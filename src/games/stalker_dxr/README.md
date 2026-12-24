# RenoDX for S.T.A.L.K.E.R.: Shadow of Chernobyl (OGSR + X-Ray DXR Path Tracing)

**Version:** `v1.0.0-rc.1`  
**Maintainer:** AndreaV23  
**Target:** OGSR Engine x64 + **X-Ray DXR Path Tracing** (`xrDXR.dll`, tonemap compute shader CRC32 `0x276C52D2`)

---

## Overview

This RenoDX add-on upgrades **S.T.A.L.K.E.R. OGSR + X-Ray DXR Path Tracing** to **true native 16-bit scRGB HDR** with end-to-end **DCI-P3 / BT.2020 Wide Color Gamut**.

Because X-Ray DXR computes lighting in a D3D12 Path Tracer and blits into OGSR Engine's D3D11 swapchain, this add-on bridges both APIs cleanly without triggering `DXGI_ERROR_DEVICE_HUNG`:

- **D3D12 Path Tracing Hook (`0x276C52D2`):** Intercepts X-Ray DXR's final compute tonemapper directly on **unclamped physical linear radiance** before any SDR clipping occurs, maintaining 100% feature parity with Depth of Field, Kinematic Motion Blur, 5-mip HDR Bloom, 3D Ray-Traced Rain Streaks, Night Vision Goggles (NVG), OGSR radiation/damage Post-FX, and FidelityFX CAS.
- **D3D11 Swapchain Upgrade (`RGBA16F` + `scRGB`):** Promotes only the DX11 swapchain backbuffer to 16-bit floating point (`DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709`) while keeping OGSR's native 2D HUD, PDA, inventory, and menus blending cleanly at an independent **UI Brightness** and locked PC **Gamma 2.2** EOTF.

---

## Key Features

- **4 Official RenoDX HDR Tone Mapping Engines + True 1:1 Vanilla SDR (`Off`):**
  - **Vanilla+ (Extended SDR)** *(Default / Recommended)*: Preserves the game's exact SDR shadow and midtone look (respecting ACES, AgX, Khronos, Hable, and GT selected in the X-Ray DXR `F6` menu) while smoothly extending highlights to your display's exact Peak Nits using an infinite-headroom Neutwo + C1-continuous Exponential Roll-Off ceiling.
  - **RenoDRT:** Official RenoDX engine with selectable **Daniele Evo**, **Neutwo**, or **ITU-R BT.2408 Hermite Spline** curves.
  - **PsychoV30 (Physiological LMS):** Stockman-Sharpe cone-response model with exact BT.2020 target volume projection for photographic realism.
  - **ACES 1.3 Native (`RGC + RRT + ODT`):** Full Reference Gamut Compression + RRT + ODT calibrated to display peak.
- **True Wide Color Gamut (DCI-P3 / BT.2020) End-to-End:**
  - FidelityFX CAS runs in perceptual **BT.2020 ST.2084 PQ** (zero Rec.709 gamut clipping or colored edge halos).
  - Perceptual mid-gray **BT.2020 Gamut Compression** eliminates hard-clipping banding on intense fire, anomalies, and sunsets.
  - Signed Extended Gamma 2.2 (`SignPow`) preserves negative scRGB BT.709 WCG channels across the DX11 backbuffer.
- **Decoupled 3D EOTF vs 2D UI Brightness & Gamma:**
  - Adjust **Game Paper White**, **UI / HUD / PDA Brightness**, and **3D Gamma Correction** (`sRGB` / `Gamma 2.2` / `Gamma 2.4 BT.1886`) independently with automatic peak pre-compensation.
- **OLED-First Tuning & S.T.A.L.K.E.R. Post-FX Controls:**
  - **Simple / Advanced** Settings Mode, live **Runtime Status** indicator, and one-click **Auto-Detect Display Peak & Paper White**.
  - Selectable **Hue Processor** (`OKLab`, `ICtCp PQ HDR`, `Darktable UCS`), **Flare / Anti-Glare** (removes path-tracing denoiser haze), **Near-Black Detail** (strictly preserves `0.0` pure OLED black), **10-Bit PQ Triangular Dithering**, **NVG Peak Ceiling**, **HDR Bloom / Vignette / Chromatic Aberration** multipliers, and optional **RenoDX Perceptual Film Grain** (Kodak/Bartleson).
- **7 Curated Presets** *(all preserve your calibrated Peak Brightness)* + **Real-Time HDR Diagnostics** (*Split-Screen A/B SDR vs HDR*, *Luminance Heatmap in Nits*, and *WCG Gamut Visualizer*).

---

## Compatibility & Requirements

- **Supported:** S.T.A.L.K.E.R.: Shadow of Chernobyl running **OGSR Engine x64** + **X-Ray DXR Path Tracing** (`xrDXR.dll` with tonemap shader hash `0x276C52D2`).
- **Not Supported:** Vanilla 2007 DX9 S.T.A.L.K.E.R., or OGSR Engine without X-Ray DXR.
- **Note on Future X-Ray DXR Updates:** If a future `xrDXR.dll` release recompiles `tonemap_cs.cso`, the shader CRC32 hash will change; the top status bar in the RenoDX overlay will immediately alert you if `0x276C52D2` is no longer matched.
- **OS & Software:** Windows 10/11 with **HDR enabled** in Display Settings + **ReShade (Full Add-on Support)** installed for DirectX 10/11/12 (`dxgi.dll`).

---

## Installation

1. Install **ReShade with Full Add-on Support** into `STALKER Shadow of Chernobyl\bin_x64\xrEngine.exe` selecting **DirectX 10/11/12** (`dxgi.dll`).
2. Copy **`renodx-stalker_dxr.addon64`** into `STALKER Shadow of Chernobyl\bin_x64\` (alongside `dxgi.dll` and `xrEngine.exe`).
3. Enable **HDR** in Windows Display Settings (and disable Windows Auto HDR for `xrEngine.exe` if enabled).
4. Launch the game, press **`Home`** to open the ReShade overlay, and open the **RenoDX - S.T.A.L.K.E.R. X-Ray DXR** tab.
5. Verify that the top status line shows **`X-Ray DXR Tonemap (0x276C52D2): ACTIVE`** once in-game, then click **`Auto-Detect Display Peak & Paper White`** (or enter your display's real HGiG/calibrated peak nits manually).

---

## Recommended Calibration Tips

- **Default Look (Faithful Extended SDR):** Keeps the exact artistic tone and midtones of X-Ray DXR SDR while deepening OLED shadows and opening bright highlights (sun, campfires, anomalies, lightning) cleanly up to your display peak.
- **In-Game `F6` X-Ray DXR Menu:** Leave your preferred tonemapper (`AgX`, `ACES`, `Khronos`, `Hable`, or `GT`) active — **Vanilla+** automatically adapts to whichever mode you pick in `F6`.
- **Dark-Room OLED Setup:** Try **`Gritty SoC / Dark Room Cinema (ACES 1.3)`** or lower **Game Paper White** to `170-185 nits` and **UI Brightness** to `150-165 nits` for maximum dynamic punch and HUD comfort.
- **Verification:** Switch `Settings Mode` to **Advanced** and try **Split-Screen A/B** or **Luminance Heatmap (Nits)** under *Diagnostics & Verification*.
