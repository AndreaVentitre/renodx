#ifndef SRC_STALKER_DXR_TONEMAP_COMMON_HLSLI_
#define SRC_STALKER_DXR_TONEMAP_COMMON_HLSLI_

// Shared resources, color science, 4 RenoDX HDR engines, and post-FX helpers
// for S.T.A.L.K.E.R. OGSR + X-Ray DXR Path Tracing tonemap compute shaders.
// Callers must include "./shared.h" and define FrameCB : register(b0) first.

struct GPULight {
  float4 posRange;
  float4 colorRadius;
  float4 dirCosCone;
  uint4  typeFlags;
};

RaytracingAccelerationStructure g_Scene     : register(t0);
StructuredBuffer<GPULight>      g_Lights    : register(t4);
StructuredBuffer<float>         g_Exposure  : register(t9);
RWTexture2D<float4>             g_Output    : register(u6);
SamplerState                    g_SampClamp : register(s1);

// 10x10 shared tile for HDR-safe FidelityFX CAS (stored in perceptual PQ [0..1])
groupshared float3 s_CasTile[10][10];

// ----------------------------------------------------------------------------
// Utility & Hash Helpers (matching original tonemap_cs)
// ----------------------------------------------------------------------------
float Luma709(float3 c) {
  return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

bool IsBadColor(float3 c) {
  return any(isnan(c)) || any(isinf(c));
}

uint XxHash32(uint x, uint y, uint seed) {
  uint h = seed + 374761393u + x * 3266489917u;
  h = ((h << 17) | (h >> 15)) * 668265263u;
  h += y * 3266489917u;
  h = ((h << 17) | (h >> 15)) * 668265263u;
  h ^= (h >> 15);
  h *= 2246822519u;
  h ^= (h >> 13);
  h *= 3266489917u;
  h ^= (h >> 16);
  return h;
}

float InterleavedGradientNoise(float2 px) {
  return frac(52.9829189f * frac(dot(px, float2(0.06711056f, 0.00583715f))));
}

// ----------------------------------------------------------------------------
// Reference Color Science, Gamma Transport & Wide Color Gamut Helpers
// ----------------------------------------------------------------------------
float ComputeCompensatedPeakRatio(float rawPeakRatio, float gammaMode) {
  float r = max(rawPeakRatio, 1.0f);
  if (gammaMode < 0.5f) {
    return r;
  }
  float g = (gammaMode > 1.5f) ? 2.4f : 2.2f;
  // Pre-compensate peak so ApplyGammaTo3D lands at EXACT peak_white_nits!
  return renodx::color::correct::Gamma(r, true, g);
}

float3 ApplyGammaTo3D(float3 color, float gammaMode) {
  if (gammaMode < 0.5f) {
    return color;
  }
  float g = (gammaMode > 1.5f) ? 2.4f : 2.2f;
  return renodx::color::correct::GammaSafe(color, false, g);
}

// Backbuffer transport is strictly fixed Extended Gamma 2.2 (SignPow):
// Decouples 3D scene EOTF (sRGB / 2.2 / 2.4) from native 2D UI / HUD / PDA!
float3 EncodeBackbufferSafe(float3 linearRelUI) {
  return renodx::color::gamma::EncodeSafe(linearRelUI, 2.2f);
}

float3 ConvertBT709ToBT2020Safe(float3 bt709Linear, bool usePerceptualCompress) {
  float3 bt2020 = renodx::color::bt2020::from::BT709(bt709Linear);
  if (usePerceptualCompress) {
    float y = renodx::color::y::from::BT2020(bt2020);
    if (y > 1e-6f) {
      static const float MID_GRAY_GAMMA = 2.491446f;
      float3 enc = renodx::color::gamma::EncodeSafe(bt2020, MID_GRAY_GAMMA);
      float encGray = renodx::color::gamma::Encode(y, MID_GRAY_GAMMA);
      float3 comp = renodx::color::correct::GamutCompress(enc, encGray);
      bt2020 = renodx::color::gamma::DecodeSafe(comp, MID_GRAY_GAMMA);
    } else {
      bt2020 = max(bt2020, 0.0f);
    }
  } else {
    bt2020 = max(bt2020, 0.0f);
  }
  return max(bt2020, 0.0f);
}

float3 ApplyLinearFlare(float3 c, float flare) {
  if (flare <= 1e-5f) return c;
  float y = renodx::color::y::from::BT709(c);
  if (y <= 1e-7f) return 0.0f;
  // Removes path-tracing denoiser near-black haze while keeping midtones/highlights intact
  float k = 0.035f * flare * flare;
  float yNew = (y * y) / (y + k);
  return c * (yNew / y);
}

float3 ApplyZoneNearBlackProtect(float3 c, float strength) {
  if (strength <= 1e-4f) return c;
  float y = renodx::color::y::from::BT709(max(c, 0.0f));
  // Selective micro-lift ONLY in [0.0005 .. 0.05] for bunker/tunnel readability;
  // Strictly identity at 0.0 (pure OLED black) and above 0.065!
  float mask = smoothstep(0.0f, 0.004f, y) * (1.0f - smoothstep(0.016f, 0.065f, y));
  return c * (1.0f + strength * 0.28f * mask);
}

float3 ApplyHighlightChromaPolish(float3 color, float peakRatio, float hiSat, float blowout) {
  if (abs(hiSat - 1.0f) <= 1e-4f && blowout <= 1e-4f) {
    return color;
  }
  float y = renodx::color::y::from::BT709(color);
  if (y <= 1e-6f) return color;

  float3 lab = renodx::color::oklab::from::BT709(color);
  float hiWeight = smoothstep(0.55f, 2.20f, y);
  float peakNorm = saturate((y - 0.85f) / max(peakRatio - 0.85f, 0.25f));

  // Highlight Saturation boost/cut (fades gently near extreme peak)
  float satMult = lerp(1.0f, hiSat, hiWeight * (1.0f - 0.55f * peakNorm));
  // Organic filmic desaturation toward peak (blowout / dechroma)
  float blowoutMult = lerp(1.0f, max(1.0f - 0.72f * blowout, 0.15f), pow(peakNorm, 1.35f));

  lab.yz *= (satMult * blowoutMult);
  return renodx::color::bt709::from::OkLab(lab);
}

float3 HableCurveSDR(float3 x) {
  return ((x * (0.15f * x + 0.05f) + 0.004f) / (x * (0.15f * x + 0.50f) + 0.06f)) - (0.02f / 0.30f);
}

// ----------------------------------------------------------------------------
// 4 Reference RenoDX HDR Tone Mapping Engines
// ----------------------------------------------------------------------------

// Engine 1: Vanilla+ (Faithful Extended SDR - Exact Vanilla SDR Shadows/Midtones + Neutwo HDR Highlights)
float3 TonemapHDR_VanillaPlus(
    float3 sceneLinear,
    float3 sdrVanilla,
    float compPeakRatio,
    int hueProc,
    float hueCorr,
    float hiSat,
    float blowout) {
  float3 c = max(sceneLinear, 0.0f);
  float yIn = renodx::color::y::from::BT709(c);
  if (yIn <= 1e-7f) return 0.0f;

  // 1) Neutral HDR vs Neutral SDR luminance delta (infinite-headroom C-infinity Neutwo curve)
  float3 sdrNeutral = renodx::tonemap::neutwo::BT709(c, 1.0f);
  float3 hdrLum     = renodx::tonemap::neutwo::BT709(c, compPeakRatio);
  float3 hdrPerCh   = renodx::tonemap::neutwo::PerChannel(c, compPeakRatio.xxx);

  float yHdrLum = renodx::color::y::from::BT709(hdrLum);
  float peakNorm = saturate((yHdrLum - 0.80f) / max(compPeakRatio - 0.80f, 0.25f));
  float3 hdrTarget = lerp(hdrLum, hdrPerCh, saturate(blowout * pow(peakNorm, 1.30f)));

  // 2) UpgradeToneMap: exact Vanilla shadows/midtones + seamless HDR highlight extension
  float yHdr  = renodx::color::y::from::BT709(hdrTarget);
  float ySdrN = renodx::color::y::from::BT709(sdrNeutral);
  float ySdrV = renodx::color::y::from::BT709(sdrVanilla);

  float ratio = 1.0f;
  if (yHdr < ySdrN) {
    ratio = renodx::math::DivideSafe(yHdr, ySdrN, 1.0f);
  } else {
    float yDelta = max(0.0f, yHdr - ySdrN);
    float yNew = ySdrV + yDelta;
    ratio = (ySdrV > 1e-6f) ? (yNew / ySdrV) : 0.0f;
  }

  float3 upgraded = sdrVanilla * ratio;

  // Preserve organic chromaticity from untonemapped HDR highlights above SDR white
  float hiBlend = smoothstep(0.85f, 2.50f, yHdr);
  float3 hdrColorAtUpY = hdrTarget * renodx::math::DivideSafe(renodx::color::y::from::BT709(upgraded), yHdr, 1.0f);
  upgraded = lerp(upgraded, hdrColorAtUpY, hiBlend * 0.45f);

  // Smooth C1-continuous ceiling at compPeakRatio (zero step discontinuity or hard clipping)
  float yUp = renodx::color::y::from::BT709(upgraded);
  float rollStart = compPeakRatio * 0.95f;
  if (yUp > rollStart) {
    float yCap = renodx::tonemap::ExponentialRollOff(yUp, rollStart, compPeakRatio);
    upgraded *= renodx::math::DivideSafe(yCap, yUp, 1.0f);
  }

  // Perceptual Hue restoration (OKLab / ICtCp / Darktable UCS) + Highlight Saturation
  if (hueCorr > 1e-4f) {
    upgraded = renodx::color::correct::Hue(upgraded, c, hueCorr, hueProc);
  }
  upgraded = ApplyHighlightChromaPolish(upgraded, compPeakRatio, hiSat, blowout);
  return upgraded;
}

// Engine 2: Official RenoDRT (Daniele Evo / Neutwo / Hermite Spline BT.2408)
float3 TonemapHDR_RenoDRT(
    float3 sceneLinear,
    float compPeakRatio,
    float exposure,
    float highlights,
    float shadows,
    float contrast,
    float saturation,
    float hiSat,
    float blowout,
    float flare,
    float hueCorr,
    float hueProc,
    float method) {
  float3 c = max(sceneLinear, 0.0f);
  if (renodx::color::y::from::BT709(c) <= 1e-7f) return 0.0f;

  renodx::tonemap::renodrt::Config cfg = renodx::tonemap::renodrt::config::Create();
  cfg.nits_peak = compPeakRatio * 100.0f;
  cfg.mid_gray_value = 0.18f;
  cfg.mid_gray_nits = 18.0f;  // Anchors 0.18 -> 0.18 (1:1 SDR midtone brightness)
  cfg.exposure = exposure;
  cfg.highlights = highlights;
  cfg.shadows = shadows;
  cfg.contrast = contrast;
  cfg.saturation = saturation;
  cfg.dechroma = blowout;
  cfg.blowout = clamp(-(hiSat - 1.0f) * 0.5f, -0.5f, 0.5f);
  // Small positive floor avoids 0/0 in Daniele when flare == 0 on near-black pixels
  cfg.flare = max(0.035f * flare * flare, 1e-6f);
  cfg.hue_correction_strength = hueCorr;
  cfg.hue_correction_source = c;
  cfg.hue_correction_type = renodx::tonemap::renodrt::config::hue_correction_type::CUSTOM;
  cfg.hue_correction_method = hueProc;
  cfg.working_color_space = 0.0f;  // BT.709 extended linear
  cfg.clamp_color_space = 1.0f;    // BT.2020 Wide Color Gamut!
  cfg.clamp_peak = -1.0f;
  cfg.white_clip = 100.0f;

  if (method < 0.5f) {
    cfg.tone_map_method = renodx::tonemap::renodrt::config::tone_map_method::DANIELE;
  } else if (method < 1.5f) {
    cfg.tone_map_method = renodx::tonemap::renodrt::config::tone_map_method::NEUTWO;
  } else {
    cfg.tone_map_method = renodx::tonemap::renodrt::config::tone_map_method::HERMITE_SPLINE;
  }

  return renodx::tonemap::renodrt::BT709(c, cfg);
}

// Engine 3: Official PsychoV30 (Stockman-Sharpe LMS Physiological Cone-Response Model)
float3 TonemapHDR_PsychoV30(
    float3 sceneLinear,
    float compPeakRatio,
    float exposure,
    float highlights,
    float shadows,
    float contrast,
    float saturation,
    float hiSat,
    float blowout,
    float flare,
    bool useGamutCompress) {
  float3 c = ApplyLinearFlare(max(sceneLinear, 0.0f), flare);
  if (renodx::color::y::from::BT709(c) <= 1e-7f) return 0.0f;

  float3 mapped = renodx::tonemap::psychov::psychotm_test30(
      c,
      compPeakRatio,
      exposure,
      highlights,
      shadows,
      contrast,
      saturation,
      1.0f,
      100.0f,
      1.0f,
      1.0f,
      0,
      1.0f,
      float3(0.18f, 0.18f, 0.18f),
      float3(0.18f, 0.18f, 0.18f),
      useGamutCompress ? 1.0f : 0.0f,
      1,  // Target volume: BT.2020 cube (Wide Color Gamut)
      1.0f,
      renodx::tonemap::psychov::PSYCHO30_AUTO_COMPRESSION_SENTINEL,
      renodx::tonemap::psychov::PSYCHO30_SOURCE_BOUNDARY_BT709);

  if (abs(hiSat - 1.0f) > 1e-4f || blowout > 1e-4f) {
    mapped = ApplyHighlightChromaPolish(mapped, compPeakRatio, hiSat, blowout * 0.5f);
  }
  return mapped;
}

// Engine 4: Official ACES 1.3 Native (RGC + RRT + ODT calibrated to exact Peak Nits)
float3 TonemapHDR_ACES13(
    float3 sceneLinear,
    float compPeakRatio,
    float paperWhiteNits,
    int hueProc,
    float hueCorr,
    float hiSat,
    float blowout) {
  float3 c = max(sceneLinear, 0.0f);
  if (renodx::color::y::from::BT709(c) <= 1e-7f) return 0.0f;

  static const float ACES_MID_GRAY = 0.10f;
  static const float ACES_MIN = 0.0001f;
  const float midGrayScale = 0.18f / ACES_MID_GRAY;  // 1.8f

  float acesMin = (ACES_MIN / max(paperWhiteNits, 40.0f)) / midGrayScale;
  float acesMax = compPeakRatio / midGrayScale;

  float3 mapped = renodx::tonemap::aces::RGCAndRRTAndODT(c, acesMin * 48.0f, acesMax * 48.0f);
  mapped = (mapped / 48.0f) * midGrayScale;

  if (hueCorr > 1e-4f) {
    // Soft hue restoration so ACES retains filmic character while preventing yellow-clipped fire
    mapped = renodx::color::correct::Hue(mapped, c, hueCorr * 0.55f, hueProc);
  }
  mapped = ApplyHighlightChromaPolish(mapped, compPeakRatio, hiSat, blowout * 0.5f);
  return mapped;
}

// ----------------------------------------------------------------------------
// Shared Post-FX: DoF + Chromatic Aberration, Motion Blur + Bloom
// ----------------------------------------------------------------------------
float ApplyDepthOfFieldAndCA(
    Texture2D<float4> texScene,
    Texture2D<float> texDepth,
    float2 uv,
    float2 dispF,
    float2 depthF,
    int2 depthMax,
    float depthC,
    float minDepth,
    float2 centered,
    bool useHdrPath,
    inout float3 col) {
  float caAmt = max(0.0f, postFxParams1.w) * (useHdrPath ? max(STALKER_CUSTOM_CA, 0.0f) : 1.0f);
  bool hasCA = (caAmt > 1e-4f);
  float2 caOff = hasCA ? (centered * (caAmt * 0.012f * dot(centered, centered))) : 0.0f;

  float dofBlend = 0.0f;
  if (dofParams0.y > 0.5f) {
    float adsW = saturate(dofParams0.x);
    float adsStr = max(0.0f, dofParams0.z);
    float maxRad = clamp(dofParams0.w, 1.5f, 24.0f);
    float nearBlur = max(0.0f, dofParams1.x);
    float afRange = max(1.0f, dofParams1.y);
    float reloadBlur = saturate(dofParams1.z);

    float focusDist = g_Exposure[2];
    if (isnan(focusDist) || isinf(focusDist) || focusDist < 0.75f || focusDist > 160.0f) {
      focusDist = 12.0f;
    }

    float aspect = dispF.x / max(1.0f, dispF.y);
    float radial = length(float2(centered.x * aspect, centered.y));
    bool isHudWeapon = (minDepth < 0.58f);

    float coc = 0.0f;
    if (adsW > 0.01f && adsStr > 0.001f) {
      if (isHudWeapon) {
        float edge = smoothstep(0.09f, 0.24f, radial);
        float nearFactor = 0.35f + 0.65f * (1.0f - smoothstep(0.10f, 0.26f, depthC));
        coc = max(0.0f, nearBlur * adsW * edge * nearFactor);
      } else {
        float distBlur = saturate(abs(depthC - focusDist) / max(focusDist + 2.5f, 4.0f));
        float periph = smoothstep(0.12f, 0.62f, radial) * 0.68f;
        float mask = smoothstep(0.06f, 0.18f, radial);
        coc = max(0.0f, adsStr * adsW * saturate(periph + distBlur * 0.55f) * mask);
      }
    }
    if (!isHudWeapon && reloadBlur > 0.02f) {
      float relMask = 0.45f + 0.55f * smoothstep(0.10f, 0.55f, radial);
      coc = max(coc, reloadBlur * 0.65f * relMask);
    }
    if (!isHudWeapon && dofParams0.y > 1.5f && adsW < 0.5f) {
      float dClamped = min(depthC, 140.0f);
      float afCoc = abs(dClamped - focusDist) / max(dClamped * 0.65f + afRange, 2.5f);
      float afW = smoothstep(0.16f, 0.90f, afCoc) * (0.72f - adsW * 1.44f);
      coc = max(coc, afW);
    }

    float blurPx = saturate(coc) * maxRad;
    if (blurPx >= 0.45f) {
      dofBlend = smoothstep(0.45f, 1.45f, blurPx);
      float2 invDisp = 1.0f / dispF;
      float ign = InterleavedGradientNoise(uv * dispF);
      float rotJitter = ign * 2.827433f * smoothstep(2.0f, 7.5f, blurPx);

      float3 centerCol = col;
      if (hasCA) {
        float3 c0 = texScene.SampleLevel(g_SampClamp, clamp(uv, 0.001f, 0.999f), 0).rgb;
        float rS = texScene.SampleLevel(g_SampClamp, clamp(uv + caOff, 0.001f, 0.999f), 0).r;
        float bS = texScene.SampleLevel(g_SampClamp, clamp(uv - caOff, 0.001f, 0.999f), 0).b;
        centerCol = float3(
            (isnan(rS) || isinf(rS)) ? c0.r : rS,
            c0.g,
            (isnan(bS) || isinf(bS)) ? c0.b : bS);
        if (IsBadColor(centerCol)) centerCol = col;
      }

      float3 acc = centerCol * 1.15f;
      float wSum = 1.15f;
      float fgMargin = max(0.65f, depthC * 0.09f);

      [unroll]
      for (int i = 0; i < 12; ++i) {
        float rNorm = sqrt((float(i) + 0.65f) / 12.0f);
        float ang = rotJitter + float(i + 1) * 2.39996323f;
        float2 sUv = clamp(uv + float2(cos(ang), sin(ang)) * (blurPx * rNorm) * invDisp, 0.001f, 0.999f);
        int2 sdPx = clamp(int2(floor(sUv * depthF - jitterDisplay.xy)), int2(0, 0), depthMax);
        float sDepth = texDepth.Load(int3(sdPx, 0));

        float tapW = 0.0f;
        if (isHudWeapon) {
          if (sDepth >= 0.62f) {
            tapW = 0.12f;
          } else {
            tapW = 1.15f - 0.30f * rNorm;
            if (sDepth + fgMargin < depthC) {
              tapW *= saturate(abs(sDepth - focusDist) / max(focusDist + 2.5f, 4.0f) * 1.5f);
            }
          }
        } else {
          if (sDepth >= 0.62f) {
            tapW = 1.15f - 0.30f * rNorm;
            if (sDepth + fgMargin < depthC) {
              tapW *= saturate(abs(sDepth - focusDist) / max(focusDist + 2.5f, 4.0f) * 1.5f);
            }
          }
        }

        if (tapW > 0.01f) {
          float3 sCol = texScene.SampleLevel(g_SampClamp, sUv, 0).rgb;
          if (!IsBadColor(sCol)) {
            float bokehBoost = 1.0f + 0.35f * saturate((Luma709(sCol) - 2.2f) * 0.12f);
            float w = tapW * bokehBoost;
            acc += sCol * w;
            wSum += w;
          }
        }
      }
      col = lerp(centerCol, acc / max(wSum, 1e-4f), dofBlend);
    }
  }

  // Standalone Chromatic Aberration when DoF wasn't active
  if (hasCA && dofBlend < 0.01f) {
    float rS = texScene.SampleLevel(g_SampClamp, clamp(uv + caOff, 0.001f, 0.999f), 0).r;
    float bS = texScene.SampleLevel(g_SampClamp, clamp(uv - caOff, 0.001f, 0.999f), 0).b;
    if (!isnan(rS) && !isinf(rS)) col.r = rS;
    if (!isnan(bS) && !isinf(bS)) col.b = bS;
  }

  return dofBlend;
}

void ApplyMotionBlurAndBloom(
    Texture2D<float4> texScene,
    Texture2D<float> texDepth,
    Texture2D<float2> texMvec,
    Texture2D<float4> texBloom,
    int2 px,
    float2 uv,
    float2 dispF,
    float2 depthF,
    int2 depthMax,
    float depthC,
    float minDepth,
    float dofBlend,
    bool useHdrPath,
    inout float3 col) {
  float mbStr = max(0.0f, postFxParams0.z) * saturate(1.0f - dofBlend * 1.35f);
  if (mbStr > 1e-4f) {
    bool isHud = (minDepth < 0.65f);
    float hudFactor = isHud ? (1.0f - saturate(postFxParams1.x)) : 1.0f;
    if (!isHud || hudFactor > 0.04f) {
      uint mvW, mvH;
      texMvec.GetDimensions(mvW, mvH);
      float2 mvF = float2(max(1u, mvW), max(1u, mvH));
      int2 mvMax = int2((int)mvW - 1, (int)mvH - 1);
      int2 mPx = clamp(int2(floor(uv * mvF - jitterDisplay.xy)), int2(0, 0), mvMax);
      float2 mv = texMvec.Load(int3(mPx, 0));

      float2 renderF = max(1.0f, float2(resolutionFrame.xy));
      float2 velUv = (mv / renderF) * (mbStr * hudFactor);
      float velPx = length(velUv * dispF);
      if (velPx > 1.25f) {
        float maxMbPx = clamp(postFxParams0.w, 2.0f, 36.0f);
        if (velPx > maxMbPx) velUv *= (maxMbPx / velPx);

        float jitter = frac(52.98292f * frac(
            dot(float2(px), float2(0.06711056f, 0.00583715f)) +
            float(resolutionFrame.z & 31u) * 0.6180339f)) - 0.5f;
        float mvLen = length(mv);

        float3 acc = col;
        float wSum = 1.0f;
        [loop]
        for (int k = -4; k <= 4; ++k) {
          if (k == 0) continue;
          float2 sUv = clamp(uv + velUv * ((float(k) + jitter) * 0.125f), 0.001f, 0.999f);
          int2 sdPx = clamp(int2(floor(sUv * depthF - jitterDisplay.xy)), int2(0, 0), depthMax);
          float sDepth = texDepth.Load(int3(sdPx, 0));
          if (isHud != (sDepth < 0.65f)) continue;

          float dTol = max(0.18f, min(depthC, sDepth) * 0.14f);
          float dW = saturate(1.0f - abs(depthC - sDepth) / dTol);

          int2 smPx = clamp(int2(floor(sUv * mvF - jitterDisplay.xy)), int2(0, 0), mvMax);
          float2 sMv = texMvec.Load(int3(smPx, 0));
          float vW = saturate(1.0f - length(sMv - mv) / max(2.5f, mvLen * 0.45f));

          float w = dW * vW;
          if (w > 0.02f) {
            float3 sCol = texScene.SampleLevel(g_SampClamp, sUv, 0).rgb;
            if (!IsBadColor(sCol)) {
              acc += sCol * w;
              wSum += w;
            }
          }
        }
        col = acc / max(wSum, 1e-4f);
      }
    }
  }

  // 5-Mip HDR Bloom (ResourceDescriptorHeap[25]) with RenoDX HDR Bloom scaling
  float bloomInt = max(0.0f, postFxParams0.x) * (useHdrPath ? max(STALKER_CUSTOM_BLOOM, 0.0f) : 1.0f);
  if (bloomInt > 1e-5f) {
    float3 bloom = texBloom.SampleLevel(g_SampClamp, uv, 0).rgb;
    if (!IsBadColor(bloom)) {
      col += max(bloom, 0.0f) * bloomInt;
    }
  }
}

// ----------------------------------------------------------------------------
// 3D Ray-Traced Rain Streaks (exact 2-layer DDA + RayQuery roof occlusion)
// ----------------------------------------------------------------------------
void TraceRainLayer(
    float3 camPos, float3 rayDir, float2 p0, float2 rd2, float rd2Len2,
    float invResScale, float maxT, float rainAlpha,
    float cellSize, float invCellSize, float tStart, float tMaxCap,
    float densityScale, float speedBase, float speedRange,
    float lenBase, float lenRange, float farFadeStart, float farFadeInvRange,
    uint seedA, uint seedB, int maxSteps,
    inout float accumAlpha, inout float accumSpec,
    inout float2 refractOff, inout float closestT, inout float3 hitPos) {
  float tEnd = min(maxT, tMaxCap);
  if (tEnd <= tStart) return;

  float dens = saturate(pow(saturate(rainAlpha), 0.65f) * densityScale);
  float2 startPos = p0 + rd2 * tStart;
  int2 cell = int2(floor(startPos * invCellSize));
  int2 stepDir = int2(rd2.x >= 0.0f ? 1 : -1, rd2.y >= 0.0f ? 1 : -1);

  float2 tDelta = float2(
      abs(rd2.x) > 1e-5f ? abs(cellSize / rd2.x) : 1e9f,
      abs(rd2.y) > 1e-5f ? abs(cellSize / rd2.y) : 1e9f);

  float2 nextBound = float2(
      (float)(cell.x + (rd2.x >= 0.0f ? 1 : 0)) * cellSize,
      (float)(cell.y + (rd2.y >= 0.0f ? 1 : 0)) * cellSize);

  float2 tMax = float2(
      abs(rd2.x) > 1e-5f ? ((nextBound.x - startPos.x) / rd2.x + tStart) : 1e9f,
      abs(rd2.y) > 1e-5f ? ((nextBound.y - startPos.y) / rd2.y + tStart) : 1e9f);

  float tCur = tStart;
  float timeSec = camPosTime.w;

  [loop]
  for (int step = 0; step < maxSteps; ++step) {
    float tNext = min(min(tMax.x, tMax.y), tEnd);

    uint h1 = XxHash32((uint)cell.x, (uint)cell.y, seedA);
    uint h2 = XxHash32((uint)cell.x ^ 2654435769u, (uint)cell.y, seedB);

    float prob = float(h1 & 1023u) * (1.0f / 1024.0f);
    if (prob < dens) {
      float2 dropXZ = (float2(cell) + 0.15f + float2(
          float((h1 >> 10) & 255u) * (0.7f / 255.0f),
          float((h1 >> 18) & 255u) * (0.7f / 255.0f))) * cellSize;

      float tHit = dot(dropXZ - p0, rd2) / rd2Len2;
      if (tHit >= tCur - 1e-4f && tHit <= tNext + 1e-4f) {
        float2 diff = (p0 + rd2 * tHit) - dropXZ;
        float dist = length(diff);
        float radius = max(0.0024f, tHit * invResScale);
        if (dist < radius) {
          float fallSpeed = speedBase + float(h2 & 255u) * (speedRange / 255.0f);
          float streakLen = lenBase + float((h2 >> 8) & 255u) * (lenRange / 255.0f);
          float phaseOff  = float((h2 >> 16) & 1023u) * (1.0f / 1024.0f);
          float brightRnd = float(h1 >> 26);

          float hitY = camPos.y + rayDir.y * tHit;
          float f = frac((hitY + fallSpeed * timeSec) / streakLen + phaseOff);
          float duty = 0.15f + pow(saturate(rainAlpha), 0.65f) * 0.07f;
          if (f < duty) {
            float u = f / duty;
            float head = exp(-81.1516f * (u - 0.08f) * (u - 0.08f));
            float tail = smoothstep(0.0f, 0.05f, u) * pow(max(1.0f - u, 0.0f), 1.55f) * 0.76f;
            float profile = head * 0.98f + tail;

            float radFall = 1.0f - smoothstep(radius * 0.12f, radius, dist);
            float nearFade = smoothstep(tStart, tStart + 0.7f, tHit);
            float farFade = 1.0f - smoothstep(farFadeStart, farFadeStart + 1.0f / farFadeInvRange, tHit);
            float thin = sqrt(saturate(0.0024f / radius));
            float alpha = (0.391f + brightRnd * 0.002920635f) * profile * thin * (nearFade * radFall * farFade);

            float splash = 0.0f;
            if (u < 0.22f) {
              float dSurf = abs(maxT - tHit);
              if (dSurf < 0.35f) {
                splash = (1.0f - dSurf / 0.35f) * (0.45f - u * 2.045455f);
              }
            }

            if (alpha > 0.003f) {
              float3 wp = camPos + rayDir * tHit;
              bool occluded = false;
              if (weatherTexIds.z != 0u) {
                RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_CULL_NON_OPAQUE> rq;
                RayDesc rd;
                rd.Origin = wp;
                rd.Direction = float3(0.0f, 1.0f, 0.0f);
                rd.TMin = 0.05f;
                rd.TMax = 55.0f;
                rq.TraceRayInline(g_Scene, 0, 0x01, rd);
                rq.Proceed();
                occluded = (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT);
              }

              if (!occluded) {
                accumAlpha = saturate(accumAlpha + alpha * (1.0f - accumAlpha));
                accumSpec  = max(accumSpec, (head * 0.85f + splash) * (nearFade * radFall * farFade));
                if (tHit < closestT) {
                  closestT = tHit;
                  float sgn = ((diff.x - diff.y) >= 0.0f) ? 1.0f : -1.0f;
                  refractOff = float2((0.0022f + head * 0.0014f) * sgn, 0.0032f);
                  hitPos = wp;
                }
                if (accumAlpha > 0.42f) break;
              }
            }
          }
        }
      }
    }

    if (tNext >= tEnd) break;
    tCur = tNext;
    if (tMax.x < tMax.y) {
      cell.x += stepDir.x;
      tMax.x += tDelta.x;
    } else {
      cell.y += stepDir.y;
      tMax.y += tDelta.y;
    }
  }
}

void ApplyRayTracedRain(
    Texture2D<float4> texScene,
    float2 uv,
    float2 dispF,
    float depthC,
    float3 skyAmb,
    bool normalizeHdrSun,
    inout float3 col) {
  float rainDens = saturate(rainParams.w);
  if (rainDens <= 0.01f) return;

  float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
  float4 pNear = invViewProj0 * ndc.x + invViewProj1 * ndc.y + invViewProj3;
  float4 pFar  = pNear + invViewProj2;
  float3 rayDir = normalize(pFar.xyz / pFar.w - pNear.xyz / pNear.w);
  float3 camFwd = normalize(camDirPad.xyz);

  float rayDist = 80.0f;
  if (depthC <= 60000.0f) {
    rayDist = depthC / max(0.25f, dot(rayDir, camFwd));
    if (rayDist < 0.55f) return;
  }

  float2 wDir = windParams.xy;
  float wLen = length(wDir);
  wDir = (wLen > 1e-4f) ? (wDir / wLen) : float2(0.8f, 0.6f);
  float wStr = clamp(windParams.z, 0.08f, 1.0f);
  float wT = windParams.w;
  float gust = 0.84f + 0.24f * sin(wT * 0.47f) + 0.10f * sin(wT * 1.13f);
  float sway = wStr * 0.055f * sin(wT * 0.37f + 1.3f);
  float mag = gust * (wStr * 0.42f + 0.14f);
  float2 shear = float2(mag * wDir.x - sway * wDir.y, mag * wDir.y + sway * wDir.x);

  float2 p0 = camPosTime.xz - shear * camPosTime.y;
  float2 rd2 = rayDir.xz - shear * rayDir.y;
  float rd2Len2 = dot(rd2, rd2);
  if (rd2Len2 < 1e-4f) return;

  float invResScale = 1.15f / max(1.0f, dispF.y);
  float accumAlpha = 0.0f;
  float accumSpec = 0.0f;
  float2 refractOff = float2(0.002f, 0.0028f);
  float closestT = 1e9f;
  float3 hitPos = camPosTime.xyz;

  // Near layer (cell 0.5m, 28 steps)
  TraceRainLayer(
      camPosTime.xyz, rayDir, p0, rd2, rd2Len2, invResScale, rayDist - 0.04f, rainDens,
      0.5f, 2.0f, 0.45f, 11.5f, 0.96f, 11.5f, 3.5f, 2.6f, 1.5f, 7.2f, 0.25f,
      1388665635u, 2510349254u, 28,
      accumAlpha, accumSpec, refractOff, closestT, hitPos);

  // Far fine layer (cell 0.24m, 30 steps)
  if (accumAlpha < 0.45f && rayDist > 1.1f) {
    TraceRainLayer(
        camPosTime.xyz, rayDir, p0, rd2, rd2Len2, invResScale, rayDist - 0.05f, rainDens,
        0.24f, 4.166667f, 1.05f, 7.2f, 1.05f, 9.5f, 3.7f, 2.0f, 1.2f, 4.5f, 0.37f,
        1744718402u, 2871439724u, 30,
        accumAlpha, accumSpec, refractOff, closestT, hitPos);
  }

  if (accumAlpha <= 1e-4f) return;

  float3 refrCol = texScene.SampleLevel(g_SampClamp, clamp(uv + refractOff, 0.001f, 0.999f), 0).rgb;
  if (IsBadColor(refrCol)) refrCol = col;

  float3 rainTint = pow(max(rainParams.xyz, float3(0.25f, 0.28f, 0.32f)), 2.2f);
  float3 rainEnv = skyAmb * rainTint;

  float3 dynLit = 0.0f;
  uint numL = min(sceneCounts.z, 12u);
  float dynGain = max(0.0f, ptMatParams.x);
  if (numL > 0u && dynGain > 1e-4f) {
    [loop]
    for (uint li = 0u; li < numL; ++li) {
      GPULight L = g_Lights[li];
      float3 toL = L.posRange.xyz - hitPos;
      float d2 = dot(toL, toL);
      float r = L.posRange.w;
      if (d2 >= r * r || d2 < 1e-5f) continue;
      float d = sqrt(d2);
      float3 lDir = toL / d;
      float att = saturate(1.0f - d / r);
      att = (att * att) / (d2 + 0.18f);
      if (L.typeFlags.x != 0u) {
        float3 sDir = normalize(L.dirCosCone.xyz);
        float cosA = dot(-lDir, sDir);
        float cosOut = L.dirCosCone.w;
        float cosIn = min(0.999f, cosOut + 0.14f);
        att *= smoothstep(cosOut, cosIn, cosA);
      }
      if (att > 1e-4f) {
        float phase = 0.55f + 1.35f * pow(saturate(dot(rayDir, lDir)), 3.0f);
        dynLit += L.colorRadius.xyz * (dynGain * 0.55f * att * phase);
      }
    }
  }

  float3 sunDir = normalize(sunDirExposure.xyz);
  float sunVis = smoothstep(0.0f, 0.14f, sunDir.y);
  if (sunVis > 0.001f) {
    float3 sunRaw = max(sunColorFlags.xyz, 0.0f);
    float3 sunC;
    float sunWeight;
    if (normalizeHdrSun) {
      float sunMax = max(sunRaw.r, max(sunRaw.g, sunRaw.b));
      sunC = (sunMax > 1.0f) ? (pow(sunRaw / sunMax, 2.2f) * sunMax) : pow(sunRaw, 2.2f);
      sunWeight = 0.55f;
    } else {
      sunC = pow(sunRaw, 1.85f);
      sunWeight = 0.18f;
    }
    float sunPhase = 0.18f + 0.82f * pow(saturate(dot(rayDir, sunDir)), 6.0f);
    dynLit += sunC * (sunVis * sunWeight * sunPhase * max(0.0f, ptLightParams.x));
  }

  float bgLuma = saturate(Luma709(refrCol) * 2.2f);
  float envW = (0.45f + 0.55f * bgLuma) * (0.45f + 0.75f * accumSpec);
  float3 dropCol = refrCol * (0.92f + 0.40f * saturate(accumSpec)) +
                   rainEnv * envW +
                   dynLit * (0.55f + 0.85f * accumSpec);
  col = lerp(col, dropCol, accumAlpha);
}

// ----------------------------------------------------------------------------
// Night Vision Goggles (NVG) & Thermal (exact parity between v0.1 & v0.2)
// ----------------------------------------------------------------------------
float3 EvaluateNightVisionSDR(
    float3 col,
    float2 uv,
    float2 dispF,
    float2 centered,
    float depthC,
    float autoExp) {
  float aspect = dispF.x / max(1.0f, dispF.y);
  float2 nc = float2(centered.x * aspect, centered.y);
  float rad = clamp(nvgParams0.x, 0.25f, 1.25f);
  float tubes = nvgParams0.y;
  float gain = clamp(nvgParams0.z, 0.4f, 3.0f);
  float vigNvg = clamp(nvgParams0.w, 0.0f, 1.0f);
  float noiseNvg = clamp(nvgParams1.x, 0.0f, 1.0f);
  float scanNvg = clamp(nvgParams1.y, 0.0f, 2.0f);
  float scintNvg = clamp(nvgParams1.z, 0.9f, 0.9999f);
  float colMode = nvgParams1.w;

  float dTube;
  if (tubes > 1.5f && tubes < 3.0f) {
    float off = rad * 0.48f;
    dTube = min(length(float2(nc.x - off, nc.y)), length(float2(nc.x + off, nc.y)));
  } else if (tubes >= 3.0f) {
    float o1 = rad * 0.36f, o2 = rad * 0.84f;
    dTube = min(
        min(length(float2(nc.x - o1, nc.y)), length(float2(nc.x + o1, nc.y))),
        min(length(float2(nc.x - o2, nc.y)), length(float2(nc.x + o2, nc.y))));
  } else {
    dTube = length(nc);
  }

  float tubeMask = 1.0f - smoothstep(rad * 0.88f, rad * 1.04f, dTube);
  float tubeVig  = 1.0f - smoothstep(rad * 0.35f, rad * 1.02f, dTube) * (0.45f + vigNvg * 0.45f);

  uint tFrame = (uint)floor(camPosTime.w * 45.0f);
  uint2 hPx = uint2(floor(uv * dispF * 0.5f));
  uint2 fPx = uint2(floor(uv * dispF));
  float n1 = float(XxHash32(hPx.x, hPx.y, tFrame) >> 8) * 5.960464e-8f;
  float n2 = float(XxHash32(fPx.x, fPx.y, tFrame ^ 1367130551u) >> 8) * 5.960464e-8f;

  if (weatherTexIds.w <= 1u) {
    float l = Luma709(max(col, 0.0f) * (autoExp * 7.5f * gain * tonemapGrade.x));
    float v = pow(saturate(l / (l + 0.45f)), 0.78f);
    float distAtt = (depthC < 1000.0f) ? (1.0f - smoothstep(8.0f, 180.0f, depthC) * 0.35f) : 0.85f;
    v *= distAtt;
    v *= (1.0f - sin(uv.y * dispF.y * 1.5f) * 0.045f * saturate(scanNvg));
    v += (n1 - 0.5f) * noiseNvg * 0.24f * sqrt(gain);
    float scThresh = scintNvg - (1.0f - scintNvg) * 1.5f * max(0.0f, gain - 1.0f);
    if (n2 > scThresh) v = 1.0f;

    float3 phos = (colMode > 1.5f && colMode < 2.5f) ? float3(0.84f, 0.93f, 1.0f)
                : (colMode >= 2.5f)                  ? float3(0.32f, 0.74f, 1.0f)
                                                     : float3(0.22f, 1.00f, 0.36f);
    float3 baseC = saturate(v) * phos;
    float bloomW = smoothstep(0.82f, 1.0f, v) * 0.72f;
    return saturate(lerp(baseC, float3(0.95f, 1.0f, 0.96f), bloomW) * tubeVig) * tubeMask;
  }

  float l = Luma709(max(col, 0.0f) * (tonemapGrade.x * autoExp));
  float v = saturate(pow(l / (l + 0.35f), 0.70f));
  float3 tCol = v.xxx;
  if (weatherTexIds.w == 2u) {
    float t1 = saturate(v * 2.0f);
    float t2 = saturate(v * 2.0f - 1.0f);
    tCol = float3(0.05f, 0.06f, 0.16f) + t1 * (float3(0.80f, 0.19f, -0.11f) + t2 * float3(0.15f, 0.73f, 0.77f));
  }
  return saturate((tCol + (n1 - 0.5f) * noiseNvg * 0.08f) * tubeVig) * tubeMask;
}

// ----------------------------------------------------------------------------
// Final Stage: BT.2020 PQ CAS, Film Grain, Independent UI Scale & Output Store
// ----------------------------------------------------------------------------
void FinalizeCasGrainAndWriteOutput(uint2 dtid, uint2 gtid, uint dispW, uint dispH) {
  if (dtid.x >= dispW || dtid.y >= dispH) return;

  float2 mainUv = (float2(dtid) + 0.5f) / float2(max(1u, dispW), max(1u, dispH));
  bool isSplitLeftMain = (RENODX_TONE_MAP_TYPE >= 0.5f &&
                          STALKER_DEBUG_MODE > 0.5f && STALKER_DEBUG_MODE < 1.5f &&
                          mainUv.x < STALKER_SPLIT_POSITION);
  bool useHdrMain = (RENODX_TONE_MAP_TYPE >= 0.5f) && !isSplitLeftMain;

  // WCG + HDR-Safe FidelityFX CAS (running in perceptual BT.2020 ST.2084 PQ [0..1]!)
  uint cx = gtid.x + 1u;
  uint cy = gtid.y + 1u;
  float3 pq = s_CasTile[cy][cx];

  float casStr = postFxParams1.y;
  if (tonemapParams.w == 0u && casStr > 0.005f) {
    float3 b = s_CasTile[cy - 1u][cx];
    float3 d = s_CasTile[cy][cx - 1u];
    float3 f = s_CasTile[cy][cx + 1u];
    float3 h = s_CasTile[cy + 1u][cx];

    float3 mn = min(pq, min(min(b, d), min(f, h)));
    float3 mx = max(pq, max(max(b, d), max(f, h)));
    float3 amp = sqrt(saturate(min(mn, 1.0f - mx) / max(mx, 1e-4f)));
    float peakW = -1.0f / (8.0f - 3.0f * saturate(casStr));
    float3 w = amp * peakW;
    pq = saturate((pq + w * (b + d + f + h)) / (1.0f + 4.0f * w));
  }

  // Original X-Ray DXR Film Grain (when selected or in Vanilla SDR mode)
  bool useRenodxGrain = (useHdrMain && STALKER_FILM_GRAIN_TYPE >= 0.5f);
  float grainAmt = max(0.0f, postFxParams2.x);
  if (tonemapParams.w == 0u && !useRenodxGrain && grainAmt > 1e-4f) {
    uint h = XxHash32(dtid.x, dtid.y, resolutionFrame.z);
    float rnd = float((h & 65535u) ^ (h >> 16)) * 3.051804e-5f - 1.0f;
    float yPq = renodx::color::y::from::BT2020(pq);
    float mask = smoothstep(0.01f, 0.14f, yPq) * (1.0f - 0.5f * abs(yPq * 2.0f - 1.0f));
    pq = saturate(pq + rnd * (grainAmt * 0.45f * mask));
  }

  // Decode BT.2020 PQ -> Linear Nits -> BT.709 WCG container
  float3 outNitsBT2020 = renodx::color::pq::DecodeSafe(pq, 1.0f);
  float3 outNitsBT709  = renodx::color::bt709::from::BT2020(outNitsBT2020);
  if (IsBadColor(outNitsBT709)) outNitsBT709 = 0.0f;

  // RenoDX Perceptual Film Grain (Bartleson/Kodak model - zero noise in pure OLED black!)
  if (tonemapParams.w == 0u && useRenodxGrain && STALKER_FILM_GRAIN_STR > 1e-4f) {
    float pw = max(RENODX_DIFFUSE_WHITE_NITS, 40.0f);
    float seed = frac(float(resolutionFrame.z & 4095u) * 0.6180339887f);
    float3 relPW = outNitsBT709 / pw;
    relPW = renodx::effects::ApplyFilmGrain(
        relPW,
        mainUv,
        seed,
        STALKER_FILM_GRAIN_STR * 0.045f,
        1.0f);
    outNitsBT709 = relPW * pw;
  }

  // Independent UI scaling: divide by UI nits so swapchain_final recovers exact 3D nits
  // while native 2D HUD/PDA/Menus stay at comfortable graphics_white_nits!
  float uiNits = max(RENODX_GRAPHICS_WHITE_NITS, 40.0f);
  float3 outRelUI = outNitsBT709 / uiNits;
  float3 finalOut = EncodeBackbufferSafe(outRelUI);

  g_Output[dtid] = float4(finalOut, 1.0f);
}

#endif  // SRC_STALKER_DXR_TONEMAP_COMMON_HLSLI_
