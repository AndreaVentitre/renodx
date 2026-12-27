#define ImTextureID ImU64
#define DEBUG_LEVEL_0

#include <d3d12.h>
#include <windows.h>

#include <atomic>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <set>
#include <shared_mutex>
#include <span>
#include <sstream>
#include <string>
#include <system_error>
#include <unordered_set>

#include <deps/imgui/imgui.h>
#include <include/reshade.hpp>

#include <embed/shaders.h>

#include "../../mods/shader.hpp"
#include "../../mods/swapchain.hpp"
#include "../../utils/bitwise.hpp"
#include "../../utils/dlss_hook.hpp"
#include "../../utils/format.hpp"
#include "../../utils/hash.hpp"
#include "../../utils/path.hpp"
#include "../../utils/platform.hpp"
#include "../../utils/settings.hpp"
#include "./shared.h"

static_assert(sizeof(ShaderInjectData) == 28 * sizeof(float),
              "ShaderInjectData must stay 28 floats (7 float4) for D3D12 root signature budget.");

namespace {

ShaderInjectData shader_injection = {};
float current_settings_mode = 0.f;  // 0 = Simple, 1 = Advanced

std::atomic<uint32_t> g_active_tonemap_hash = 0u;
std::atomic<bool> g_display_info_valid = false;
std::atomic<bool> g_display_hdr_enabled = false;
std::atomic<float> g_detected_peak_nits = 0.f;
std::atomic<float> g_detected_sdr_white_nits = 203.f;

struct FgProxyState {
  std::shared_mutex mutex;
  uint32_t swapchain_width = 0u;
  uint32_t swapchain_height = 0u;
  bool d3d12_rgba16f_swapchain_active = false;
  std::unordered_set<uint64_t> upgraded_resources;
  std::unordered_set<uint64_t> logged_proxy_upgrades;
  std::unordered_set<uint64_t> logged_proxy_views;
  std::unordered_set<uint64_t> logged_diag_views;
  std::unordered_set<uint64_t> logged_diag_pipelines;
};

FgProxyState g_fg_proxy_state = {};
thread_local bool g_pending_fg_proxy_upgrade = false;
bool g_dlss_hooks_attached = false;

renodx::mods::shader::CustomShaders custom_shaders = {
    // Embedded compute tonemapper in bin_x64\xrDXR.dll (X-Ray DXR Path Tracing v0.2-beta)
    CustomShaderEntryCallback(0xF87000C3, [](reshade::api::command_list*) {
      g_active_tonemap_hash.store(0xF87000C3u, std::memory_order_relaxed);
      return true;
    }),
    // Standalone bin_x64\dxr_shaders\tonemap_cs.cso (X-Ray DXR Path Tracing v0.1-beta)
    CustomShaderEntryCallback(0x276C52D2, [](reshade::api::command_list*) {
      g_active_tonemap_hash.store(0x276C52D2u, std::memory_order_relaxed);
      return true;
    }),
};

// In Native DX12 SwapChain mode, xrDXR.dll creates a cross-API D3D11/D3D12 shared NT-handle
// R8G8B8A8_UNORM texture (SRV | RTV) for OGSR 2D UI compositing and CopyResource to the D3D12
// swapchain backbuffer. Upgrading it to R16G16B16A16_FLOAT promotes sharedBackbuf12, sharedOut12
// (tonemap u6), and hudlessTex12 (DLSS-G / FSR 3.1 FG / XeSS-FG HUD-less input) in unison.
bool OnCreateSharedBackbufferResource(
    reshade::api::device* device,
    reshade::api::resource_desc& desc,
    reshade::api::subresource_data* /*initial_data*/,
    reshade::api::resource_usage /*initial_state*/) {
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d11) return false;
  if (desc.type != reshade::api::resource_type::texture_2d) return false;
  if (desc.texture.format != reshade::api::format::r8g8b8a8_unorm
      && desc.texture.format != reshade::api::format::r8g8b8a8_typeless) {
    return false;
  }
  if (desc.texture.levels != 1u || desc.texture.depth_or_layers != 1u || desc.texture.samples != 1u) {
    return false;
  }
  if (!renodx::utils::bitwise::HasFlag(desc.flags, reshade::api::resource_flags::shared_nt_handle)) {
    return false;
  }
  constexpr auto required_usage = reshade::api::resource_usage::render_target
                                  | reshade::api::resource_usage::shader_resource;
  if (!renodx::utils::bitwise::HasFlag(desc.usage, required_usage)) return false;

  const auto old_format = desc.texture.format;
  desc.texture.format = reshade::api::format::r16g16b16a16_float;

  std::stringstream s;
  s << "stalker_dxr::OnCreateSharedBackbufferResource(Upgraded shared D3D11 backbuffer "
    << desc.texture.width << "x" << desc.texture.height
    << " from " << old_format << " to " << desc.texture.format
    << ", usage=0x" << std::hex << static_cast<uint32_t>(desc.usage)
    << ", flags=0x" << static_cast<uint32_t>(desc.flags) << std::dec << ")";
  reshade::log::message(reshade::log::level::info, s.str().c_str());
  return true;
}

// Rewrites explicit 8-bit RGBA8 SRV/RTV/UAV views targeting upgraded R16G16B16A16_FLOAT
// textures across D3D11 and D3D12 (covers explicit xrDXR views and FSR 3.1 FG proxy views).
bool OnCreateSharedResourceView(
    reshade::api::device* device,
    reshade::api::resource resource,
    reshade::api::resource_usage usage_type,
    reshade::api::resource_view_desc& desc) {
  if (device == nullptr || resource.handle == 0u) return false;
  const auto api = device->get_api();
  if (api != reshade::api::device_api::d3d11 && api != reshade::api::device_api::d3d12) return false;
  if (desc.type != reshade::api::resource_view_type::texture_2d
      && desc.type != reshade::api::resource_view_type::texture_2d_array) {
    return false;
  }
  if (desc.format != reshade::api::format::r8g8b8a8_unorm
      && desc.format != reshade::api::format::r8g8b8a8_unorm_srgb
      && desc.format != reshade::api::format::r8g8b8a8_typeless) {
    return false;
  }

  const auto resource_desc = device->get_resource_desc(resource);
  if (resource_desc.type != reshade::api::resource_type::texture_2d) return false;
  if (resource_desc.texture.format != reshade::api::format::r16g16b16a16_float
      && resource_desc.texture.format != reshade::api::format::r16g16b16a16_typeless) {
    return false;
  }

  const auto old_format = desc.format;
  desc.format = reshade::api::format::r16g16b16a16_float;

  std::stringstream s;
  s << "stalker_dxr::OnCreateSharedResourceView(Upgraded view on "
    << (api == reshade::api::device_api::d3d12 ? "D3D12" : "D3D11")
    << " resource=" << PRINT_PTR(resource.handle)
    << " (" << resource_desc.texture.width << "x" << resource_desc.texture.height << ")"
    << " usage=0x" << std::hex << static_cast<uint32_t>(usage_type) << std::dec
    << " from " << old_format << " to " << desc.format << ")";
  reshade::log::message(reshade::log::level::info, s.str().c_str());
  return true;
}

// Restricts cb13 injection on D3D12 to xrDXR.dll's own root signatures so FSR 3.1 FG /
// Streamline middleware layouts are left untouched. D3D11 is always allowed (-nodx12sc).
// Root DWORD accounting mirrors mods::shader::OnCreatePipelineLayout (pre-injection cost).
bool OnCreatePipelineLayoutFilter(
    reshade::api::device* device,
    std::span<reshade::api::pipeline_layout_param> params) {
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d12) return true;

  uint32_t cbv_index = 0u;
  uint32_t root_dwords = 0u;
  const auto is_root_view_type = [](reshade::api::descriptor_type type) {
    return type == reshade::api::descriptor_type::constant_buffer
           || type == reshade::api::descriptor_type::buffer_shader_resource_view
           || type == reshade::api::descriptor_type::buffer_unordered_access_view
           || type == reshade::api::descriptor_type::acceleration_structure;
  };
  for (const auto& param : params) {
    switch (param.type) {
      case reshade::api::pipeline_layout_param_type::descriptor_table:
        if (param.descriptor_table.count == 0u || param.descriptor_table.ranges == nullptr) break;
        if (param.descriptor_table.ranges[0].count != 0u) ++root_dwords;
        for (uint32_t i = 0u; i < param.descriptor_table.count; ++i) {
          const auto& range = param.descriptor_table.ranges[i];
          if (range.type == reshade::api::descriptor_type::constant_buffer
              && range.dx_register_space == 0u
              && cbv_index < range.dx_register_index + range.count) {
            cbv_index = range.dx_register_index + range.count;
          }
        }
        break;
      case reshade::api::pipeline_layout_param_type::push_constants:
        if (param.push_constants.dx_register_space == 0u
            && cbv_index < param.push_constants.dx_register_index + param.push_constants.count) {
          cbv_index = param.push_constants.dx_register_index + param.push_constants.count;
        } else {
          root_dwords += param.push_constants.count;
        }
        break;
      case reshade::api::pipeline_layout_param_type::push_descriptors:
        if (param.push_descriptors.count != 0u) {
          root_dwords += (param.push_descriptors.count == 1u && param.push_descriptors.binding == 0u
                          && is_root_view_type(param.push_descriptors.type))
                             ? 2u
                             : 1u;
        }
        if (param.push_descriptors.type == reshade::api::descriptor_type::constant_buffer
            && param.push_descriptors.dx_register_space == 0u
            && cbv_index < param.push_descriptors.dx_register_index + param.push_descriptors.count) {
          cbv_index = param.push_descriptors.dx_register_index + param.push_descriptors.count;
        }
        break;
      case reshade::api::pipeline_layout_param_type::descriptor_table_with_static_samplers:
      case reshade::api::pipeline_layout_param_type::push_descriptors_with_static_samplers: {
        const auto& table = param.descriptor_table_with_static_samplers;
        if (table.count == 0u || table.ranges == nullptr) break;
        const bool is_pdss = param.type == reshade::api::pipeline_layout_param_type::push_descriptors_with_static_samplers;
        if (is_pdss && table.ranges[0].static_samplers != nullptr) break;  // static sampler param: 0 DWORDs
        if (table.ranges[0].count != 0u) {
          if (is_pdss && table.count == 1u && table.ranges[0].count == 1u && table.ranges[0].binding == 0u) {
            root_dwords += is_root_view_type(table.ranges[0].type) ? 2u : 1u;
          } else {
            for (uint32_t i = 0u; i < table.count; ++i) {
              const auto& range = table.ranges[i];
              if (range.count == 0u) continue;
              if (range.type == reshade::api::descriptor_type::sampler && range.static_samplers != nullptr) continue;
              ++root_dwords;
              break;
            }
          }
        }
        for (uint32_t i = 0u; i < table.count; ++i) {
          const auto& range = table.ranges[i];
          if (range.type == reshade::api::descriptor_type::constant_buffer
              && range.dx_register_space == 0u
              && cbv_index < range.dx_register_index + range.count) {
            cbv_index = range.dx_register_index + range.count;
          }
        }
        break;
      }
      default:
        break;
    }
  }

  // Pre-injection param counts: 18 (31 DWORDs, static sampler at 17), 6 (7 DWORDs, static sampler at 5),
  // 3 (6 DWORDs). The 4-param / 4-DWORD layout and FSR 3.1 FG layouts are excluded.
  const auto param_count = static_cast<uint32_t>(params.size());
  const bool allowed = (param_count == 18u && root_dwords == 31u)
                       || (param_count == 6u && root_dwords == 7u)
                       || (param_count == 3u && root_dwords == 6u);

  static std::mutex mutex;
  static std::set<uint64_t> logged;
  const uint64_t key = (static_cast<uint64_t>(param_count) << 33) | (static_cast<uint64_t>(root_dwords) << 1) | (allowed ? 1u : 0u);
  const std::lock_guard lock(mutex);
  if (logged.insert(key).second) {
    std::stringstream s;
    s << "stalker_dxr::OnCreatePipelineLayoutFilter(D3D12 " << (allowed ? "allowed" : "skipped")
      << " param_count=" << param_count << " root_dwords=" << root_dwords << ")";
    reshade::log::message(reshade::log::level::info, s.str().c_str());
  }
  return allowed;
}

bool IsPrimarySwapchainWindow(void* hwnd) {
  if (hwnd == nullptr) return true;
  auto* const window = static_cast<HWND>(hwnd);
  return !renodx::utils::platform::IsToolWindow(window)
         && !renodx::utils::platform::IsDummyWindow(window);
}

#if RESHADE_API_VERSION >= 17
bool OnCreateSwapchain(
    reshade::api::device_api /*device_api*/,
    reshade::api::swapchain_desc& desc,
    void* hwnd) {
#else
bool OnCreateSwapchain(reshade::api::swapchain_desc& desc, void* hwnd) {
#endif
  if (!renodx::utils::bitwise::HasFlag(
          desc.back_buffer.usage,
          reshade::api::resource_usage::render_target)) {
    return false;
  }
  if (!IsPrimarySwapchainWindow(hwnd)) return false;
  if (desc.back_buffer.texture.width != 0u && desc.back_buffer.texture.height != 0u) {
    const std::unique_lock lock(g_fg_proxy_state.mutex);
    g_fg_proxy_state.swapchain_width = desc.back_buffer.texture.width;
    g_fg_proxy_state.swapchain_height = desc.back_buffer.texture.height;
  }
  return false;
}

void OnInitSwapchainInfo(reshade::api::swapchain* swapchain, bool /*resize*/) {
  if (swapchain == nullptr) return;

  if (auto* device = swapchain->get_device();
      device != nullptr && IsPrimarySwapchainWindow(swapchain->get_hwnd())) {
    const auto back_buffer = swapchain->get_current_back_buffer();
    if (back_buffer.handle != 0u) {
      const auto back_buffer_desc = device->get_resource_desc(back_buffer);
      if (back_buffer_desc.texture.width != 0u && back_buffer_desc.texture.height != 0u) {
        const std::unique_lock lock(g_fg_proxy_state.mutex);
        g_fg_proxy_state.swapchain_width = back_buffer_desc.texture.width;
        g_fg_proxy_state.swapchain_height = back_buffer_desc.texture.height;
        if (device->get_api() == reshade::api::device_api::d3d12) {
          g_fg_proxy_state.d3d12_rgba16f_swapchain_active =
              back_buffer_desc.texture.format == reshade::api::format::r16g16b16a16_float
              || back_buffer_desc.texture.format == reshade::api::format::r16g16b16a16_typeless;
        }
      }
    }
  }

  const auto info = renodx::utils::swapchain::GetDisplayInfo(swapchain, false);
  if (info.output_desc.has_value()) {
    g_display_hdr_enabled.store(info.hdr_enabled, std::memory_order_relaxed);
    if (info.peak_nits >= 200.f && info.peak_nits <= 10000.f) {
      g_detected_peak_nits.store(std::round(info.peak_nits), std::memory_order_relaxed);
    }
    if (info.sdr_white_nits >= 80.f && info.sdr_white_nits <= 480.f) {
      g_detected_sdr_white_nits.store(std::round(info.sdr_white_nits), std::memory_order_relaxed);
    }
    g_display_info_valid.store(true, std::memory_order_relaxed);
  }
}

// Upgrades exact swapchain-sized D3D12 R8G8B8A8_UNORM FG proxy textures in-place:
// Streamline DLSS-G proxies (usage=0x1ccc) and AMD FSR 3.1 FG swapchain proxy (usage=0x1cc8).
// Render-resolution textures (e.g. 2958x1664) are skipped.
bool OnCreateFgProxyResource(
    reshade::api::device* device,
    reshade::api::resource_desc& desc,
    reshade::api::subresource_data* /*initial_data*/,
    reshade::api::resource_usage initial_state) {
  g_pending_fg_proxy_upgrade = false;
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d12) return false;
  if (desc.type != reshade::api::resource_type::texture_2d) return false;
  if (desc.texture.format != reshade::api::format::r8g8b8a8_unorm) return false;

  const auto usage_bits = static_cast<uint32_t>(desc.usage);
  if (usage_bits != 0x1CCCu && usage_bits != 0x1CC8u) return false;

  uint32_t target_width = 0u;
  uint32_t target_height = 0u;
  {
    const std::shared_lock lock(g_fg_proxy_state.mutex);
    target_width = g_fg_proxy_state.swapchain_width;
    target_height = g_fg_proxy_state.swapchain_height;
  }
  if (target_width == 0u || target_height == 0u) return false;
  if (desc.texture.width != target_width || desc.texture.height != target_height) return false;

  const auto old_format = desc.texture.format;
  desc.texture.format = reshade::api::format::r16g16b16a16_float;
  g_pending_fg_proxy_upgrade = true;

  const uint64_t log_key = (static_cast<uint64_t>(desc.texture.width) << 48)
                           ^ (static_cast<uint64_t>(desc.texture.height) << 32)
                           ^ (static_cast<uint64_t>(usage_bits) << 16)
                           ^ (static_cast<uint64_t>(initial_state) & 0xFFFFu);
  bool should_log = false;
  {
    const std::unique_lock lock(g_fg_proxy_state.mutex);
    should_log = g_fg_proxy_state.logged_proxy_upgrades.insert(log_key).second;
  }
  if (should_log) {
    std::stringstream s;
    s << "stalker_dxr::OnCreateFgProxyResource(Upgraded in-place "
      << desc.texture.width << "x" << desc.texture.height
      << " from " << old_format << " to " << desc.texture.format
      << ", usage=0x" << std::hex << usage_bits
      << ", flags=0x" << static_cast<uint32_t>(desc.flags)
      << ", initial_state=0x" << static_cast<uint32_t>(initial_state) << std::dec << ")";
    reshade::log::message(reshade::log::level::info, s.str().c_str());
  }
  return true;
}

void OnInitFgProxyResource(
    reshade::api::device* device,
    const reshade::api::resource_desc& /*desc*/,
    const reshade::api::subresource_data* /*initial_data*/,
    reshade::api::resource_usage /*initial_state*/,
    reshade::api::resource resource) {
  if (!g_pending_fg_proxy_upgrade) return;
  g_pending_fg_proxy_upgrade = false;
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d12 || resource.handle == 0u) return;

  const std::unique_lock lock(g_fg_proxy_state.mutex);
  g_fg_proxy_state.upgraded_resources.insert(resource.handle);
}

void OnDestroyFgProxyResource(reshade::api::device* device, reshade::api::resource resource) {
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d12 || resource.handle == 0u) return;

  const std::unique_lock lock(g_fg_proxy_state.mutex);
  g_fg_proxy_state.upgraded_resources.erase(resource.handle);
}

bool OnCreateFgProxyResourceView(
    reshade::api::device* device,
    reshade::api::resource resource,
    reshade::api::resource_usage usage_type,
    reshade::api::resource_view_desc& desc) {
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d12 || resource.handle == 0u) return false;
  if (desc.type != reshade::api::resource_view_type::texture_2d
      && desc.type != reshade::api::resource_view_type::texture_2d_array) {
    return false;
  }
  if (desc.format != reshade::api::format::r8g8b8a8_unorm) return false;

  {
    const std::shared_lock lock(g_fg_proxy_state.mutex);
    if (!g_fg_proxy_state.upgraded_resources.contains(resource.handle)) return false;
  }

  const auto old_format = desc.format;
  desc.format = reshade::api::format::r16g16b16a16_float;

  const uint64_t log_key = (static_cast<uint64_t>(usage_type) << 32) | static_cast<uint64_t>(old_format);
  bool should_log = false;
  {
    const std::unique_lock lock(g_fg_proxy_state.mutex);
    should_log = g_fg_proxy_state.logged_proxy_views.insert(log_key).second;
  }
  if (should_log) {
    std::stringstream s;
    s << "stalker_dxr::OnCreateFgProxyResourceView(Upgraded view on resource="
      << PRINT_PTR(resource.handle)
      << " usage=0x" << std::hex << static_cast<uint32_t>(usage_type) << std::dec
      << " from " << old_format << " to " << desc.format << ")";
    reshade::log::message(reshade::log::level::info, s.str().c_str());
  }
  return true;
}

// Read-only diagnostic: logs once per unique RGBA8 view targeting a swapchain-sized
// RGBA16F D3D12 resource (excluding tracked FG proxy resources already rewritten above).
bool OnCreateD3D12DiagnosticResourceView(
    reshade::api::device* device,
    reshade::api::resource resource,
    reshade::api::resource_usage usage_type,
    reshade::api::resource_view_desc& desc) {
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d12 || resource.handle == 0u) return false;
  if (desc.type != reshade::api::resource_view_type::texture_2d
      && desc.type != reshade::api::resource_view_type::texture_2d_array) {
    return false;
  }
  if (desc.format != reshade::api::format::r8g8b8a8_unorm
      && desc.format != reshade::api::format::r8g8b8a8_unorm_srgb) {
    return false;
  }

  uint32_t target_width = 0u;
  uint32_t target_height = 0u;
  {
    const std::shared_lock lock(g_fg_proxy_state.mutex);
    target_width = g_fg_proxy_state.swapchain_width;
    target_height = g_fg_proxy_state.swapchain_height;
  }
  if (target_width == 0u || target_height == 0u) return false;

  const auto resource_desc = device->get_resource_desc(resource);
  if (resource_desc.type != reshade::api::resource_type::texture_2d) return false;
  if (resource_desc.texture.width != target_width || resource_desc.texture.height != target_height) return false;
  if (resource_desc.texture.format != reshade::api::format::r16g16b16a16_float
      && resource_desc.texture.format != reshade::api::format::r16g16b16a16_typeless) {
    return false;
  }

  const uint64_t log_key = (static_cast<uint64_t>(usage_type) << 48)
                           ^ (static_cast<uint64_t>(desc.format) << 32)
                           ^ (static_cast<uint64_t>(resource_desc.usage) << 8)
                           ^ static_cast<uint64_t>(resource_desc.flags);
  bool should_log = false;
  {
    const std::unique_lock lock(g_fg_proxy_state.mutex);
    should_log = g_fg_proxy_state.logged_diag_views.insert(log_key).second;
  }
  if (should_log) {
    std::stringstream s;
    s << "stalker_dxr::OnCreateD3D12DiagnosticResourceView("
      << resource_desc.texture.width << "x" << resource_desc.texture.height
      << " view_type=" << desc.type
      << " view_usage=0x" << std::hex << static_cast<uint32_t>(usage_type) << std::dec
      << " view_format=" << desc.format
      << " res_usage=0x" << std::hex << static_cast<uint32_t>(resource_desc.usage)
      << " res_flags=0x" << static_cast<uint32_t>(resource_desc.flags) << std::dec << ")";
    reshade::log::message(reshade::log::level::warning, s.str().c_str());
  }
  return false;
}

// Read-only diagnostic: logs once per unique D3D12 graphics PSO created with an RGBA8
// render target format (helps confirm FSR 3.1 FG UI-composition callback mismatches).
bool OnCreateD3D12DiagnosticPipeline(
    reshade::api::device* device,
    reshade::api::pipeline_layout /*layout*/,
    uint32_t subobject_count,
    const reshade::api::pipeline_subobject* subobjects) {
  if (device == nullptr || device->get_api() != reshade::api::device_api::d3d12) return false;
  if (subobjects == nullptr || subobject_count == 0u) return false;

  uint32_t matched_slot = 0u;
  uint32_t rt_count = 0u;
  auto matched_format = reshade::api::format::unknown;
  const reshade::api::shader_desc* vs_desc = nullptr;
  const reshade::api::shader_desc* ps_desc = nullptr;

  for (uint32_t i = 0u; i < subobject_count; ++i) {
    const auto& subobject = subobjects[i];
    switch (subobject.type) {
      case reshade::api::pipeline_subobject_type::render_target_formats: {
        if (subobject.data == nullptr || subobject.count == 0u) break;
        const auto* formats = static_cast<const reshade::api::format*>(subobject.data);
        for (uint32_t slot = 0u; slot < subobject.count; ++slot) {
          if (formats[slot] == reshade::api::format::r8g8b8a8_unorm
              || formats[slot] == reshade::api::format::r8g8b8a8_unorm_srgb) {
            matched_slot = slot;
            rt_count = subobject.count;
            matched_format = formats[slot];
            break;
          }
        }
        break;
      }
      case reshade::api::pipeline_subobject_type::vertex_shader:
        if (subobject.data != nullptr && subobject.count != 0u) {
          vs_desc = static_cast<const reshade::api::shader_desc*>(subobject.data);
        }
        break;
      case reshade::api::pipeline_subobject_type::pixel_shader:
        if (subobject.data != nullptr && subobject.count != 0u) {
          ps_desc = static_cast<const reshade::api::shader_desc*>(subobject.data);
        }
        break;
      default:
        break;
    }
  }
  if (matched_format == reshade::api::format::unknown) return false;

  uint32_t target_width = 0u;
  uint32_t target_height = 0u;
  bool d3d12_rgba16f = false;
  {
    const std::shared_lock lock(g_fg_proxy_state.mutex);
    target_width = g_fg_proxy_state.swapchain_width;
    target_height = g_fg_proxy_state.swapchain_height;
    d3d12_rgba16f = g_fg_proxy_state.d3d12_rgba16f_swapchain_active;
  }
  if (target_width == 0u || target_height == 0u) return false;

  const uint32_t vs_hash = (vs_desc != nullptr && vs_desc->code != nullptr && vs_desc->code_size != 0u)
                               ? renodx::utils::hash::ComputeCRC32(
                                     static_cast<const uint8_t*>(vs_desc->code),
                                     vs_desc->code_size)
                               : 0u;
  const uint32_t ps_hash = (ps_desc != nullptr && ps_desc->code != nullptr && ps_desc->code_size != 0u)
                               ? renodx::utils::hash::ComputeCRC32(
                                     static_cast<const uint8_t*>(ps_desc->code),
                                     ps_desc->code_size)
                               : 0u;

  const uint64_t log_key = (static_cast<uint64_t>(vs_hash) << 32)
                           ^ static_cast<uint64_t>(ps_hash)
                           ^ (static_cast<uint64_t>(matched_slot) << 16)
                           ^ (static_cast<uint64_t>(rt_count) << 8)
                           ^ static_cast<uint64_t>(matched_format);
  bool should_log = false;
  {
    const std::unique_lock lock(g_fg_proxy_state.mutex);
    should_log = g_fg_proxy_state.logged_diag_pipelines.insert(log_key).second;
  }
  if (should_log) {
    std::stringstream s;
    s << "stalker_dxr::OnCreateD3D12DiagnosticPipeline("
      << "rt_slot=" << matched_slot
      << " rt_count=" << rt_count
      << " format=" << matched_format
      << " vs=0x" << std::hex << vs_hash
      << " ps=0x" << ps_hash << std::dec
      << " swapchain=" << target_width << "x" << target_height
      << " d3d12_rgba16f=" << (d3d12_rgba16f ? "true" : "false") << ")";
    reshade::log::message(reshade::log::level::warning, s.str().c_str());
  }
  return false;
}

void OnOverrideDlssgOptions(const sl::ViewportHandle& /*viewport*/, sl::DLSSGOptions& options) {
  if (options.colorBufferFormat == 0u
      && options.hudLessBufferFormat == 0u
      && options.uiBufferFormat == 0u) {
    return;
  }

  const uint32_t old_color_format = options.colorBufferFormat;
  const uint32_t old_hudless_format = options.hudLessBufferFormat;
  options.colorBufferFormat = DXGI_FORMAT_R16G16B16A16_FLOAT;
  options.hudLessBufferFormat = DXGI_FORMAT_R16G16B16A16_FLOAT;

  static std::atomic<bool> logged = false;
  if (!logged.exchange(true, std::memory_order_relaxed)) {
    std::stringstream s;
    s << "stalker_dxr::OnOverrideDlssgOptions(Overrode sl::DLSSGOptions"
      << " colorBufferFormat=0x" << std::hex << old_color_format
      << "->0x" << options.colorBufferFormat
      << " hudLessBufferFormat=0x" << old_hudless_format
      << "->0x" << options.hudLessBufferFormat
      << " uiBufferFormat=0x" << options.uiBufferFormat << std::dec << ")";
    reshade::log::message(reshade::log::level::info, s.str().c_str());
  }
}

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
    float nvg_peak_mult = 115.f,
    float custom_vignette = 100.f,
    float custom_ca = 100.f,
    float output_dither = 1.f,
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
  renodx::utils::settings::UpdateSetting("NvgPeakMult", nvg_peak_mult);
  renodx::utils::settings::UpdateSetting("CustomVignette", custom_vignette);
  renodx::utils::settings::UpdateSetting("CustomChromaticAberration", custom_ca);
  renodx::utils::settings::UpdateSetting("OutputDither", output_dither);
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
      100.f,  // NVG Peak Ceiling: 100% SDR
      100.f,  // Vignette: 100% Vanilla
      100.f,  // Chromatic Aberration: 100% Vanilla
      0.f,    // Output Dithering: Off
      0.f     // Diagnostics: Off
  );
}

bool IsHdrActive() { return shader_injection.tone_map_type >= 0.5f; }
bool IsAdvancedMode() { return current_settings_mode >= 0.5f; }
bool IsRenoDrtActive() { return shader_injection.tone_map_type > 1.5f && shader_injection.tone_map_type < 2.5f; }

renodx::utils::settings::Settings settings = {
    // =========================================================================
    // TOP STICKY STATUS & VIEW MODE
    // =========================================================================
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::CUSTOM,
        .can_reset = false,
        .label = "RuntimeStatus",
        .on_draw = []() {
          switch (g_active_tonemap_hash.load(std::memory_order_relaxed)) {
            case 0xF87000C3u:
              ImGui::TextColored(ImVec4(0.32f, 0.90f, 0.45f, 1.0f),
                                 "X-Ray DXR Tonemap: 0xF87000C3 (v0.2-beta) ACTIVE");
              break;
            case 0x276C52D2u:
              ImGui::TextColored(ImVec4(0.32f, 0.90f, 0.45f, 1.0f),
                                 "X-Ray DXR Tonemap: 0x276C52D2 (v0.1-beta) ACTIVE");
              break;
            default:
              ImGui::TextColored(ImVec4(1.00f, 0.74f, 0.22f, 1.0f),
                                 "X-Ray DXR Tonemap: Waiting for 3D scene (supports 0xF87000C3 v0.2-beta / 0x276C52D2 v0.1-beta)");
              break;
          }

          if (g_display_info_valid.load(std::memory_order_relaxed)) {
            const bool hdr_on = g_display_hdr_enabled.load(std::memory_order_relaxed);
            const float det_peak = g_detected_peak_nits.load(std::memory_order_relaxed);
            const float det_sdr = g_detected_sdr_white_nits.load(std::memory_order_relaxed);
            if (hdr_on) {
              if (det_peak >= 200.f) {
                ImGui::TextColored(ImVec4(0.45f, 0.82f, 1.00f, 1.0f),
                                   "Windows HDR: ON  |  Display EDID/Calibration Peak: %.0f nits  |  SDR White: %.0f nits",
                                   det_peak, det_sdr);
              } else {
                ImGui::TextColored(ImVec4(0.45f, 0.82f, 1.00f, 1.0f),
                                   "Windows HDR: ON  |  SDR White: %.0f nits", det_sdr);
              }
            } else {
              ImGui::TextColored(ImVec4(1.00f, 0.35f, 0.35f, 1.0f),
                                 "Windows HDR: OFF  -  Enable HDR in Windows Display Settings!");
            }
          }
          return false;
        },
        .is_global = true,
        .is_sticky = true,
    },
    new renodx::utils::settings::Setting{
        .key = "SettingsMode",
        .binding = &current_settings_mode,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 0.f,
        .can_reset = false,
        .label = "Settings Mode",
        .tooltip =
            "- Simple: Shows essential HDR calibration, color grading, and curated presets.\n"
            "- Advanced: Reveals Hue Processor, Flare, Near-Black OLED tuning, BT.2020 Gamut\n"
            "  Mapping, 10-Bit Dithering, Bloom/NVG/Vignette/CA overrides, Film Grain & Diagnostics.",
        .labels = {"Simple", "Advanced"},
        .is_global = true,
        .is_sticky = true,
    },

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
            "  seamlessly extending highlights to display peak with a C1-continuous roll-off.\n"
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
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Auto-Detect Display Peak & Paper White",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Reads your display's Peak Luminance and Windows SDR Content Brightness from\n"
            "Windows HDR Calibration / EDID and applies them to Peak Brightness and Game Paper White.",
        .is_enabled = []() {
          return IsHdrActive()
                 && g_display_info_valid.load(std::memory_order_relaxed)
                 && g_display_hdr_enabled.load(std::memory_order_relaxed);
        },
        .on_change = []() {
          const float det_peak = g_detected_peak_nits.load(std::memory_order_relaxed);
          const float det_sdr = g_detected_sdr_white_nits.load(std::memory_order_relaxed);
          if (det_peak >= 200.f && det_peak <= 4000.f) {
            renodx::utils::settings::UpdateSetting("ToneMapPeakNits", det_peak);
          }
          if (det_sdr >= 80.f && det_sdr <= 400.f) {
            renodx::utils::settings::UpdateSetting("ToneMapGameNits", det_sdr);
          }
        },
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
            "from the 3D scene (without affecting 3D Paper White, 3D Gamma, or Peak Nits).\n"
            "140-180 nits keeps static HUD elements comfortable and OLED burn-in friendly.",
        .min = 80.f,
        .max = 400.f,
    },
    new renodx::utils::settings::Setting{
        .key = "GammaCorrection",
        .binding = &shader_injection.gamma_correction,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 1.f,
        .label = "3D Gamma Correction (EOTF)",
        .section = "Tone Mapping & Display",
        .tooltip =
            "Reference RenoDX gamma correction applied strictly to the 3D scene (UI/HUD/PDA\n"
            "stay cleanly locked to PC Gamma 2.2) with automatic peak pre-compensation:\n"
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
    // SECTION 3: HDR COLOR SCIENCE & OLED TUNING (ADVANCED)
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
    },
    new renodx::utils::settings::Setting{
        .key = "OutputDither",
        .binding = &shader_injection.output_dither,
        .value_type = renodx::utils::settings::SettingValueType::INTEGER,
        .default_value = 1.f,
        .label = "10-Bit Output Dithering (TPDF)",
        .section = "HDR Color Science & OLED",
        .tooltip =
            "Applies subtle perceptual PQ triangular dithering in the final swapchain pass\n"
            "to eliminate faint 10-bit gradient banding in foggy/overcast skies.\n"
            "Strictly preserves pure 0.0 OLED black pixels.",
        .labels = {"Off", "On (Recommended)"},
        .is_enabled = IsHdrActive,
        .is_visible = IsAdvancedMode,
    },

    // =========================================================================
    // SECTION 4: X-RAY DXR EFFECTS & PERCEPTUAL FILM GRAIN (ADVANCED)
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
        .is_visible = IsAdvancedMode,
    },
    new renodx::utils::settings::Setting{
        .key = "NvgPeakMult",
        .binding = &shader_injection.nvg_peak_mult,
        .default_value = 115.f,
        .label = "NVG Peak Ceiling (% of Paper White)",
        .section = "Effects & Film Grain",
        .tooltip =
            "Controls Night Vision Goggles (NVG) maximum brightness relative to Paper White\n"
            "(default 115% = ~233 nits at 203 PW). Keeps NVG comfortable in a dark room\n"
            "without blasting full 1500-nit green/white phosphor into your eyes.",
        .min = 50.f,
        .max = 250.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
        .is_visible = IsAdvancedMode,
    },
    new renodx::utils::settings::Setting{
        .key = "CustomVignette",
        .binding = &shader_injection.custom_vignette,
        .default_value = 100.f,
        .label = "Vignette Intensity (%)",
        .section = "Effects & Film Grain",
        .tooltip =
            "Scales X-Ray DXR's built-in screen-edge vignette (100 = original, 0 = disabled).",
        .min = 0.f,
        .max = 200.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
        .is_visible = IsAdvancedMode,
    },
    new renodx::utils::settings::Setting{
        .key = "CustomChromaticAberration",
        .binding = &shader_injection.custom_ca,
        .default_value = 100.f,
        .label = "Chromatic Aberration (%)",
        .section = "Effects & Film Grain",
        .tooltip =
            "Scales X-Ray DXR's built-in lens chromatic aberration (100 = original, 0 = disabled).",
        .min = 0.f,
        .max = 200.f,
        .is_enabled = IsHdrActive,
        .parse = [](float v) { return v * 0.01f; },
        .is_visible = IsAdvancedMode,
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = []() { return IsAdvancedMode() && shader_injection.custom_film_grain_type >= 0.5f; },
    },

    // =========================================================================
    // SECTION 5: HDR DIAGNOSTICS & VERIFICATION (ADVANCED)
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
        .is_visible = IsAdvancedMode,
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
        .is_visible = []() { return IsAdvancedMode() && shader_injection.debug_mode > 0.5f && shader_injection.debug_mode < 1.5f; },
    },

    // =========================================================================
    // SECTION 6: CALIBRATED PRESETS (ALWAYS VISIBLE, PRESERVES USER PEAK NITS)
    // =========================================================================
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Faithful Extended SDR (Reference HDR)",
        .section = "Calibrated Presets",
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
        .label = "PsychoV30 Photographic Realism (LMS)",
        .section = "Calibrated Presets",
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
        .label = "RenoDRT Reference (Daniele Evo)",
        .section = "Calibrated Presets",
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
        .label = "High-Impact Zone HDR",
        .section = "Calibrated Presets",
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
        .label = "Gritty SoC / Dark Room Cinema (ACES 1.3)",
        .section = "Calibrated Presets",
        .tooltip =
            "Tuned for pitch-black room viewing with the bleak 2007 SoC atmosphere:\n"
            "Native ACES 1.3, 3D Gamma 2.4 (BT.1886, UI stays Gamma 2.2), 170-nit Paper White,\n"
            "150-nit UI, slightly desaturated midtones (48), and piercing flashlights/lightning.",
        .on_change = []() {
          ApplyPreset(4.f, 170.f, 150.f, 2.f, 1.f, 85.f, 85.f,
                      1.02f, 58.f, 47.f, 52.f, 48.f, 55.f, 18.f, 14.f, 20.f, 0.f, 0.f, 25.f, 0.f, 1.f);
        },
    },
    new renodx::utils::settings::Setting{
        .value_type = renodx::utils::settings::SettingValueType::BUTTON,
        .label = "Underground & Night (OLED Readability)",
        .section = "Calibrated Presets",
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
        .label = "Neutral Purist (1:1 Zero Grading)",
        .section = "Calibrated Presets",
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
    "Reference 16-bit scRGB HDR Mod for S.T.A.L.K.E.R. OGSR + X-Ray DXR Path Tracing (v1.1 RC1)";

BOOL APIENTRY DllMain(HMODULE h_module, DWORD fdw_reason, LPVOID lpv_reserved) {
  switch (fdw_reason) {
    case DLL_PROCESS_ATTACH: {
      if (!reshade::register_addon(h_module)) return FALSE;

      renodx::mods::swapchain::use_resource_cloning = true;
      renodx::mods::swapchain::prevent_multiple_flip_swapchains_per_window = false;
      renodx::mods::swapchain::swap_chain_proxy_shaders = {
          {
              reshade::api::device_api::d3d11,
              {
                  .vertex_shader = __swap_chain_proxy_vertex_shader_dx11,
                  .pixel_shader = __swapchain_final_dx11,
              },
          },
          {
              reshade::api::device_api::d3d12,
              {
                  .vertex_shader = __swap_chain_proxy_vertex_shader_dx12,
                  .pixel_shader = __swapchain_final_dx12,
              },
          },
      };
      renodx::mods::swapchain::expected_constant_buffer_index = 13;
      renodx::mods::swapchain::expected_constant_buffer_space = 0;

      // Inject b13 (space0) even into D3D12 root signatures that already use push constants.
      renodx::mods::shader::force_pipeline_cloning = true;
      renodx::mods::shader::allow_multiple_push_constants = true;
      renodx::mods::shader::expected_constant_buffer_index = 13;
      renodx::mods::shader::expected_constant_buffer_space = 0;
      renodx::mods::shader::on_create_pipeline_layout = OnCreatePipelineLayoutFilter;

      renodx::utils::settings::Use(fdw_reason, &settings, &OnPresetOff);

      // Only load sl.interposer.dll and attach dlss_hook when DLSS-G (fgBackend=2) is
      // selected in dxr_settings.ini. When fgBackend=0 (DLSS-RR only) or fgBackend=3
      // (FSR 3.1 FG), leave Streamline and NGX completely unhooked to avoid interfering
      // with ReShade D3D12 proxy interfaces inside NVSDK_NGX_D3D12_EvaluateFeature.
      const auto exe_base = renodx::utils::path::GetExecutableBasePath();
      bool dlssg_enabled = false;
      if (std::ifstream settings_file(exe_base / L"dxr_settings.ini"); settings_file.is_open()) {
        std::string line;
        while (std::getline(settings_file, line)) {
          if (line.rfind("fgBackend=", 0) == 0) {
            dlssg_enabled = (line.size() >= 11 && line[10] == '2'
                             && (line.size() == 11 || line[11] == '\r' || line[11] == ' ' || line[11] == '\t'));
            break;
          }
        }
      }

      if (dlssg_enabled) {
        const std::string configured_streamline = renodx::utils::settings::ReadGlobalString("StreamlinePath");
        const std::string configured_dlss = renodx::utils::settings::ReadGlobalString("DLSSPath");
        const std::filesystem::path streamline_path =
            configured_streamline.empty()
                ? (exe_base / L"sl.interposer.dll")
                : std::filesystem::path(configured_streamline);
        const std::filesystem::path dlss_path =
            configured_dlss.empty()
                ? (exe_base / L"nvngx_dlss.dll")
                : std::filesystem::path(configured_dlss);

        std::error_code ec;
        HMODULE sl_interposer_module = GetModuleHandleW(L"sl.interposer.dll");
        if (sl_interposer_module == nullptr && std::filesystem::exists(streamline_path, ec)) {
          const DWORD load_flags = streamline_path.is_absolute()
                                       ? (LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)
                                       : 0u;
          sl_interposer_module = LoadLibraryExW(streamline_path.c_str(), nullptr, load_flags);
        }
        ec.clear();
        HMODULE nvngx_dlss_module = GetModuleHandleW(L"nvngx_dlss.dll");
        if (nvngx_dlss_module == nullptr && std::filesystem::exists(dlss_path, ec)) {
          const DWORD load_flags = dlss_path.is_absolute()
                                       ? (LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)
                                       : 0u;
          nvngx_dlss_module = LoadLibraryExW(dlss_path.c_str(), nullptr, load_flags);
        }

        renodx::utils::dlss_hook::streamline_interposer_file_path =
            (sl_interposer_module != nullptr) ? "sl.interposer.dll" : configured_streamline;
        renodx::utils::dlss_hook::nvngx_dlss_file_path =
            (nvngx_dlss_module != nullptr)
                ? "nvngx_dlss.dll"
                : (configured_dlss.empty() ? "nvngx_dlss.dll" : configured_dlss);

        if (sl_interposer_module != nullptr) {
          renodx::utils::streamline::v2::override_dlssg_set_options = &OnOverrideDlssgOptions;
          renodx::utils::dlss_hook::Use(DLL_PROCESS_ATTACH);
          g_dlss_hooks_attached = true;
          reshade::log::message(
              reshade::log::level::info,
              "stalker_dxr::DllMain(Installed Streamline DLSS-G options hook on sl.interposer.dll)");
        } else {
          reshade::log::message(
              reshade::log::level::info,
              "stalker_dxr::DllMain(sl.interposer.dll not present; skipping DLSS-G options hook)");
        }
      } else {
        reshade::log::message(
            reshade::log::level::info,
            "stalker_dxr::DllMain(fgBackend!=2 in dxr_settings.ini; skipping Streamline/DLSS hooks)");
      }

      reshade::register_event<reshade::addon_event::create_swapchain>(OnCreateSwapchain);
      reshade::register_event<reshade::addon_event::init_swapchain>(OnInitSwapchainInfo);
      reshade::register_event<reshade::addon_event::create_resource>(OnCreateSharedBackbufferResource);
      reshade::register_event<reshade::addon_event::create_resource>(OnCreateFgProxyResource);
      reshade::register_event<reshade::addon_event::init_resource>(OnInitFgProxyResource);
      reshade::register_event<reshade::addon_event::destroy_resource>(OnDestroyFgProxyResource);
      reshade::register_event<reshade::addon_event::create_resource_view>(OnCreateFgProxyResourceView);
      reshade::register_event<reshade::addon_event::create_resource_view>(OnCreateD3D12DiagnosticResourceView);
      reshade::register_event<reshade::addon_event::create_resource_view>(OnCreateSharedResourceView);
      reshade::register_event<reshade::addon_event::create_pipeline>(OnCreateD3D12DiagnosticPipeline);
      break;
    }
    case DLL_PROCESS_DETACH:
      reshade::unregister_event<reshade::addon_event::create_pipeline>(OnCreateD3D12DiagnosticPipeline);
      reshade::unregister_event<reshade::addon_event::create_resource_view>(OnCreateSharedResourceView);
      reshade::unregister_event<reshade::addon_event::create_resource_view>(OnCreateD3D12DiagnosticResourceView);
      reshade::unregister_event<reshade::addon_event::create_resource_view>(OnCreateFgProxyResourceView);
      reshade::unregister_event<reshade::addon_event::destroy_resource>(OnDestroyFgProxyResource);
      reshade::unregister_event<reshade::addon_event::init_resource>(OnInitFgProxyResource);
      reshade::unregister_event<reshade::addon_event::create_resource>(OnCreateFgProxyResource);
      reshade::unregister_event<reshade::addon_event::create_resource>(OnCreateSharedBackbufferResource);
      reshade::unregister_event<reshade::addon_event::init_swapchain>(OnInitSwapchainInfo);
      reshade::unregister_event<reshade::addon_event::create_swapchain>(OnCreateSwapchain);
      if (g_dlss_hooks_attached) {
        renodx::utils::streamline::v2::override_dlssg_set_options = nullptr;
        renodx::utils::dlss_hook::Use(DLL_PROCESS_DETACH);
        g_dlss_hooks_attached = false;
      }
      renodx::utils::settings::Use(fdw_reason, &settings, &OnPresetOff);
      reshade::unregister_addon(h_module);
      break;
  }

  renodx::mods::swapchain::Use(fdw_reason, &shader_injection);
  renodx::mods::shader::Use(fdw_reason, custom_shaders, &shader_injection);

  return TRUE;
}
