#ifndef SRC_STALKER_DXR_SHARED_H_
#define SRC_STALKER_DXR_SHARED_H_

struct ShaderInjectData {
  float tone_map_type;           // 0 = SDR Compare, 1 = Zone HDR (scRGB Native)
  float peak_white_nits;         // Picco reale OLED (es. 1000 nits)
  float diffuse_white_nits;      // Paper White & UI (es. 203 nits)
  float graphics_white_nits;     // Scala UI/PDA dedicata
  float decode_gamma;            // EOTF gamma (default 2.20)
  float tone_map_exposure;       // Esposizione globale
  float tone_map_highlights;     // Alte luci (cieli, nebbia)
  float tone_map_shadows;        // Ombre (bunker, sotterranei)
  float tone_map_contrast;       // Contrasto
  float tone_map_saturation;     // Saturazione
  float tone_map_highlight_sat;  // Saturazione alte luci (falo', anomalie)
  float tone_map_blowout;        // Roll-off cromatico alte luci
  float tone_map_hue_correction; // Protezione tinte OKLab
  float shadow_floor_protect;    // Micro-dettaglio near-black OLED
  float black_floor_trim;        // Micro-trim nero assoluto OLED
};

#ifndef __cplusplus
cbuffer cb_renodx : register(b13) {
  ShaderInjectData shader_injection : packoffset(c0);
}

#define RENODX_TONE_MAP_TYPE            shader_injection.tone_map_type
#define RENODX_PEAK_WHITE_NITS          shader_injection.peak_white_nits
#define RENODX_DIFFUSE_WHITE_NITS       shader_injection.diffuse_white_nits
#define RENODX_GRAPHICS_WHITE_NITS      shader_injection.graphics_white_nits
#define STALKER_DECODE_GAMMA            shader_injection.decode_gamma
#define RENODX_TONE_MAP_EXPOSURE        shader_injection.tone_map_exposure
#define RENODX_TONE_MAP_HIGHLIGHTS      shader_injection.tone_map_highlights
#define RENODX_TONE_MAP_SHADOWS         shader_injection.tone_map_shadows
#define RENODX_TONE_MAP_CONTRAST        shader_injection.tone_map_contrast
#define RENODX_TONE_MAP_SATURATION      shader_injection.tone_map_saturation
#define RENODX_TONE_MAP_HIGHLIGHT_SAT   shader_injection.tone_map_highlight_sat
#define RENODX_TONE_MAP_BLOWOUT         shader_injection.tone_map_blowout
#define RENODX_TONE_MAP_HUE_CORRECTION  shader_injection.tone_map_hue_correction
#define STALKER_SHADOW_FLOOR_PROTECT    shader_injection.shadow_floor_protect
#define STALKER_BLACK_FLOOR_TRIM        shader_injection.black_floor_trim

#include "../../shaders/renodx.hlsl"
#endif

#endif  // SRC_STALKER_DXR_SHARED_H_
