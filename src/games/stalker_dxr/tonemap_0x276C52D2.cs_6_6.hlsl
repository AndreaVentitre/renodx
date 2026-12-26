#include "./shared.h"

// ============================================================================
// S.T.A.L.K.E.R. OGSR + X-Ray DXR - Reference RenoDX HDR Compute Shader (SM 6.6)
// 100% Feature Parity with v0.1-beta tonemap_cs.cso (CRC32: 0x276C52D2)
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
  uint4    tonemapParams;    // +0x160 (cb[22]): .xy=dispRes, .z=inputHeapIdx(7/8), .w=debugView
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
  float4   gamePP3;          // +0x300 (cb[48]): .xyz=colorAdd
  float4   nvgParams0;       // +0x310 (cb[49]): .x=radius, .y=numTubes, .z=gain, .w=vignette
  float4   nvgParams1;       // +0x320 (cb[50]): .x=noise, .y=scanlines, .z=scintillation, .w=colorMode
  float4   dofParams0;       // +0x330 (cb[51]): .x=adsWeight, .y=dofMode, .z=adsStrength, .w=maxRadiusPx
  float4   dofParams1;       // +0x340 (cb[52]): .x=nearBlur, .y=autoFocusRange, .z=reloadBlur, .w=enableGamePP
};

#include "./tonemap_common.hlsli"

// ----------------------------------------------------------------------------
// Exact v0.1-beta Vanilla SDR Tonemappers (modes 0..4, linear [0..1])
// ----------------------------------------------------------------------------
float3 TonemapVanillaSDR_ACES(float3 x) {
  x = max(x, 0.0f);
  return saturate((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f));
}

float3 TonemapVanillaSDR_AgX(float3 x) {
  static const float3x3 agxInset = float3x3(
      0.8424791f, 0.0784336f, 0.0792237f,
      0.0423282f, 0.8784686f, 0.0791661f,
      0.0423757f, 0.0784336f, 0.8791430f);
  static const float3x3 agxOutset = float3x3(
       1.1968790f, -0.0980209f, -0.0990297f,
      -0.0528969f,  1.1519030f, -0.0989612f,
      -0.0529716f, -0.0980435f,  1.1510740f);
  float3 v = max(mul(agxInset, max(x, 0.0f)), 1e-10f);
  v = saturate((log2(v) + 12.47393f) / 16.5f);
  float3 v2 = v * v;
  float3 v4 = v2 * v2;
  v = 15.5f * v4 * v2 - 40.14f * v4 * v + 31.96f * v4 - 6.868f * v2 * v + 0.4298f * v2 + 0.1191f * v - 0.00232f;
  v = max(mul(agxOutset, saturate(v)), 0.0f);
  return saturate(pow(v, 2.2f));
}

float3 TonemapVanillaSDR_Khronos(float3 x) {
  x = max(x, 0.0f);
  float mn = min(x.r, min(x.g, x.b));
  float offset = (mn < 0.08f) ? (mn - 6.25f * mn * mn) : 0.04f;
  x = max(x - offset, 0.0f);
  float peak = max(x.r, max(x.g, x.b));
  const float startCompression = 0.76f;
  if (peak <= startCompression) return saturate(x);
  const float d = 1.0f - startCompression;
  float newPeak = 1.0f - (d * d) / (peak + d - startCompression);
  float3 scaled = x * (newPeak / max(peak, 1e-5f));
  float g = 1.0f - 1.0f / (1.0f + 0.15f * (peak - newPeak));
  return saturate(lerp(scaled, newPeak.xxx, g));
}

float3 TonemapVanillaSDR_Hable(float3 x, float whitePoint) {
  float wp = max(whitePoint, 1.5f);
  float3 curr = HableCurveSDR(max(x, 0.0f) * 2.0f);
  float3 whiteScale = 1.0f / max(HableCurveSDR(wp.xxx), 1e-4f);
  return saturate(curr * whiteScale);
}

float3 TonemapVanillaSDR_GT(float3 x) {
  x = max(x, 0.0f);
  const float P = 1.0f;
  const float a = 1.0f;
  const float m = 0.22f;
  const float l = 0.40f;
  const float c = 1.33f;
  const float l0 = ((P - m) * l) / a;
  const float S0 = m + l0;
  const float S1 = m + a * l0;
  const float C2 = (a * P) / max(P - S1, 1e-4f);
  const float CP = -C2 / P;
  float3 w0 = 1.0f - smoothstep(0.0f, m, x);
  float3 w2 = step(m + l0, x);
  float3 w1 = 1.0f - w0 - w2;
  float3 T = m * pow(max(x / m, 1e-6f), c);
  float3 L = m + a * (x - m);
  float3 S = P - (P - S1) * exp(CP * (x - S0));
  return saturate(T * w0 + L * w1 + S * w2);
}

float3 EvaluateVanillaSDR(float3 x, uint tmMode, float wp) {
  if (tmMode == 0u) return TonemapVanillaSDR_ACES(x);
  if (tmMode == 1u) return TonemapVanillaSDR_AgX(x);
  if (tmMode == 2u) return TonemapVanillaSDR_Khronos(x);
  if (tmMode == 3u) return TonemapVanillaSDR_Hable(x, wp);
  return TonemapVanillaSDR_GT(x);
}

// ----------------------------------------------------------------------------
// Core Per-Pixel Pipeline (exact v0.1-beta parity + Zone HDR)
// Returns perceptual PQ [0..1] for HDR-safe FidelityFX CAS
// ----------------------------------------------------------------------------
float3 ComputePixelPQ(int2 px, uint dispW, uint dispH, float autoExp) {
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

  // 1) OGSR GamePP Duality (concussion / radiation double-vision)
  if (dofParams1.w > 0.5f) {
    float2 dualOff = gamePP0.xy * 0.5f;
    if (dot(dualOff, dualOff) > 1e-7f) {
      float3 cA = texScene.SampleLevel(g_SampClamp, clamp(uv - dualOff, 0.001f, 0.999f), 0).rgb;
      float3 cB = texScene.SampleLevel(g_SampClamp, clamp(uv + dualOff, 0.001f, 0.999f), 0).rgb;
      if (!IsBadColor(cA) && !IsBadColor(cB)) {
        col = 0.5f * (cA + cB);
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

  // 6) 3D Ray-Traced Rain Streaks
  float3 skyAmb = pow(max(skyColorWeight.xyz, float3(0.10f, 0.11f, 0.14f)), 2.2f) * 0.24f +
                  pow(max(ambientPad.xyz,     float3(0.05f, 0.05f, 0.07f)), 2.2f) * 0.14f;
  ApplyRayTracedRain(texScene, uv, dispF, depthC, skyAmb, false, col);

  // 7) Main Color Grading + Reference RenoDX HDR Tone Mapping vs Night Vision (NVG)
  float paperWhite = max(RENODX_DIFFUSE_WHITE_NITS, 40.0f);
  float sdrWhite   = isSplitLeftPx ? 203.0f : paperWhite;
  float peakNits   = max(RENODX_PEAK_WHITE_NITS, paperWhite);
  float gammaMode  = RENODX_GAMMA_CORRECTION;
  float compPeakRatio = ComputeCompensatedPeakRatio(peakNits / paperWhite, gammaMode);
  bool useGamutCompress = (STALKER_GAMUT_COMPRESSION >= 0.5f);

  float3 outLinRelPW = 0.0f;

  if (weatherTexIds.w == 0u) {
    float expScale = tonemapGrade.x * autoExp;
    float3 c = max(col, 0.0f) * expScale;

    // White Balance (Temperature & Tint)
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

    // Gain (Highlights RGB)
    c *= max(colorGrade2.xyz, 0.0f);

    // Contrast + Toe / Shoulder pivoted around 0.18 mid-gray
    float cToe = clamp(tonemapGrade.y * toeShoulderPad.x, 0.25f, 2.5f);
    float cShd = clamp(tonemapGrade.y * toeShoulderPad.y, 0.25f, 2.5f);
    if (abs(cToe - 1.0f) > 0.001f || abs(cShd - 1.0f) > 0.001f) {
      float3 tBlend = smoothstep(0.072f, 0.396f, c);
      float3 p = lerp(cToe.xxx, cShd.xxx, tBlend);
      float3 shaped = 0.18f * pow(max(c / 0.18f, 1e-6f), p);
      c.r = (c.r <= 1e-7f) ? 0.0f : shaped.r;
      c.g = (c.g <= 1e-7f) ? 0.0f : shaped.g;
      c.b = (c.b <= 1e-7f) ? 0.0f : shaped.b;
    }

    // Lift (Shadows RGB, exponential shadow mask)
    float3 lift = colorGrade1.yzw;
    if (dot(lift, lift) > 1e-7f) {
      float yL = Luma709(c);
      c = max(c + lift * (0.18f * exp(-yL * 6.492127f)), 0.0f);
    }

    // Vibrance & Saturation
    float vib = colorGrade0.z;
    float sat = tonemapGrade.z;
    if (abs(vib) > 0.001f || abs(sat - 1.0f) > 0.001f) {
      float y = Luma709(c);
      float mx = max(c.r, max(c.g, c.b));
      float mn = min(c.r, min(c.g, c.b));
      float satCur = (mx > 1e-5f) ? ((mx - mn) / mx) : 0.0f;
      float sTot = max(0.0f, sat + vib * (1.0f - satCur));
      c = max(lerp(y.xxx, c, sTot), 0.0f);
    }

    float wp = colorGrade0.x;
    uint tmMode = ptTuning.x;

    if (!useHdrPath) {
      outLinRelPW = EvaluateVanillaSDR(c, tmMode, wp);
    } else {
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
        float3 sdrVanilla = EvaluateVanillaSDR(max(c, 0.0f), tmMode, wp);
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
    }

    // In-game Gamma / Midtones (WCG-safe SignPow: never clips > 1.0 or negative WCG!)
    float gammaVal = colorGrade0.y;
    if (abs(gammaVal - 1.0f) > 0.001f) {
      float invG = 1.0f / clamp(gammaVal, 0.5f, 2.0f);
      outLinRelPW = renodx::math::SignPow(outLinRelPW, invG.xxx);
    }

    // Vignette (HDR & WCG-safe linear multiply)
    float vig = saturate(postFxParams1.z * (useHdrPath ? max(STALKER_CUSTOM_VIGNETTE, 0.0f) : 1.0f));
    if (vig > 1e-4f) {
      float2 vd = float2(centered.x * 1.12f, centered.y);
      float v = saturate(1.0f - dot(vd, vd) * 0.85f);
      outLinRelPW *= (1.0f - vig + vig * v * v);
    }
  } else {
    float3 nvgSdr = EvaluateNightVisionSDR(col, uv, dispF, centered, depthC, autoExp);
    float nvgMult = max(STALKER_NVG_PEAK_MULT, 0.25f);
    outLinRelPW = renodx::color::gamma::DecodeSafe(nvgSdr, 2.2f) * (useHdrPath ? nvgMult : 1.0f);
  }

  // 8) OGSR Game Post-FX (radiation static, damage/bleeding, blackout fade - HDR & WCG-safe!)
  if (dofParams1.w > 0.5f) {
    float noiseInt = saturate(gamePP0.z);
    float grayF    = saturate(gamePP0.w);
    float3 colBase = gamePP1.xyz;
    float noiseGr  = max(0.1f, gamePP1.w);
    float3 grayCol = gamePP2.xyz;
    float noiseFps = max(1.0f, gamePP2.w);
    float3 colAdd  = gamePP3.xyz;

    bool hasBase = (dot(colBase, colBase) >= 1e-6f);
    bool hasAdd  = (dot(colAdd, colAdd)   >= 1e-6f);
    if (hasBase || noiseInt >= 1e-4f || grayF >= 1e-4f || hasAdd) {
      if (!hasBase) colBase = float3(0.5f, 0.5f, 0.5f);

      float3 g22 = renodx::color::gamma::EncodeSafe(outLinRelPW, 2.2f);
      if (grayF > 1e-4f) {
        float gVal = dot(g22, grayCol);
        g22 = lerp(g22, gVal.xxx, grayF);
      }
      if (noiseInt > 1e-4f) {
        uint nf = (uint)floor(camPosTime.w * noiseFps);
        float scale = clamp(0.65f / noiseGr, 0.25f, 1.0f);
        uint2 nPx = uint2(floor(uv * dispF * scale));
        uint hA = XxHash32(nPx.x, nPx.y, nf);
        uint hB = XxHash32(nPx.x, nPx.y, nf ^ 2654435769u);
        float nMul = 0.76f + float(hA >> 8) * 2.861023e-8f;
        float nSpk = smoothstep(0.988f, 1.0f, float(hB >> 8) * 5.960464e-8f) * (noiseInt * 0.45f);
        g22 = lerp(g22, g22 * nMul + nSpk, saturate(noiseInt * 0.85f));
      }
      g22 = (g22 * colBase + colAdd) * 2.0f;
      if (!useHdrPath) g22 = saturate(g22);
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

  float autoExp = 1.0f;
  if (colorGrade2.w > 0.5f) {
    float e = g_Exposure[0];
    if (!isnan(e) && !isinf(e) && e >= 0.2f && e <= 5.0f) {
      autoExp = e;
    }
  }

  // Populate 10x10 shared tile (8x8 + 1px border) in BT.2020 ST.2084 PQ [0..1]
  int2 tileOrigin = int2(gid.xy * 8u) - int2(1, 1);
  if (gidx < 100u) {
    uint ty = gidx / 10u;
    uint tx = gidx % 10u;
    s_CasTile[ty][tx] = ComputePixelPQ(tileOrigin + int2((int)tx, (int)ty), dispW, dispH, autoExp);
  }
  uint gidx2 = gidx + 64u;
  if (gidx2 < 100u) {
    uint ty = gidx2 / 10u;
    uint tx = gidx2 % 10u;
    s_CasTile[ty][tx] = ComputePixelPQ(tileOrigin + int2((int)tx, (int)ty), dispW, dispH, autoExp);
  }

  GroupMemoryBarrierWithGroupSync();

  FinalizeCasGrainAndWriteOutput(dtid.xy, gtid.xy, dispW, dispH);
}
