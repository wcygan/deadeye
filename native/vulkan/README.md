# Deadeye Vulkan 1.3 Backend (Linux & Windows)

Cross-platform C23 Vulkan 1.3 implementation of Deadeye's `deye_m3_*` 3D renderer ABI, matching `native/metal/` byte-for-byte in struct layouts, shading math, and frame-graph stages, tuned for discrete Nvidia (Turing/Ampere/Ada/Blackwell) and AMD RDNA GPUs.

## Architecture & Speed-Limit Design

- **Zero Hard Link Dependency on Vulkan SDK / Loader**:
  - Dynamically loads `libvulkan.so.1` (Linux) or `vulkan-1.dll` (Windows) via `dlopen`/`LoadLibraryA` and resolves all Vulkan 1.3 core + extension entry points at runtime.
  - Uses system `<vulkan/vulkan.h>` automatically when present (`__has_include(<vulkan/vulkan.h>)`), and falls back to the clean Khronos ABI header `vk_mini_headers.h` when compiling without the Vulkan SDK headers installed.
- **Vulkan 1.3 Core Features**:
  - `VK_KHR_dynamic_rendering` (zero legacy `VkRenderPass`/`VkFramebuffer` objects)
  - `VK_KHR_synchronization2` (`vkCmdPipelineBarrier2`, `vkQueueSubmit2`)
  - `VK_KHR_timeline_semaphore` (3-slot `BGRA8_SRGB` output ring with zero per-frame stalls)
  - `VK_EXT_descriptor_indexing` / Vulkan 1.2 descriptor indexing (`UPDATE_AFTER_BIND`, `PARTIALLY_BOUND`, `GL_EXT_nonuniform_qualifier` bindless 2D texture + parallax cubemap arrays)
  - `vkCmdDrawIndexedIndirectCount` (batches 2,500+ CS2 map draw calls into `<= 4` indirect draws per stage grouped by `(index_type, cull_mode)`)
  - `VkPipelineCache` disk persistence (`<cache_dir>/deadeye-vk-v1.cache`)
- **Memory & Upload Design**:
  - 64 MB device-local `VkDeviceMemory` slab sub-allocator (`map_slabs` freed in one sweep on `deye_m3_reset_map`, `persist_slabs` for shared meshes/FX/defaults), avoiding Vulkan's 4096 allocation limit.
  - Persistent 64 MB mapped staging ring + explicit `deye_m3_begin_upload` / `deye_m3_end_upload` batching.
  - Triple-buffered 16 MB ReBAR-preferred (`DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT`) per-frame uniform/SSBO/indirect arenas.
  - Native BC1, BC3, BC4, BC5, BC6H (UFLOAT/SFLOAT), BC7, RGBA8, RGBA16F, and R32F texture upload with `deye_m3_set_max_tex_dim` mip-0 capping for low-VRAM GPUs.
- **UI Interop**:
  - Exports OS external memory handles on the 3-slot `BGRA8_SRGB` output ring (`VK_KHR_external_memory_win32` NT `HANDLE` on Windows; `VK_KHR_external_memory_fd` on Linux) via `deye_m3_export_handle`.
  - Provides fast host-cached staging readback (`deye_m3_readback_bgra8`) for immediate `upload_external` fallback.
- **6-Pass Nvidia Frame Graph (`vk_passes.c`)**:
  1. Moving sun shadows (`D32_SFLOAT`, dynamic actors & props)
  2. Optional 3D skybox (`R16G16B16A16_SFLOAT`, 4x MSAA inline resolve)
  3. Early-Z Depth + Octahedral View-Normal Prepass (Hi-Z + A2C on High/Ultra)
  4. Compute MSAA4/1x Resolve + Intel XeGTAO + 13-tap Cross-Bilateral Denoise
  5. Forward PBR Map (all 8 CS2 material kinds, baked lightmaps/probes/cubemaps/indoor lights) + Sky (`Equal` at `0.0`) + Skinned Agents + Viewmodel + Transparent Water/Glass/Effects
  6. 32^3 Volumetric Smoke Raymarch (single + multi-cloud up to 4 + HE blast carving + `smoke_depth`) + Fire Flipbooks/Patches/X-Ray + Compute 64x36 Auto-Exposure + 4-Level Bloom + CS2 Present (Hable tone curve, 32^3 LUT, 1-px T-junction pinhole suppression, Flashbang whiteout, Sniper Scope vignette & reticle)

## Driver & Toolchain Requirements

- **Nvidia GPU**: GeForce GTX 16xx / RTX 20xx / 30xx / 40xx / 50xx with R515+ drivers (Vulkan 1.3 + `VK_KHR_dynamic_rendering` + `VK_KHR_synchronization2`).
- **AMD GPU**: RDNA1+ with Mesa RADV 22.1+ (Linux) or Adrenalin 22.5+ (Windows).
- **Shader Compilation**: `glslc` (from Vulkan SDK / shaderc) or `glslangValidator` (from glslang), plus Python 3.

## Building Shaders & Verifying on Linux / Windows

1. **Compile GLSL 4.60 shaders to embedded SPIR-V header**:
   ```bash
   chmod +x scripts/compile-vk-shaders.sh
   ./scripts/compile-vk-shaders.sh
   ```
   This validates all 51 shaders against `--target-env=vulkan1.3` (and runs `spirv-val` if installed) and writes `native/vulkan/vk_spirv.h`. For rapid shader iteration without recompiling C, pass `--out-spv-dir <dir>` and set `DEADEYE_VK_SPIRV_DIR=<dir>`.

2. **Compile C23 backend sources**:
   ```bash
   # Linux
   clang -O2 -std=c23 -Wall -Wextra -Werror -Inative/vulkan \
     -c native/vulkan/vk_context.c native/vulkan/vk_upload.c native/vulkan/vk_passes.c

   # Windows (Clang-CL / MinGW-w64 Clang)
   clang -O2 -std=c23 -Wall -Wextra -Werror -Inative/vulkan \
     -c native/vulkan/vk_context.c native/vulkan/vk_upload.c native/vulkan/vk_passes.c
   ```

3. **Run with Vulkan Validation Layers (Linux/Windows QA)**:
   Enable `VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation` and run Deadeye's offline 3D render tests (`blood test -k render3d`) against a local `.pack` map to verify zero validation errors, pixel-exact PBR parity with Metal 3, and GPU timestamp timings via `deye_m3_last_timings`.

## Verification Status

- Verified on macOS (Apple clang 21, `-std=c23 -Wall -Wextra -Werror`): all C23 files (`vk_context.c`, `vk_upload.c`, `vk_passes.c`) and ABI layout `static_assert`s compile cleanly with 0 warnings and 0 errors, and `vk_types.h` matches `native/metal/m3_types.h` struct-for-struct and symbol-for-symbol.
- Runtime Vulkan 1.3 execution on discrete Nvidia/AMD GPUs and `glslc`/`glslangValidator` SPIR-V compilation have not yet been executed on Linux/Windows hardware (neither `glslc` nor a Vulkan 1.3 Linux/Windows ICD is present on this macOS host) and should be verified on target Linux/Windows machines during CI/platform bring-up.
