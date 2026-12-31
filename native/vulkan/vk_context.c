// Deadeye Vulkan 1.3 — Dynamic Loader (Linux libvulkan.so.1 / Windows vulkan-1.dll),
// Discrete Nvidia/AMD Device Selection, Slab Allocator, VkPipelineCache Persistence,
// Bindless Descriptor Indexing, 3-Slot BGRA8_SRGB Ring + Timeline Semaphores,
// and OS External Memory Export (DMABUF FD / Win32 NT HANDLE).
#define DEYE_VK_INTERNAL 1
#include "vk_types.h"
#include "vk_spirv.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if defined(_WIN32)
#  include <windows.h>
#  include <direct.h>
#  define DEYE_MKDIR(p) _mkdir(p)
#else
#  include <dlfcn.h>
#  include <sys/stat.h>
#  include <unistd.h>
#  define DEYE_MKDIR(p) mkdir((p), 0755)
#endif

// -----------------------------------------------------------------------------
// Global State & Timing
// -----------------------------------------------------------------------------

static DeyeVkDevice *g_shared_dev = NULL;
static DeyeVkContext *g_contexts[DEYE_VK_MAX_CONTEXTS];

double deye_vk_now_ms(void) {
#if defined(_WIN32)
    LARGE_INTEGER freq, now;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&now);
    return (double)now.QuadPart * 1000.0 / (double)freq.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
#endif
}

DeyeVkContext *deye_vk_lookup(uint64_t host) {
    if (!host) return NULL;
    for (uint32_t i = 0; i < DEYE_VK_MAX_CONTEXTS; i++) {
        if (g_contexts[i] && g_contexts[i]->host_id == host) {
            return g_contexts[i];
        }
    }
    return NULL;
}

static uint64_t vk_align_up(uint64_t val, uint64_t align) {
    if (align <= 1) return val;
    return (val + align - 1u) & ~(align - 1u);
}

// -----------------------------------------------------------------------------
// Dynamic Vulkan Loader (Zero Hard Link Dependency on libvulkan / vulkan-1.dll)
// -----------------------------------------------------------------------------

static bool vk_load_library(DeyeVkDispatch *vk) {
#if defined(_WIN32)
    HMODULE h = LoadLibraryA("vulkan-1.dll");
    if (!h) return false;
    vk->lib_handle = (void *)h;
    vk->GetInstanceProcAddr = (PFN_vkGetInstanceProcAddr)(void *)GetProcAddress(h, "vkGetInstanceProcAddr");
#elif defined(__APPLE__)
    void *h = dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!h) h = dlopen("libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!h) return false;
    vk->lib_handle = h;
    vk->GetInstanceProcAddr = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
#else
    void *h = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!h) h = dlopen("libvulkan.so", RTLD_NOW | RTLD_LOCAL);
    if (!h) return false;
    vk->lib_handle = h;
    vk->GetInstanceProcAddr = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
#endif
    if (!vk->GetInstanceProcAddr) return false;
    vk->EnumerateInstanceVersion = (PFN_vkEnumerateInstanceVersion)vk->GetInstanceProcAddr(VK_NULL_HANDLE, "vkEnumerateInstanceVersion");
    vk->CreateInstance = (PFN_vkCreateInstance)vk->GetInstanceProcAddr(VK_NULL_HANDLE, "vkCreateInstance");
    return vk->CreateInstance != NULL;
}

#define VK_LOAD_INST(vk, inst, fn) \
    do { (vk)->fn = (PFN_vk##fn)(vk)->GetInstanceProcAddr((inst), "vk" #fn); } while (0)
#define VK_LOAD_DEV(vk, dev, fn) \
    do { (vk)->fn = (PFN_vk##fn)(vk)->GetDeviceProcAddr((dev), "vk" #fn); } while (0)

static bool vk_load_instance_procs(DeyeVkDispatch *vk, VkInstance inst) {
    VK_LOAD_INST(vk, inst, DestroyInstance);
    VK_LOAD_INST(vk, inst, EnumeratePhysicalDevices);
    VK_LOAD_INST(vk, inst, GetPhysicalDeviceProperties);
    VK_LOAD_INST(vk, inst, GetPhysicalDeviceFeatures2);
    VK_LOAD_INST(vk, inst, GetPhysicalDeviceQueueFamilyProperties);
    VK_LOAD_INST(vk, inst, GetPhysicalDeviceMemoryProperties);
    VK_LOAD_INST(vk, inst, EnumerateDeviceExtensionProperties);
    VK_LOAD_INST(vk, inst, CreateDevice);
    VK_LOAD_INST(vk, inst, GetDeviceProcAddr);
    return vk->EnumeratePhysicalDevices && vk->CreateDevice && vk->GetDeviceProcAddr;
}

static bool vk_load_device_procs(DeyeVkDispatch *vk, VkDevice dev) {
    VK_LOAD_DEV(vk, dev, DestroyDevice);
    VK_LOAD_DEV(vk, dev, GetDeviceQueue);
    VK_LOAD_DEV(vk, dev, DeviceWaitIdle);
    VK_LOAD_DEV(vk, dev, QueueSubmit2);
    VK_LOAD_DEV(vk, dev, QueueWaitIdle);
    VK_LOAD_DEV(vk, dev, AllocateMemory);
    VK_LOAD_DEV(vk, dev, FreeMemory);
    VK_LOAD_DEV(vk, dev, MapMemory);
    VK_LOAD_DEV(vk, dev, UnmapMemory);
    VK_LOAD_DEV(vk, dev, CreateBuffer);
    VK_LOAD_DEV(vk, dev, DestroyBuffer);
    VK_LOAD_DEV(vk, dev, GetBufferMemoryRequirements);
    VK_LOAD_DEV(vk, dev, BindBufferMemory);
    VK_LOAD_DEV(vk, dev, CreateImage);
    VK_LOAD_DEV(vk, dev, DestroyImage);
    VK_LOAD_DEV(vk, dev, GetImageMemoryRequirements);
    VK_LOAD_DEV(vk, dev, BindImageMemory);
    VK_LOAD_DEV(vk, dev, CreateImageView);
    VK_LOAD_DEV(vk, dev, DestroyImageView);
    VK_LOAD_DEV(vk, dev, CreateSampler);
    VK_LOAD_DEV(vk, dev, DestroySampler);
    VK_LOAD_DEV(vk, dev, CreateShaderModule);
    VK_LOAD_DEV(vk, dev, DestroyShaderModule);
    VK_LOAD_DEV(vk, dev, CreatePipelineCache);
    VK_LOAD_DEV(vk, dev, DestroyPipelineCache);
    VK_LOAD_DEV(vk, dev, GetPipelineCacheData);
    VK_LOAD_DEV(vk, dev, CreateDescriptorSetLayout);
    VK_LOAD_DEV(vk, dev, DestroyDescriptorSetLayout);
    VK_LOAD_DEV(vk, dev, CreateDescriptorPool);
    VK_LOAD_DEV(vk, dev, DestroyDescriptorPool);
    VK_LOAD_DEV(vk, dev, ResetDescriptorPool);
    VK_LOAD_DEV(vk, dev, AllocateDescriptorSets);
    VK_LOAD_DEV(vk, dev, UpdateDescriptorSets);
    VK_LOAD_DEV(vk, dev, CreatePipelineLayout);
    VK_LOAD_DEV(vk, dev, DestroyPipelineLayout);
    VK_LOAD_DEV(vk, dev, CreateGraphicsPipelines);
    VK_LOAD_DEV(vk, dev, CreateComputePipelines);
    VK_LOAD_DEV(vk, dev, DestroyPipeline);
    VK_LOAD_DEV(vk, dev, CreateCommandPool);
    VK_LOAD_DEV(vk, dev, DestroyCommandPool);
    VK_LOAD_DEV(vk, dev, ResetCommandPool);
    VK_LOAD_DEV(vk, dev, AllocateCommandBuffers);
    VK_LOAD_DEV(vk, dev, BeginCommandBuffer);
    VK_LOAD_DEV(vk, dev, EndCommandBuffer);
    VK_LOAD_DEV(vk, dev, CreateSemaphore);
    VK_LOAD_DEV(vk, dev, DestroySemaphore);
    VK_LOAD_DEV(vk, dev, WaitSemaphores);
    VK_LOAD_DEV(vk, dev, GetSemaphoreCounterValue);
    VK_LOAD_DEV(vk, dev, CreateQueryPool);
    VK_LOAD_DEV(vk, dev, DestroyQueryPool);
    VK_LOAD_DEV(vk, dev, GetQueryPoolResults);
    VK_LOAD_DEV(vk, dev, CmdResetQueryPool);
    VK_LOAD_DEV(vk, dev, CmdWriteTimestamp2);
    VK_LOAD_DEV(vk, dev, CmdPipelineBarrier2);
    VK_LOAD_DEV(vk, dev, CmdBeginRendering);
    VK_LOAD_DEV(vk, dev, CmdEndRendering);
    VK_LOAD_DEV(vk, dev, CmdBindPipeline);
    VK_LOAD_DEV(vk, dev, CmdBindDescriptorSets);
    VK_LOAD_DEV(vk, dev, CmdPushConstants);
    VK_LOAD_DEV(vk, dev, CmdSetViewport);
    VK_LOAD_DEV(vk, dev, CmdSetScissor);
    VK_LOAD_DEV(vk, dev, CmdSetCullMode);
    VK_LOAD_DEV(vk, dev, CmdSetFrontFace);
    VK_LOAD_DEV(vk, dev, CmdSetDepthTestEnable);
    VK_LOAD_DEV(vk, dev, CmdSetDepthWriteEnable);
    VK_LOAD_DEV(vk, dev, CmdSetDepthCompareOp);
    VK_LOAD_DEV(vk, dev, CmdBindIndexBuffer);
    VK_LOAD_DEV(vk, dev, CmdDraw);
    VK_LOAD_DEV(vk, dev, CmdDrawIndexed);
    VK_LOAD_DEV(vk, dev, CmdDrawIndexedIndirectCount);
    VK_LOAD_DEV(vk, dev, CmdDispatch);
    VK_LOAD_DEV(vk, dev, CmdCopyBuffer);
    VK_LOAD_DEV(vk, dev, CmdCopyBufferToImage);
    VK_LOAD_DEV(vk, dev, CmdCopyImageToBuffer);
    VK_LOAD_DEV(vk, dev, CmdCopyImage);
    VK_LOAD_DEV(vk, dev, CmdClearColorImage);
    VK_LOAD_DEV(vk, dev, GetMemoryFdKHR);
    VK_LOAD_DEV(vk, dev, GetMemoryWin32HandleKHR);
    return vk->QueueSubmit2 && vk->CmdBeginRendering && vk->CmdPipelineBarrier2 &&
           vk->WaitSemaphores && vk->CreateGraphicsPipelines && vk->CreateComputePipelines;
}

// -----------------------------------------------------------------------------
// Memory Type Selection & Device-Local Slab Allocator
// -----------------------------------------------------------------------------

uint32_t deye_vk_find_memory_type(const DeyeVkDevice *d, uint32_t type_bits,
                                  VkMemoryPropertyFlags req, VkMemoryPropertyFlags pref) {
    uint32_t fallback = UINT32_MAX;
    for (uint32_t i = 0; i < d->mem_props.memoryTypeCount; i++) {
        if ((type_bits & (1u << i)) == 0) continue;
        VkMemoryPropertyFlags f = d->mem_props.memoryTypes[i].propertyFlags;
        if ((f & req) != req) continue;
        if ((f & pref) == pref) return i;
        if (fallback == UINT32_MAX) fallback = i;
    }
    return fallback;
}

static bool vk_slab_suballoc(DeyeVkContext *ctx, const VkMemoryRequirements *req,
                             VkMemoryPropertyFlags mem_req, VkMemoryPropertyFlags mem_pref,
                             bool persistent_slab, VkDeviceMemory *out_mem, VkDeviceSize *out_off) {
    DeyeVkDevice *d = ctx->dev;
    uint32_t mtype = deye_vk_find_memory_type(d, req->memoryTypeBits, mem_req, mem_pref);
    if (mtype == UINT32_MAX) return false;

    DeyeVkMemSlab *slabs = persistent_slab ? ctx->persist_slabs : ctx->map_slabs;
    uint32_t *slab_count = persistent_slab ? &ctx->persist_slab_count : &ctx->map_slab_count;

    // Respect bufferImageGranularity so buffers & images safely coexist in a slab.
    VkDeviceSize align = req->alignment;
    if (d->props.limits.bufferImageGranularity > align) {
        align = d->props.limits.bufferImageGranularity;
    }

    for (uint32_t i = 0; i < *slab_count; i++) {
        if (slabs[i].memory_type_index != mtype) continue;
        VkDeviceSize off = vk_align_up(slabs[i].used, align);
        if (off + req->size <= slabs[i].size) {
            slabs[i].used = off + req->size;
            *out_mem = slabs[i].memory;
            *out_off = off;
            return true;
        }
    }

    if (*slab_count >= DEYE_VK_MAX_SLABS) return false;
    VkDeviceSize slab_sz = DEYE_VK_HEAP_SLAB_BYTES;
    if (req->size > slab_sz) slab_sz = vk_align_up(req->size, 4096u);

    VkMemoryAllocateInfo ai = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = slab_sz,
        .memoryTypeIndex = mtype,
    };
    VkDeviceMemory mem = VK_NULL_HANDLE;
    if (d->vk.AllocateMemory(d->device, &ai, NULL, &mem) != VK_SUCCESS) return false;

    DeyeVkMemSlab *s = &slabs[(*slab_count)++];
    s->memory = mem;
    s->size = slab_sz;
    s->used = req->size;
    s->memory_type_index = mtype;
    *out_mem = mem;
    *out_off = 0;
    return true;
}

bool deye_vk_alloc_buffer(DeyeVkContext *ctx, VkDeviceSize size, VkBufferUsageFlags usage,
                          VkMemoryPropertyFlags mem_req, VkMemoryPropertyFlags mem_pref,
                          bool persistent_slab, bool dedicated, DeyeVkBuffer *out) {
    memset(out, 0, sizeof(*out));
    if (!ctx || !ctx->dev || size == 0) return false;
    DeyeVkDevice *d = ctx->dev;

    VkBufferCreateInfo bci = {
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = size,
        .usage = usage,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };
    if (d->vk.CreateBuffer(d->device, &bci, NULL, &out->buffer) != VK_SUCCESS) return false;

    VkMemoryRequirements req;
    d->vk.GetBufferMemoryRequirements(d->device, out->buffer, &req);

    bool host_visible = (mem_req & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) != 0;
    bool use_ded = dedicated || host_visible || (req.size > (DEYE_VK_HEAP_SLAB_BYTES / 2u));

    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkDeviceSize off = 0;
    if (use_ded) {
        uint32_t mtype = deye_vk_find_memory_type(d, req.memoryTypeBits, mem_req, mem_pref);
        if (mtype == UINT32_MAX) {
            d->vk.DestroyBuffer(d->device, out->buffer, NULL);
            memset(out, 0, sizeof(*out));
            return false;
        }
        VkMemoryDedicatedAllocateInfo dai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
            .buffer = out->buffer,
        };
        VkMemoryAllocateInfo ai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .pNext = &dai,
            .allocationSize = req.size,
            .memoryTypeIndex = mtype,
        };
        if (d->vk.AllocateMemory(d->device, &ai, NULL, &mem) != VK_SUCCESS) {
            d->vk.DestroyBuffer(d->device, out->buffer, NULL);
            memset(out, 0, sizeof(*out));
            return false;
        }
        out->memory = mem;
        out->dedicated = true;
    } else {
        if (!vk_slab_suballoc(ctx, &req, mem_req, mem_pref, persistent_slab, &mem, &off)) {
            d->vk.DestroyBuffer(d->device, out->buffer, NULL);
            memset(out, 0, sizeof(*out));
            return false;
        }
    }

    if (d->vk.BindBufferMemory(d->device, out->buffer, mem, off) != VK_SUCCESS) {
        deye_vk_destroy_buffer(d, out);
        return false;
    }

    if (host_visible && out->dedicated) {
        if (d->vk.MapMemory(d->device, out->memory, 0, size, 0, &out->mapped) != VK_SUCCESS) {
            deye_vk_destroy_buffer(d, out);
            return false;
        }
    }
    out->size = size;
    return true;
}

void deye_vk_destroy_buffer(DeyeVkDevice *d, DeyeVkBuffer *b) {
    if (!d || !b) return;
    if (b->mapped && b->memory) {
        d->vk.UnmapMemory(d->device, b->memory);
    }
    if (b->buffer) {
        d->vk.DestroyBuffer(d->device, b->buffer, NULL);
    }
    if (b->dedicated && b->memory) {
        d->vk.FreeMemory(d->device, b->memory, NULL);
    }
    memset(b, 0, sizeof(*b));
}

bool deye_vk_alloc_image(DeyeVkContext *ctx, const VkImageCreateInfo *ci_in, VkImageViewType view_type,
                         VkImageAspectFlags aspect, bool persistent_slab, bool dedicated,
                         bool exportable, DeyeVkImage *out) {
    memset(out, 0, sizeof(*out));
    out->export_fd = -1;
    if (!ctx || !ctx->dev || !ci_in) return false;
    DeyeVkDevice *d = ctx->dev;

    VkImageCreateInfo ci = *ci_in;
    VkExternalMemoryImageCreateInfo ext_ci = {
        .sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
        .pNext = ci.pNext,
    };
    VkExternalMemoryHandleTypeFlags handle_types = 0;
    if (exportable) {
#if defined(_WIN32)
        if (d->has_ext_mem_win32) handle_types = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_WIN32_BIT;
#else
        if (d->has_ext_mem_fd) handle_types = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT;
#endif
        if (handle_types != 0) {
            ext_ci.handleTypes = handle_types;
            ci.pNext = &ext_ci;
            dedicated = true;
        }
    }

    if (d->vk.CreateImage(d->device, &ci, NULL, &out->image) != VK_SUCCESS) return false;

    VkMemoryRequirements req;
    d->vk.GetImageMemoryRequirements(d->device, out->image, &req);

    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkDeviceSize off = 0;
    bool use_ded = dedicated || exportable || (req.size > (DEYE_VK_HEAP_SLAB_BYTES / 2u));

    if (use_ded) {
        uint32_t mtype = deye_vk_find_memory_type(d, req.memoryTypeBits,
                                                  VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
                                                  VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (mtype == UINT32_MAX) {
            d->vk.DestroyImage(d->device, out->image, NULL);
            memset(out, 0, sizeof(*out));
            out->export_fd = -1;
            return false;
        }
        VkMemoryDedicatedAllocateInfo dai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
            .image = out->image,
        };
        VkExportMemoryAllocateInfo emai = {
            .sType = VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,
            .pNext = &dai,
            .handleTypes = handle_types,
        };
        VkMemoryAllocateInfo ai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .pNext = (handle_types != 0) ? (const void *)&emai : (const void *)&dai,
            .allocationSize = req.size,
            .memoryTypeIndex = mtype,
        };
        if (d->vk.AllocateMemory(d->device, &ai, NULL, &mem) != VK_SUCCESS) {
            d->vk.DestroyImage(d->device, out->image, NULL);
            memset(out, 0, sizeof(*out));
            out->export_fd = -1;
            return false;
        }
        out->memory = mem;
        out->dedicated = true;
    } else {
        if (!vk_slab_suballoc(ctx, &req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
                              VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, persistent_slab, &mem, &off)) {
            d->vk.DestroyImage(d->device, out->image, NULL);
            memset(out, 0, sizeof(*out));
            out->export_fd = -1;
            return false;
        }
    }

    if (d->vk.BindImageMemory(d->device, out->image, mem, off) != VK_SUCCESS) {
        deye_vk_destroy_image(d, out);
        return false;
    }

    VkImageViewCreateInfo vci = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        .image = out->image,
        .viewType = view_type,
        .format = ci.format,
        .subresourceRange = {
            .aspectMask = aspect,
            .baseMipLevel = 0,
            .levelCount = ci.mipLevels,
            .baseArrayLayer = 0,
            .layerCount = ci.arrayLayers,
        },
    };
    if (d->vk.CreateImageView(d->device, &vci, NULL, &out->view) != VK_SUCCESS) {
        deye_vk_destroy_image(d, out);
        return false;
    }

    // Export OS external memory handle for zero-copy UI interop when supported.
    if (exportable && out->dedicated && out->memory && handle_types != 0) {
#if defined(_WIN32)
        if (d->vk.GetMemoryWin32HandleKHR) {
            VkMemoryGetWin32HandleInfoKHR gi = {
                .sType = VK_STRUCTURE_TYPE_MEMORY_GET_WIN32_HANDLE_INFO_KHR,
                .memory = out->memory,
                .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_WIN32_BIT,
            };
            void *h = NULL;
            if (d->vk.GetMemoryWin32HandleKHR(d->device, &gi, &h) == VK_SUCCESS) {
                out->export_win32_handle = (uint64_t)(uintptr_t)h;
            }
        }
#else
        if (d->vk.GetMemoryFdKHR) {
            VkMemoryGetFdInfoKHR gi = {
                .sType = VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR,
                .memory = out->memory,
                .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT,
            };
            int fd = -1;
            if (d->vk.GetMemoryFdKHR(d->device, &gi, &fd) == VK_SUCCESS) {
                out->export_fd = fd;
            }
        }
#endif
    }

    out->format = ci.format;
    out->layout = ci.initialLayout;
    out->aspect = aspect;
    out->width = ci.extent.width;
    out->height = ci.extent.height;
    out->depth = ci.extent.depth;
    out->mip_levels = ci.mipLevels;
    out->array_layers = ci.arrayLayers;
    out->samples = ci.samples;
    return true;
}

void deye_vk_destroy_image(DeyeVkDevice *d, DeyeVkImage *img) {
    if (!d || !img) return;
#if defined(_WIN32)
    if (img->export_win32_handle) {
        CloseHandle((HANDLE)(uintptr_t)img->export_win32_handle);
    }
#else
    // Empty images in a calloc'd context have export_fd == 0 and own no fd.
    if (img->image && img->export_fd >= 0) {
        close(img->export_fd);
    }
#endif
    if (img->view) d->vk.DestroyImageView(d->device, img->view, NULL);
    if (img->image) d->vk.DestroyImage(d->device, img->image, NULL);
    if (img->dedicated && img->memory) d->vk.FreeMemory(d->device, img->memory, NULL);
    memset(img, 0, sizeof(*img));
    img->export_fd = -1;
}

void deye_vk_transition_image(const DeyeVkDispatch *vk, VkCommandBuffer cmd, DeyeVkImage *img,
                              VkImageLayout new_layout, VkPipelineStageFlags2 dst_stage,
                              VkAccessFlags2 dst_access) {
    if (!img || !img->image) return;
    if (img->layout == new_layout && new_layout != VK_IMAGE_LAYOUT_GENERAL) return;

    VkPipelineStageFlags2 src_stage = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT;
    VkAccessFlags2 src_access = VK_ACCESS_2_MEMORY_WRITE_BIT;
    if (img->layout == VK_IMAGE_LAYOUT_UNDEFINED) {
        src_stage = VK_PIPELINE_STAGE_2_TOP_OF_PIPE_BIT;
        src_access = VK_ACCESS_2_NONE;
    } else if (img->layout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL) {
        src_stage = VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT;
        src_access = VK_ACCESS_2_TRANSFER_WRITE_BIT;
    } else if (img->layout == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL) {
        src_stage = VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT;
        src_access = VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT;
    } else if (img->layout == VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL ||
               img->layout == VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL) {
        src_stage = VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
        src_access = VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT;
    } else if (img->layout == VK_IMAGE_LAYOUT_GENERAL) {
        src_stage = VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
        src_access = VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT;
    } else if (img->layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL) {
        src_stage = VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
        src_access = VK_ACCESS_2_NONE;
    }

    VkImageMemoryBarrier2 imb = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
        .srcStageMask = src_stage,
        .srcAccessMask = src_access,
        .dstStageMask = dst_stage,
        .dstAccessMask = dst_access,
        .oldLayout = img->layout,
        .newLayout = new_layout,
        .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .image = img->image,
        .subresourceRange = {
            .aspectMask = img->aspect,
            .baseMipLevel = 0,
            .levelCount = img->mip_levels,
            .baseArrayLayer = 0,
            .layerCount = img->array_layers,
        },
    };
    VkDependencyInfo dep = {
        .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
        .imageMemoryBarrierCount = 1,
        .pImageMemoryBarriers = &imb,
    };
    vk->CmdPipelineBarrier2(cmd, &dep);
    img->layout = new_layout;
}

// -----------------------------------------------------------------------------
// SPIR-V Loader (Embedded C23 Header + Runtime Directory Fallback)
// -----------------------------------------------------------------------------

static VkShaderModule vk_load_shader(DeyeVkDevice *d, const char *name) {
    const DeyeVkSpirvEntry *emb = deye_vk_find_embedded_spirv(name);
    if (emb && emb->words && emb->byte_len >= 4u) {
        VkShaderModuleCreateInfo ci = {
            .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
            .codeSize = emb->byte_len,
            .pCode = emb->words,
        };
        VkShaderModule mod = VK_NULL_HANDLE;
        if (d->vk.CreateShaderModule(d->device, &ci, NULL, &mod) == VK_SUCCESS) {
            return mod;
        }
    }

    // Fallback: runtime .spv loading from DEADEYE_VK_SPIRV_DIR or <cache_dir>/spirv/<name>.spv.
    const char *env_dir = getenv("DEADEYE_VK_SPIRV_DIR");
    const char *base_dir = (env_dir && env_dir[0]) ? env_dir : d->spirv_dir;
    if (!base_dir || !base_dir[0]) return VK_NULL_HANDLE;

    char path[768];
    snprintf(path, sizeof(path), "%s/%s.spv", base_dir, name);
    FILE *fp = fopen(path, "rb");
    if (!fp) return VK_NULL_HANDLE;
    fseek(fp, 0, SEEK_END);
    long fsz = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    if (fsz <= 0 || (fsz & 3L) != 0) {
        fclose(fp);
        return VK_NULL_HANDLE;
    }
    uint32_t *buf = (uint32_t *)malloc((size_t)fsz);
    if (!buf) {
        fclose(fp);
        return VK_NULL_HANDLE;
    }
    size_t got = fread(buf, 1, (size_t)fsz, fp);
    fclose(fp);
    VkShaderModule mod = VK_NULL_HANDLE;
    if (got == (size_t)fsz) {
        VkShaderModuleCreateInfo ci = {
            .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
            .codeSize = (size_t)fsz,
            .pCode = buf,
        };
        (void)d->vk.CreateShaderModule(d->device, &ci, NULL, &mod);
    }
    free(buf);
    return mod;
}

// -----------------------------------------------------------------------------
// Pipeline Builders (Vulkan 1.3 Dynamic Rendering + Pipeline Cache)
// -----------------------------------------------------------------------------

typedef enum {
    VK_BLEND_NONE = 0,
    VK_BLEND_ALPHA,
    VK_BLEND_ADDITIVE,
    VK_BLEND_PREMUL,
} DeyeVkBlendMode;

static VkPipelineColorBlendAttachmentState vk_blend_att(DeyeVkBlendMode mode) {
    VkPipelineColorBlendAttachmentState a = {
        .colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                          VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT,
    };
    if (mode == VK_BLEND_NONE) return a;
    a.blendEnable = VK_TRUE;
    a.colorBlendOp = VK_BLEND_OP_ADD;
    a.alphaBlendOp = VK_BLEND_OP_ADD;
    if (mode == VK_BLEND_ALPHA) {
        a.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
        a.dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
        a.srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
        a.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    } else if (mode == VK_BLEND_ADDITIVE) {
        a.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
        a.dstColorBlendFactor = VK_BLEND_FACTOR_ONE;
        a.srcAlphaBlendFactor = VK_BLEND_FACTOR_ZERO;
        a.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
    } else {
        a.srcColorBlendFactor = VK_BLEND_FACTOR_ONE;
        a.dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
        a.srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
        a.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    }
    return a;
}

static VkPipeline vk_make_gfx_pipe(DeyeVkDevice *d, VkPipelineLayout layout,
                                   const char *vs_name, const char *fs_name,
                                   VkFormat color0, VkFormat color1, VkFormat depth_fmt,
                                   VkSampleCountFlagBits samples, bool a2c, DeyeVkBlendMode blend) {
    VkShaderModule vs = vk_load_shader(d, vs_name);
    if (!vs) return VK_NULL_HANDLE;
    VkShaderModule fs = fs_name ? vk_load_shader(d, fs_name) : VK_NULL_HANDLE;
    if (fs_name && !fs) {
        d->vk.DestroyShaderModule(d->device, vs, NULL);
        return VK_NULL_HANDLE;
    }

    VkPipelineShaderStageCreateInfo stages[2] = {
        {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            .stage = VK_SHADER_STAGE_VERTEX_BIT,
            .module = vs,
            .pName = "main",
        },
        {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
            .module = fs,
            .pName = "main",
        },
    };

    VkPipelineVertexInputStateCreateInfo vi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
    };
    VkPipelineInputAssemblyStateCreateInfo ia = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
    };
    VkPipelineViewportStateCreateInfo vp = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1,
        .scissorCount = 1,
    };
    VkPipelineRasterizationStateCreateInfo rs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        .polygonMode = VK_POLYGON_MODE_FILL,
        .cullMode = VK_CULL_MODE_BACK_BIT,
        .frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE,
        .lineWidth = 1.0f,
    };
    VkPipelineMultisampleStateCreateInfo ms = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = samples,
        .alphaToCoverageEnable = a2c ? VK_TRUE : VK_FALSE,
    };
    VkPipelineDepthStencilStateCreateInfo ds = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        .depthTestEnable = (depth_fmt != VK_FORMAT_UNDEFINED) ? VK_TRUE : VK_FALSE,
        .depthWriteEnable = (depth_fmt != VK_FORMAT_UNDEFINED) ? VK_TRUE : VK_FALSE,
        .depthCompareOp = VK_COMPARE_OP_GREATER_OR_EQUAL,
    };

    VkFormat color_fmts[2];
    VkPipelineColorBlendAttachmentState color_atts[2];
    uint32_t color_count = 0;
    if (color0 != VK_FORMAT_UNDEFINED) {
        color_fmts[color_count] = color0;
        color_atts[color_count] = vk_blend_att(blend);
        color_count++;
    }
    if (color1 != VK_FORMAT_UNDEFINED) {
        color_fmts[color_count] = color1;
        color_atts[color_count] = vk_blend_att(VK_BLEND_NONE);
        color_count++;
    }

    VkPipelineColorBlendStateCreateInfo cb = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = color_count,
        .pAttachments = color_atts,
    };

    const VkDynamicState dyn_states[] = {
        VK_DYNAMIC_STATE_VIEWPORT,
        VK_DYNAMIC_STATE_SCISSOR,
        VK_DYNAMIC_STATE_CULL_MODE,
        VK_DYNAMIC_STATE_FRONT_FACE,
        VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE,
        VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE,
        VK_DYNAMIC_STATE_DEPTH_COMPARE_OP,
    };
    VkPipelineDynamicStateCreateInfo dyn = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = (uint32_t)(sizeof(dyn_states) / sizeof(dyn_states[0])),
        .pDynamicStates = dyn_states,
    };

    VkPipelineRenderingCreateInfo rend = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
        .colorAttachmentCount = color_count,
        .pColorAttachmentFormats = color_count ? color_fmts : NULL,
        .depthAttachmentFormat = depth_fmt,
    };

    VkGraphicsPipelineCreateInfo pci = {
        .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        .pNext = &rend,
        .stageCount = fs ? 2u : 1u,
        .pStages = stages,
        .pVertexInputState = &vi,
        .pInputAssemblyState = &ia,
        .pViewportState = &vp,
        .pRasterizationState = &rs,
        .pMultisampleState = &ms,
        .pDepthStencilState = &ds,
        .pColorBlendState = &cb,
        .pDynamicState = &dyn,
        .layout = layout,
    };

    VkPipeline pipe = VK_NULL_HANDLE;
    if (d->vk.CreateGraphicsPipelines(d->device, d->pipeline_cache, 1, &pci, NULL, &pipe) == VK_SUCCESS) {
        d->pipeline_count++;
    }
    d->vk.DestroyShaderModule(d->device, vs, NULL);
    if (fs) d->vk.DestroyShaderModule(d->device, fs, NULL);
    return pipe;
}

static VkPipeline vk_make_comp_pipe(DeyeVkDevice *d, VkPipelineLayout layout, const char *cs_name) {
    VkShaderModule cs = vk_load_shader(d, cs_name);
    if (!cs) return VK_NULL_HANDLE;
    VkComputePipelineCreateInfo pci = {
        .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
        .stage = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            .stage = VK_SHADER_STAGE_COMPUTE_BIT,
            .module = cs,
            .pName = "main",
        },
        .layout = layout,
    };
    VkPipeline pipe = VK_NULL_HANDLE;
    if (d->vk.CreateComputePipelines(d->device, d->pipeline_cache, 1, &pci, NULL, &pipe) == VK_SUCCESS) {
        d->pipeline_count++;
    }
    d->vk.DestroyShaderModule(d->device, cs, NULL);
    return pipe;
}

// -----------------------------------------------------------------------------
// Descriptor Set Layouts, Samplers, Pipeline Cache & Shared Device Init
// -----------------------------------------------------------------------------

static bool vk_init_samplers_and_layouts(DeyeVkDevice *d) {
    const float max_aniso = d->props.limits.maxSamplerAnisotropy;
    const float anisos[3] = {4.0f, 8.0f, 16.0f};
    for (int i = 0; i < 3; i++) {
        float a = (anisos[i] <= max_aniso) ? anisos[i] : max_aniso;
        VkSamplerCreateInfo sci = {
            .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = VK_FILTER_LINEAR,
            .minFilter = VK_FILTER_LINEAR,
            .mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR,
            .addressModeU = VK_SAMPLER_ADDRESS_MODE_REPEAT,
            .addressModeV = VK_SAMPLER_ADDRESS_MODE_REPEAT,
            .addressModeW = VK_SAMPLER_ADDRESS_MODE_REPEAT,
            .anisotropyEnable = (a > 1.0f) ? VK_TRUE : VK_FALSE,
            .maxAnisotropy = a,
            .maxLod = VK_LOD_CLAMP_NONE,
        };
        if (d->vk.CreateSampler(d->device, &sci, NULL, &d->samplers[i]) != VK_SUCCESS) return false;
    }
    // [3] clamp linear, [4] repeat linear
    {
        VkSamplerCreateInfo sci = {
            .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = VK_FILTER_LINEAR,
            .minFilter = VK_FILTER_LINEAR,
            .mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR,
            .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .maxLod = VK_LOD_CLAMP_NONE,
        };
        if (d->vk.CreateSampler(d->device, &sci, NULL, &d->samplers[3]) != VK_SUCCESS) return false;
        sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_REPEAT;
        sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_REPEAT;
        sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_REPEAT;
        if (d->vk.CreateSampler(d->device, &sci, NULL, &d->samplers[4]) != VK_SUCCESS) return false;
    }
    // [5] shadow compare (PCF <=)
    {
        VkSamplerCreateInfo sci = {
            .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = VK_FILTER_LINEAR,
            .minFilter = VK_FILTER_LINEAR,
            .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST,
            .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .compareEnable = VK_TRUE,
            .compareOp = VK_COMPARE_OP_LESS_OR_EQUAL,
            .maxLod = 0.0f,
        };
        if (d->vk.CreateSampler(d->device, &sci, NULL, &d->samplers[5]) != VK_SUCCESS) return false;
    }

    // Set 0: Bindless 2D textures + parallax cubemaps + 5 regular samplers + 1 shadow compare sampler.
    {
        const VkDescriptorSetLayoutBinding b[4] = {
            {0, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, d->max_bindless_2d, VK_SHADER_STAGE_ALL, NULL},
            {1, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, d->max_bindless_cubes, VK_SHADER_STAGE_ALL, NULL},
            {2, VK_DESCRIPTOR_TYPE_SAMPLER, 5, VK_SHADER_STAGE_ALL, &d->samplers[0]},
            {3, VK_DESCRIPTOR_TYPE_SAMPLER, 1, VK_SHADER_STAGE_ALL, &d->samplers[5]},
        };
        const VkDescriptorBindingFlags bf[4] = {
            VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT | VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT,
            VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT | VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT,
            0,
            0,
        };
        VkDescriptorSetLayoutBindingFlagsCreateInfo bfci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO,
            .bindingCount = 4,
            .pBindingFlags = bf,
        };
        VkDescriptorSetLayoutCreateInfo lci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .pNext = &bfci,
            .flags = VK_DESCRIPTOR_SET_LAYOUT_CREATE_UPDATE_AFTER_BIND_POOL_BIT,
            .bindingCount = 4,
            .pBindings = b,
        };
        if (d->vk.CreateDescriptorSetLayout(d->device, &lci, NULL, &d->bindless_set_layout) != VK_SUCCESS) return false;
    }

    // Set 1 (World / Prepass / Sky / Transparent): 17 bindings
    {
        VkDescriptorSetLayoutBinding b[17];
        b[0] = (VkDescriptorSetLayoutBinding){0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_ALL_GRAPHICS, NULL};
        for (uint32_t i = 1; i <= 7; i++) {
            b[i] = (VkDescriptorSetLayoutBinding){i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_ALL_GRAPHICS, NULL};
        }
        for (uint32_t i = 8; i <= 16; i++) {
            b[i] = (VkDescriptorSetLayoutBinding){i, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL};
        }
        VkDescriptorSetLayoutCreateInfo lci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = 17,
            .pBindings = b,
        };
        if (d->vk.CreateDescriptorSetLayout(d->device, &lci, NULL, &d->world_set_layout) != VK_SUCCESS) return false;
    }

    // Set 1 (Actors / Props / Viewmodel / Trails / Glows / Fire): 14 bindings
    {
        const VkDescriptorSetLayoutBinding b[14] = {
            {0,  VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_ALL_GRAPHICS, NULL},
            {1,  VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_ALL_GRAPHICS, NULL},
            {2,  VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_ALL_GRAPHICS, NULL},
            {3,  VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_ALL_GRAPHICS, NULL},
            {4,  VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_ALL_GRAPHICS, NULL},
            {5,  VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {6,  VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {7,  VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {8,  VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  9, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {9,  VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {10, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {11, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {12, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {13, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
        };
        VkDescriptorSetLayoutCreateInfo lci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = 14,
            .pBindings = b,
        };
        if (d->vk.CreateDescriptorSetLayout(d->device, &lci, NULL, &d->actor_set_layout) != VK_SUCCESS) return false;
    }

    // Set 1 (FX Resolve / GTAO / Smoke): 8 bindings
    {
        const VkDescriptorSetLayoutBinding b[8] = {
            {0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_ALL, NULL},
            {1, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_ALL, NULL},
            {2, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_ALL, NULL},
            {3, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  1, VK_SHADER_STAGE_COMPUTE_BIT, NULL},
            {4, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  1, VK_SHADER_STAGE_COMPUTE_BIT, NULL},
            {5, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {6, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  4, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {7, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  4, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
        };
        VkDescriptorSetLayoutCreateInfo lci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = 8,
            .pBindings = b,
        };
        if (d->vk.CreateDescriptorSetLayout(d->device, &lci, NULL, &d->fx_set_layout) != VK_SUCCESS) return false;
    }

    // Set 1 (Post Luma / Reduce / Bloom / Present): 7 bindings
    {
        const VkDescriptorSetLayoutBinding b[7] = {
            {0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_ALL, NULL},
            {1, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_ALL, NULL},
            {2, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_ALL, NULL},
            {3, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_ALL, NULL},
            {4, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {5, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
            {6, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  1, VK_SHADER_STAGE_COMPUTE_BIT, NULL},
        };
        VkDescriptorSetLayoutCreateInfo lci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = 7,
            .pBindings = b,
        };
        if (d->vk.CreateDescriptorSetLayout(d->device, &lci, NULL, &d->post_set_layout) != VK_SUCCESS) return false;
    }

    VkPushConstantRange pcr = {
        .stageFlags = VK_SHADER_STAGE_ALL,
        .offset = 0,
        .size = sizeof(DeyeVkPushConst),
    };
    const VkDescriptorSetLayout sets_w[2] = {d->bindless_set_layout, d->world_set_layout};
    const VkDescriptorSetLayout sets_a[2] = {d->bindless_set_layout, d->actor_set_layout};
    const VkDescriptorSetLayout sets_f[2] = {d->bindless_set_layout, d->fx_set_layout};
    const VkDescriptorSetLayout sets_p[2] = {d->bindless_set_layout, d->post_set_layout};

    VkPipelineLayoutCreateInfo plci = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = 2,
        .pushConstantRangeCount = 1,
        .pPushConstantRanges = &pcr,
    };
    plci.pSetLayouts = sets_w;
    if (d->vk.CreatePipelineLayout(d->device, &plci, NULL, &d->world_pipe_layout) != VK_SUCCESS) return false;
    plci.pSetLayouts = sets_a;
    if (d->vk.CreatePipelineLayout(d->device, &plci, NULL, &d->actor_pipe_layout) != VK_SUCCESS) return false;
    plci.pSetLayouts = sets_f;
    if (d->vk.CreatePipelineLayout(d->device, &plci, NULL, &d->fx_pipe_layout) != VK_SUCCESS) return false;
    plci.pSetLayouts = sets_p;
    if (d->vk.CreatePipelineLayout(d->device, &plci, NULL, &d->post_pipe_layout) != VK_SUCCESS) return false;
    return true;
}

static void vk_load_pipeline_cache(DeyeVkDevice *d) {
    void *init_data = NULL;
    size_t init_len = 0;
    if (d->cache_path[0]) {
        FILE *fp = fopen(d->cache_path, "rb");
        if (fp) {
            fseek(fp, 0, SEEK_END);
            long sz = ftell(fp);
            fseek(fp, 0, SEEK_SET);
            if (sz > 16) {
                init_data = malloc((size_t)sz);
                if (init_data && fread(init_data, 1, (size_t)sz, fp) == (size_t)sz) {
                    init_len = (size_t)sz;
                    d->archive_hit = true;
                } else {
                    free(init_data);
                    init_data = NULL;
                }
            }
            fclose(fp);
        }
    }
    VkPipelineCacheCreateInfo pcci = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO,
        .initialDataSize = init_len,
        .pInitialData = init_data,
    };
    (void)d->vk.CreatePipelineCache(d->device, &pcci, NULL, &d->pipeline_cache);
    free(init_data);
}

static void vk_save_pipeline_cache(DeyeVkDevice *d) {
    if (!d || !d->pipeline_cache || !d->cache_path[0]) return;
    size_t sz = 0;
    if (d->vk.GetPipelineCacheData(d->device, d->pipeline_cache, &sz, NULL) != VK_SUCCESS || sz == 0) return;
    void *buf = malloc(sz);
    if (!buf) return;
    if (d->vk.GetPipelineCacheData(d->device, d->pipeline_cache, &sz, buf) == VK_SUCCESS) {
        FILE *fp = fopen(d->cache_path, "wb");
        if (fp) {
            (void)fwrite(buf, 1, sz, fp);
            fclose(fp);
        }
    }
    free(buf);
}

static void vk_build_all_pipelines(DeyeVkDevice *d) {
    const VkFormat HDR   = VK_FORMAT_R16G16B16A16_SFLOAT;
    const VkFormat DEPTH = VK_FORMAT_D32_SFLOAT;
    const VkFormat NORM  = VK_FORMAT_R8G8B8A8_UNORM;
    const VkFormat OUT   = VK_FORMAT_B8G8R8A8_SRGB;

    for (int m = 0; m < 2; m++) {
        VkSampleCountFlagBits sc = (m == 0) ? VK_SAMPLE_COUNT_1_BIT : VK_SAMPLE_COUNT_4_BIT;
        d->sky_pipe[m] = vk_make_gfx_pipe(d, d->world_pipe_layout, "sky.vert", "sky.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->sky_blit_pipe[m] = vk_make_gfx_pipe(d, d->world_pipe_layout, "sky.vert", "sky_blit.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);

        d->prepass_pipe[m][0][0] = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "prepass_opaque.frag", NORM, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->prepass_pipe[m][1][0] = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "prepass_mask.frag", NORM, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->prepass_pipe[m][1][1] = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "prepass_mask.frag", NORM, VK_FORMAT_UNDEFINED, DEPTH, sc, (m == 1), VK_BLEND_NONE);
        d->prepass_pipe[m][0][1] = d->prepass_pipe[m][0][0];

        d->map_pipe[m][0] = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "map_opaque.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->map_pipe[m][1] = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "map_mask.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->map_pipe[m][2] = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "map_blend.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_ALPHA);
        d->map_pipe[m][3] = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "map_blend.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_ADDITIVE);

        d->player_pipe[m] = vk_make_gfx_pipe(d, d->actor_pipe_layout, "player.vert", "player.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->player_ground_pipe[m] = vk_make_gfx_pipe(d, d->actor_pipe_layout, "player_ground.vert", "player_ground.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_ALPHA);
        d->prop_pipe[m] = vk_make_gfx_pipe(d, d->actor_pipe_layout, "prop.vert", "prop.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->viewmodel_pipe[m] = vk_make_gfx_pipe(d, d->actor_pipe_layout, "viewmodel.vert", "viewmodel.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_NONE);
        d->trail_pipe[m] = vk_make_gfx_pipe(d, d->actor_pipe_layout, "trail.vert", "trail.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_ALPHA);
        d->glow_pipe[m] = vk_make_gfx_pipe(d, d->actor_pipe_layout, "glow.vert", "glow.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_ADDITIVE);
        d->replay_pipe[m] = vk_make_gfx_pipe(d, d->actor_pipe_layout, "replay.vert", "replay.frag", HDR, VK_FORMAT_UNDEFINED, DEPTH, sc, false, VK_BLEND_PREMUL);
    }

    d->water_pipe = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "water.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_ALPHA);
    d->glass_pipe = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "glass.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_ALPHA);
    d->effects_pipe = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "effects.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_ALPHA);
    d->effects_additive_pipe = vk_make_gfx_pipe(d, d->world_pipe_layout, "map.vert", "effects.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_ADDITIVE);

    d->trail_depth_pipe = vk_make_gfx_pipe(d, d->actor_pipe_layout, "trail.vert", "trail_dt.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_ALPHA);
    d->xray_pipe = vk_make_gfx_pipe(d, d->actor_pipe_layout, "trail.vert", "trail_xray.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_ALPHA);
    d->fire_patch_pipe = vk_make_gfx_pipe(d, d->actor_pipe_layout, "fire_patch.vert", "fire_patch.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_PREMUL);
    d->fire_sprite_pipe = vk_make_gfx_pipe(d, d->actor_pipe_layout, "fire_sprite.vert", "fire_sprite.frag", HDR, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_PREMUL);

    d->shadow_player_pipe = vk_make_gfx_pipe(d, d->actor_pipe_layout, "shadow_player.vert", NULL, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, DEPTH, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_NONE);
    d->shadow_prop_pipe = vk_make_gfx_pipe(d, d->actor_pipe_layout, "shadow_prop.vert", NULL, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, DEPTH, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_NONE);

    d->resolve_msaa4_pipe = vk_make_comp_pipe(d, d->fx_pipe_layout, "resolve_msaa4.comp");
    d->resolve_depth_msaa4_pipe = vk_make_comp_pipe(d, d->fx_pipe_layout, "resolve_depth_msaa4.comp");
    d->resolve_1x_pipe = vk_make_comp_pipe(d, d->fx_pipe_layout, "resolve_1x.comp");
    d->resolve_depth_1x_pipe = vk_make_comp_pipe(d, d->fx_pipe_layout, "resolve_depth_1x.comp");
    d->gtao_main_pipe = vk_make_comp_pipe(d, d->fx_pipe_layout, "gtao_main.comp");
    d->gtao_denoise_pipe = vk_make_comp_pipe(d, d->fx_pipe_layout, "gtao_denoise.comp");

    d->smoke_single_pipe = vk_make_gfx_pipe(d, d->fx_pipe_layout, "smoke.vert", "smoke_single.frag", HDR, VK_FORMAT_R32_SFLOAT, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_NONE);
    d->smoke_multi_pipe = vk_make_gfx_pipe(d, d->fx_pipe_layout, "smoke.vert", "smoke_multi.frag", HDR, VK_FORMAT_R32_SFLOAT, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_NONE);

    d->post_luminance_pipe = vk_make_comp_pipe(d, d->post_pipe_layout, "post_luma.comp");
    d->post_reduce_pipe = vk_make_comp_pipe(d, d->post_pipe_layout, "post_reduce.comp");
    d->post_threshold_pipe = vk_make_comp_pipe(d, d->post_pipe_layout, "post_threshold.comp");
    d->post_blur_pipe = vk_make_comp_pipe(d, d->post_pipe_layout, "post_blur.comp");
    d->post_copy_pipe = vk_make_comp_pipe(d, d->post_pipe_layout, "post_copy.comp");
    d->post_combine_pipe = vk_make_comp_pipe(d, d->post_pipe_layout, "post_combine.comp");
    d->post_present_pipe = vk_make_gfx_pipe(d, d->post_pipe_layout, "post.vert", "post_present.frag", OUT, VK_FORMAT_UNDEFINED, VK_FORMAT_UNDEFINED, VK_SAMPLE_COUNT_1_BIT, false, VK_BLEND_NONE);
}

static bool vk_has_ext(const VkExtensionProperties *exts, uint32_t count, const char *name) {
    for (uint32_t i = 0; i < count; i++) {
        if (strcmp(exts[i].extensionName, name) == 0) return true;
    }
    return false;
}

static DeyeVkDevice *vk_create_shared_device(const char *cache_dir, size_t cache_dir_len) {
    DeyeVkDevice *d = (DeyeVkDevice *)calloc(1, sizeof(DeyeVkDevice));
    if (!d) return NULL;
    if (!vk_load_library(&d->vk)) {
        free(d);
        return NULL;
    }

    uint32_t api_ver = VK_API_VERSION_1_0;
    if (d->vk.EnumerateInstanceVersion) {
        (void)d->vk.EnumerateInstanceVersion(&api_ver);
    }
    if (api_ver < VK_API_VERSION_1_3) {
        free(d);
        return NULL;
    }

    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "Deadeye",
        .applicationVersion = 1,
        .pEngineName = "DeadeyeVK13",
        .engineVersion = 1,
        .apiVersion = VK_API_VERSION_1_3,
    };
    VkInstanceCreateInfo ici = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
    };
    if (d->vk.CreateInstance(&ici, NULL, &d->instance) != VK_SUCCESS) {
        free(d);
        return NULL;
    }
    if (!vk_load_instance_procs(&d->vk, d->instance)) {
        free(d);
        return NULL;
    }

    uint32_t gpu_count = 0;
    (void)d->vk.EnumeratePhysicalDevices(d->instance, &gpu_count, NULL);
    if (gpu_count == 0) {
        d->vk.DestroyInstance(d->instance, NULL);
        free(d);
        return NULL;
    }
    if (gpu_count > 16u) gpu_count = 16u;
    VkPhysicalDevice gpus[16];
    (void)d->vk.EnumeratePhysicalDevices(d->instance, &gpu_count, gpus);

    // Score physical devices: prefer Vulkan 1.3 discrete Nvidia/AMD GPUs with BCn + bindless.
    int best_score = -1;
    VkPhysicalDevice best_gpu = VK_NULL_HANDLE;
    VkPhysicalDeviceVulkan12Features best_f12;
    VkPhysicalDeviceVulkan13Features best_f13;
    VkPhysicalDeviceFeatures2 best_f2;
    memset(&best_f12, 0, sizeof(best_f12));
    memset(&best_f13, 0, sizeof(best_f13));
    memset(&best_f2, 0, sizeof(best_f2));

    for (uint32_t i = 0; i < gpu_count; i++) {
        VkPhysicalDeviceProperties props;
        d->vk.GetPhysicalDeviceProperties(gpus[i], &props);
        if (props.apiVersion < VK_API_VERSION_1_3) continue;

        VkPhysicalDeviceVulkan13Features f13 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES};
        VkPhysicalDeviceVulkan12Features f12 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, .pNext = &f13};
        VkPhysicalDeviceFeatures2 f2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &f12};
        d->vk.GetPhysicalDeviceFeatures2(gpus[i], &f2);

        if (!f13.dynamicRendering || !f13.synchronization2 || !f12.timelineSemaphore ||
            !f12.descriptorIndexing || !f12.shaderSampledImageArrayNonUniformIndexing ||
            !f12.descriptorBindingPartiallyBound || !f12.descriptorBindingSampledImageUpdateAfterBind ||
            !f2.features.textureCompressionBC || !f2.features.imageCubeArray) {
            continue;
        }

        int score = 100;
        if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) score += 10000;
        else if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU) score += 1000;
        if (props.vendorID == 0x10DEu) score += 2000; // Nvidia
        else if (props.vendorID == 0x1002u) score += 1500; // AMD
        if (f12.drawIndirectCount) score += 200;
        if (score > best_score) {
            best_score = score;
            best_gpu = gpus[i];
            best_f2 = f2;
            best_f12 = f12;
            best_f13 = f13;
        }
    }

    if (!best_gpu) {
        d->vk.DestroyInstance(d->instance, NULL);
        free(d);
        return NULL;
    }

    d->phys = best_gpu;
    d->vk.GetPhysicalDeviceProperties(d->phys, &d->props);
    d->vk.GetPhysicalDeviceMemoryProperties(d->phys, &d->mem_props);

    // Discover queue families (graphics+compute+transfer, plus optional async compute & transfer).
    uint32_t qf_count = 0;
    d->vk.GetPhysicalDeviceQueueFamilyProperties(d->phys, &qf_count, NULL);
    if (qf_count > 32u) qf_count = 32u;
    VkQueueFamilyProperties qfp[32];
    d->vk.GetPhysicalDeviceQueueFamilyProperties(d->phys, &qf_count, qfp);

    d->gfx_family = UINT32_MAX;
    d->compute_family = UINT32_MAX;
    d->transfer_family = UINT32_MAX;
    for (uint32_t i = 0; i < qf_count; i++) {
        if ((qfp[i].queueFlags & (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT)) == (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT)) {
            if (d->gfx_family == UINT32_MAX) d->gfx_family = i;
        }
        if ((qfp[i].queueFlags & VK_QUEUE_COMPUTE_BIT) && !(qfp[i].queueFlags & VK_QUEUE_GRAPHICS_BIT)) {
            if (d->compute_family == UINT32_MAX) d->compute_family = i;
        }
        if ((qfp[i].queueFlags & VK_QUEUE_TRANSFER_BIT) &&
            !(qfp[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) &&
            !(qfp[i].queueFlags & VK_QUEUE_COMPUTE_BIT)) {
            if (d->transfer_family == UINT32_MAX) d->transfer_family = i;
        }
    }
    if (d->gfx_family == UINT32_MAX) {
        d->vk.DestroyInstance(d->instance, NULL);
        free(d);
        return NULL;
    }
    d->has_async_compute = (d->compute_family != UINT32_MAX);
    d->has_dedicated_transfer = (d->transfer_family != UINT32_MAX);
    if (!d->has_async_compute) d->compute_family = d->gfx_family;
    if (!d->has_dedicated_transfer) d->transfer_family = d->gfx_family;

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qcis[3];
    uint32_t qci_count = 0;
    qcis[qci_count++] = (VkDeviceQueueCreateInfo){
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = d->gfx_family,
        .queueCount = 1,
        .pQueuePriorities = &prio,
    };
    if (d->has_async_compute) {
        qcis[qci_count++] = (VkDeviceQueueCreateInfo){
            .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = d->compute_family,
            .queueCount = 1,
            .pQueuePriorities = &prio,
        };
    }
    if (d->has_dedicated_transfer && d->transfer_family != d->compute_family) {
        qcis[qci_count++] = (VkDeviceQueueCreateInfo){
            .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = d->transfer_family,
            .queueCount = 1,
            .pQueuePriorities = &prio,
        };
    }

    // Check optional OS external memory extensions.
    uint32_t ext_count = 0;
    (void)d->vk.EnumerateDeviceExtensionProperties(d->phys, NULL, &ext_count, NULL);
    VkExtensionProperties *exts = ext_count ? (VkExtensionProperties *)malloc(ext_count * sizeof(VkExtensionProperties)) : NULL;
    if (exts) (void)d->vk.EnumerateDeviceExtensionProperties(d->phys, NULL, &ext_count, exts);

    const char *enabled_exts[4];
    uint32_t enabled_ext_count = 0;
#if defined(_WIN32)
    if (exts && vk_has_ext(exts, ext_count, "VK_KHR_external_memory_win32")) {
        enabled_exts[enabled_ext_count++] = "VK_KHR_external_memory_win32";
        d->has_ext_mem_win32 = true;
    }
#else
    if (exts && vk_has_ext(exts, ext_count, "VK_KHR_external_memory_fd")) {
        enabled_exts[enabled_ext_count++] = "VK_KHR_external_memory_fd";
        d->has_ext_mem_fd = true;
    }
#endif
    free(exts);

    // Enable required Vulkan 1.3 + 1.2 + core features cleanly.
    VkPhysicalDeviceVulkan13Features en13 = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
        .synchronization2 = VK_TRUE,
        .dynamicRendering = VK_TRUE,
        .maintenance4 = best_f13.maintenance4,
    };
    VkPhysicalDeviceVulkan12Features en12 = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
        .pNext = &en13,
        .drawIndirectCount = best_f12.drawIndirectCount,
        .descriptorIndexing = VK_TRUE,
        .shaderSampledImageArrayNonUniformIndexing = VK_TRUE,
        .descriptorBindingSampledImageUpdateAfterBind = VK_TRUE,
        .descriptorBindingPartiallyBound = VK_TRUE,
        .runtimeDescriptorArray = best_f12.runtimeDescriptorArray,
        .timelineSemaphore = VK_TRUE,
        .scalarBlockLayout = best_f12.scalarBlockLayout,
    };
    VkPhysicalDeviceFeatures2 en2 = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
        .pNext = &en12,
        .features = {
            .fullDrawIndexUint32 = best_f2.features.fullDrawIndexUint32,
            .imageCubeArray = VK_TRUE,
            .independentBlend = best_f2.features.independentBlend,
            .multiDrawIndirect = best_f2.features.multiDrawIndirect,
            .drawIndirectFirstInstance = best_f2.features.drawIndirectFirstInstance,
            .samplerAnisotropy = best_f2.features.samplerAnisotropy,
            .textureCompressionBC = VK_TRUE,
            .shaderSampledImageArrayDynamicIndexing = best_f2.features.shaderSampledImageArrayDynamicIndexing,
        },
    };
    d->has_draw_indirect_count = (best_f12.drawIndirectCount == VK_TRUE);

    VkDeviceCreateInfo dci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .pNext = &en2,
        .queueCreateInfoCount = qci_count,
        .pQueueCreateInfos = qcis,
        .enabledExtensionCount = enabled_ext_count,
        .ppEnabledExtensionNames = enabled_exts,
    };
    if (d->vk.CreateDevice(d->phys, &dci, NULL, &d->device) != VK_SUCCESS) {
        d->vk.DestroyInstance(d->instance, NULL);
        free(d);
        return NULL;
    }
    if (!vk_load_device_procs(&d->vk, d->device)) {
        d->vk.DestroyDevice(d->device, NULL);
        d->vk.DestroyInstance(d->instance, NULL);
        free(d);
        return NULL;
    }

    d->vk.GetDeviceQueue(d->device, d->gfx_family, 0, &d->gfx_queue);
    d->vk.GetDeviceQueue(d->device, d->compute_family, 0, &d->compute_queue);
    d->vk.GetDeviceQueue(d->device, d->transfer_family, 0, &d->transfer_queue);

    d->max_bindless_2d = DEYE_VK_MAX_BINDLESS_2D;
    if (d->props.limits.maxDescriptorSetSampledImages > 128u &&
        d->props.limits.maxDescriptorSetSampledImages - 128u < d->max_bindless_2d) {
        d->max_bindless_2d = d->props.limits.maxDescriptorSetSampledImages - 128u;
    }
    d->max_bindless_cubes = DEYE_VK_MAX_PARALLAX_CUBES;

    if (cache_dir && cache_dir_len > 0 && cache_dir_len < 440u) {
        char dir[448];
        memcpy(dir, cache_dir, cache_dir_len);
        dir[cache_dir_len] = '\0';
        (void)DEYE_MKDIR(dir);
        snprintf(d->cache_path, sizeof(d->cache_path), "%s/deadeye-vk-v1.cache", dir);
        snprintf(d->spirv_dir, sizeof(d->spirv_dir), "%s/spirv", dir);
    }

    vk_load_pipeline_cache(d);
    if (!vk_init_samplers_and_layouts(d)) {
        d->vk.DestroyDevice(d->device, NULL);
        d->vk.DestroyInstance(d->instance, NULL);
        free(d);
        return NULL;
    }
    vk_build_all_pipelines(d);
    vk_save_pipeline_cache(d);
    return d;
}

static DeyeVkDevice *vk_shared_device(const char *cache_dir, size_t cache_dir_len) {
    if (!g_shared_dev) {
        g_shared_dev = vk_create_shared_device(cache_dir, cache_dir_len);
    }
    return g_shared_dev;
}

// -----------------------------------------------------------------------------
// Quality Flags & Target Allocation
// -----------------------------------------------------------------------------

uint32_t deye_vk_quality_shader_flags(uint32_t quality) {
    switch (quality) {
        case DEYE_M3_QUALITY_LOW:
            return 0u;
        case DEYE_M3_QUALITY_MEDIUM:
            return DEYE_M3_Q_AO | DEYE_M3_Q_SPECULAR_AO | DEYE_M3_Q_FOLIAGE_SSS |
                   DEYE_M3_Q_WETNESS | DEYE_M3_Q_WATER | DEYE_M3_Q_GLASS |
                   DEYE_M3_Q_PARALLAX | DEYE_M3_Q_INDOOR_CUBEMAPS | DEYE_M3_Q_DETAIL_TEX;
        case DEYE_M3_QUALITY_HIGH:
            return DEYE_M3_Q_AO | DEYE_M3_Q_SPECULAR_AO | DEYE_M3_Q_FOLIAGE_SSS |
                   DEYE_M3_Q_WETNESS | DEYE_M3_Q_WATER | DEYE_M3_Q_GLASS |
                   DEYE_M3_Q_A2C | DEYE_M3_Q_PARALLAX | DEYE_M3_Q_INDOOR_CUBEMAPS |
                   DEYE_M3_Q_INDOOR_LIGHTS | DEYE_M3_Q_DETAIL_TEX;
        default:
            return DEYE_M3_Q_AO | DEYE_M3_Q_AO_MULTI_BOUNCE | DEYE_M3_Q_SPECULAR_AO |
                   DEYE_M3_Q_FOLIAGE_SSS | DEYE_M3_Q_WETNESS | DEYE_M3_Q_WATER |
                   DEYE_M3_Q_GLASS | DEYE_M3_Q_A2C | DEYE_M3_Q_PARALLAX |
                   DEYE_M3_Q_INDOOR_CUBEMAPS | DEYE_M3_Q_INDOOR_LIGHTS | DEYE_M3_Q_DETAIL_TEX;
    }
}

static bool vk_make_rt(DeyeVkContext *ctx, uint32_t w, uint32_t h, VkFormat fmt,
                       VkSampleCountFlagBits samples, VkImageUsageFlags usage,
                       VkImageAspectFlags aspect, bool exportable, DeyeVkImage *out) {
    VkImageCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType = VK_IMAGE_TYPE_2D,
        .format = fmt,
        .extent = {w ? w : 1u, h ? h : 1u, 1u},
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = samples,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = usage,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    return deye_vk_alloc_image(ctx, &ci, VK_IMAGE_VIEW_TYPE_2D, aspect, true, true, exportable, out);
}

static void vk_destroy_targets(DeyeVkContext *ctx) {
    DeyeVkDevice *d = ctx->dev;
    for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
        deye_vk_destroy_image(d, &ctx->output_ring[i]);
    }
    deye_vk_destroy_image(d, &ctx->hdr_msaa);
    deye_vk_destroy_image(d, &ctx->sky_depth_msaa);
    deye_vk_destroy_image(d, &ctx->sky_bg);
    deye_vk_destroy_image(d, &ctx->msaa_depth);
    deye_vk_destroy_image(d, &ctx->msaa_normal);
    deye_vk_destroy_image(d, &ctx->resolved_depth);
    deye_vk_destroy_image(d, &ctx->resolved_normal);
    deye_vk_destroy_image(d, &ctx->ao_raw);
    deye_vk_destroy_image(d, &ctx->ao_denoised);
    deye_vk_destroy_image(d, &ctx->scene_resolved);
    deye_vk_destroy_image(d, &ctx->scene_copy);
    deye_vk_destroy_image(d, &ctx->hdr_post);
    deye_vk_destroy_image(d, &ctx->smoke_depth);
    for (int i = 0; i < 4; i++) {
        deye_vk_destroy_image(d, &ctx->bloom_level[i]);
        deye_vk_destroy_image(d, &ctx->bloom_scratch[i]);
    }
    deye_vk_destroy_buffer(d, &ctx->readback_buf);
}

bool deye_vk_ensure_targets(DeyeVkContext *ctx, uint32_t w, uint32_t h, uint32_t quality,
                            bool need_skybox, bool need_shadow) {
    if (!ctx || !w || !h || w > 4096u || h > 4096u) return false;
    DeyeVkDevice *d = ctx->dev;
    const VkSampleCountFlagBits sc = (quality >= DEYE_M3_QUALITY_HIGH) ? VK_SAMPLE_COUNT_4_BIT : VK_SAMPLE_COUNT_1_BIT;
    const bool half_ao = (quality == DEYE_M3_QUALITY_MEDIUM) || (w > 1920u || h > 1200u);
    const uint32_t ao_w = half_ao ? (w / 2u ? w / 2u : 1u) : w;
    const uint32_t ao_h = half_ao ? (h / 2u ? h / 2u : 1u) : h;

    const bool changed = (ctx->target_w != w || ctx->target_h != h ||
                          ctx->target_quality != quality || !ctx->scene_resolved.image);
    if (changed) {
        (void)d->vk.DeviceWaitIdle(d->device);
        vk_destroy_targets(ctx);

        ctx->target_w = w;
        ctx->target_h = h;
        ctx->target_quality = quality;
        ctx->current_slot = 0;
        ctx->active_slot = 0;

        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            if (!vk_make_rt(ctx, w, h, VK_FORMAT_B8G8R8A8_SRGB, VK_SAMPLE_COUNT_1_BIT,
                            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
                            VK_IMAGE_ASPECT_COLOR_BIT, true, &ctx->output_ring[i])) {
                return false;
            }
            ctx->slot_fence[i] = 0;
        }

        if (sc == VK_SAMPLE_COUNT_4_BIT) {
            if (!vk_make_rt(ctx, w, h, VK_FORMAT_R16G16B16A16_SFLOAT, sc,
                            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT,
                            VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->hdr_msaa)) return false;
        }
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_D32_SFLOAT, sc,
                        VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT,
                        VK_IMAGE_ASPECT_DEPTH_BIT, false, &ctx->sky_depth_msaa)) return false;
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_D32_SFLOAT, sc,
                        VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                        VK_IMAGE_ASPECT_DEPTH_BIT, false, &ctx->msaa_depth)) return false;
        if (quality != DEYE_M3_QUALITY_LOW) {
            if (!vk_make_rt(ctx, w, h, VK_FORMAT_R8G8B8A8_UNORM, sc,
                            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                            VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->msaa_normal)) return false;
        }

        const VkImageUsageFlags rw = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT;
        const VkImageUsageFlags rt_rw = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
                                        VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;

        if (!vk_make_rt(ctx, w, h, VK_FORMAT_R32_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->resolved_depth)) return false;
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->resolved_normal)) return false;
        if (!vk_make_rt(ctx, ao_w, ao_h, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->ao_raw)) return false;
        if (!vk_make_rt(ctx, ao_w, ao_h, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->ao_denoised)) return false;
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rt_rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->scene_resolved)) return false;
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rt_rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->scene_copy)) return false;
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rt_rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->hdr_post)) return false;
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_R32_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rt_rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->smoke_depth)) return false;

        if (!ctx->post_luma.image) {
            if (!vk_make_rt(ctx, 64, 36, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->post_luma)) return false;
            if (!vk_make_rt(ctx, 1, 1, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT,
                            rw | VK_IMAGE_USAGE_TRANSFER_DST_BIT, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->post_exposure)) return false;
        }
        uint32_t bw = (w / 4u) ? (w / 4u) : 1u;
        uint32_t bh = (h / 4u) ? (h / 4u) : 1u;
        for (int i = 0; i < 4; i++) {
            ctx->bloom_w[i] = bw;
            ctx->bloom_h[i] = bh;
            if (!vk_make_rt(ctx, bw, bh, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->bloom_level[i])) return false;
            if (!vk_make_rt(ctx, bw, bh, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT, rw, VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->bloom_scratch[i])) return false;
            bw = (bw / 2u) ? (bw / 2u) : 1u;
            bh = (bh / 2u) ? (bh / 2u) : 1u;
        }

        // Persistent host-cached readback buffer for fast deye_m3_readback_bgra8.
        (void)deye_vk_alloc_buffer(ctx, (VkDeviceSize)w * (VkDeviceSize)h * 4u,
                                   VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                                   VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                                   VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
                                   true, true, &ctx->readback_buf);
    }

    if (need_skybox && (!ctx->sky_bg.image || ctx->sky_bg.width != w || ctx->sky_bg.height != h)) {
        deye_vk_destroy_image(d, &ctx->sky_bg);
        if (!vk_make_rt(ctx, w, h, VK_FORMAT_R16G16B16A16_SFLOAT, VK_SAMPLE_COUNT_1_BIT,
                        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                        VK_IMAGE_ASPECT_COLOR_BIT, false, &ctx->sky_bg)) return false;
    }

    const uint32_t want_sh = need_shadow
        ? (quality == DEYE_M3_QUALITY_ULTRA ? 4096u : (quality == DEYE_M3_QUALITY_HIGH ? 3072u : (quality == DEYE_M3_QUALITY_MEDIUM ? 2048u : 1536u)))
        : 1u;
    if (!ctx->moving_shadow_depth.image || ctx->moving_shadow_size != want_sh) {
        deye_vk_destroy_image(d, &ctx->moving_shadow_depth);
        ctx->moving_shadow_size = want_sh;
        if (!vk_make_rt(ctx, want_sh, want_sh, VK_FORMAT_D32_SFLOAT, VK_SAMPLE_COUNT_1_BIT,
                        VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                        VK_IMAGE_ASPECT_DEPTH_BIT, false, &ctx->moving_shadow_depth)) return false;
    }
    return true;
}

// -----------------------------------------------------------------------------
// Frame Arena & Per-Frame Descriptor Allocation
// -----------------------------------------------------------------------------

void *deye_vk_arena_alloc(DeyeVkContext *ctx, uint32_t slot, VkDeviceSize size,
                          VkDeviceSize *out_offset, VkBuffer *out_buf) {
    DeyeVkFrameArena *a = &ctx->frame_arena[slot];
    if (!a->buf.mapped || size == 0) return NULL;
    VkDeviceSize off = vk_align_up(a->head, a->align);
    if (off + size > a->buf.size) return NULL;
    a->head = off + size;
    if (out_offset) *out_offset = off;
    if (out_buf) *out_buf = a->buf.buffer;
    return (uint8_t *)a->buf.mapped + off;
}

VkDescriptorSet deye_vk_alloc_frame_set(DeyeVkContext *ctx, uint32_t slot, VkDescriptorSetLayout layout) {
    VkDescriptorSetAllocateInfo ai = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool = ctx->frame_desc_pool[slot],
        .descriptorSetCount = 1,
        .pSetLayouts = &layout,
    };
    VkDescriptorSet ds = VK_NULL_HANDLE;
    if (ctx->dev->vk.AllocateDescriptorSets(ctx->dev->device, &ai, &ds) != VK_SUCCESS) {
        return VK_NULL_HANDLE;
    }
    return ds;
}

// -----------------------------------------------------------------------------
// Public C ABI Lifecycle & Configuration
// -----------------------------------------------------------------------------

void deye_m3_prefetch(const uint8_t *data, size_t len) {
    (void)data; (void)len;
}

uint64_t deye_m3_map_stage(uint64_t start_ns, const uint8_t *label, size_t len) {
    (void)start_ns; (void)label; (void)len;
    return 0;
}

// Only the active map is resident on Vulkan. Report misses to Blood so it
// never treats CPU metadata as a live set of GPU allocations.
uint64_t deye_m3_activate_cached_map(uint64_t host, uint64_t map_key) {
    (void)host; (void)map_key;
    return 0;
}

void deye_m3_cache_current_map(uint64_t host, uint64_t map_key) {
    (void)host; (void)map_key;
}

void deye_m3_trim_cached_maps(uint64_t host, uint64_t budget, uint64_t incoming,
                              uint64_t *keys, size_t count) {
    (void)host; (void)budget; (void)incoming;
    if (keys) for (size_t i = 0; i < count; i++) keys[i] = 0;
}

void deye_m3_warm(const char *cache_dir, size_t cache_dir_len) {
    (void)vk_shared_device(cache_dir, cache_dir_len);
}

void deye_m3_set_max_tex_dim(uint64_t host, uint32_t max_dim) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (ctx) ctx->max_tex_dim = max_dim;
}

void deye_m3_set_pov_fx(uint64_t host, float flash_alpha, float scope_amount, float scope_zoom_blur) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return;
    ctx->pov_flash_alpha = flash_alpha;
    ctx->pov_scope_amount = scope_amount;
    ctx->pov_scope_zoom_blur = scope_zoom_blur;
}

uint64_t deye_m3_create(uint64_t host, const char *cache_dir, size_t cache_dir_len) {
    if (!host) return 0;
    if (deye_vk_lookup(host)) return 1;
    DeyeVkDevice *d = vk_shared_device(cache_dir, cache_dir_len);
    if (!d) return 0;

    int free_idx = -1;
    for (int i = 0; i < (int)DEYE_VK_MAX_CONTEXTS; i++) {
        if (!g_contexts[i]) { free_idx = i; break; }
    }
    if (free_idx < 0) return 0;

    DeyeVkContext *ctx = (DeyeVkContext *)calloc(1, sizeof(DeyeVkContext));
    if (!ctx) return 0;
    ctx->host_id = host;
    ctx->dev = d;
    for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) ctx->output_ring[i].export_fd = -1;

    // Timeline semaphores for frame ring and async uploads.
    VkSemaphoreTypeCreateInfo stci = {
        .sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
        .semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE,
        .initialValue = 0,
    };
    VkSemaphoreCreateInfo sci = {
        .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO,
        .pNext = &stci,
    };
    if (d->vk.CreateSemaphore(d->device, &sci, NULL, &ctx->timeline_sem) != VK_SUCCESS ||
        d->vk.CreateSemaphore(d->device, &sci, NULL, &ctx->upload_sem) != VK_SUCCESS) {
        free(ctx);
        return 0;
    }

    // Per-ring-slot command pools, descriptor pools, timestamp query pools, and 16 MB frame arenas.
    VkDeviceSize arena_align = d->props.limits.minUniformBufferOffsetAlignment;
    if (d->props.limits.minStorageBufferOffsetAlignment > arena_align) {
        arena_align = d->props.limits.minStorageBufferOffsetAlignment;
    }
    if (arena_align < 256u) arena_align = 256u;

    for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
        VkCommandPoolCreateInfo cpci = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .flags = VK_COMMAND_POOL_CREATE_TRANSIENT_BIT | VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            .queueFamilyIndex = d->gfx_family,
        };
        if (d->vk.CreateCommandPool(d->device, &cpci, NULL, &ctx->frame_cmd_pool[i]) != VK_SUCCESS) goto fail;
        VkCommandBufferAllocateInfo cbai = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = ctx->frame_cmd_pool[i],
            .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = 1,
        };
        if (d->vk.AllocateCommandBuffers(d->device, &cbai, &ctx->frame_cmd[i]) != VK_SUCCESS) goto fail;

        const VkDescriptorPoolSize psizes[4] = {
            {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 256},
            {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 512},
            {VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1024},
            {VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 128},
        };
        VkDescriptorPoolCreateInfo dpci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .maxSets = 256,
            .poolSizeCount = 4,
            .pPoolSizes = psizes,
        };
        if (d->vk.CreateDescriptorPool(d->device, &dpci, NULL, &ctx->frame_desc_pool[i]) != VK_SUCCESS) goto fail;

        // Prefer ReBAR (DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT) on modern Nvidia RTX GPUs!
        if (!deye_vk_alloc_buffer(ctx, 16u * 1024u * 1024u,
                                  VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT | VK_BUFFER_USAGE_STORAGE_BUFFER_BIT |
                                  VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
                                  VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                                  VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                                  true, true, &ctx->frame_arena[i].buf)) goto fail;
        ctx->frame_arena[i].align = arena_align;

        VkQueryPoolCreateInfo qpci = {
            .sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
            .queryType = VK_QUERY_TYPE_TIMESTAMP,
            .queryCount = 2,
        };
        (void)d->vk.CreateQueryPool(d->device, &qpci, NULL, &ctx->timestamp_pool[i]);
    }

    // Upload command pool + persistent 64 MB staging ring.
    {
        VkCommandPoolCreateInfo cpci = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            .queueFamilyIndex = d->gfx_family,
        };
        if (d->vk.CreateCommandPool(d->device, &cpci, NULL, &ctx->upload_cmd_pool) != VK_SUCCESS) goto fail;
        VkCommandBufferAllocateInfo cbai = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = ctx->upload_cmd_pool,
            .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = 1,
        };
        if (d->vk.AllocateCommandBuffers(d->device, &cbai, &ctx->upload_cmd) != VK_SUCCESS) goto fail;
        if (!deye_vk_alloc_buffer(ctx, DEYE_VK_STAGING_RING_BYTES,
                                  VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
                                  VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                                  VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                                  true, true, &ctx->upload_staging)) goto fail;
    }

    // Global bindless descriptor pool + Set 0.
    {
        const VkDescriptorPoolSize psizes[2] = {
            {VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, d->max_bindless_2d + d->max_bindless_cubes},
            {VK_DESCRIPTOR_TYPE_SAMPLER, 6},
        };
        VkDescriptorPoolCreateInfo dpci = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .flags = VK_DESCRIPTOR_POOL_CREATE_UPDATE_AFTER_BIND_BIT,
            .maxSets = 1,
            .poolSizeCount = 2,
            .pPoolSizes = psizes,
        };
        if (d->vk.CreateDescriptorPool(d->device, &dpci, NULL, &ctx->bindless_pool) != VK_SUCCESS) goto fail;
        VkDescriptorSetAllocateInfo dsai = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
            .descriptorPool = ctx->bindless_pool,
            .descriptorSetCount = 1,
            .pSetLayouts = &d->bindless_set_layout,
        };
        if (d->vk.AllocateDescriptorSets(d->device, &dsai, &ctx->bindless_set) != VK_SUCCESS) goto fail;
    }

    g_contexts[free_idx] = ctx;
    if (!deye_vk_make_defaults(ctx)) {
        deye_m3_release(host);
        return 0;
    }
    return 1;

fail:
    deye_m3_release(host);
    free(ctx);
    return 0;
}

void deye_m3_reset_map(uint64_t host) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return;
    DeyeVkDevice *d = ctx->dev;
    bool uploaded = deye_vk_flush_uploads(ctx, true);
    ctx->upload_failed = d->vk.DeviceWaitIdle(d->device) != VK_SUCCESS;
    ctx->upload_pending = false;
    ctx->upload_recording = false;
    ctx->explicit_upload_batch = false;
    if (!ctx->upload_failed && ctx->smoke_writes) deye_vk_discard_smoke(ctx);
    if (!ctx->upload_failed && !uploaded) deye_vk_destroy_image(d, &ctx->smoke_volumes[0]);
    ctx->upload_staging_head = 0;

    deye_vk_destroy_buffer(d, &ctx->geom_buf);
    deye_vk_destroy_buffer(d, &ctx->slots_buf);
    deye_vk_destroy_buffer(d, &ctx->materials_buf);
    deye_vk_destroy_buffer(d, &ctx->probe_vols_buf);
    deye_vk_destroy_buffer(d, &ctx->env_maps_buf);
    deye_vk_destroy_buffer(d, &ctx->indoor_lights_buf);
    deye_vk_destroy_buffer(d, &ctx->slot_lists_buf);
    free(ctx->batches);
    ctx->batches = NULL;
    ctx->batch_count = 0;

    if (ctx->tex2d_slots) {
        for (uint32_t i = 0; i < ctx->tex2d_capacity; i++) {
            deye_vk_destroy_image(d, &ctx->tex2d_slots[i]);
        }
        free(ctx->tex2d_slots);
        ctx->tex2d_slots = NULL;
        ctx->tex2d_capacity = 0;
    }
    for (uint32_t i = 0; i < DEYE_VK_MAX_PARALLAX_CUBES; i++) {
        deye_vk_destroy_image(d, &ctx->parallax_cubes[i]);
    }
    deye_vk_destroy_image(d, &ctx->sky_cube);
    deye_vk_destroy_image(d, &ctx->env_cube_array);
    deye_vk_destroy_image(d, &ctx->probe_irradiance_3d);
    deye_vk_destroy_image(d, &ctx->probe_shadows_3d);
    deye_vk_destroy_image(d, &ctx->lut_3d);

    // Free all map device-local slabs in one clean sweep!
    for (uint32_t i = 0; i < ctx->map_slab_count; i++) {
        if (ctx->map_slabs[i].memory) d->vk.FreeMemory(d->device, ctx->map_slabs[i].memory, NULL);
    }
    ctx->map_slab_count = 0;

    ctx->stage_vis_batch_count = 0;
    ctx->stage_vis_sky_batch_count = 0;
    ctx->stage_player_count = 0;
    ctx->stage_bone_count = 0;
    ctx->stage_prop_count = 0;
    ctx->stage_trail_count = 0;
    ctx->stage_trails_dt_count = 0;
    ctx->stage_xray_count = 0;
    ctx->stage_glow_count = 0;
    ctx->stage_cue_count = 0;
    ctx->stage_patch_count = 0;
    ctx->stage_sprite_count = 0;

    ctx->tex2d_dirty = true;
    ctx->parallax_dirty = true;
    deye_vk_sync_bindless_descriptors(ctx);
}

void deye_m3_release(uint64_t host) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return;
    DeyeVkDevice *d = ctx->dev;
    deye_m3_reset_map(host);

    vk_destroy_targets(ctx);
    deye_vk_destroy_image(d, &ctx->moving_shadow_depth);
    deye_vk_destroy_image(d, &ctx->post_luma);
    deye_vk_destroy_image(d, &ctx->post_exposure);

    deye_vk_destroy_image(d, &ctx->def_white_2d);
    deye_vk_destroy_image(d, &ctx->def_black_2d);
    deye_vk_destroy_image(d, &ctx->def_flat_normal_2d);
    deye_vk_destroy_image(d, &ctx->def_noise_2d);
    deye_vk_destroy_image(d, &ctx->def_palette_2d);
    deye_vk_destroy_image(d, &ctx->def_cube);
    deye_vk_destroy_image(d, &ctx->def_cube_array);
    deye_vk_destroy_image(d, &ctx->def_vol_3d);
    deye_vk_destroy_image(d, &ctx->def_lut_3d);
    deye_vk_destroy_image(d, &ctx->def_smoke_noise_3d);
    deye_vk_destroy_buffer(d, &ctx->dummy_ssbo);

    deye_vk_destroy_image(d, &ctx->smoke_noise_3d);
    deye_vk_destroy_image(d, &ctx->fire_noise_2d);
    deye_vk_destroy_image(d, &ctx->fire_palette_2d);
    for (uint32_t i = 0; i < DEYE_VK_MAX_FLIPBOOKS; i++) deye_vk_destroy_image(d, &ctx->flipbooks[i]);
    for (uint32_t i = 0; i < DEYE_VK_MAX_SMOKE_SLOTS; i++) {
        deye_vk_destroy_image(d, &ctx->smoke_volumes[i]);
        deye_vk_destroy_image(d, &ctx->smoke_masks[i]);
    }
    for (uint32_t i = 0; i < DEYE_VK_MAX_MESHES; i++) {
        deye_vk_destroy_buffer(d, &ctx->skinned_meshes[i].vertices);
        deye_vk_destroy_buffer(d, &ctx->skinned_meshes[i].indices);
        deye_vk_destroy_buffer(d, &ctx->prop_meshes[i].vertices);
        deye_vk_destroy_buffer(d, &ctx->prop_meshes[i].indices);
    }
    if (ctx->shared_tex_slots) {
        for (uint32_t i = 0; i < ctx->shared_tex_capacity; i++) {
            deye_vk_destroy_image(d, &ctx->shared_tex_slots[i]);
        }
        free(ctx->shared_tex_slots);
        ctx->shared_tex_slots = NULL;
        ctx->shared_tex_capacity = 0;
    }
    for (uint32_t i = 0; i < ctx->persist_slab_count; i++) {
        if (ctx->persist_slabs[i].memory) d->vk.FreeMemory(d->device, ctx->persist_slabs[i].memory, NULL);
    }

    deye_vk_destroy_buffer(d, &ctx->upload_staging);
    if (ctx->upload_cmd_pool) d->vk.DestroyCommandPool(d->device, ctx->upload_cmd_pool, NULL);
    if (ctx->bindless_pool) d->vk.DestroyDescriptorPool(d->device, ctx->bindless_pool, NULL);
    if (ctx->timeline_sem) d->vk.DestroySemaphore(d->device, ctx->timeline_sem, NULL);
    if (ctx->upload_sem) d->vk.DestroySemaphore(d->device, ctx->upload_sem, NULL);

    for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
        deye_vk_destroy_buffer(d, &ctx->frame_arena[i].buf);
        if (ctx->frame_desc_pool[i]) d->vk.DestroyDescriptorPool(d->device, ctx->frame_desc_pool[i], NULL);
        if (ctx->frame_cmd_pool[i]) d->vk.DestroyCommandPool(d->device, ctx->frame_cmd_pool[i], NULL);
        if (ctx->timestamp_pool[i]) d->vk.DestroyQueryPool(d->device, ctx->timestamp_pool[i], NULL);
    }

    for (uint32_t i = 0; i < DEYE_VK_NUM_STAGES; i++) free(ctx->stage_buckets[i]);
    for (uint32_t i = 0; i < 4u; i++) free(ctx->sky_buckets[i]);
    free(ctx->stage_vis_batches);
    free(ctx->stage_vis_sky_batches);
    free(ctx->stage_players);
    free(ctx->stage_bones);
    free(ctx->stage_props);
    free(ctx->stage_trails);
    free(ctx->stage_trails_dt);
    free(ctx->stage_xray);
    free(ctx->stage_glows);
    free(ctx->stage_cues);
    free(ctx->stage_patches);
    free(ctx->stage_sprites);

    for (uint32_t i = 0; i < DEYE_VK_MAX_CONTEXTS; i++) {
        if (g_contexts[i] == ctx) { g_contexts[i] = NULL; break; }
    }
    free(ctx);
}

uint64_t deye_m3_export_handle(uint64_t host, int32_t *out_fd, uint64_t *out_win32_handle,
                               uint32_t *out_w, uint32_t *out_h) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    DeyeVkImage *img = &ctx->output_ring[ctx->active_slot];
    if (!img->image) return 0;
    if (out_fd) *out_fd = img->export_fd;
    if (out_win32_handle) *out_win32_handle = img->export_win32_handle;
    if (out_w) *out_w = img->width;
    if (out_h) *out_h = img->height;
    return (img->export_fd >= 0 || img->export_win32_handle != 0) ? 1u : 0u;
}
