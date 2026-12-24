#define ImTextureID ImU64
#define DEBUG_LEVEL_0

#include <deps/imgui/imgui.h>
#include <include/reshade.hpp>

#include <embed/shaders.h>

#include "../../mods/shader.hpp"
#include "../../mods/swapchain.hpp"
#include "../../utils/settings.hpp"
#include "./shared.h"

static_assert(sizeof(ShaderInjectData) == 24 * sizeof(float),
              "ShaderInjectData must stay 24 floats (6 float4) for D3D12 root signature budget.");

namespace {

ShaderInjectData shader_injection = {};

renodx::mods::shader::CustomShaders custom_shaders = {
    // Hash of bin_x64\dxr_shaders\tonemap_cs.cso (X-Ray DXR Path Tracing)
    CustomShaderEntry(0x276C52D2),
};

// Applies a creative HDR preset while preserving the user's calibrated Peak Brightness (Nits).
void ApplyPreset(
    float tone_map_type,
    float game_nits,
    float ui_nits,
    float gamma_correction,
    float hue_processor,
    float hue_correction,
    float custom_bloom,
    float exposure,
    float highlights,
    float shadows,
    float contrast,
    float saturation,
    float highlight_sat,
    float blowout,
    float flare,
    float shadow_floor_protect,
    float black_floor_trim,
    float film_grain_type,
    float film_grain_str,
    float reno_drt_method,
    float gamut_compression,
    float debug_mode = 0.f) {
  renodx::utils::settings::UpdateSetting("ToneMapType", tone_map_type);
  renodx::utils::settings::UpdateSetting("ToneMapGameNits", game_nits);
  renodx::utils::settings::UpdateSetting("ToneMapUINits", ui_nits);
  renodx::utils::settings::UpdateSetting("GammaCorrection", gamma_correction);
  renodx::utils::settings::UpdateSetting("ToneMapHueProcessor", hue_processor);
  renodx::utils::settings::UpdateSetting("ToneMapHueCorrection", hue_correction);
  renodx::utils::settings::UpdateSetting("CustomBloom", custom_bloom);
  renodx::utils::settings::UpdateSetting("ColorGradeExposure", exposure);
  renodx::utils::settings::UpdateSetting("ColorGradeHighlights", highlights);
  renodx::utils::settings::UpdateSetting("ColorGradeShadows", shadows);
  renodx::utils::settings::UpdateSetting("ColorGradeContrast", contrast);
  renodx::utils::settings::UpdateSetting("ColorGradeSaturation", saturation);
  renodx::utils::settings::UpdateSetting("ColorGradeHighlightSaturation", highlight_sat);
  renodx::utils::settings::UpdateSetting("ColorGradeBlowout", blowout);
  renodx::utils::settings::UpdateSetting("ColorGradeFlare", flare);
  renodx::utils::settings::UpdateSetting("ShadowFloorProtect", shadow_floor_protect);
  renodx::utils::settings::UpdateSetting("BlackFloorTrim", black_floor_trim);
  renodx::utils::settings::UpdateSetting("CustomFilmGrainType", film_grain_type);
  renodx::utils::settings::UpdateSetting("CustomFilmGrainStrength", film_grain_str);
  renodx::utils::settings::UpdateSetting("RenoDRTMethod", reno_drt_method);
  renodx::utils::settings::UpdateSetting("GamutCompression", gamut_compression);
  renodx::utils::settings::UpdateSetting("DebugMode", debug_mode);
}

void OnPresetOff() {
  // Fully bypasses HDR extension and restores 1:1 Vanilla SDR at 203 nits (Gamma 2.2)
  renodx::utils::settings::UpdateSetting("ToneMapPeakNits", 203.f);
  ApplyPreset(
      0.f,    // ToneMapType: Off (Vanilla SDR)
      203.f,  // 3D Paper White
      203.f,  // UI Brightness
      1.f,    // Gamma 2.2 (PC Standard)
      0.f,    // Hue Processor: OKLab
      0.f,    // Hue Correction
      100.f,  // Bloom: 100% Vanilla
      1.00f,  // Exposure
      50.f,   // Highlights
      50.f,   // Shadows
      50.f,   // Contrast
      50.f,   // Saturation
      50.f,   // Highlight Saturation
      0.f,    // Blowout
      0.f,    // Flare
      0.f,    // Near-Black Detail
      0.f,    // Black Floor Trim
      0.f,    // Film Grain: Original X-Ray DXR
      0.f,    // Film Grain Strength
      0.f,    // RenoDRT Curve
      0.f,    // Gamut Compression
      0.f     // Diagnostics: Off
  );
}

bool IsHdrActive() { return shader_injection.tone_map_type >= 0.5f; }
bool IsRenoDrtActive() { return shader_injection.tone_map_type > 1.5f && shader_injection.tone_map_type < 2.5f; }

renodx::utils::settings::Settings settings = {
    // =========================================================================
    // SECTION 1: TONE MAPPING & DISPLAY CALIBRATION
    // =========================================================================
    new renodx::utils::settings::Setting{
        .key = "ToneMapType",
        .binding = &shader_injection.tone_map_type,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 1.f,
        .label = "HDR Tone Mapping Engine",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Selects the native 16-bit scRGB HDR tone mapping engine:\n"
            "- Off (Vanilla SDR): 1:1 original SDR output for accurate A/B comparison.\n"
            "- Vanilla+ (Extended SDR): RECOMMENDED. Preserves the game's exact SDR shadows\n"
            "  and midtones (respecting ACES/AgX/Khronos/Hable/GT in the F6 menu) while\n"
            "  seamlessly extending highlights to display peak with a C-infinity Neutwo roll-off.\n"
            "- RenoDRT: Official RenoDX engine (Daniele Evo / Neutwo / ITU-R BT.2408 Hermite).\n"
            "- PsychoV30 (Physiological LMS): Cone-response model (Stockman-Sharpe LMS) with\n"
            "  exact BT.2020 volume projection for maximum photographic realism.\n"
            "- ACES 1.3 (RGC+RRT+ODT): Full cinematic ACES 1.3 pipeline calibrated to Peak Nits.",
        .labels = {
            "Off (Vanilla SDR)",
            "Vanilla+ (Extended SDR)",
            "RenoDRT",
            "PsychoV30 (Physiological LMS)",
            "ACES 1.3 (RGC+RRT+ODT)",
        },
    },
    new renodx::utils::settings::Setting{
        .key = "RenoDRTMethod",
        .binding = &shader_injection.reno_drt_method,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 0.f,
        .label = "RenoDRT Tone Curve",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Highlight compression curve used by the RenoDRT engine:\n"
            "- Daniele Evo: Smooth, balanced cinematic highlight roll-off.\n"
            "- Neutwo: Neutral midtones with more direct highlight punch.\n"
            "- Hermite Spline (BT.2408): Broadcast-standard ITU-R BT.2408 spline roll-off.",
        .labels = {"Daniele Evo", "Neutwo", "Hermite Spline (BT.2408)"},
        .is_enabled = IsRenoDrtActive,
        .is_visible = IsRenoDrtActive,
    },
    new renodx::utils::settings::Setting{
        .key = "ToneMapPeakNits",
        .binding = &shader_injection.peak_white_nits,
        .default_value = 1500.f,
        .label = "Peak Brightness (Nits)",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Set this to your display's true peak luminance in nits (e.g., 1500 nits for\n"
            "LG OLED G-series in HGiG, 800-1000 nits for standard HDR OLEDs).\n"
            "All HDR engines converge smoothly to this exact value with zero clipping.\n"
            "Note: Switching creative presets below preserves your calibrated Peak Nits.",
        .min = 200.f,
        .max = 4000.f,
        .is_enabled = IsHdrActive,
    },
    new renodx::utils::settings::Setting{
        .key = "ToneMapGameNits",
        .binding = &shader_injection.diffuse_white_nits,
        .default_value = 203.f,
        .label = "Game Paper White (Nits)",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Diffuse reference white brightness for the 3D world (ITU-R BT.2408 = 203 nits).\n"
            "Lowering it (e.g., 170-185 nits) increases dynamic headroom toward Peak Nits,\n"
            "making campfires, sunlight, and lamps pop dramatically in a dark room.",
        .min = 80.f,
        .max = 400.f,
    },
    new renodx::utils::settings::Setting{
        .key = "ToneMapUINits",
        .binding = &shader_injection.graphics_white_nits,
        .default_value = 180.f,
        .label = "UI / HUD / PDA Brightness (Nits)",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Controls 2D HUD, crosshair, PDA, inventory, and menu brightness INDEPENDENTLY\n"
            "from the 3D scene (without affecting 3D Paper White or Peak Nits).\n"
            "140-180 nits keeps static HUD elements comfortable and OLED burn-in friendly.",
        .min = 80.f,
        .max = 400.f,
    },
    new renodx::utils::settings::Setting{
        .key = "GammaCorrection",
        .binding = &shader_injection.gamma_correction,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 1.f,
        .label = "Gamma Correction (EOTF)",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Reference RenoDX gamma correction with automatic peak pre-compensation\n"
            "(keeps Peak Nits strictly locked without over-brightening highlights):\n"
            "- sRGB (None): Slightly lifted near-black shadows (piecewise sRGB curve).\n"
            "- Gamma 2.2 (PC Standard): RECOMMENDED. Matches true PC SDR monitor rendering.\n"
            "- Gamma 2.4 (BT.1886): Deeper, cinematic shadow density for pitch-black rooms.",
        .labels = {"sRGB (None)", "Gamma 2.2 (PC Standard)", "Gamma 2.4 (BT.1886)"},
        .is_enabled = IsHdrActive,
    },

    // =========================================================================
    // SECTION 2: LINEAR HDR COLOR GRADING
    // =========================================================================
    new renodx::utils::settings::Setting{
        .key = "ColorGradeExposure",
        .binding = &shader_injection.tone_map_exposure,
        .default_value = 1.00f,
        .label = "Exposure",
        .section = "HDR Color Grading",
        .tooltip =
            "Global linear light multiplier applied before tone mapping (1.00 = neutral).\n"
            "Scales scene brightness proportionally without lifting true 0.0 OLED black.",
        .min = 0.50f,
        .max = 2.00f,
        .format = "%.2f",
        .is_enabled = IsHdrActive,
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeHighlights",
        .binding = &shader_injection.tone_map_highlights,
        .default_value = 56.f,
        .label = "Highlights",
        .section = "HDR Color Grading",
        .tooltip =
            "Expands or attenuates highlights above 18% mid-gray only (50 = neutral).\n"
            "Values above 50 (e.g., 55-64) accentuate sun shafts, sky, speculars, campfires,\n"
            "and anomalies up to Peak Nits while keeping SDR midtones faithful.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.02f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeShadows",
        .binding = &shader_injection.tone_map_shadows,
        .default_value = 47.f,
        .label = "Shadows",
        .section = "HDR Color Grading",
        .tooltip =
            "Adjusts shadow depth below 18% mid-gray (50 = neutral).\n"
            "Below 50 (e.g., 44-48) anchors shadows more firmly for OLED depth;\n"
            "above 50 opens dark interiors without raising pure 0.0 black.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.02f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeContrast",
        .binding = &shader_injection.tone_map_contrast,
        .default_value = 50.f,
        .label = "Contrast",
        .section = "HDR Color Grading",
        .tooltip =
            "Perceptual contrast pivoted around 18% mid-gray (50 = neutral, faithful to SDR).\n"
            "Increases or softens tonal separation between shadows and highlights.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.02f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeSaturation",
        .binding = &shader_injection.tone_map_saturation,
        .default_value = 50.f,
        .label = "Saturation",
        .section = "HDR Color Grading",
        .tooltip =
            "Global color intensity in perceptual color space (50 = neutral, original SDR\n"
            "palette). Preserves natural hues and Wide Color Gamut headroom without clipping.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.02f; },
    },

    // =========================================================================
    // SECTION 3: HDR COLOR SCIENCE & OLED TUNING
    // =========================================================================
    new renodx::utils::settings::Setting{
        .key = "ToneMapHueProcessor",
        .binding = &shader_injection.tone_map_hue_processor,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 1.f,
        .label = "Hue Processor",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Perceptual color space used for high-luminance hue restoration:\n"
            "- OKLab: Fast, balanced, and very natural across midtones.\n"
            "- ICtCp (PQ HDR): RECOMMENDED. Native HDR PQ color space, excels at preserving\n"
            "  accurate fire, lamp, and anomaly hues at 500-1500+ nits.\n"
            "- Darktable UCS: Highest perceptual hue fidelity (slightly heavier on GPU).",
        .labels = {"OKLab", "ICtCp (PQ HDR)", "Darktable UCS"},
        .is_enabled = IsHdrActive,
    },
    new renodx::utils::settings::Setting{
        .key = "ToneMapHueCorrection",
        .binding = &shader_injection.tone_map_hue_correction,
        .default_value = 80.f,
        .label = "Hue Correction",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Strength of perceptual hue restoration after HDR compression (0 = off, 100 = full).\n"
            "Values around 75-90 keep campfires, explosions, and sunsets rich amber-orange\n"
            "instead of shifting toward acid yellow at high luminance.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeHighlightSaturation",
        .binding = &shader_injection.tone_map_highlight_sat,
        .default_value = 53.f,
        .label = "Highlight Saturation",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Targeted saturation for HDR highlights only (50 = neutral).\n"
            "Values around 52-60 keep campfires, electrical arcs, and anomalies rich and\n"
            "luminous without washing out prematurely to white.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.02f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeBlowout",
        .binding = &shader_injection.tone_map_blowout,
        .default_value = 20.f,
        .label = "Highlight Roll-Off / Blowout",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Natural film-like highlight desaturation toward white near peak luminance.\n"
            "0 = full chroma all the way to Peak Nits;\n"
            "18-28 = realistic organic roll-off on the sun, halogens, and lightning.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeFlare",
        .binding = &shader_injection.tone_map_flare,
        .default_value = 12.f,
        .label = "Flare / Anti-Glare (Denoiser Haze)",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Removes subtle near-black gray haze introduced by path-tracing denoising\n"
            "without altering midtones or highlights (0 = off).\n"
            "Values around 10-25 deliver crisp, clean OLED blacks at night and indoors.",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ShadowFloorProtect",
        .binding = &shader_injection.shadow_floor_protect,
        .default_value = 14.f,
        .label = "Near-Black Detail (OLED)",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Selective micro-lift strictly just above black (0.0005-0.05) to prevent OLED\n"
            "near-black crush in bunkers and underground labs.\n"
            "True 0.0 black remains strictly untouched (pixels fully off).",
        .max = 100.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "BlackFloorTrim",
        .binding = &shader_injection.black_floor_trim,
        .default_value = 0.f,
        .label = "OLED Black Floor Trim",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Fine final output black-level offset (-5 .. +5).\n"
            "0 = neutral; negative values (-1/-2) trim any residual raised black floor;\n"
            "positive values gently lift the very bottom of the shadow floor.",
        .min = -5.f,
        .max = 5.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.001f; },
    },
    new renodx::utils::settings::Setting{
        .key = "GamutCompression",
        .binding = &shader_injection.gamut_compression,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 1.f,
        .label = "BT.2020 Gamut Mapping (WCG)",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Handles Wide Color Gamut colors beyond Rec.709 (DCI-P3 / BT.2020):\n"
            "- Hard Clamp BT.2020: Hard-clips out-of-gamut channels (may cause mild banding).\n"
            "- Perceptual BT.2020 (Recommended): Smoothly compresses extreme primaries at\n"
            "  constant luminance while unlocking full OLED DCI-P3/BT.2020 color volume.",
        .labels = {"Hard Clamp BT.2020", "Perceptual BT.2020 (Recommended)"},
        .is_enabled = IsHdrActive,
    },

    // =========================================================================
    // SECTION 4: X-RAY DXR EFFECTS & PERCEPTUAL FILM GRAIN
    // =========================================================================
    new renodx::utils::settings::Setting{
        .key = "CustomBloom",
        .binding = &shader_injection.custom_bloom,
        .default_value = 100.f,
        .label = "HDR Bloom Intensity (%)",
        .section = "Effects & Film Grain",
        .tooltip =
            "Scales X-Ray DXR's native 5-mip HDR bloom (100 = original).\n"
            "On high-peak HDR displays (1000-1500+ nits), lowering bloom slightly (80-95%)\n"
            "makes bright lights crisper and less hazy while preserving natural glow.",
        .min = 0.f,
        .max = 200.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "CustomFilmGrainType",
        .binding = &shader_injection.custom_film_grain_type,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 0.f,
        .label = "Film Grain Type",
        .section = "Effects & Film Grain",
        .tooltip =
            "- Original X-Ray DXR: Uses the game's built-in Film Grain setting (F6 menu).\n"
            "- RenoDX Perceptual (Kodak/Bartleson): Replaces grain with physically modeled\n"
            "  35mm film grain (zero noise in pure OLED black, fine texture in midtones,\n"
            "  clean and transparent on bright HDR highlights).",
        .labels = {"Original X-Ray DXR", "RenoDX Perceptual (Kodak/Bartleson)"},
        .is_enabled = IsHdrActive,
    },
    new renodx::utils::settings::Setting{
        .key = "CustomFilmGrainStrength",
        .binding = &shader_injection.custom_film_grain_str,
        .default_value = 25.f,
        .label = "RenoDX Film Grain Strength (%)",
        .section = "Effects & Film Grain",
        .tooltip =
            "Intensity of RenoDX Perceptual Film Grain (0 = off, 20-35 = subtle and natural,\n"
            "50+ = heavier 35mm stock). Active only when 'RenoDX Perceptual' is selected.",
        .max = 100.f,
        .is_enabled = []() { return IsHdrActive() && shader_injection.custom_film_grain_type >= 0.5f; },
        .parse = [](float v) { return v * 0.01f; },
        .is_visible = []() { return shader_injection.custom_film_grain_type >= 0.5f; },
    },

    // =========================================================================
    // SECTION 5: HDR DIAGNOSTICS & VERIFICATION
    // =========================================================================
    new renodx::utils::settings::Setting{
        .key = "DebugMode",
        .binding = &shader_injection.debug_mode,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 0.f,
        .label = "HDR Diagnostic Mode",
        .section = "Diagnostics & Verification",
        .tooltip =
            "Real-time visualizers to verify HDR signal accuracy:\n"
            "- Off (Normal): Standard HDR rendering.\n"
            "- Split-Screen A/B: Left = Vanilla SDR (203 nits) | Right = Native HDR.\n"
            "- Luminance Heatmap (Nits): Black = 0 nits | Gray = SDR (<=PW) | Blue/Cyan = 203-400 |\n"
            "  Green/Yellow = 400-800 | Orange/Red = 800-Peak | Magenta = Over-Peak.\n"
            "- WCG Gamut Visualizer: Highlights pixels actively using DCI-P3 / BT.2020 (>Rec.709).",
        .labels = {
            "Off (Normal)",
            "Split-Screen A/B (SDR | HDR)",
            "Luminance Heatmap (Nits)",
            "WCG Gamut Visualizer (>Rec.709)",
        },
        .is_enabled = IsHdrActive,
    },
    new renodx::utils::settings::Setting{
        .key = "SplitPosition",
        .binding = &shader_injection.split_position,
        .default_value = 50.f,
        .label = "Split-Screen Divider (%)",
        .section = "Diagnostics & Verification",
        .tooltip = "Moves the vertical divider between Vanilla SDR (left) and Native HDR (right).",
        .min = 5.f,
        .max = 95.f,
        .is_enabled = []() { return IsHdrActive() && shader_injection.debug_mode > 0.5f && shader_injection.debug_mode < 1.5f; },
        .parse = [](float v) { return v * 0.01f; },
        .is_visible = []() { return shader_injection.debug_mode > 0.5f && shader_injection.debug_mode < 1.5f; },
    },

    // =========================================================================
    // SECTION 6: CALIBRATED PRESETS (PRESERVES USER PEAK NITS)
    // =========================================================================
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: Faithful Extended SDR (Reference HDR)",
        .section = "Calibrated Presets",
        .group = "presets",
        .tooltip =
            "RECOMMENDED: Faithfully reproduces original SDR midtones and colors\n"
            "(Vanilla+, Contrast 50, Saturation 50, Gamma 2.2) while extending deep OLED\n"
            "blacks (Shadows 47, Flare 12) and accentuating highlights (Highlights 56) to Peak Nits.",
        .on_change = []() {
          ApplyPreset(1.f, 203.f, 180.f, 1.f, 1.f, 80.f, 100.f,
                      1.00f, 56.f, 47.f, 50.f, 50.f, 53.f, 20.f, 12.f, 14.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: PsychoV30 Photographic Realism (LMS)",
        .section = "Calibrated Presets",
        .group = "presets",
        .tooltip =
            "Maximum natural realism and color accuracy: uses the physiological PsychoV30\n"
            "cone-response model (Stockman-Sharpe LMS) with exact BT.2020 volume mapping,\n"
            "tightened bloom (90%), Flare 15, and completely organic highlight transitions.",
        .on_change = []() {
          ApplyPreset(3.f, 203.f, 175.f, 1.f, 1.f, 75.f, 90.f,
                      1.00f, 54.f, 48.f, 52.f, 52.f, 52.f, 18.f, 15.f, 12.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: RenoDRT Reference (Daniele Evo)",
        .section = "Calibrated Presets",
        .group = "presets",
        .tooltip =
            "Signature RenoDX reference look: official RenoDRT (Daniele Evo) engine with\n"
            "anchored 18% mid-gray, ICtCp PQ hue protection, Flare 18 for sculpted OLED\n"
            "blacks, and silky-smooth highlight roll-off to display peak.",
        .on_change = []() {
          ApplyPreset(2.f, 203.f, 175.f, 1.f, 1.f, 80.f, 95.f,
                      1.00f, 55.f, 48.f, 53.f, 52.f, 54.f, 22.f, 18.f, 15.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: High-Impact Zone HDR",
        .section = "Calibrated Presets",
        .group = "presets",
        .tooltip =
            "Maximum dynamic punch on high-brightness OLEDs: 185-nit Paper White for huge\n"
            "highlight headroom, 165-nit UI, boosted Highlights (64), vivid campfires and\n"
            "anomalies (58), Flare 20, and 90% bloom for razor-sharp light sources.",
        .on_change = []() {
          ApplyPreset(1.f, 185.f, 165.f, 1.f, 1.f, 82.f, 90.f,
                      1.00f, 64.f, 46.f, 53.f, 52.f, 58.f, 24.f, 20.f, 16.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: Gritty SoC / Dark Room Cinema (ACES 1.3)",
        .section = "Calibrated Presets",
        .group = "presets",
        .tooltip =
            "Tuned for pitch-black room viewing with the bleak 2007 SoC atmosphere:\n"
            "Native ACES 1.3, Gamma 2.4 (BT.1886), 170-nit Paper White, 150-nit UI,\n"
            "slightly desaturated midtones (48), and piercing flashlights/lightning to peak.",
        .on_change = []() {
          ApplyPreset(4.f, 170.f, 150.f, 2.f, 1.f, 85.f, 85.f,
                      1.02f, 58.f, 47.f, 52.f, 48.f, 55.f, 18.f, 14.f, 20.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: Underground & Night (OLED Readability)",
        .section = "Calibrated Presets",
        .group = "presets",
        .tooltip =
            "Ideal for dark labs (X-18, X-16, Agroprom), nights without NVG, or bright rooms:\n"
            "gently lifts near-black detail (Shadows 54, Near-Black 35, 220-nit Paper White,\n"
            "Flare 0) while preserving pure 0.0 black and full HDR peak highlights.",
        .on_change = []() {
          ApplyPreset(1.f, 220.f, 180.f, 1.f, 0.f, 80.f, 95.f,
                      1.04f, 58.f, 54.f, 49.f, 50.f, 54.f, 22.f, 0.f, 35.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: Neutral Purist (1:1 Zero Grading)",
        .section = "Calibrated Presets",
        .group = "presets",
        .tooltip =
            "100% neutral baseline with zero color grading adjustments (all sliders at 50/1.00,\n"
            "Flare 0, Near-Black 0, Gamma 2.2, 203-nit UI). Ideal for inspecting raw Path Tracing\n"
            "HDR output or building your own custom calibration from scratch.",
        .on_change = []() {
          ApplyPreset(1.f, 203.f, 203.f, 1.f, 1.f, 75.f, 100.f,
                      1.00f, 50.f, 50.f, 50.f, 50.f, 50.f, 15.f, 0.f, 0.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
};

}  // namespace

extern "C" __declspec(dllexport) constexpr const char* NAME = "RenoDX - S.T.A.L.K.E.R. X-Ray DXR";
extern "C" __declspec(dllexport) constexpr const char* DESCRIPTION =
    "Reference 16-bit scRGB HDR Mod for S.T.A.L.K.E.R. OGSR + X-Ray DXR Path Tracing";

BOOL APIENTRY DllMain(HMODULE h_module, DWORD fdw_reason, LPVOID lpv_reserved) {
  switch (fdw_reason) {
    case DLL_PROCESS_ATTACH:
      if (!reshade::register_addon(h_module)) return FALSE;

      // Upgrade only the DX11 swapchain without touching xrDXR.dll's D3D12 device.
      // use_resource_cloning with empty swap_chain_upgrade_targets clones ONLY the backbuffer
      // so swapchain_final runs on Present (Extended Gamma -> linear BT.2020/scRGB).
      renodx::mods::swapchain::ignored_device_apis = {reshade::api::device_api::d3d12};
      renodx::mods::swapchain::use_resource_cloning = true;
      renodx::mods::swapchain::swap_chain_proxy_vertex_shader = __swap_chain_proxy_vertex_shader;
      renodx::mods::swapchain::swap_chain_proxy_pixel_shader = __swapchain_final;
      renodx::mods::swapchain::expected_constant_buffer_index = 13;
      renodx::mods::swapchain::expected_constant_buffer_space = 0;

      // Inject b13 (space0) even into D3D12 root signatures that already use push constants.
      renodx::mods::shader::force_pipeline_cloning = true;
      renodx::mods::shader::allow_multiple_push_constants = true;
      renodx::mods::shader::expected_constant_buffer_index = 13;
      renodx::mods::shader::expected_constant_buffer_space = 0;
      break;
    case DLL_PROCESS_DETACH:
      reshade::unregister_addon(h_module);
      break;
  }

  renodx::utils::settings::Use(fdw_reason, &settings, &OnPresetOff);
  renodx::mods::swapchain::Use(fdw_reason, &shader_injection);
  renodx::mods::shader::Use(fdw_reason, custom_shaders, &shader_injection);

  return TRUE;
}
