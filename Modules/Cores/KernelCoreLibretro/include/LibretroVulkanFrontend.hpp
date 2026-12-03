#ifndef KP_LIBRETRO_VULKAN_FRONTEND_HPP
#define KP_LIBRETRO_VULKAN_FRONTEND_HPP

#include <cstddef>
#include <cstdint>

struct retro_hw_render_interface;

namespace kernelplay {

/// Minimal libretro Vulkan frontend (RETRO_HW_CONTEXT_VULKAN) backed by the shared
/// MoltenVK.framework embedded in KernelPlay.app/Frameworks. MoltenVK is opened lazily with
/// dlopen, so KernelCoreLibretro keeps zero link-time Vulkan dependency and 2D cores never
/// touch it.
///
/// Flow (mirrors RetroArch's vulkan driver, offscreen):
///   1. Core calls SET_HW_RENDER(VULKAN) + SET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE.
///   2. After retro_load_game the host calls `init()`: VkInstance + offscreen CAMetalLayer
///      surface, then the core's negotiation `create_device` builds the VkDevice.
///   3. Host calls the core's `context_reset`; core fetches `hw_render_interface()`.
///   4. Each RETRO_HW_FRAME_BUFFER_VALID frame is copied image->host buffer (`readback`) and
///      delivered as XRGB8888 to the existing Metal presenter.
///   5. After retro_deinit (before dlclose) the host calls `shutdown()`.
class LibretroVulkanFrontend {
public:
    LibretroVulkanFrontend();
    ~LibretroVulkanFrontend();

    LibretroVulkanFrontend(const LibretroVulkanFrontend&) = delete;
    LibretroVulkanFrontend& operator=(const LibretroVulkanFrontend&) = delete;

    /// True when MoltenVK can be dlopen'ed and exposes vkGetInstanceProcAddr.
    static bool is_moltenvk_available();

    /// Stores the core's negotiation interface (pointer stays owned by the core).
    void set_negotiation_interface(const void* iface);

    /// Creates instance, surface and device. Returns false with a reason in `last_error()`.
    bool init();

    bool is_ready() const;

    /// Interface handed to the core through RETRO_ENVIRONMENT_GET_HW_RENDER_INTERFACE.
    const retro_hw_render_interface* hw_render_interface() const;

    /// Copies the last image passed to set_image into CPU memory as XRGB8888.
    /// `out_pixels` stays valid until the next readback/shutdown.
    bool readback(unsigned width, unsigned height, const void** out_pixels, size_t* out_pitch);

    /// Waits for the GPU and destroys device/surface/instance. Must run after retro_deinit
    /// and before the core is dlclose'd (the negotiation destroy_device lives in the core).
    void shutdown();

    const char* last_error() const;

    struct Impl;

private:
    Impl* impl_;
};

} // namespace kernelplay

#endif /* KP_LIBRETRO_VULKAN_FRONTEND_HPP */
