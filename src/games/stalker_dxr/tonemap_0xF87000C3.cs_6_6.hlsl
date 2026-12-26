#include "./shared.h"

// ============================================================================
// S.T.A.L.K.E.R. OGSR + X-Ray DXR - Reference RenoDX HDR Compute Shader (SM 6.6)
// 100% Feature Parity with embedded v0.2-beta tonemap_cs (CRC32: 0xF87000C3)
// Shared color science, 4 HDR engines, and post-FX live in tonemap_common.hlsli.
// ============================================================================

cbuffer FrameCB : register(b0) {
  float4   invViewProj0;     // +0x000 (cb[0])
  float4   invViewProj1;     // +0x010 (cb[1])
  float4   invViewProj2;     // +0x020 (cb[2])
  float4   invViewProj3;     // +0x030 (cb[3])
  float4x4 prevViewProj;     // +0x040 (cb[4..7])
  float4x4 currViewProj;     // +0x080 (cb[8..11])
  float4   camPosTime;       // +0x0C0 (cb[12])
  float4   sunDirExposure;   // +0x0D0 (cb[13])
  float4   sunColorFlags;    // +0x0E0 (cb[14])
  float4   skyColorWeight;   // +0x0F0 (cb[15])
  float4   fogColorDensity;  // +0x100 (cb[16])
  float4   skyRotFogRange;   // +0x110 (cb[17])
  uint4    resolutionFrame;  // +0x120 (cb[18])
  uint4    sceneCounts;      // +0x130 (cb[19])
  float4   jitterDisplay;    // +0x140 (cb[20])
  float4   camDirPad;        // +0x150 (cb[21])
  uint4    tonemapParams;    // +0x160 (cb[22]): .xy=dispRes, .z=inputHeapIdx, .w=debugView
  float4   tonemapGrade;     // +0x170 (cb[23]): .x=exposure, .y=contrast, .z=saturation
  uint4    ptTuning;         // +0x180 (cb[24]): .x=tonemapMode (0..4)
  float4   ambientPad;       // +0x190 (cb[25])
  float4   toeShoulderPad;   // +0x1A0 (cb[26]): .x=toe, .y=shoulder
  float4   windParams;       // +0x1B0 (cb[27])
  float4   windPrevParams;   // +0x1C0 (cb[28])
  float4   ptLightParams;    // +0x1D0 (cb[29])
  float4   ptMatParams;      // +0x1E0 (cb[30])
  float4   ptMiscParams;     // +0x1F0 (cb[31])
  float4   volParams0;       // +0x200 (cb[32])
  float4   volParams1;       // +0x210 (cb[33])
  float4   colorGrade0;      // +0x220 (cb[34]): .x=whitePoint, .y=gamma, .z=vibrance, .w=temperature
  float4   colorGrade1;      // +0x230 (cb[35]): .x=tint, .yzw=liftRGB
  float4   colorGrade2;      // +0x240 (cb[36]): .xyz=gainRGB, .w=enableAutoExposure
  float4   autoExpParams0;   // +0x250 (cb[37])
  float4   autoExpParams1;   // +0x260 (cb[38])
  float4   postFxParams0;    // +0x270 (cb[39]): .x=bloomIntensity, .z=motionBlurStrength, .w=motionBlurMaxPx
  float4   postFxParams1;    // +0x280 (cb[40]): .x=motionBlurHudKeep, .y=casStrength, .z=vignette, .w=chromaticAb
  float4   postFxParams2;    // +0x290 (cb[41]): .x=filmGrain
  uint4    weatherTexIds;    // +0x2A0 (cb[42]): .z=rainRayQueryEnable, .w=nvgMode
  float4   cloudsColor;      // +0x2B0 (cb[43])
  float4   rainParams;       // +0x2C0 (cb[44]): .xyz=rainColor, .w=rainDensity
  float4   gamePP0;          // +0x2D0 (cb[45]): .xy=duality, .z=noiseInt, .w=grayFactor
  float4   gamePP1;          // +0x2E0 (cb[46]): .xyz=colorBase, .w=noiseGrain
  float4   gamePP2;          // +0x2F0 (cb[47]): .xyz=grayColor, .w=noiseFps
  float4   gamePP3;          // +0x300 (cb[48]): .xyz=colorAdd, .w=ppBlur
  float4   nvgParams0;       // +0x310 (cb[49]): .x=radius, .y=numTubes, .z=gain, .w=vignette
  float4   nvgParams1;       // +0x320 (cb[50]): .x=noise, .y=scanlines, .z=scintillation, .w=colorMode
  float4   dofParams0;       // +0x330 (cb[51]): .x=adsWeight, .y=dofMode, .z=adsStrength, .w=maxRadiusPx
  float4   dofParams1;       // +0x340 (cb[52]): .x=nearBlur, .y=autoFocusRange, .z=reloadBlur, .w=enableGamePP
  float4   framePad53;       // +0x350 (cb[53])
  float4   framePad54;       // +0x360 (cb[54])
  float4   framePad55;       // +0x370 (cb[55])
  float4   hemiColor;        // +0x380 (cb[56]): .xyz=hemiColor, .w=hemiScale
  float4   framePad57[16];   // +0x390..0x480 (cb[57..72], total 1168 bytes)
};

#include "./tonemap_common.hlsli"

struct AutoExposureState {
  float exposure;  // g_Exposure[0] in [0.08, 6.00], default 1.0
  float contrast;  // g_Exposure[3] in [0.50, 1.80], default 1.0
  float gamma;     // g_Exposure[4] in [0.70, 1.40], default 1.0
  float darkness;  // g_Exposure[5] in [0.00, 1.00], default 0.0
  float scotopic;  // g_Exposure[6] in [0.00, 1.00], default 0.0
};

// ----------------------------------------------------------------------------
// Exact v0.2-beta Calibrated Filmic Curves (modes 0..4)
// Modes 0, 2, 3, 4 compute linear [0..1]; Mode 1 (AgX Punchy) outputs sRGB [0..1].
// ----------------------------------------------------------------------------
float3 TonemapVanillaLinear_ACES(float3 x, float wp) {
  static const float3x3 acesIn = float3x3(
      0.61319f, 0.33951f, 0.04737f,
      0.07021f, 0.91634f, 0.01345f,
      0.02062f, 0.10957f, 0.86961f);
  static const float3x3 acesOut = float3x3(
       1.70505f, -0.62179f, -0.08326f,
      -0.13026f,  1.14080f, -0.01055f,
      -0.02400f, -0.12897f,  1.15297f);
  static const float3 ap1Luma = float3(0.272229f, 0.674082f, 0.0536895f);

  float3 ap1 = max(mul(acesIn, max(x, 0.0f)), 0.0f);
  float y1 = dot(ap1, ap1Luma);
  ap1 = lerp(y1.xxx, ap1, 0.95f);

  float3 v = ap1 * 1.15f;
  ap1 = (v * (278.5085f * v + 10.7772f)) / (v * (293.6045f * v + 88.7122f) + 80.6889f);

  float y2 = dot(ap1, ap1Luma);
  ap1 = lerp(y2.xxx, ap1, 0.93f);
  float3 rgb = saturate(mul(acesOut, ap1));

  float w = max(wp, 1.0f) * 1.15f;
  float wScale = (w * (278.5085f * w + 10.7772f)) / (w * (293.6045f * w + 88.7122f) + 80.6889f);
  return saturate(rgb / max(wScale, 0.25f));
}

float3 TonemapVanillaEncoded_AgX(float3 x, float wp, float aeDark) {
  static const float3x3 agxInset = float3x3(
      0.84247905f, 0.07843360f, 0.07922374f,
      0.04232824f, 0.87846863f, 0.07916613f,
      0.04237565f, 0.07843360f, 0.87914300f);
  static const float3x3 agxOutset = float3x3(
       1.19687903f, -0.09802088f, -0.09902974f,
      -0.05289685f,  1.15190315f, -0.09896117f,
      -0.05297164f, -0.09804345f,  1.15107369f);

  float maxEv = clamp(log2(max(wp, 1.0f)) + 1.44110596f + 0.65f * saturate(aeDark), 1.0f, 7.0f);
  float3 v = max(mul(agxInset, max(x, 0.0f)), 1e-10f);
  float3 ev = clamp(log2(v), -12.4739304f, maxEv);
  v = (ev + 12.4739304f) / (maxEv + 12.4739304f);

  float3 v2 = v * v;
  float3 v4 = v2 * v2;
  v = 15.5f * v4 * v2 - 40.14f * v4 * v + 31.96f * v4 - 6.868f * v2 * v + 0.4298f * v2 + 0.1191f * v - 0.00232f;
  v = saturate(mul(agxOutset, saturate(v)));

  float3 low  = 0.46f * pow(max(v / 0.46f, 1e-6f), 1.10f);
  float3 high = 1.0f - 0.54f * pow(max((1.0f - v) / 0.54f, 1e-6f), 1.06f);
  v.r = (v.r < 0.46f) ? low.r : high.r;
  v.g = (v.g < 0.46f) ? low.g : high.g;
  v.b = (v.b < 0.46f) ? low.b : high.b;

  float y = Luma709(v);
  return saturate(lerp(y.xxx, v, 1.14f));
}

float3 TonemapVanillaLinear_Khronos(float3 x, float wp) {
  x = max(x, 0.0f);
  float mn = min(x.r, min(x.g, x.b));
  float offset = (mn < 0.08f) ? (mn - 6.25f * mn * mn) : 0.04f;
  x -= offset;
  float peak = max(x.r, max(x.g, x.b));
  const float startCompression = 0.76f;
  if (peak < startCompression) return saturate(x);
  float d = clamp(wp / 6.0f, 0.35f, 2.5f) * 0.24f;
  float newPeak = 1.0f - (d * d) / (peak + d - startCompression);
  float3 scaled = x * (newPeak / max(peak, 1e-5f));
  float g = 1.0f - 1.0f / (1.0f + 0.15f * (peak - newPeak));
  return saturate(lerp(scaled, newPeak.xxx, g));
}

float3 TonemapVanillaLinear_Hable(float3 x, float wp) {
  float3 curr = HableCurveSDR(max(x, 0.0f) * 1.85f);
  float whiteScale = 1.0f / max(HableCurveSDR((max(wp, 1.0f) * 1.85f).xxx).x, 1e-4f);
  return saturate(curr * whiteScale);
}

float3 TonemapVanillaLinear_GT(float3 x, float wp) {
  float3 xs = max(x, 0.0f) * 1.05f;
  float l = clamp(clamp(wp / 6.0f, 0.35f, 2.5f) * 0.42f, 0.15f, 0.72f);
  const float m = 0.22f;
  float l0 = 0.78f * l;
  float S0 = m + l0;
  float tailSpan = 0.78f - l0;
  float3 w0 = 1.0f - smoothstep(0.0f, m, xs);
  float3 w2 = step(S0.xxx, xs);
  float3 w1 = 1.0f - w0 - w2;
  float3 T = m * pow(max(xs / m, 1e-6f), 1.25f);
  float3 L = xs;
  float3 S = 1.0f - tailSpan * exp(-(xs - S0) / tailSpan);
  return saturate(T * w0 + L * w1 + S * w2);
}

float3 EvaluateVanillaLinear(float3 x, uint tmMode, float wp, float aeDark) {
  if (tmMode == 0u) return TonemapVanillaLinear_ACES(x, wp);
  if (tmMode == 1u) return renodx::color::srgb::Decode(TonemapVanillaEncoded_AgX(x, wp, aeDark));
  if (tmMode == 2u) return TonemapVanillaLinear_Khronos(x, wp);
  if (tmMode == 3u) return TonemapVanillaLinear_Hable(x, wp);
  return TonemapVanillaLinear_GT(x, wp);
}

float3 EvaluateVanillaEncoded(float3 x, uint tmMode, float wp, float aeDark) {
  if (tmMode == 1u) return TonemapVanillaEncoded_AgX(x, wp, aeDark);
  return renodx::color::srgb::Encode(EvaluateVanillaLinear(x, tmMode, wp, aeDark));
}

// ----------------------------------------------------------------------------
// v0.2-beta Resolution-Independent Radiation Static & OGSR Game Post-FX
// ----------------------------------------------------------------------------
float3 ApplyGamePP_v02(float3 g22, float2 uv, float2 dispF, bool clampSdr) {
  if (dofParams1.w <= 0.5f) return g22;
  float noiseInt = saturate(gamePP0.z);
  float grayF    = saturate(gamePP0.w);
  float3 colBase = gamePP1.xyz;
  float noiseGr  = max(0.1f, gamePP1.w);
  float3 grayCol = gamePP2.xyz;
  float noiseFps = max(1.0f, gamePP2.w);
  float3 colAdd  = gamePP3.xyz;

  bool hasBase = (dot(colBase, colBase) >= 1e-6f);
  bool hasAdd  = (dot(colAdd, colAdd)   >= 1e-6f);
  if (!hasBase && noiseInt < 1e-4f && grayF < 1e-4f && !hasAdd) return g22;
  if (!hasBase) colBase = float3(0.5f, 0.5f, 0.5f);

  if (grayF > 1e-4f) {
    float gVal = dot(g22, grayCol);
    g22 = lerp(g22, gVal.xxx, grayF);
  }
  if (noiseInt > 1e-4f) {
    uint nf = (uint)floor(camPosTime.w * noiseFps);
    float blockSize = max(1.0f, dispF.y * (2.0f / 1080.0f) * clamp(noiseGr, 0.35f, 3.0f));
    float2 pxPos = uv * dispF;
    uint2 bPx = uint2(floor(pxPos / blockSize));
    uint2 fPx = uint2(floor(pxPos));
    uint hBlockA = XxHash32(bPx.x, bPx.y, nf);
    uint hBlockB = XxHash32(bPx.x, bPx.y, nf ^ 2654435769u);
    uint hFine   = XxHash32(fPx.x, fPx.y, nf ^ 1367130551u);

    float rBlockA = float(hBlockA >> 8) * 5.96046448e-8f;
    float rBlockB = float(hBlockB >> 8) * 5.96046448e-8f;
    float rFine   = float(hFine   >> 8) * 5.96046448e-8f;

    float nMul = 0.14f + (rBlockA * 0.72f + rFine * 0.28f) * 1.72f;
    float brightSpk = smoothstep(0.976f, 0.996f, rBlockB) * (noiseInt * 0.95f);
    float darkDrop  = (1.0f - smoothstep(0.002f, 0.018f, rBlockB)) * (noiseInt * 0.35f);
    float3 noisy = g22 * nMul + (brightSpk - darkDrop);
    if (clampSdr) {
      noisy = saturate(noisy);
    } else {
      noisy = max(noisy, min(g22, 0.0f));
    }
    g22 = lerp(g22, noisy, noiseInt);
  }
  g22 = (g22 * colBase + colAdd) * 2.0f;
  if (clampSdr) {
    g22 = saturate(g22);
  }
  return g22;
}

// ----------------------------------------------------------------------------
// Core Per-Pixel Pipeline (exact v0.2-beta parity + Zone HDR)
// Returns perceptual PQ [0..1] for HDR-safe FidelityFX CAS
// ----------------------------------------------------------------------------
float3 ComputePixelPQ(int2 px, uint dispW, uint dispH, AutoExposureState ae) {
  Texture2D<float4> texScene = ResourceDescriptorHeap[NonUniformResourceIndex(tonemapParams.z)];
  Texture2D<float>  texDepth = ResourceDescriptorHeap[14];
  Texture2D<float2> texMvec  = ResourceDescriptorHeap[15];
  Texture2D<float4> texBloom = ResourceDescriptorHeap[25];

  px = clamp(px, int2(0, 0), int2((int)dispW - 1, (int)dispH - 1));
  float2 dispF = float2(dispW, dispH);
  float2 uv = (float2(px) + 0.5f) / dispF;

  float3 col = texScene.SampleLevel(g_SampClamp, uv, 0).rgb;
  if (IsBadColor(col)) col = 0.0f;

  // Debug views (F10)
  if (tonemapParams.w != 0u) {
    float3 dbgLin = renodx::color::gamma::DecodeSafe(saturate(col), 2.2f);
    float3 dbg2020 = max(renodx::color::bt2020::from::BT709(dbgLin), 0.0f);
    return renodx::color::pq::EncodeSafe(dbg2020 * max(RENODX_DIFFUSE_WHITE_NITS, 40.0f), 1.0f);
  }

  // Depth load (render res with jitter offset) + 5-tap cross minDepth for HUD weapon protection
  uint depthW, depthH;
  texDepth.GetDimensions(depthW, depthH);
  float2 depthF = float2(max(1u, depthW), max(1u, depthH));
  int2 depthMax = int2((int)depthW - 1, (int)depthH - 1);
  int2 dPx = clamp(int2(floor(uv * depthF - jitterDisplay.xy)), int2(0, 0), depthMax);

  float depthC = texDepth.Load(int3(dPx, 0));
  float depthL = texDepth.Load(int3(clamp(dPx + int2(-1, 0), int2(0, 0), depthMax), 0));
  float depthR = texDepth.Load(int3(clamp(dPx + int2( 1, 0), int2(0, 0), depthMax), 0));
  float depthU = texDepth.Load(int3(clamp(dPx + int2( 0,-1), int2(0, 0), depthMax), 0));
  float depthD = texDepth.Load(int3(clamp(dPx + int2( 0, 1), int2(0, 0), depthMax), 0));
  float minDepth = min(depthC, min(min(depthL, depthR), min(depthU, depthD)));

  // 1) OGSR GamePP Duality (*0.25 in v0.2-beta) + 4-tap heavy-radiation blur (ppBlur)
  if (dofParams1.w > 0.5f) {
    float2 dualOff = gamePP0.xy * 0.25f;
    if (dot(dualOff, dualOff) > 1e-7f) {
      float3 cA = texScene.SampleLevel(g_SampClamp, clamp(uv - dualOff, 0.001f, 0.999f), 0).rgb;
      float3 cB = texScene.SampleLevel(g_SampClamp, clamp(uv + dualOff, 0.001f, 0.999f), 0).rgb;
      if (!IsBadColor(cA) && !IsBadColor(cB)) {
        col = 0.5f * (cA + cB);
      }
    }

    float ppBlur = saturate(gamePP3.w);
    if (ppBlur > 0.01f) {
      float2 blurOffUv = (ppBlur * 2.5f) / dispF;
      float3 t0 = texScene.SampleLevel(g_SampClamp, uv + float2( blurOffUv.x,  blurOffUv.y), 0).rgb;
      float3 t1 = texScene.SampleLevel(g_SampClamp, uv + float2(-blurOffUv.x,  blurOffUv.y), 0).rgb;
      float3 t2 = texScene.SampleLevel(g_SampClamp, uv + float2( blurOffUv.x, -blurOffUv.y), 0).rgb;
      float3 t3 = texScene.SampleLevel(g_SampClamp, uv + float2(-blurOffUv.x, -blurOffUv.y), 0).rgb;
      float3 blurred = col * 0.36f + (t0 + t1 + t2 + t3) * 0.16f;
      if (!IsBadColor(blurred)) {
        col = lerp(col, blurred, ppBlur * 0.75f);
      }
    }
  }

  // Determine active HDR path for this pixel (Split-Screen A/B Left runs 1:1 Vanilla SDR)
  bool isSplitLeftPx = (RENODX_TONE_MAP_TYPE >= 0.5f &&
                        STALKER_DEBUG_MODE > 0.5f && STALKER_DEBUG_MODE < 1.5f &&
                        uv.x < STALKER_SPLIT_POSITION);
  bool useHdrPath = (RENODX_TONE_MAP_TYPE >= 0.5f) && !isSplitLeftPx;
  float2 centered = uv - 0.5f;

  // 2-5) CA, DoF, Motion Blur, and 5-Mip HDR Bloom
  float dofBlend = ApplyDepthOfFieldAndCA(
      texScene, texDepth, uv, dispF, depthF, depthMax, depthC, minDepth, centered, useHdrPath, col);
  ApplyMotionBlurAndBloom(
      texScene, texDepth, texMvec, texBloom, px, uv, dispF, depthF, depthMax, depthC, minDepth, dofBlend, useHdrPath, col);

  // 6) 3D Ray-Traced Rain Streaks (v0.2-beta hemisphere ambient + normalized HDR sun)
  float3 skyAmb = pow(max(hemiColor.xyz,  float3(0.02f, 0.02f, 0.03f)), 2.2f) * (max(hemiColor.w, 0.0f) * 0.28f) +
                  pow(max(ambientPad.xyz, float3(0.02f, 0.02f, 0.03f)), 2.2f) * 0.14f;
  ApplyRayTracedRain(texScene, uv, dispF, depthC, skyAmb, true, col);

  // 7) Main Color Grading + Reference RenoDX HDR Tone Mapping vs Night Vision (NVG)
  float paperWhite = max(RENODX_DIFFUSE_WHITE_NITS, 40.0f);
  float sdrWhite   = isSplitLeftPx ? 203.0f : paperWhite;
  float peakNits   = max(RENODX_PEAK_WHITE_NITS, paperWhite);
  float gammaMode  = RENODX_GAMMA_CORRECTION;
  float compPeakRatio = ComputeCompensatedPeakRatio(peakNits / paperWhite, gammaMode);
  bool useGamutCompress = (STALKER_GAMUT_COMPRESSION >= 0.5f);

  float3 outLinRelPW = 0.0f;

  if (!useHdrPath) {
    // Exact 1:1 v0.2-beta Vanilla SDR encoded chain (NO double-encoding)
    float3 vanillaEncoded;
    if (weatherTexIds.w == 0u) {
      float3 c = max(col, 0.0f) * (tonemapGrade.x * ae.exposure);

      float temp = colorGrade0.w;
      float tint = colorGrade1.x;
      if (abs(temp) >= 1e-4f || abs(tint) >= 1e-4f) {
        float3 wb = max(float3(
            1.0f + tint * 0.10f + temp * 0.24f,
            1.0f - tint * 0.16f,
            1.0f + tint * 0.10f - temp * 0.24f), 0.25f);
        float wbL = max(0.25f, Luma709(wb));
        c = max(c * (wb / wbL), 0.0f);
      }

      c *= max(colorGrade2.xyz, 0.0f);

      float cToe = clamp(tonemapGrade.y * toeShoulderPad.x * ae.contrast, 0.30f, 2.35f);
      float cShd = clamp(tonemapGrade.y * toeShoulderPad.y * (1.0f - 0.14f * saturate(ae.darkness)), 0.30f, 2.35f);
      if (abs(cToe - 1.0f) > 0.001f || abs(cShd - 1.0f) > 0.001f) {
        float3 tBlend = smoothstep(0.063f, 0.405f, c);
        float3 p = lerp(cToe.xxx, cShd.xxx, tBlend);
        float3 shaped = 0.18f * pow(max(c, 1e-6f) / 0.18f, p);
        c.r = (c.r <= 1e-7f) ? 0.0f : shaped.r;
        c.g = (c.g <= 1e-7f) ? 0.0f : shaped.g;
        c.b = (c.b <= 1e-7f) ? 0.0f : shaped.b;
      }

      float3 lift = colorGrade1.yzw;
      if (dot(lift, lift) > 1e-7f) {
        float yL = Luma709(c);
        c = max(c + lift * (0.18f * exp(-yL * 4.5f)), 0.0f);
      }

      float yPre = Luma709(c);
      float darkDesat = saturate(ae.scotopic) * 0.24f * exp(-yPre * 24.0f);
      float vib = colorGrade0.z;
      float sat = tonemapGrade.z;
      if (abs(vib) > 0.001f || abs(sat - 1.0f) > 0.001f || darkDesat > 0.001f) {
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float satCur = (mx > 1e-5f) ? ((mx - mn) / mx) : 0.0f;
        float sTot = max(0.0f, (sat + vib * (1.0f - satCur)) * (1.0f - darkDesat));
        c = max(lerp(yPre.xxx, c, sTot), 0.0f);
      }

      vanillaEncoded = EvaluateVanillaEncoded(c, ptTuning.x, colorGrade0.x, ae.darkness);

      float gammaEff = clamp(colorGrade0.y * ae.gamma, 0.55f, 1.85f);
      if (abs(gammaEff - 1.0f) > 0.001f) {
        vanillaEncoded = pow(max(vanillaEncoded, 0.0f), 1.0f / gammaEff);
      }
      vanillaEncoded = saturate(vanillaEncoded);

      float vig = saturate(postFxParams1.z);
      if (vig > 1e-4f) {
        float2 vd = float2(centered.x * 1.12f, centered.y);
        float v = saturate(1.0f - dot(vd, vd) * 0.85f);
        vanillaEncoded *= (1.0f - vig + vig * v * v);
      }
    } else {
      vanillaEncoded = EvaluateNightVisionSDR(col, uv, dispF, centered, depthC, ae.exposure);
    }

    vanillaEncoded = ApplyGamePP_v02(vanillaEncoded, uv, dispF, true);
    outLinRelPW = renodx::color::gamma::DecodeSafe(vanillaEncoded, 2.2f);
  } else {
    // 4 Official RenoDX HDR Engines
    if (weatherTexIds.w == 0u) {
      float3 c = max(col, 0.0f) * (tonemapGrade.x * ae.exposure);

      float temp = colorGrade0.w;
      float tint = colorGrade1.x;
      if (abs(temp) >= 1e-4f || abs(tint) >= 1e-4f) {
        float3 wb = max(float3(
            1.0f + tint * 0.10f + temp * 0.24f,
            1.0f - tint * 0.16f,
            1.0f + tint * 0.10f - temp * 0.24f), 0.25f);
        float wbL = max(0.25f, Luma709(wb));
        c = max(c * (wb / wbL), 0.0f);
      }

      c *= max(colorGrade2.xyz, 0.0f);

      float cToe = clamp(tonemapGrade.y * toeShoulderPad.x * ae.contrast, 0.30f, 2.35f);
      float cShd = clamp(tonemapGrade.y * toeShoulderPad.y * (1.0f - 0.14f * saturate(ae.darkness)), 0.30f, 2.35f);
      if (abs(cToe - 1.0f) > 0.001f || abs(cShd - 1.0f) > 0.001f) {
        float3 tBlend = smoothstep(0.063f, 0.405f, c);
        float3 p = lerp(cToe.xxx, cShd.xxx, tBlend);
        float3 shaped = 0.18f * pow(max(c, 1e-6f) / 0.18f, p);
        c.r = (c.r <= 1e-7f) ? 0.0f : shaped.r;
        c.g = (c.g <= 1e-7f) ? 0.0f : shaped.g;
        c.b = (c.b <= 1e-7f) ? 0.0f : shaped.b;
      }

      float3 lift = colorGrade1.yzw;
      if (dot(lift, lift) > 1e-7f) {
        float yL = Luma709(c);
        c = max(c + lift * (0.18f * exp(-yL * 4.5f)), 0.0f);
      }

      float yPre = Luma709(c);
      float darkDesat = saturate(ae.scotopic) * 0.24f * exp(-yPre * 24.0f);
      float vib = colorGrade0.z;
      float sat = tonemapGrade.z;
      if (abs(vib) > 0.001f || abs(sat - 1.0f) > 0.001f || darkDesat > 0.001f) {
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float satCur = (mx > 1e-5f) ? ((mx - mn) / mx) : 0.0f;
        float sTot = max(0.0f, (sat + vib * (1.0f - satCur)) * (1.0f - darkDesat));
        c = max(lerp(yPre.xxx, c, sTot), 0.0f);
      }

      float exposure   = max(RENODX_TONE_MAP_EXPOSURE, 0.05f);
      float highlights = max(RENODX_TONE_MAP_HIGHLIGHTS, 0.05f);
      float shadows    = max(RENODX_TONE_MAP_SHADOWS, 0.05f);
      float contrast   = max(RENODX_TONE_MAP_CONTRAST, 0.05f);
      float saturation = max(RENODX_TONE_MAP_SATURATION, 0.0f);
      float hiSat      = max(RENODX_TONE_MAP_HIGHLIGHT_SAT, 0.0f);
      float blowout    = saturate(RENODX_TONE_MAP_BLOWOUT);
      float flare      = saturate(RENODX_TONE_MAP_FLARE);
      float hueCorr    = saturate(RENODX_TONE_MAP_HUE_CORRECTION);
      int hueProc      = (RENODX_TONE_MAP_HUE_PROCESSOR > 1.5f) ? 2 :
                         ((RENODX_TONE_MAP_HUE_PROCESSOR > 0.5f) ? 1 : 0);

      // Selective OLED Near-Black micro-detail (identity at 0.0 pure black!)
      c = ApplyZoneNearBlackProtect(c, STALKER_SHADOW_FLOOR_PROTECT);

      float tmType = RENODX_TONE_MAP_TYPE;
      if (tmType < 1.5f) {
        c = ApplyLinearFlare(c, flare);
        c = renodx::color::grade::UserColorGrading(
            c, exposure, highlights, shadows, contrast, saturation, 0.0f, 0.0f);
        float3 sdrVanilla = EvaluateVanillaLinear(max(c, 0.0f), ptTuning.x, colorGrade0.x, ae.darkness);
        outLinRelPW = TonemapHDR_VanillaPlus(
            c, sdrVanilla, compPeakRatio, hueProc, hueCorr, hiSat, blowout);
      } else if (tmType < 2.5f) {
        outLinRelPW = TonemapHDR_RenoDRT(
            c, compPeakRatio,
            exposure, highlights, shadows, contrast, saturation,
            hiSat, blowout, flare, hueCorr, (float)hueProc, STALKER_RENO_DRT_METHOD);
      } else if (tmType < 3.5f) {
        outLinRelPW = TonemapHDR_PsychoV30(
            c, compPeakRatio,
            exposure, highlights, shadows, contrast, saturation,
            hiSat, blowout, flare, useGamutCompress);
      } else {
        c = ApplyLinearFlare(c, flare);
        c = renodx::color::grade::UserColorGrading(
            c, exposure, highlights, shadows, contrast, saturation, 0.0f, 0.0f);
        outLinRelPW = TonemapHDR_ACES13(
            c, compPeakRatio, paperWhite, hueProc, hueCorr, hiSat, blowout);
      }

      // Peak-safe & WCG-safe C1-continuous Adaptive Gamma (g_Exposure[4])
      float gammaEff = clamp(colorGrade0.y * ae.gamma, 0.55f, 1.85f);
      if (abs(gammaEff - 1.0f) > 0.001f) {
        float y = renodx::color::y::from::BT709(outLinRelPW);
        if (y > 1e-7f) {
          float invG = 1.0f / gammaEff;
          float yShaped;
          if (y <= 1.0f) {
            yShaped = pow(y, invG);
          } else {
            float headSpan = max(compPeakRatio - 1.0f, 0.25f);
            float u = saturate((y - 1.0f) / headSpan);
            float f = (invG * u) / (1.0f + (invG - 1.0f) * u);
            yShaped = min(1.0f + headSpan * f, compPeakRatio);
          }
          outLinRelPW *= (yShaped / y);
        }
      }

      // Vignette (HDR & WCG-safe linear multiply)
      float vig = saturate(postFxParams1.z * max(STALKER_CUSTOM_VIGNETTE, 0.0f));
      if (vig > 1e-4f) {
        float2 vd = float2(centered.x * 1.12f, centered.y);
        float v = saturate(1.0f - dot(vd, vd) * 0.85f);
        outLinRelPW *= (1.0f - vig + vig * v * v);
      }
    } else {
      float3 nvgSdr = EvaluateNightVisionSDR(col, uv, dispF, centered, depthC, ae.exposure);
      outLinRelPW = renodx::color::gamma::DecodeSafe(nvgSdr, 2.2f) * max(STALKER_NVG_PEAK_MULT, 0.25f);
    }

    // Apply v0.2 GamePP in Extended Gamma 2.2 (SignPow preserves >1.0 HDR & <0.0 WCG!)
    if (dofParams1.w > 0.5f) {
      float3 g22 = renodx::color::gamma::EncodeSafe(outLinRelPW, 2.2f);
      g22 = ApplyGamePP_v02(g22, uv, dispF, false);
      outLinRelPW = renodx::color::gamma::DecodeSafe(g22, 2.2f);
    }
  }

  // Convert to TRUE display-referred linear nits (applying Gamma Correction on 3D HDR)
  float3 outNitsBT709;
  if (useHdrPath) {
    float3 displayRelPW = ApplyGammaTo3D(outLinRelPW, gammaMode);
    outNitsBT709 = displayRelPW * paperWhite;
  } else {
    outNitsBT709 = saturate(outLinRelPW) * sdrWhite;
  }

  // Encode into BT.2020 ST.2084 PQ [0..1] for WCG-safe FidelityFX CAS!
  float3 outNitsBT2020 = ConvertBT709ToBT2020Safe(outNitsBT709, useHdrPath && useGamutCompress);
  return renodx::color::pq::EncodeSafe(outNitsBT2020, 1.0f);
}

// ----------------------------------------------------------------------------
// Main Compute Entrypoint ([numthreads(8, 8, 1)])
// ----------------------------------------------------------------------------
[numthreads(8, 8, 1)]
void main(
    uint3 dtid : SV_DispatchThreadID,
    uint3 gtid : SV_GroupThreadID,
    uint3 gid  : SV_GroupID,
    uint  gidx : SV_GroupIndex) {
  uint dispW = tonemapParams.x;
  uint dispH = tonemapParams.y;

  AutoExposureState ae;
  ae.exposure = 1.0f;
  ae.contrast = 1.0f;
  ae.gamma    = 1.0f;
  ae.darkness = 0.0f;
  ae.scotopic = 0.0f;

  if (colorGrade2.w > 0.5f) {
    float e0 = g_Exposure[0];
    if (!isnan(e0) && !isinf(e0) && e0 >= 0.08f && e0 <= 6.0f) ae.exposure = e0;
    float e3 = g_Exposure[3];
    if (!isnan(e3) && !isinf(e3) && e3 >= 0.50f && e3 <= 1.80f) ae.contrast = e3;
    float e4 = g_Exposure[4];
    if (!isnan(e4) && !isinf(e4) && e4 >= 0.70f && e4 <= 1.40f) ae.gamma = e4;
    float e5 = g_Exposure[5];
    if (!isnan(e5) && !isinf(e5) && e5 >= 0.0f && e5 <= 1.0f) ae.darkness = e5;
    float e6 = g_Exposure[6];
    if (!isnan(e6) && !isinf(e6) && e6 >= 0.0f && e6 <= 1.0f) ae.scotopic = e6;
  }

  // Populate 10x10 shared tile (8x8 + 1px border) in BT.2020 ST.2084 PQ [0..1]
  int2 tileOrigin = int2(gid.xy * 8u) - int2(1, 1);
  if (gidx < 100u) {
    uint ty = gidx / 10u;
    uint tx = gidx % 10u;
    s_CasTile[ty][tx] = ComputePixelPQ(tileOrigin + int2((int)tx, (int)ty), dispW, dispH, ae);
  }
  uint gidx2 = gidx + 64u;
  if (gidx2 < 100u) {
    uint ty = gidx2 / 10u;
    uint tx = gidx2 % 10u;
    s_CasTile[ty][tx] = ComputePixelPQ(tileOrigin + int2((int)tx, (int)ty), dispW, dispH, ae);
  }

  GroupMemoryBarrierWithGroupSync();

  FinalizeCasGrainAndWriteOutput(dtid.xy, gtid.xy, dispW, dispH);
}
