#ifndef SRC_STALKER_DXR_SHARED_H_
#define SRC_STALKER_DXR_SHARED_H_

// Must be 32-bit aligned (28 floats = 112 bytes, 7 float4 registers).
// Keeps D3D12 root signature safely within the 64-DWORD hardware limit (31 + 28 = 59).
struct ShaderInjectData {
  // Block 0: Core Output & Display Calibration
  float tone_map_type;           // 0 = Off (Vanilla SDR), 1 = Vanilla+, 2 = RenoDRT, 3 = PsychoV30, 4 = ACES 1.3
  float peak_white_nits;         // Real display peak luminance in nits (default 1500 nits)
  float diffuse_white_nits;      // 3D scene diffuse paper white in nits (default 203 nits)
  float graphics_white_nits;     // Independent 2D UI / HUD / PDA white level in nits (default 180 nits)

  // Block 1: 3D EOTF / Gamma, Hue Processor & Bloom
  float gamma_correction;        // 0 = sRGB (None), 1 = Gamma 2.2 (PC Standard), 2 = Gamma 2.4 (BT.1886) [3D only]
  float tone_map_hue_processor;  // 0 = OKLab, 1 = ICtCp (Native PQ HDR), 2 = Darktable UCS
  float tone_map_hue_correction; // Hue restoration strength 0..1 (default 0.80)
  float custom_bloom;            // X-Ray DXR 5-mip HDR Bloom multiplier (default 1.00)

  // Block 2: RenoDX Linear Color Grading
  float tone_map_exposure;       // Linear scene exposure multiplier (default 1.00)
  float tone_map_highlights;     // Highlights boost/attenuation (1.00 = neutral)
  float tone_map_shadows;        // Shadows depth/lift (1.00 = neutral)
  float tone_map_contrast;       // Perceptual contrast pivoted at 18% mid-gray (1.00 = neutral)

  // Block 3: Chrominance, Highlights & Anti-Glare
  float tone_map_saturation;     // Global perceptual saturation (1.00 = neutral)
  float tone_map_highlight_sat;  // Highlight-only saturation (1.00 = neutral)
  float tone_map_blowout;        // Filmic highlight desaturation / dechroma toward peak (0..1)
  float tone_map_flare;          // Anti-glare / path-tracing denoiser near-black haze removal (0..1)

  // Block 4: OLED Black Floor & Perceptual Film Grain
  float shadow_floor_protect;    // Selective near-black OLED shadow detail recovery (0..1)
  float black_floor_trim;        // Fine output black floor trim (-0.005..+0.005)
  float custom_film_grain_type;  // 0 = Original X-Ray DXR, 1 = RenoDX Perceptual Film Grain
  float custom_film_grain_str;   // RenoDX perceptual film grain strength (0..1)

  // Block 5: Advanced Engine & Diagnostics
  float reno_drt_method;         // 0 = Daniele Evo, 1 = Neutwo, 2 = Hermite Spline (ITU-R BT.2408)
  float gamut_compression;       // 0 = Hard Clamp BT.2020, 1 = Perceptual BT.2020 Gamut Compression
  float debug_mode;              // 0 = Off, 1 = Split-Screen A/B (SDR|HDR), 2 = Luminance Heatmap, 3 = WCG Visualizer
  float split_position;          // Split-Screen divider position (0..1, default 0.50)

  // Block 6: S.T.A.L.K.E.R. Post-FX & Output Dithering
  float nvg_peak_mult;           // Night Vision (NVG) peak multiplier relative to Paper White (default 1.15)
  float custom_vignette;         // X-Ray DXR vignette multiplier (0..2, default 1.00)
  float custom_ca;               // X-Ray DXR chromatic aberration multiplier (0..2, default 1.00)
  float output_dither;           // 0 = Off, 1 = 10-bit Perceptual PQ Triangular Dithering
};

#ifndef __cplusplus
cbuffer cb_renodx : register(b13) {
  ShaderInjectData shader_injection : packoffset(c0);
}

#define RENODX_TONE_MAP_TYPE            shader_injection.tone_map_type
#define RENODX_PEAK_WHITE_NITS          shader_injection.peak_white_nits
#define RENODX_DIFFUSE_WHITE_NITS       shader_injection.diffuse_white_nits
#define RENODX_GRAPHICS_WHITE_NITS      shader_injection.graphics_white_nits

#define RENODX_GAMMA_CORRECTION         shader_injection.gamma_correction
#define RENODX_TONE_MAP_HUE_PROCESSOR   shader_injection.tone_map_hue_processor
#define RENODX_TONE_MAP_HUE_CORRECTION  shader_injection.tone_map_hue_correction
#define STALKER_CUSTOM_BLOOM            shader_injection.custom_bloom

#define RENODX_TONE_MAP_EXPOSURE        shader_injection.tone_map_exposure
#define RENODX_TONE_MAP_HIGHLIGHTS      shader_injection.tone_map_highlights
#define RENODX_TONE_MAP_SHADOWS         shader_injection.tone_map_shadows
#define RENODX_TONE_MAP_CONTRAST        shader_injection.tone_map_contrast

#define RENODX_TONE_MAP_SATURATION      shader_injection.tone_map_saturation
#define RENODX_TONE_MAP_HIGHLIGHT_SAT   shader_injection.tone_map_highlight_sat
#define RENODX_TONE_MAP_BLOWOUT         shader_injection.tone_map_blowout
#define RENODX_TONE_MAP_FLARE           shader_injection.tone_map_flare

#define STALKER_SHADOW_FLOOR_PROTECT    shader_injection.shadow_floor_protect
#define STALKER_BLACK_FLOOR_TRIM        shader_injection.black_floor_trim
#define STALKER_FILM_GRAIN_TYPE         shader_injection.custom_film_grain_type
#define STALKER_FILM_GRAIN_STR          shader_injection.custom_film_grain_str

#define STALKER_RENO_DRT_METHOD         shader_injection.reno_drt_method
#define STALKER_GAMUT_COMPRESSION       shader_injection.gamut_compression
#define STALKER_DEBUG_MODE              shader_injection.debug_mode
#define STALKER_SPLIT_POSITION          shader_injection.split_position

#define STALKER_NVG_PEAK_MULT           shader_injection.nvg_peak_mult
#define STALKER_CUSTOM_VIGNETTE         shader_injection.custom_vignette
#define STALKER_CUSTOM_CA               shader_injection.custom_ca
#define STALKER_OUTPUT_DITHER           shader_injection.output_dither

#include "../../shaders/renodx.hlsl"
#endif

#endif  // SRC_STALKER_DXR_SHARED_H_
