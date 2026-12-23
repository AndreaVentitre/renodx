#include "./shared.h"

#define ZONE_HDR_PEAK_NITS          RENODX_PEAK_WHITE_NITS
#define ZONE_HDR_PAPER_WHITE_NITS   RENODX_DIFFUSE_WHITE_NITS
#define ZONE_HDR_HUE_CORRECTION     RENODX_TONE_MAP_HUE_CORRECTION
#define ZONE_HDR_HIGHLIGHT_SAT      RENODX_TONE_MAP_HIGHLIGHT_SAT
#define ZONE_HDR_BLOWOUT            RENODX_TONE_MAP_BLOWOUT
#define ZONE_HDR_NEAR_BLACK_PROTECT STALKER_SHADOW_FLOOR_PROTECT

// ============================================================================
// S.T.A.L.K.E.R. OGSR + X-Ray DXR — Zone HDR Compute Shader (SM 6.6)
// 100% Feature Parity with original tonemap_cs.cso (CRC32: 0x276C52D2)
// Upgraded to true unclamped 16-bit float HDR + Perceptual PQ FidelityFX CAS
// Output encoding: Extended Gamma 2.2 (1.0 = Paper White, >1.0 = HDR Highlights)
//   -> Allows native OGSR DX11 2D UI/HUD & ImGui alpha blending on RGBA16F
//   -> Decoded to Linear scRGB (nits / 80.0) by StalkerDXR_ZoneHDR_Output.fx
//      (or swapchain_final.ps_5_0.hlsl in the compiled RenoDX C++ addon)
// ============================================================================

// === CALIBRAZIONE DISPLAY & ATMOSFERA DELLA ZONA (Modifica + Ctrl+F11 in gioco) ===
#ifndef ZONE_HDR_PEAK_NITS
  #define ZONE_HDR_PEAK_NITS          1000.0f  // Picco reale OLED (es. 800-1000 nits HGiG / Filmmaker)
#endif
#ifndef ZONE_HDR_PAPER_WHITE_NITS
  #define ZONE_HDR_PAPER_WHITE_NITS    203.0f  // Bianco diffuso di riferimento (180-203 nits per la Zona)
#endif
#ifndef ZONE_HDR_HUE_CORRECTION
  #define ZONE_HDR_HUE_CORRECTION        0.75f // Protezione tinte OKLab (evita fuoco/tramonti giallastri)
#endif
#ifndef ZONE_HDR_HIGHLIGHT_SAT
  #define ZONE_HDR_HIGHLIGHT_SAT         1.06f // Pienezza cromatica alte luci (falo', anomalie, lampioni)
#endif
#ifndef ZONE_HDR_BLOWOUT
  #define ZONE_HDR_BLOWOUT               0.26f // Desaturazione progressiva verso il picco HDR
#endif
#ifndef ZONE_HDR_NEAR_BLACK_PROTECT
  #define ZONE_HDR_NEAR_BLACK_PROTECT    0.20f // Micro-dettaglio bunker/sotterranei con nero puro 0.0
#endif
#ifndef ZONE_HDR_NVG_MAX_MULT
  #define ZONE_HDR_NVG_MAX_MULT          1.15f // Limite confortevole per NVG (evita abbagliamento 1000 nits)
#endif
// Imposta a 1 solo se vuoi output scRGB lineare diretto SENZA StalkerDXR_ZoneHDR_Output.fx
#ifndef ZONE_HDR_DIRECT_SCRGB
  #define ZONE_HDR_DIRECT_SCRGB          0
#endif

struct GPULight {
  float4 posRange;
  float4 colorRadius;
  float4 dirCosCone;
  uint4  typeFlags;
};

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

RaytracingAccelerationStructure g_Scene     : register(t0);
StructuredBuffer<GPULight>      g_Lights    : register(t4);
StructuredBuffer<float>         g_Exposure  : register(t9);
RWTexture2D<float4>             g_Output    : register(u6);
SamplerState                    g_SampClamp : register(s1);

// 10x10 shared tile for HDR-safe FidelityFX CAS (stored in perceptual PQ [0..1])
groupshared float3 s_CasTile[10][10];

// ----------------------------------------------------------------------------
// Utility & Hash Helpers (matching original tonemap_cs.cso)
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
// Color Space & ST.2084 PQ Perceptual Encoding (for HDR-safe CAS & OKLab Hue)
// ----------------------------------------------------------------------------
static const float PQ_M1 = 0.1593017578125f;
static const float PQ_M2 = 78.84375f;
static const float PQ_C1 = 0.8359375f;
static const float PQ_C2 = 18.8515625f;
static const float PQ_C3 = 18.6875f;

float3 SafePow3(float3 x, float e) {
  float3 m = max(x, 0.0f);
  float3 r;
  r.x = (m.x <= 1e-7f) ? 0.0f : pow(m.x, e);
  r.y = (m.y <= 1e-7f) ? 0.0f : pow(m.y, e);
  r.z = (m.z <= 1e-7f) ? 0.0f : pow(m.z, e);
  return r;
}

float3 LinearNitsToPQ(float3 nits) {
  float3 y = saturate(max(nits, 0.0f) / 10000.0f);
  float3 ym1 = SafePow3(y, PQ_M1);
  return pow((PQ_C1 + PQ_C2 * ym1) / (1.0f + PQ_C3 * ym1), PQ_M2);
}

float3 PQToLinearNits(float3 pq) {
  float3 p = saturate(pq);
  float3 pm2 = SafePow3(p, 1.0f / PQ_M2);
  float3 num = max(pm2 - PQ_C1, 0.0f);
  float3 den = max(PQ_C2 - PQ_C3 * pm2, 1e-6f);
  return SafePow3(num / den, 1.0f / PQ_M1) * 10000.0f;
}

// BT.709 Linear <-> OKLab (for hue-accurate HDR highlight roll-off on fire/anomalies)
float3 BT709ToOKLab(float3 c) {
  float l = 0.4122214708f * c.r + 0.5363325363f * c.g + 0.0514459929f * c.b;
  float m = 0.2119034982f * c.r + 0.6806995451f * c.g + 0.1073969566f * c.b;
  float s = 0.0883024619f * c.r + 0.2817188376f * c.g + 0.6299787005f * c.b;
  float l_ = pow(max(l, 0.0f), 1.0f / 3.0f);
  float m_ = pow(max(m, 0.0f), 1.0f / 3.0f);
  float s_ = pow(max(s, 0.0f), 1.0f / 3.0f);
  return float3(
      0.2104542553f * l_ + 0.7936177850f * m_ - 0.0040720468f * s_,
      1.9779984951f * l_ - 2.4285922050f * m_ + 0.4505937099f * s_,
      0.0259040371f * l_ + 0.7827717662f * m_ - 0.8086757660f * s_);
}

float3 OKLabToBT709(float3 lab) {
  float l_ = lab.x + 0.3963377774f * lab.y + 0.2158037573f * lab.z;
  float m_ = lab.x - 0.1055613458f * lab.y - 0.0638541728f * lab.z;
  float s_ = lab.x - 0.0894841775f * lab.y - 1.2914855480f * lab.z;
  float l = l_ * l_ * l_;
  float m = m_ * m_ * m_;
  float s = s_ * s_ * s_;
  return float3(
       4.0767416621f * l - 3.3077115913f * m + 0.2309699292f * s,
      -1.2684380046f * l + 2.6097574011f * m - 0.3413193965f * s,
      -0.0041960863f * l - 0.7034186147f * m + 1.7076147010f * s);
}

// Soft BT.2020 gamut boundary clamp in BT.709 scRGB container (prevents negative OLED subpixel clipping)
float3 ClampToBT2020InBT709(float3 c709) {
  // BT.709 -> BT.2020
  static const float3x3 m709to2020 = float3x3(
      0.6274039f, 0.3292830f, 0.0433131f,
      0.0690973f, 0.9195404f, 0.0113623f,
      0.0163914f, 0.0880133f, 0.8955953f);
  static const float3x3 m2020to709 = float3x3(
       1.6604910f, -0.5876411f, -0.0728499f,
      -0.1245505f,  1.1328999f, -0.0083494f,
      -0.0181508f, -0.1005789f,  1.1187297f);
  float3 c2020 = max(mul(m709to2020, c709), 0.0f);
  return mul(m2020to709, c2020);
}

// ----------------------------------------------------------------------------
// Zone HDR Tonemappers (Linear Scene-Referred -> Linear Display-Referred, 1.0 = Paper White)
// ----------------------------------------------------------------------------
float3 ApplyZoneNearBlackProtect(float3 c, float strength) {
  if (strength <= 1e-4f) return c;
  float y = Luma709(max(c, 0.0f));
  // Selective micro-lift ONLY in [0.0005 .. 0.05] for bunker/tunnel readability;
  // Strictly identity at 0.0 (pure OLED black) and above 0.06!
  float mask = smoothstep(0.0f, 0.004f, y) * (1.0f - smoothstep(0.016f, 0.065f, y));
  return c * (1.0f + strength * 0.28f * mask);
}

// Smooth rational highlight compressor: identity up to shoulderStart, smoothly approaches peakRatio
float CompressHighlightScalar(float x, float shoulderStart, float peakRatio) {
  if (x <= shoulderStart) return x;
  float range = max(peakRatio - shoulderStart, 0.05f);
  float d = x - shoulderStart;
  return shoulderStart + range * (d / (d + range));
}

// RenoDRT-style Zone HDR Tone Mapper (Luminance + Per-Channel Hybrid + OKLab Hue Restore)
float3 TonemapZoneHDR_RenoDRT(float3 x, float peakRatio, float whitePoint) {
  x = max(x, 0.0f);
  float yIn = Luma709(x);
  if (yIn <= 1e-7f) return 0.0f;

  // Filmic midtone & toe shaping (keeps S.T.A.L.K.E.R.'s grounded, moody density)
  float wpScale = clamp(whitePoint / 6.0f, 0.5f, 2.5f);
  float shoulderStart = lerp(0.55f, 0.92f, saturate((peakRatio - 1.5f) / 4.5f));

  // 1) Luminance-mapped HDR path (preserves rich chroma in anomalies, fires, sunsets)
  float yMapped = CompressHighlightScalar(yIn, shoulderStart, peakRatio);
  float3 lumMapped = x * (yMapped / yIn);

  // 2) Per-channel compressed path (natural highlight desaturation toward peak)
  float3 perChan;
  perChan.r = CompressHighlightScalar(x.r, shoulderStart, peakRatio);
  perChan.g = CompressHighlightScalar(x.g, shoulderStart, peakRatio);
  perChan.b = CompressHighlightScalar(x.b, shoulderStart, peakRatio);

  // Adaptive blowout blend: clean saturation in midtones, organic roll-off at extreme peaks
  float peakNorm = saturate((yMapped - shoulderStart) / max(peakRatio - shoulderStart, 0.1f));
  float blowoutFactor = saturate(ZONE_HDR_BLOWOUT * pow(peakNorm, 1.35f) / wpScale);
  float3 hybrid = lerp(lumMapped, perChan, blowoutFactor);

  // OKLab hue correction + subtle highlight chroma polish (keeps campfires amber-orange, never acid yellow)
  float3 labIn  = BT709ToOKLab(x / max(yIn, 1e-4f));
  float3 labOut = BT709ToOKLab(max(hybrid, 0.0f));
  float cIn  = length(labIn.yz);
  float cOut = length(labOut.yz);
  if (cIn > 1e-5f && cOut > 1e-5f) {
    float2 dirIn  = labIn.yz / cIn;
    float2 dirOut = labOut.yz / cOut;
    float2 dirBlend = normalize(lerp(dirOut, dirIn, ZONE_HDR_HUE_CORRECTION));
    float hiBoost = lerp(1.0f, ZONE_HDR_HIGHLIGHT_SAT, smoothstep(0.6f, 2.2f, yMapped) * (1.0f - 0.65f * peakNorm));
    labOut.yz = dirBlend * (cOut * hiBoost);
    hybrid = max(OKLabToBT709(labOut), 0.0f);
  }

  return ClampToBT2020InBT709(hybrid);
}

// Mode 0: ACES Filmic Extended HDR (AP1 working space + OKLab hue stability)
float3 TonemapZoneHDR_ACES(float3 x, float peakRatio, float whitePoint) {
  static const float3x3 sRGBToAP1 = float3x3(
      0.61319f, 0.33951f, 0.04737f,
      0.07021f, 0.91634f, 0.01345f,
      0.02062f, 0.10957f, 0.86961f);
  static const float3x3 AP1TosRGB = float3x3(
       1.70505f, -0.62179f, -0.08326f,
      -0.13026f,  1.14080f, -0.01055f,
      -0.02400f, -0.12897f,  1.15297f);

  float3 ap1 = max(mul(sRGBToAP1, max(x, 0.0f)), 0.0f);
  // Subtle ACES RRT sweetening (96% saturation in AP1)
  float yAp1 = dot(ap1, float3(0.272229f, 0.674082f, 0.0536895f));
  ap1 = lerp(yAp1.xxx, ap1, 0.96f);

  // Apply Zone HDR curve in AP1 then return to BT.709 with hue check
  float3 srgbPre = max(mul(AP1TosRGB, ap1), 0.0f);
  // Slight ACES toe contrast (~1.06 around mid-gray) before HDR compression
  float y = Luma709(srgbPre);
  if (y > 1e-6f) {
    float toeFactor = lerp(1.06f, 1.0f, saturate(y / 0.35f));
    srgbPre *= pow(max(y / 0.18f, 1e-5f), toeFactor - 1.0f);
  }
  return TonemapZoneHDR_RenoDRT(srgbPre, peakRatio, whitePoint);
}

// Mode 1 (CONSIGLIATO): AgX Punchy Midtones + True RenoDRT Zone HDR Extension
float3 TonemapZoneHDR_AgX(float3 x, float peakRatio, float whitePoint) {
  // Subtle AgX inset matrix for organic highlight purity (clouds, fog, sky shafts)
  static const float3x3 agxInset = float3x3(
      0.8424791f, 0.0784336f, 0.0792237f,
      0.0423282f, 0.8784686f, 0.0791661f,
      0.0423757f, 0.0784336f, 0.8791430f);
  static const float3x3 agxOutset = float3x3(
       1.1968790f, -0.0980209f, -0.0990297f,
      -0.0528969f,  1.1519030f, -0.0989612f,
      -0.0529716f, -0.0980435f,  1.1510740f);

  x = max(x, 0.0f);
  float3 inset = max(mul(agxInset, x), 0.0f);
  float3 mapped = TonemapZoneHDR_RenoDRT(inset, peakRatio, whitePoint);
  float3 outset = max(mul(agxOutset, mapped), 0.0f);

  // Preserve AgX Punchy micro-contrast in dark/midtones without clipping HDR highlights
  float y = Luma709(outset);
  if (y > 1e-6f) {
    float punch = lerp(1.09f, 1.0f, smoothstep(0.12f, 1.4f, y));
    float yNew = 0.18f * pow(max(y / 0.18f, 1e-5f), punch);
    outset *= (yNew / y);
    outset = lerp(Luma709(outset).xxx, outset, lerp(1.06f, 1.0f, smoothstep(0.8f, peakRatio, y)));
  }
  return ClampToBT2020InBT709(max(outset, 0.0f));
}

// Mode 2: Khronos PBR Neutral Extended HDR (massima fedelta' albedi/giornate plumbee)
float3 TonemapZoneHDR_KhronosHDR(float3 x, float peakRatio) {
  x = max(x, 0.0f);
  float mn = min(x.r, min(x.g, x.b));
  float offset = (mn < 0.08f) ? (mn - 6.25f * mn * mn) : 0.04f;
  x = max(x - offset, 0.0f);

  float peak = max(x.r, max(x.g, x.b));
  float startCompression = 0.76f;
  if (peak <= startCompression) return x;

  float d = max(peakRatio - startCompression, 0.1f);
  float newPeak = peakRatio - (d * d) / (peak + d - startCompression);
  float3 scaled = x * (newPeak / max(peak, 1e-5f));

  // Gentle desaturation only at extreme peaks
  float g = 1.0f - 1.0f / (1.0f + 0.12f * (peak - newPeak));
  return ClampToBT2020InBT709(lerp(scaled, newPeak.xxx, g * 0.55f));
}

// Mode 3: Uncharted 2 / Hable Extended HDR (contrasto classico SoC cupo)
float3 TonemapZoneHDR_HableHDR(float3 x, float peakRatio, float whitePoint) {
  x = max(x, 0.0f);
  // Classic Hable shadow toe + smooth HDR extension
  float y = Luma709(x);
  if (y > 1e-6f) {
    float toe = lerp(1.12f, 1.0f, smoothstep(0.02f, 0.45f, y));
    x *= pow(max(y / 0.18f, 1e-5f), toe - 1.0f);
  }
  return TonemapZoneHDR_RenoDRT(x, peakRatio, whitePoint);
}

// Mode 4: Gran Turismo (Uchimura) Native HDR Curve (P = peakRatio)
float3 TonemapZoneHDR_GT(float3 x, float peakRatio) {
  x = max(x, 0.0f);
  float P = max(peakRatio, 1.2f);  // Max display brightness relative to paper white
  float a = 1.0f;                  // Contrast
  float m = 0.22f;                 // Linear section start
  float l = 0.40f;                 // Linear section length
  float c = 1.28f;                 // Black tightness (OLED friendly)
  float b = 0.0f;                  // Pedestal (0 = pure OLED black)

  float l0 = ((P - m) * l) / a;
  float S0 = m + l0;
  float S1 = m + a * l0;
  float C2 = (a * P) / max(P - S1, 1e-4f);
  float CP = -C2 / P;

  float3 w0 = 1.0f - smoothstep(0.0f, m, x);
  float3 w2 = step(m + l0, x);
  float3 w1 = 1.0f - w0 - w2;

  float3 T = m * pow(max(x / m, 1e-6f), c) + b;
  float3 L = m + a * (x - m);
  float3 S = P - (P - S1) * exp(CP * (x - S0));
  return ClampToBT2020InBT709(max(T * w0 + L * w1 + S * w2, 0.0f));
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
    inout float2 refractOff, inout float closestT, inout float3 hitPos)
{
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

// ----------------------------------------------------------------------------
// Core Per-Pixel Pipeline (exact parity with tonemap_cs.cso + Zone HDR)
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
    float3 dbgLin = pow(saturate(col), 2.2f);
    return LinearNitsToPQ(dbgLin * ZONE_HDR_PAPER_WHITE_NITS);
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

  // 2) Chromatic Aberration setup
  float caAmt = max(0.0f, postFxParams1.w);
  bool hasCA = (caAmt > 1e-4f);
  float2 centered = uv - 0.5f;
  float2 caOff = hasCA ? (centered * (caAmt * 0.012f * dot(centered, centered))) : 0.0f;

  // 3) 12-tap Golden Angle Bokeh Depth of Field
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

  // 4) 8-tap Depth- & Velocity-Aware Kinematic Motion Blur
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

  // 5) 5-Mip HDR Bloom (ResourceDescriptorHeap[25])
  float bloomInt = max(0.0f, postFxParams0.x);
  if (bloomInt > 1e-5f) {
    float3 bloom = texBloom.SampleLevel(g_SampClamp, uv, 0).rgb;
    if (!IsBadColor(bloom)) {
      col += max(bloom, 0.0f) * bloomInt;
    }
  }

  // 6) 3D Ray-Traced Rain Streaks (exact 2-layer DDA + RayQuery + Dynamic Lights + Sun)
  float rainDens = saturate(rainParams.w);
  if (rainDens > 0.01f) {
    float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    float4 pNear = invViewProj0 * ndc.x + invViewProj1 * ndc.y + invViewProj3;
    float4 pFar  = pNear + invViewProj2;
    float3 rayDir = normalize(pFar.xyz / pFar.w - pNear.xyz / pNear.w);
    float3 camFwd = normalize(camDirPad.xyz);

    float rayDist = 80.0f;
    bool skipRain = false;
    if (depthC <= 60000.0f) {
      rayDist = depthC / max(0.25f, dot(rayDir, camFwd));
      if (rayDist < 0.55f) skipRain = true;
    }

    if (!skipRain) {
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
      if (rd2Len2 >= 1e-4f) {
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

        if (accumAlpha > 1e-4f) {
          float3 refrCol = texScene.SampleLevel(g_SampClamp, clamp(uv + refractOff, 0.001f, 0.999f), 0).rgb;
          if (IsBadColor(refrCol)) refrCol = col;

          float3 rainTint = pow(max(rainParams.xyz, float3(0.25f, 0.28f, 0.32f)), 2.2f);
          float3 skyAmb = pow(max(skyColorWeight.xyz, float3(0.10f, 0.11f, 0.14f)), 2.2f) * 0.24f +
                          pow(max(ambientPad.xyz,     float3(0.05f, 0.05f, 0.07f)), 2.2f) * 0.14f;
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
            float3 sunC = pow(max(sunColorFlags.xyz, 0.0f), 1.85f);
            float sunPhase = 0.18f + 0.82f * pow(saturate(dot(rayDir, sunDir)), 6.0f);
            dynLit += sunC * (sunVis * 0.18f * sunPhase * max(0.0f, ptLightParams.x));
          }

          float bgLuma = saturate(Luma709(refrCol) * 2.2f);
          float envW = (0.45f + 0.55f * bgLuma) * (0.45f + 0.75f * accumSpec);
          float3 dropCol = refrCol * (0.92f + 0.40f * saturate(accumSpec)) +
                           rainEnv * envW +
                           dynLit * (0.55f + 0.85f * accumSpec);
          col = lerp(col, dropCol, accumAlpha);
        }
      }
    }
  }

  // 7) Main Color Grading + Zone HDR Tonemapping vs Night Vision (NVG)
  float3 outLinRelPW = 0.0f; // Linear display-referred HDR where 1.0 = Paper White (203 nits)
  float peakRatio = max(ZONE_HDR_PEAK_NITS / max(ZONE_HDR_PAPER_WHITE_NITS, 40.0f), 1.25f);

  if (weatherTexIds.w == 0u) {
    // --- Standard Path Tracing Mode ---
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

    // OLED Near-Black Detail Protection (preserves bunker detail while keeping 0.0 strictly 0.0)
    c = ApplyZoneNearBlackProtect(c, ZONE_HDR_NEAR_BLACK_PROTECT);

    // Zone HDR Tone Mapping (all 5 modes from F6/Insert menu upgraded to true HDR!)
    float wp = colorGrade0.x;
    uint tmMode = ptTuning.x;
    if (tmMode == 0u) {
      outLinRelPW = TonemapZoneHDR_ACES(c, peakRatio, wp);
    } else if (tmMode == 1u) {
      outLinRelPW = TonemapZoneHDR_AgX(c, peakRatio, wp);
    } else if (tmMode == 2u) {
      outLinRelPW = TonemapZoneHDR_KhronosHDR(c, peakRatio);
    } else if (tmMode == 3u) {
      outLinRelPW = TonemapZoneHDR_HableHDR(c, peakRatio, wp);
    } else {
      outLinRelPW = TonemapZoneHDR_GT(c, peakRatio);
    }

    // Gamma / Midtones (HDR-safe: does NOT clip > 1.0!)
    float gammaVal = colorGrade0.y;
    if (abs(gammaVal - 1.0f) > 0.001f) {
      float invG = 1.0f / clamp(gammaVal, 0.5f, 2.0f);
      // Apply gamma relative to 1.0 smoothly so highlights scale naturally
      outLinRelPW = SafePow3(outLinRelPW, invG);
    }

    // Vignette (HDR-safe: multiplies linearly without clamping > 1.0)
    float vig = saturate(postFxParams1.z);
    if (vig > 1e-4f) {
      float2 vd = float2(centered.x * 1.12f, centered.y);
      float v = saturate(1.0f - dot(vd, vd) * 0.85f);
      outLinRelPW *= (1.0f - vig + vig * v * v);
    }
  } else {
    // --- Night Vision Goggles (NVG, exact parity, OLED-black mask, comfortable HDR ceiling) ---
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

    float3 nvgSdr;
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
      nvgSdr = saturate(lerp(baseC, float3(0.95f, 1.0f, 0.96f), bloomW) * tubeVig) * tubeMask;
    } else {
      float l = Luma709(max(col, 0.0f) * (tonemapGrade.x * autoExp));
      float v = saturate(pow(l / (l + 0.35f), 0.70f));
      float3 tCol = v.xxx;
      if (weatherTexIds.w == 2u) {
        float t1 = saturate(v * 2.0f);
        float t2 = saturate(v * 2.0f - 1.0f);
        tCol = float3(0.05f, 0.06f, 0.16f) + t1 * (float3(0.80f, 0.19f, -0.11f) + t2 * float3(0.15f, 0.73f, 0.77f));
      }
      nvgSdr = saturate((tCol + (n1 - 0.5f) * noiseNvg * 0.08f) * tubeVig) * tubeMask;
    }
    // Convert NVG to linear display-referred HDR with comfortable ceiling (1.15x paper white)
    outLinRelPW = SafePow3(nvgSdr, 2.2f) * ZONE_HDR_NVG_MAX_MULT;
  }

  // 8) OGSR Game Post-FX (radiation static, damage/bleeding, blackout fade — HDR-safe!)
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

      // Apply OGSR PP in perceptual Gamma 2.2 (unclamped > 1.0 so HDR highlights survive!)
      float3 g22 = SafePow3(outLinRelPW, 1.0f / 2.2f);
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
      g22 = max((g22 * colBase + colAdd) * 2.0f, 0.0f);
      outLinRelPW = SafePow3(g22, 2.2f);
    }
  }

  // Convert linear HDR (nits) -> Perceptual PQ [0..1] for HDR-safe FidelityFX CAS
  return LinearNitsToPQ(outLinRelPW * ZONE_HDR_PAPER_WHITE_NITS);
}

// ----------------------------------------------------------------------------
// Main Compute Entrypoint ([numthreads(8, 8, 1)])
// ----------------------------------------------------------------------------
[numthreads(8, 8, 1)]
void main(
    uint3 dtid  : SV_DispatchThreadID,
    uint3 gtid  : SV_GroupThreadID,
    uint3 gid   : SV_GroupID,
    uint  gidx  : SV_GroupIndex)
{
  uint dispW = tonemapParams.x;
  uint dispH = tonemapParams.y;

  float autoExp = 1.0f;
  if (colorGrade2.w > 0.5f) {
    float e = g_Exposure[0];
    if (!isnan(e) && !isinf(e) && e >= 0.2f && e <= 5.0f) {
      autoExp = e;
    }
  }

  // Populate 10x10 shared tile (8x8 + 1px border) in PQ [0..1]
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

  if (dtid.x >= dispW || dtid.y >= dispH) return;

  // 9) HDR-Safe FidelityFX CAS (running in perceptual ST.2084 PQ [0..1]!)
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

  // 10) HDR-Safe Film Grain (attenuates to 0 at pure OLED black & extreme highlights)
  float grainAmt = max(0.0f, postFxParams2.x);
  if (tonemapParams.w == 0u && grainAmt > 1e-4f) {
    uint h = XxHash32(dtid.x, dtid.y, resolutionFrame.z);
    float rnd = float((h & 65535u) ^ (h >> 16)) * 3.051804e-5f - 1.0f;
    float yPq = Luma709(pq);
    float mask = smoothstep(0.01f, 0.14f, yPq) * (1.0f - 0.5f * abs(yPq * 2.0f - 1.0f));
    pq = saturate(pq + rnd * (grainAmt * 0.45f * mask));
  }

  // Decode PQ -> Linear Nits -> Final Output
  float3 outNits = PQToLinearNits(pq);
  float3 outLinRelPW = outNits / max(ZONE_HDR_PAPER_WHITE_NITS, 40.0f);

#if ZONE_HDR_DIRECT_SCRGB
  // Direct Linear scRGB (1.0 = 80 nits)
  float3 finalOut = outNits / 80.0f;
#else
  // Extended Gamma 2.2 (1.0 = Paper White, >1.0 = HDR Highlights)
  // Native alpha-blending for OGSR DX11 2D UI/HUD + decoded to scRGB by StalkerDXR_ZoneHDR_Output.fx
  float3 finalOut = SafePow3(outLinRelPW, 1.0f / 2.2f);
#endif

  g_Output[dtid.xy] = float4(finalOut, 1.0f);
}
