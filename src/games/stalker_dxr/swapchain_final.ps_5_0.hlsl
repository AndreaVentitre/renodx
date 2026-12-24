#include "./shared.h"

Texture2D    t0 : register(t0);
SamplerState s0 : register(s0);

float3 CompressOrClampBT2020(float3 bt709Linear, bool usePerceptualCompress) {
  float3 bt2020 = renodx::color::bt2020::from::BT709(bt709Linear);
  if (usePerceptualCompress) {
    float y = renodx::color::y::from::BT2020(bt2020);
    if (y > 1e-6f) {
      // Mid-gray perceptual gamut compression (exact renodx::draw::SwapChainPass method)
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
  return renodx::color::bt709::from::BT2020(bt2020);
}

float3 ApplyPerceptualDither10Bit(float3 bt709Nits, float2 pixelPos) {
  float y = renodx::color::y::from::BT709(bt709Nits);
  if (y <= 1e-4f) return bt709Nits;  // Strictly preserve pure 0.0 OLED black

  // Spatial Interleaved Gradient Noise -> zero-mean triangular PDF in [-1, +1]
  float n1 = frac(52.9829189f * frac(dot(pixelPos, float2(0.06711056f, 0.00583715f))));
  float n2 = frac(52.9829189f * frac(dot(pixelPos + float2(5.588238f, 11.176476f), float2(0.06711056f, 0.00583715f))));
  float tpdf = n1 - n2;

  float3 bt2020 = max(renodx::color::bt2020::from::BT709(bt709Nits), 0.0f);
  float3 pq = renodx::color::pq::EncodeSafe(bt2020, 1.0f);
  // Subtle 0.75 LSB 10-bit PQ dither, smoothly faded in above near-black
  float mask = saturate(y * 25.0f);
  pq = saturate(pq + (tpdf * (0.75f / 1023.0f) * mask));
  float3 dithered2020 = renodx::color::pq::DecodeSafe(pq, 1.0f);
  return renodx::color::bt709::from::BT2020(dithered2020);
}

float3 RenderLuminanceHeatmap(float3 nits, float paperWhite, float peakNits) {
  float y = max(renodx::color::y::from::BT709(nits), 0.0f);
  float3 vis = 0.0f;
  if (y <= 0.005f) {
    // Pure OLED black check
    vis = float3(0.0f, 0.0f, 0.0f);
  } else if (y <= paperWhite) {
    // SDR range: clean grayscale (0..PaperWhite)
    float t = saturate(y / max(paperWhite, 1.0f));
    float g = pow(t, 0.65f) * 0.45f;
    vis = g.xxx;
  } else if (y <= 400.0f) {
    // Low HDR (PaperWhite..400 nits): Blue -> Cyan
    float t = saturate((y - paperWhite) / max(400.0f - paperWhite, 1.0f));
    vis = lerp(float3(0.05f, 0.25f, 0.90f), float3(0.05f, 0.85f, 0.95f), t);
  } else if (y <= 800.0f) {
    // Mid HDR (400..800 nits): Cyan -> Green -> Yellow
    float t = saturate((y - 400.0f) / 400.0f);
    vis = (t < 0.5f)
              ? lerp(float3(0.05f, 0.85f, 0.95f), float3(0.10f, 0.90f, 0.15f), t * 2.0f)
              : lerp(float3(0.10f, 0.90f, 0.15f), float3(0.95f, 0.90f, 0.05f), (t - 0.5f) * 2.0f);
  } else if (y <= peakNits * 1.01f) {
    // High HDR (800..Peak): Yellow -> Orange -> Red
    float t = saturate((y - 800.0f) / max(peakNits - 800.0f, 1.0f));
    vis = (t < 0.5f)
              ? lerp(float3(0.95f, 0.90f, 0.05f), float3(1.00f, 0.45f, 0.02f), t * 2.0f)
              : lerp(float3(1.00f, 0.45f, 0.02f), float3(1.00f, 0.05f, 0.05f), (t - 0.5f) * 2.0f);
  } else {
    // Over-Peak warning: Magenta
    vis = float3(1.0f, 0.0f, 0.95f);
  }
  // Display heatmap at comfortable 160 nits
  return vis * (160.0f / 80.0f);
}

float3 RenderWcgVisualizer(float3 nits, float paperWhite) {
  float y = max(renodx::color::y::from::BT709(nits), 0.0f);
  float minCh = min(nits.r, min(nits.g, nits.b));
  if (minCh < -0.25f) {
    // Beyond Rec.709 (active DCI-P3 / BT.2020 Wide Color Gamut)
    float wcgAmt = saturate((-minCh) / max(y * 0.25f, 20.0f));
    float3 dir = normalize(max(nits, 0.0f) + 1e-4f);
    float3 vivid = lerp(float3(0.15f, 0.95f, 0.85f), float3(1.0f, 0.15f, 0.65f), wcgAmt);
    return lerp(dir * 0.6f, vivid, 0.75f) * (180.0f / 80.0f);
  }
  // Inside Rec.709: muted grayscale
  float g = pow(saturate(y / max(paperWhite * 2.0f, 1.0f)), 0.65f) * 0.35f;
  return g.xxx * (160.0f / 80.0f);
}

float4 main(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target {
  float4 src = t0.Sample(s0, uv);
  float3 encoded = src.rgb;
  if (any(isnan(encoded)) || any(isinf(encoded))) {
    encoded = 0.0f;
  }

  float uiNits = max(RENODX_GRAPHICS_WHITE_NITS, 40.0f);
  float paperWhite = max(RENODX_DIFFUSE_WHITE_NITS, 40.0f);
  float peakNits = max(RENODX_PEAK_WHITE_NITS, max(paperWhite, uiNits));
  float debugMode = STALKER_DEBUG_MODE;
  bool isHdrMode = (RENODX_TONE_MAP_TYPE >= 0.5f);
  bool isSplitMode = (isHdrMode && debugMode > 0.5f && debugMode < 1.5f);
  bool isSplitLeft = (isSplitMode && uv.x < STALKER_SPLIT_POSITION);

  // Backbuffer transport is strictly fixed Extended Gamma 2.2 (SignPow):
  //  - 2D UI / HUD / PDA / Menus ALWAYS render with exact PC Gamma 2.2 fidelity
  //  - 3D scene applies its chosen sRGB / 2.2 / 2.4 EOTF inside 0x276C52D2 before encoding
  if (!isHdrMode || isSplitLeft) {
    float3 linSdr = renodx::color::gamma::DecodeSafe(encoded, 2.2f);
    float3 nitsSdr = max(linSdr, 0.0f) * uiNits;
    float sdrCap = isSplitLeft ? 203.0f : max(paperWhite, uiNits);
    nitsSdr = min(nitsSdr, sdrCap.xxx);

    if (isSplitMode && abs(uv.x - STALKER_SPLIT_POSITION) < 0.00075f) {
      return float4((250.0f / 80.0f).xxx, 1.0f);
    }
    return float4(nitsSdr / 80.0f, 1.0f);
  }

  // Optional subtle OLED black floor trim (preserves WCG negative channels)
  if (abs(STALKER_BLACK_FLOOR_TRIM) > 1e-6f) {
    float3 pos = max(encoded + STALKER_BLACK_FLOOR_TRIM, 0.0f);
    encoded = (encoded < 0.0f) ? encoded : pos;
  }

  // Decode Extended Gamma 2.2 (SignPow preserves negative BT.709 WCG channels!)
  float3 lin = renodx::color::gamma::DecodeSafe(encoded, 2.2f);
  float3 nits = lin * uiNits;

  // Perceptual BT.2020 Gamut Compression (or Hard Clamp if disabled)
  nits = CompressOrClampBT2020(nits, STALKER_GAMUT_COMPRESSION >= 0.5f);

  // Final safety knee right at display peak (prevents hard clipping from UI/3D blend spikes)
  float y = renodx::color::y::from::BT709(nits);
  float knee = peakNits * 0.96f;
  if (y > knee && y > 1e-5f) {
    float d = max(peakNits - knee, 1.0f);
    float yNew = knee + d * ((y - knee) / ((y - knee) + d));
    nits *= (yNew / y);
  }

  // Diagnostic overlays (before output dithering so diagnostics remain exact)
  if (debugMode > 1.5f && debugMode < 2.5f) {
    return float4(RenderLuminanceHeatmap(nits, paperWhite, peakNits), 1.0f);
  }
  if (debugMode >= 2.5f) {
    return float4(RenderWcgVisualizer(nits, paperWhite), 1.0f);
  }

  // Optional 10-bit perceptual PQ triangular dithering (eliminates foggy sky banding)
  if (STALKER_OUTPUT_DITHER >= 0.5f) {
    nits = ApplyPerceptualDither10Bit(nits, vpos.xy);
  }

  if (isSplitMode && abs(uv.x - STALKER_SPLIT_POSITION) < 0.00075f) {
    return float4((250.0f / 80.0f).xxx, 1.0f);
  }

  return float4(nits / 80.0f, 1.0f);
}
