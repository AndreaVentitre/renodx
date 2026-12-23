#define ImTextureID ImU64
#define DEBUG_LEVEL_0

#include <deps/imgui/imgui.h>
#include <include/reshade.hpp>

#include <embed/shaders.h>

#include "../../mods/shader.hpp"
#include "../../mods/swapchain.hpp"
#include "../../utils/settings.hpp"
#include "./shared.h"

namespace {

ShaderInjectData shader_injection = {};

renodx::mods::shader::CustomShaders custom_shaders = {
    // Hash reale di bin_x64\dxr_shaders\tonemap_cs.cso (X-Ray DXR v0.1-beta)
    CustomShaderEntry(0x276C52D2),
};

renodx::utils::settings::Settings settings = {
    new renodx::utils::settings::Setting{
        .key = "ToneMapType",
        .binding = &shader_injection.tone_map_type,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 1.f,
        .label = "Modalita' Output HDR",
        .section = "Tone Mapping",
        .labels = {"A/B SDR Clamp (203 nits)", "Zone HDR Nativo (scRGB 16-bit)"},
    },
    new renodx::utils::settings::Setting{
        .key = "ToneMapPeakNits",
        .binding = &shader_injection.peak_white_nits,
        .default_value = 1000.f,
        .label = "Peak Brightness (Nits)",
        .section = "Tone Mapping",
        .tooltip = "Picco reale del pannello OLED (es. 1000 nits HGiG / Filmmaker).",
        .min = 200.f,
        .max = 4000.f,
        .step = 10.f,
    },
    new renodx::utils::settings::Setting{
        .key = "ToneMapGameNits",
        .binding = &shader_injection.diffuse_white_nits,
        .default_value = 203.f,
        .label = "Paper White / UI (Nits)",
        .section = "Tone Mapping",
        .min = 80.f,
        .max = 400.f,
        .step = 1.f,
    },
    new renodx::utils::settings::Setting{
        .key = "DecodeGamma",
        .binding = &shader_injection.decode_gamma,
        .default_value = 2.20f,
        .label = "EOTF Decode Gamma",
        .section = "Atmosfera della Zona",
        .min = 2.00f,
        .max = 2.40f,
        .format = "%.2f",
    },
    new renodx::utils::settings::Setting{
        .key = "ToneMapHueCorrection",
        .binding = &shader_injection.tone_map_hue_correction,
        .default_value = 75.f,
        .label = "Hue Correction (OKLab)",
        .section = "Atmosfera della Zona",
        .max = 100.f,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeHighlightSaturation",
        .binding = &shader_injection.tone_map_highlight_sat,
        .default_value = 53.f,
        .label = "Highlight Saturation (Falo' & Anomalie)",
        .section = "Atmosfera della Zona",
        .max = 100.f,
        .parse = [](float v) { return v * 0.02f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ColorGradeBlowout",
        .binding = &shader_injection.tone_map_blowout,
        .default_value = 26.f,
        .label = "Highlight Roll-Off / Blowout",
        .section = "Atmosfera della Zona",
        .max = 100.f,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "ShadowFloorProtect",
        .binding = &shader_injection.shadow_floor_protect,
        .default_value = 20.f,
        .label = "Near-Black Detail (Bunker OLED)",
        .section = "Atmosfera della Zona",
        .max = 100.f,
        .parse = [](float v) { return v * 0.01f; },
    },
    new renodx::utils::settings::Setting{
        .key = "BlackFloorTrim",
        .binding = &shader_injection.black_floor_trim,
        .default_value = 0.f,
        .label = "OLED Black Floor Trim",
        .section = "Atmosfera della Zona",
        .min = -5.f,
        .max = 5.f,
        .parse = [](float v) { return v * 0.001f; },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: Zona Bilanciata (OLED 1000 nits)",
        .section = "Preset Atmosfera",
        .group = "presets",
        .on_change = []() {
          renodx::utils::settings::UpdateSetting("ToneMapType", 1.f);
          renodx::utils::settings::UpdateSetting("ToneMapPeakNits", 1000.f);
          renodx::utils::settings::UpdateSetting("ToneMapGameNits", 203.f);
          renodx::utils::settings::UpdateSetting("DecodeGamma", 2.20f);
          renodx::utils::settings::UpdateSetting("ToneMapHueCorrection", 75.f);
          renodx::utils::settings::UpdateSetting("ColorGradeHighlightSaturation", 53.f);
          renodx::utils::settings::UpdateSetting("ColorGradeBlowout", 26.f);
          renodx::utils::settings::UpdateSetting("ShadowFloorProtect", 20.f);
          renodx::utils::settings::UpdateSetting("BlackFloorTrim", 0.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Preset: SoC Cupo / Freddo Classico",
        .section = "Preset Atmosfera",
        .group = "presets",
        .on_change = []() {
          renodx::utils::settings::UpdateSetting("ToneMapType", 1.f);
          renodx::utils::settings::UpdateSetting("ToneMapPeakNits", 1000.f);
          renodx::utils::settings::UpdateSetting("ToneMapGameNits", 180.f);
          renodx::utils::settings::UpdateSetting("DecodeGamma", 2.25f);
          renodx::utils::settings::UpdateSetting("ToneMapHueCorrection", 85.f);
          renodx::utils::settings::UpdateSetting("ColorGradeHighlightSaturation", 58.f);
          renodx::utils::settings::UpdateSetting("ColorGradeBlowout", 22.f);
          renodx::utils::settings::UpdateSetting("ShadowFloorProtect", 15.f);
          renodx::utils::settings::UpdateSetting("BlackFloorTrim", 0.f);
        },
    },
};

}  // namespace

extern "C" __declspec(dllexport) constexpr const char* NAME = "RenoDX - S.T.A.L.K.E.R. X-Ray DXR";
extern "C" __declspec(dllexport) constexpr const char* DESCRIPTION =
    "Native 16-bit scRGB HDR Mod for S.T.A.L.K.E.R. OGSR + X-Ray DXR Path Tracing";

BOOL APIENTRY DllMain(HMODULE h_module, DWORD fdw_reason, LPVOID lpv_reserved) {
  switch (fdw_reason) {
    case DLL_PROCESS_ATTACH:
      if (!reshade::register_addon(h_module)) return FALSE;

      // Promuove lo swapchain DX11 a RGBA16F + scRGB.
      // xrDXR.dll::CreateSharedOutput eredita automaticamente DXGI_FORMAT_R16G16B16A16_FLOAT!
      renodx::mods::swapchain::use_resource_cloning = true;
      renodx::mods::swapchain::swap_chain_proxy_pixel_shader = __swapchain_final;
      renodx::mods::swapchain::swap_chain_upgrade_targets.push_back({
          .old_format = reshade::api::format::r8g8b8a8_unorm,
          .new_format = reshade::api::format::r16g16b16a16_float,
          .use_resource_view_cloning = true,
      });
      renodx::mods::swapchain::swap_chain_upgrade_targets.push_back({
          .old_format = reshade::api::format::b8g8r8a8_unorm,
          .new_format = reshade::api::format::r16g16b16a16_float,
          .use_resource_view_cloning = true,
      });

      renodx::mods::shader::force_pipeline_cloning = true;
      renodx::mods::shader::expected_constant_buffer_index = 13;
      break;
    case DLL_PROCESS_DETACH:
      reshade::unregister_addon(h_module);
      break;
  }

  renodx::utils::settings::Use(fdw_reason, &settings);
  renodx::mods::swapchain::Use(fdw_reason);
  renodx::mods::shader::Use(fdw_reason, custom_shaders, &shader_injection);

  return TRUE;
}
