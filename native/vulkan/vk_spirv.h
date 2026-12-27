// Deadeye Vulkan 1.3 Renderer — Embedded SPIR-V Shader Registry.
// Run `scripts/compile-vk-shaders.sh` with `glslc` or `glslangValidator` installed
// to compile all GLSL 4.60 shaders in native/vulkan/shaders/ into this header.
// When compiled without embedded SPIR-V, vk_context.c also supports runtime loading
// from DEADEYE_VK_SPIRV_DIR or <cache_dir>/spirv/<name>.spv.
#ifndef DEADEYE_VK_SPIRV_H
#define DEADEYE_VK_SPIRV_H

#include <stddef.h>
#include <stdint.h>

typedef struct DeyeVkSpirvEntry {
    const char *name;
    const uint32_t *words;
    size_t byte_len;
} DeyeVkSpirvEntry;

#ifndef DEYE_VK_HAS_EMBEDDED_SPIRV
#define DEYE_VK_HAS_EMBEDDED_SPIRV 0
#endif

static inline const DeyeVkSpirvEntry *deye_vk_find_embedded_spirv(const char *name) {
    (void)name;
    return NULL;
}

#endif // DEADEYE_VK_SPIRV_H
