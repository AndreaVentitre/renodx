# RenoDX for S.T.A.L.K.E.R.: Shadow of Chernobyl (OGSR + X-Ray DXR Path Tracing)

**Version:** `v1.1.0-rc.1`
**Maintainer:** AndreaV23
**Target:** OGSR Engine x64 + **X-Ray DXR Path Tracing v0.2-beta** (`0xF87000C3`) & **v0.1-beta** (`0x276C52D2`)

---

## Overview

This RenoDX add-on upgrades **S.T.A.L.K.E.R. OGSR + X-Ray DXR Path Tracing** to **true native 16-bit scRGB HDR** with end-to-end **DCI-P3 / BT.2020 Wide Color Gamut**.

It supports **dual-mode presentation** across both **X-Ray DXR v0.2-beta (Native DX12 SwapChain + Frame Generation)** and **`-nodx12sc` DirectX 11 SwapChain fallback**:

- **D3D12 Path Tracing Hooks (`0xF87000C3` v0.2-beta & `0x276C52D2` v0.1-beta):** Intercepts X-Ray DXR's compute tonemapper directly on **unclamped physical linear radiance** before any SDR clipping occurs, maintaining 100% feature parity with Depth of Field, Kinematic Motion Blur, 5-mip HDR Bloom, 3D Ray-Traced Rain Streaks (including `v0.2-beta` hemisphere ambient lighting and normalized HDR sun), Night Vision Goggles (NVG) / Thermal, OGSR radiation/damage Post-FX (including `v0.2-beta` 4-tap heavy-radiation blur and resolution-independent chunky static), and FidelityFX CAS.
- **Native DX12 SwapChain + Cross-API Shared Backbuffer Upgrade (`RGBA16F` + `scRGB`):** In `v0.2-beta` Native DX12 mode, upgrades both the D3D12 swapchain backbuffer (`DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709`) and the cross-API D3D11/D3D12 shared NT-handle backbuffer to `R16G16B16A16_FLOAT`. This promotes `sharedBackbuf12`, `sharedOut12` (tonemap `u6`), and `hudlessTex12` (the HUD-less 3D input for **NVIDIA DLSS 4.5 FG**, **AMD FSR 3.1 FG**, and **Intel XeSS-FG**) in unison—preserving full 16-bit HDR and negative BT.709 WCG channels across Frame Generation, `[F11]` raster fallback, and OGSR's 2D HUD, PDA, inventory, and menus. Explicit `RGBA8` SRV/RTV/UAV views targeting upgraded `RGBA16F` resources (such as FSR 3.1 FG proxy views) are automatically promoted to `R16G16B16A16_FLOAT`.
- **`-nodx12sc` D3D11 SwapChain Fallback:** Automatically selects the `vs_5_0`/`ps_5_0` proxy shaders when running on OGSR's D3D11 swapchain, keeping full backward compatibility with X-Ray DXR `v0.1-beta` (`0x276C52D2`).

---

## Key Features

- **4 Official RenoDX HDR Tone Mapping Engines + True 1:1 Vanilla SDR (`Off`):**
  - **Vanilla+ (Extended SDR)** *(Default / Recommended)*: Preserves the game's exact SDR shadow and midtone look (respecting all 5 calibrated `v0.2-beta` filmic curves selected in the `F6`/`Insert` menu: **ACES**, **AgX Punchy**, **PBR Neutral**, **Uncharted 2**, and **Gran Turismo**) while smoothly extending highlights to your display's exact Peak Nits using an infinite-headroom Neutwo + C1-continuous Exponential Roll-Off ceiling.
  - **RenoDRT:** Official RenoDX engine with selectable **Daniele Evo**, **Neutwo**, or **ITU-R BT.2408 Hermite Spline** curves.
  - **PsychoV30 (Physiological LMS):** Stockman-Sharpe cone-response model with exact BT.2020 target volume projection for photographic realism.
  - **ACES 1.3 Native (`RGC + RRT + ODT`):** Full Reference Gamut Compression + RRT + ODT calibrated to display peak.
- **X-Ray DXR `v0.2-beta` Shader Upgrades (`0xF87000C3`):**
  - **5-Channel Eye Adaptation** (`g_Exposure[0, 3, 4, 5, 6]`) with exact `v0.2-beta` clamps, shadow-contrast darkening, AgX white-point ceiling adaptation, and scotopic dark desaturation.
  - **Peak-Safe Adaptive Gamma (`g_Exposure[4]`):** C1-continuous highlight roll-off above `1.0` keeps shadows and midtones adaptive without ever allowing HDR highlights to overshoot your calibrated Peak Nits.
  - **Heavy-Radiation Blur (`ppBlur`) & Resolution-Independent Chunky Static:** Exact port of `v0.2-beta`'s 4-tap diagonal blur (`cb[48].w`) and dual-hash block/fine static spikes.
  - **Updated Hemisphere Rain Lighting & Duality:** Exact port of `hemiColor` (`cb[56]`) rain ambient lighting, normalized HDR sun tint, and `0.25x` GamePP duality offset.
- **True Wide Color Gamut (DCI-P3 / BT.2020) End-to-End:**
  - FidelityFX CAS runs in perceptual **BT.2020 ST.2084 PQ** (zero Rec.709 gamut clipping or colored edge halos).
  - Perceptual mid-gray **BT.2020 Gamut Compression** eliminates hard-clipping banding on intense fire, anomalies, and sunsets.
  - Signed Extended Gamma 2.2 (`SignPow`) preserves negative scRGB BT.709 WCG channels across both DX12 and DX11 backbuffers.
- **Decoupled 3D EOTF vs 2D UI Brightness & Gamma:**
  - Adjust **Game Paper White**, **UI / HUD / PDA Brightness**, and **3D Gamma Correction** (`sRGB` / `Gamma 2.2` / `Gamma 2.4 BT.1886`) independently with automatic peak pre-compensation.
- **OLED-First Tuning & S.T.A.L.K.E.R. Post-FX Controls:**
  - **Simple / Advanced** Settings Mode, live **Runtime Status** indicator showing the matched shader hash (`0xF87000C3 v0.2-beta` or `0x276C52D2 v0.1-beta`), and one-click **Auto-Detect Display Peak & Paper White** (now works on both Native DX12 and DX11 swapchains).
  - Selectable **Hue Processor** (`OKLab`, `ICtCp PQ HDR`, `Darktable UCS`), **Flare / Anti-Glare**, **Near-Black Detail** (strictly preserves `0.0` pure OLED black), **10-Bit PQ Triangular Dithering**, **NVG Peak Ceiling**, **HDR Bloom / Vignette / Chromatic Aberration** multipliers, and optional **RenoDX Perceptual Film Grain** (Kodak/Bartleson).
- **7 Curated Presets** *(all preserve your calibrated Peak Brightness)* + **Real-Time HDR Diagnostics** (*Split-Screen A/B SDR vs HDR*, *Luminance Heatmap in Nits*, and *WCG Gamut Visualizer*).

---

## Compatibility & Requirements

- **Supported:** S.T.A.L.K.E.R.: Shadow of Chernobyl running **OGSR Engine x64** + **X-Ray DXR Path Tracing v0.2-beta** (embedded tonemapper `0xF87000C3`) or **v0.1-beta** (`tonemap_cs.cso`, `0x276C52D2`).
- **Frame Generation:** Designed for Native DX12 SwapChain with **NVIDIA DLSS 4.5 FG**, **AMD FSR 3.1 FG**, and **Intel XeSS-FG** (and `-nodx12sc` DX11 fallback without FG).
- **Not Supported:** Vanilla 2007 DX9 S.T.A.L.K.E.R., or OGSR Engine without X-Ray DXR.
- **Note on Future X-Ray DXR Updates:** If a future `xrDXR.dll` release recompiles `tonemap_cs`, its CRC32 hash will change; the top status bar in the RenoDX overlay will immediately alert you if neither `0xF87000C3` nor `0x276C52D2` is matched.
- **OS & Software:** Windows 10/11 with **HDR enabled** in Display Settings + **ReShade (Full Add-on Support)** installed for DirectX 10/11/12 (`dxgi.dll`).

---

## Installation

1. Install **ReShade with Full Add-on Support** into `STALKER Shadow of Chernobyl\bin_x64\xrEngine.exe` selecting **DirectX 10/11/12** (`dxgi.dll`).
2. Copy **`renodx-stalker_dxr.addon64`** into `STALKER Shadow of Chernobyl\bin_x64\` (alongside `dxgi.dll` and `xrEngine.exe`).
3. Enable **HDR** in Windows Display Settings (and disable Windows Auto HDR for `xrEngine.exe` if enabled).
4. Launch the game, press **`Home`** to open the ReShade overlay, and open the **RenoDX - S.T.A.L.K.E.R. X-Ray DXR** tab.
5. Verify that the top status line shows **`X-Ray DXR Tonemap: 0xF87000C3 (v0.2-beta) ACTIVE`** (or `0x276C52D2 (v0.1-beta) ACTIVE`) once in-game, then click **`Auto-Detect Display Peak & Paper White`** (or enter your display's real HGiG/calibrated peak nits manually).

---

## Recommended Calibration Tips

- **Default Look (Faithful Extended SDR):** Keeps the exact artistic tone and midtones of X-Ray DXR SDR while deepening OLED shadows and opening bright highlights (sun, campfires, anomalies, lightning) cleanly up to your display peak.
- **In-Game `F6`/`Insert` X-Ray DXR Menu:** Leave your preferred tonemapper (**ACES**, **AgX Punchy**, **PBR Neutral**, **Uncharted 2**, or **Gran Turismo**) active — **Vanilla+** automatically adapts to whichever mode you pick.
- **Dark-Room OLED Setup:** Try **`Gritty SoC / Dark Room Cinema (ACES 1.3)`** or lower **Game Paper White** to `170-185 nits` and **UI Brightness** to `150-165 nits` for maximum dynamic punch and HUD comfort.
- **Verification:** Switch `Settings Mode` to **Advanced** and try **Split-Screen A/B** or **Luminance Heatmap (Nits)** under *Diagnostics & Verification*.

---

## Known Issues

- **Upstream X-Ray DXR `v0.2-beta` FG Backend Hot-Switch Crash:** Switching Frame Generation backends live in-game (for example, `AMD FSR 3.1 FG` -> `NVIDIA DLSS FG`) can trigger a `0xC0000005` access violation inside `xrDXR.dll`. Change your `fgBackend` setting and restart the game (or edit `dxr_settings.ini` before launching) instead of hot-switching backends.
- **Build Target & Manual Verification:** Build target `renodx-stalker_dxr` (`renodx-stalker_dxr.addon64`, via `.github/workflows/build-stalker-dxr.yml`). In `ReShade.log`, confirm `stalker_dxr::OnCreateSharedBackbufferResource` upgrades exactly one shared D3D11 backbuffer per resolution to `r16g16b16a16_float`, confirm `0xF87000C3` is replaced on D3D12 PSO creation, and verify HDR output with FG ON, FG OFF, window resize, and `-nodx12sc` DX11 fallback.
