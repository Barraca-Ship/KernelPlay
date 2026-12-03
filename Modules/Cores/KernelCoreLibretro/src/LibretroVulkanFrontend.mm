// Phase 4A: libretro Vulkan HW-render frontend for KernelCoreLibretro.
// Backed by the shared MoltenVK.framework (Khronos official, iOS arm64) that ships in
// KernelPlay.app/Frameworks. MoltenVK is dlopen'ed lazily: cores that never ask for Vulkan
// (mGBA, Snes9x, PCSX-ReARMed, melonDS) never load it.

#define VK_NO_PROTOTYPES 1
#define VK_USE_PLATFORM_METAL_EXT 1

#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>

#include "LibretroVulkanFrontend.hpp"

#include <libretro.h>
#include <libretro_vulkan.h>
#include <vulkan/vulkan_metal.h>

#include <dlfcn.h>

#include <algorithm>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace kernelplay {

namespace {

void* open_moltenvk() {
    static void* handle = nullptr;
    static std::once_flag once;
    std::call_once(once, [] {
        const char* candidates[] = {
            "@rpath/MoltenVK.framework/MoltenVK",
            "@executable_path/Frameworks/MoltenVK.framework/MoltenVK",
        };
        for (const char* path : candidates) {
            handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
            if (handle) {
                break;
            }
        }
        if (!handle) {
            NSString* fw = [[NSBundle mainBundle] privateFrameworksPath];
            if (fw) {
                NSString* full = [fw stringByAppendingPathComponent:@"MoltenVK.framework/MoltenVK"];
                handle = dlopen(full.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
            }
        }
    });
    return handle;
}

PFN_vkGetInstanceProcAddr moltenvk_gipa() {
    void* lib = open_moltenvk();
    if (!lib) {
        return nullptr;
    }
    return reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(lib, "vkGetInstanceProcAddr"));
}

bool has_extension(const std::vector<VkExtensionProperties>& list, const char* name) {
    for (const auto& ext : list) {
        if (std::strcmp(ext.extensionName, name) == 0) {
            return true;
        }
    }
    return false;
}

} // namespace

struct LibretroVulkanFrontend::Impl {
    // Loader entry points.
    PFN_vkGetInstanceProcAddr gipa = nullptr;
    PFN_vkGetDeviceProcAddr gdpa = nullptr;
    PFN_vkDestroyInstance vkDestroyInstance = nullptr;
    PFN_vkDestroySurfaceKHR vkDestroySurfaceKHR = nullptr;
    PFN_vkGetPhysicalDeviceMemoryProperties vkGetPhysicalDeviceMemoryProperties = nullptr;

    // Device-level functions resolved after create_device.
    PFN_vkDestroyDevice vkDestroyDevice = nullptr;
    PFN_vkDeviceWaitIdle vkDeviceWaitIdle = nullptr;
    PFN_vkCreateCommandPool vkCreateCommandPool = nullptr;
    PFN_vkDestroyCommandPool vkDestroyCommandPool = nullptr;
    PFN_vkAllocateCommandBuffers vkAllocateCommandBuffers = nullptr;
    PFN_vkBeginCommandBuffer vkBeginCommandBuffer = nullptr;
    PFN_vkEndCommandBuffer vkEndCommandBuffer = nullptr;
    PFN_vkResetCommandBuffer vkResetCommandBuffer = nullptr;
    PFN_vkCmdPipelineBarrier vkCmdPipelineBarrier = nullptr;
    PFN_vkCmdCopyImageToBuffer vkCmdCopyImageToBuffer = nullptr;
    PFN_vkQueueSubmit vkQueueSubmit = nullptr;
    PFN_vkCreateFence vkCreateFence = nullptr;
    PFN_vkDestroyFence vkDestroyFence = nullptr;
    PFN_vkWaitForFences vkWaitForFences = nullptr;
    PFN_vkResetFences vkResetFences = nullptr;
    PFN_vkCreateBuffer vkCreateBuffer = nullptr;
    PFN_vkDestroyBuffer vkDestroyBuffer = nullptr;
    PFN_vkGetBufferMemoryRequirements vkGetBufferMemoryRequirements = nullptr;
    PFN_vkAllocateMemory vkAllocateMemory = nullptr;
    PFN_vkFreeMemory vkFreeMemory = nullptr;
    PFN_vkBindBufferMemory vkBindBufferMemory = nullptr;
    PFN_vkMapMemory vkMapMemory = nullptr;
    PFN_vkUnmapMemory vkUnmapMemory = nullptr;
    PFN_vkInvalidateMappedMemoryRanges vkInvalidateMappedMemoryRanges = nullptr;

    const retro_hw_render_context_negotiation_interface_vulkan* negotiation = nullptr;

    VkInstance instance = VK_NULL_HANDLE;
    VkSurfaceKHR surface = VK_NULL_HANDLE;
    CAMetalLayer* layer = nil;
    retro_vulkan_context context{};
    bool ready = false;

    retro_hw_render_interface_vulkan iface{};
    std::mutex queue_mutex;
    uint32_t sync_index = 0;

    // Last image handed over through set_image.
    bool has_image = false;
    VkImage image = VK_NULL_HANDLE;
    VkFormat image_format = VK_FORMAT_UNDEFINED;
    VkImageLayout image_layout = VK_IMAGE_LAYOUT_UNDEFINED;
    VkImageSubresourceRange image_range{};
    uint32_t src_queue_family = VK_QUEUE_FAMILY_IGNORED;
    std::vector<VkSemaphore> wait_semaphores;
    VkSemaphore signal_semaphore = VK_NULL_HANDLE;

    // Readback resources.
    VkCommandPool cmd_pool = VK_NULL_HANDLE;
    VkCommandBuffer cmd = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    VkDeviceSize buffer_size = 0;
    bool memory_coherent = true;
    void* mapped = nullptr;
    std::vector<uint32_t> swizzled;

    std::string error;

    template <typename T>
    bool load_device_fn(T& fn, const char* name) {
        fn = reinterpret_cast<T>(gdpa(context.device, name));
        if (!fn) {
            error = std::string("missing device function ") + name;
        }
        return fn != nullptr;
    }

    bool create_instance();
    bool create_surface();
    bool create_device();
    bool load_device_functions();
    bool ensure_readback_resources(VkDeviceSize size);
    void destroy_readback_resources();
    void fill_interface();
};

// ---------------------------------------------------------------------------------------
// retro_hw_render_interface_vulkan callbacks (handle == Impl*)
// ---------------------------------------------------------------------------------------

static void kp_vk_set_image(void* handle, const retro_vulkan_image* image, uint32_t num_semaphores,
                            const VkSemaphore* semaphores, uint32_t src_queue_family) {
    auto* impl = static_cast<LibretroVulkanFrontend::Impl*>(handle);
    impl->wait_semaphores.clear();
    if (!image) {
        impl->has_image = false;
        return;
    }
    if (num_semaphores > 0 && semaphores != nullptr) {
        impl->wait_semaphores.reserve(num_semaphores);
        for (uint32_t i = 0; i < num_semaphores; ++i) {
            if (semaphores[i] != VK_NULL_HANDLE) {
                impl->wait_semaphores.push_back(semaphores[i]);
            }
        }
    }
    impl->image = image->create_info.image;
    impl->image_format = image->create_info.format;
    impl->image_layout = image->image_layout;
    impl->image_range = image->create_info.subresourceRange;
    impl->src_queue_family = src_queue_family;
    impl->has_image = impl->image != VK_NULL_HANDLE;
}

static uint32_t kp_vk_get_sync_index(void* handle) {
    return static_cast<LibretroVulkanFrontend::Impl*>(handle)->sync_index;
}

static uint32_t kp_vk_get_sync_index_mask(void*) {
    return 0x3u; // two frames in flight
}

static void kp_vk_set_command_buffers(void*, uint32_t, const VkCommandBuffer*) {
    // Cores that submit through the frontend are not supported; PPSSPP submits itself.
}

static void kp_vk_wait_sync_index(void*) {
    // Every readback waits on its fence, so a sync index is always free when handed out.
}

static void kp_vk_lock_queue(void* handle) {
    static_cast<LibretroVulkanFrontend::Impl*>(handle)->queue_mutex.lock();
}

static void kp_vk_unlock_queue(void* handle) {
    static_cast<LibretroVulkanFrontend::Impl*>(handle)->queue_mutex.unlock();
}

static void kp_vk_set_signal_semaphore(void* handle, VkSemaphore semaphore) {
    static_cast<LibretroVulkanFrontend::Impl*>(handle)->signal_semaphore = semaphore;
}

// ---------------------------------------------------------------------------------------
// Impl
// ---------------------------------------------------------------------------------------

bool LibretroVulkanFrontend::Impl::create_instance() {
    gipa = moltenvk_gipa();
    if (!gipa) {
        error = "MoltenVK.framework not loadable";
        return false;
    }

    auto vkCreateInstance = reinterpret_cast<PFN_vkCreateInstance>(gipa(VK_NULL_HANDLE, "vkCreateInstance"));
    auto vkEnumerateInstanceExtensionProperties = reinterpret_cast<PFN_vkEnumerateInstanceExtensionProperties>(
        gipa(VK_NULL_HANDLE, "vkEnumerateInstanceExtensionProperties"));
    auto vkEnumerateInstanceVersion =
        reinterpret_cast<PFN_vkEnumerateInstanceVersion>(gipa(VK_NULL_HANDLE, "vkEnumerateInstanceVersion"));
    if (!vkCreateInstance || !vkEnumerateInstanceExtensionProperties) {
        error = "MoltenVK missing global entry points";
        return false;
    }

    uint32_t api = VK_API_VERSION_1_0;
    if (vkEnumerateInstanceVersion) {
        vkEnumerateInstanceVersion(&api);
    }
    api = std::min<uint32_t>(api, VK_MAKE_API_VERSION(0, 1, 4, 0));

    uint32_t count = 0;
    vkEnumerateInstanceExtensionProperties(nullptr, &count, nullptr);
    std::vector<VkExtensionProperties> available(count);
    vkEnumerateInstanceExtensionProperties(nullptr, &count, available.data());

    std::vector<const char*> exts;
    const char* wanted[] = {
        VK_KHR_SURFACE_EXTENSION_NAME,
        VK_EXT_METAL_SURFACE_EXTENSION_NAME,
        VK_KHR_GET_PHYSICAL_DEVICE_PROPERTIES_2_EXTENSION_NAME,
        VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME,
        VK_EXT_SWAPCHAIN_COLOR_SPACE_EXTENSION_NAME,
    };
    for (const char* name : wanted) {
        if (has_extension(available, name)) {
            exts.push_back(name);
        }
    }
    if (!has_extension(available, VK_EXT_METAL_SURFACE_EXTENSION_NAME)) {
        error = "MoltenVK lacks VK_EXT_metal_surface";
        return false;
    }
    VkInstanceCreateFlags flags = 0;
    if (has_extension(available, VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME)) {
        exts.push_back(VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME);
        flags |= VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
    }

    VkApplicationInfo app{};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.pApplicationName = "KernelPlay";
    app.applicationVersion = 1;
    app.pEngineName = "KernelCoreLibretro";
    app.engineVersion = 1;
    app.apiVersion = api;
    if (negotiation && negotiation->get_application_info) {
        if (const VkApplicationInfo* core_app = negotiation->get_application_info()) {
            app.pApplicationName = core_app->pApplicationName;
            app.applicationVersion = core_app->applicationVersion;
            app.pEngineName = core_app->pEngineName;
            app.engineVersion = core_app->engineVersion;
            if (core_app->apiVersion != 0) {
                app.apiVersion = std::min(api, core_app->apiVersion);
            }
        }
    }

    VkInstanceCreateInfo info{};
    info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    info.flags = flags;
    info.pApplicationInfo = &app;
    info.enabledExtensionCount = static_cast<uint32_t>(exts.size());
    info.ppEnabledExtensionNames = exts.data();

    VkResult res = vkCreateInstance(&info, nullptr, &instance);
    if (res != VK_SUCCESS) {
        error = "vkCreateInstance failed (" + std::to_string(res) + ")";
        instance = VK_NULL_HANDLE;
        return false;
    }

    gdpa = reinterpret_cast<PFN_vkGetDeviceProcAddr>(gipa(instance, "vkGetDeviceProcAddr"));
    vkDestroyInstance = reinterpret_cast<PFN_vkDestroyInstance>(gipa(instance, "vkDestroyInstance"));
    vkDestroySurfaceKHR = reinterpret_cast<PFN_vkDestroySurfaceKHR>(gipa(instance, "vkDestroySurfaceKHR"));
    vkGetPhysicalDeviceMemoryProperties = reinterpret_cast<PFN_vkGetPhysicalDeviceMemoryProperties>(
        gipa(instance, "vkGetPhysicalDeviceMemoryProperties"));
    if (!gdpa || !vkDestroyInstance || !vkGetPhysicalDeviceMemoryProperties) {
        error = "MoltenVK missing instance entry points";
        return false;
    }
    return true;
}

bool LibretroVulkanFrontend::Impl::create_surface() {
    auto vkCreateMetalSurfaceEXT =
        reinterpret_cast<PFN_vkCreateMetalSurfaceEXT>(gipa(instance, "vkCreateMetalSurfaceEXT"));
    if (!vkCreateMetalSurfaceEXT) {
        error = "vkCreateMetalSurfaceEXT unavailable";
        return false;
    }
    // Offscreen layer: never attached to a view. The core renders into its own (fake swapchain)
    // images; the surface only exists so the core's device setup can query formats/caps.
    @autoreleasepool {
        layer = [CAMetalLayer layer];
        layer.device = MTLCreateSystemDefaultDevice();
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.drawableSize = CGSizeMake(1440, 816);
        layer.framebufferOnly = NO;
    }
    VkMetalSurfaceCreateInfoEXT info{};
    info.sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT;
    info.pLayer = layer;
    VkResult res = vkCreateMetalSurfaceEXT(instance, &info, nullptr, &surface);
    if (res != VK_SUCCESS) {
        error = "vkCreateMetalSurfaceEXT failed (" + std::to_string(res) + ")";
        surface = VK_NULL_HANDLE;
        return false;
    }
    return true;
}

bool LibretroVulkanFrontend::Impl::create_device() {
    if (!negotiation || !negotiation->create_device) {
        error = "core did not provide a Vulkan negotiation create_device";
        return false;
    }

    auto vkEnumeratePhysicalDevices =
        reinterpret_cast<PFN_vkEnumeratePhysicalDevices>(gipa(instance, "vkEnumeratePhysicalDevices"));
    auto vkEnumerateDeviceExtensionProperties = reinterpret_cast<PFN_vkEnumerateDeviceExtensionProperties>(
        gipa(instance, "vkEnumerateDeviceExtensionProperties"));
    if (!vkEnumeratePhysicalDevices || !vkEnumerateDeviceExtensionProperties) {
        error = "MoltenVK missing physical device entry points";
        return false;
    }
    uint32_t gpu_count = 0;
    vkEnumeratePhysicalDevices(instance, &gpu_count, nullptr);
    if (gpu_count == 0) {
        error = "no Vulkan physical device";
        return false;
    }
    std::vector<VkPhysicalDevice> gpus(gpu_count);
    vkEnumeratePhysicalDevices(instance, &gpu_count, gpus.data());
    VkPhysicalDevice gpu = gpus[0];

    uint32_t ext_count = 0;
    vkEnumerateDeviceExtensionProperties(gpu, nullptr, &ext_count, nullptr);
    std::vector<VkExtensionProperties> device_exts(ext_count);
    vkEnumerateDeviceExtensionProperties(gpu, nullptr, &ext_count, device_exts.data());

    std::vector<const char*> required;
    if (has_extension(device_exts, "VK_KHR_portability_subset")) {
        required.push_back("VK_KHR_portability_subset");
    }

    VkPhysicalDeviceFeatures features{};
    std::memset(&context, 0, sizeof(context));
    const bool ok = negotiation->create_device(&context, instance, gpu, surface, gipa, required.data(),
                                               static_cast<unsigned>(required.size()), nullptr, 0, &features);
    if (!ok || context.device == VK_NULL_HANDLE || context.queue == VK_NULL_HANDLE) {
        error = "core create_device failed";
        return false;
    }
    if (context.gpu == VK_NULL_HANDLE) {
        context.gpu = gpu;
    }
    return true;
}

bool LibretroVulkanFrontend::Impl::load_device_functions() {
    return load_device_fn(vkDestroyDevice, "vkDestroyDevice") &&
           load_device_fn(vkDeviceWaitIdle, "vkDeviceWaitIdle") &&
           load_device_fn(vkCreateCommandPool, "vkCreateCommandPool") &&
           load_device_fn(vkDestroyCommandPool, "vkDestroyCommandPool") &&
           load_device_fn(vkAllocateCommandBuffers, "vkAllocateCommandBuffers") &&
           load_device_fn(vkBeginCommandBuffer, "vkBeginCommandBuffer") &&
           load_device_fn(vkEndCommandBuffer, "vkEndCommandBuffer") &&
           load_device_fn(vkResetCommandBuffer, "vkResetCommandBuffer") &&
           load_device_fn(vkCmdPipelineBarrier, "vkCmdPipelineBarrier") &&
           load_device_fn(vkCmdCopyImageToBuffer, "vkCmdCopyImageToBuffer") &&
           load_device_fn(vkQueueSubmit, "vkQueueSubmit") &&
           load_device_fn(vkCreateFence, "vkCreateFence") &&
           load_device_fn(vkDestroyFence, "vkDestroyFence") &&
           load_device_fn(vkWaitForFences, "vkWaitForFences") &&
           load_device_fn(vkResetFences, "vkResetFences") &&
           load_device_fn(vkCreateBuffer, "vkCreateBuffer") &&
           load_device_fn(vkDestroyBuffer, "vkDestroyBuffer") &&
           load_device_fn(vkGetBufferMemoryRequirements, "vkGetBufferMemoryRequirements") &&
           load_device_fn(vkAllocateMemory, "vkAllocateMemory") &&
           load_device_fn(vkFreeMemory, "vkFreeMemory") &&
           load_device_fn(vkBindBufferMemory, "vkBindBufferMemory") &&
           load_device_fn(vkMapMemory, "vkMapMemory") &&
           load_device_fn(vkUnmapMemory, "vkUnmapMemory") &&
           load_device_fn(vkInvalidateMappedMemoryRanges, "vkInvalidateMappedMemoryRanges");
}

void LibretroVulkanFrontend::Impl::fill_interface() {
    std::memset(&iface, 0, sizeof(iface));
    iface.interface_type = RETRO_HW_RENDER_INTERFACE_VULKAN;
    iface.interface_version = RETRO_HW_RENDER_INTERFACE_VULKAN_VERSION;
    iface.handle = this;
    iface.instance = instance;
    iface.gpu = context.gpu;
    iface.device = context.device;
    iface.get_device_proc_addr = gdpa;
    iface.get_instance_proc_addr = gipa;
    iface.queue = context.queue;
    iface.queue_index = context.queue_family_index;
    iface.set_image = kp_vk_set_image;
    iface.get_sync_index = kp_vk_get_sync_index;
    iface.get_sync_index_mask = kp_vk_get_sync_index_mask;
    iface.set_command_buffers = kp_vk_set_command_buffers;
    iface.wait_sync_index = kp_vk_wait_sync_index;
    iface.lock_queue = kp_vk_lock_queue;
    iface.unlock_queue = kp_vk_unlock_queue;
    iface.set_signal_semaphore = kp_vk_set_signal_semaphore;
}

bool LibretroVulkanFrontend::Impl::ensure_readback_resources(VkDeviceSize size) {
    VkDevice dev = context.device;
    if (cmd_pool == VK_NULL_HANDLE) {
        VkCommandPoolCreateInfo pool_info{};
        pool_info.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        pool_info.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        pool_info.queueFamilyIndex = context.queue_family_index;
        if (vkCreateCommandPool(dev, &pool_info, nullptr, &cmd_pool) != VK_SUCCESS) {
            error = "vkCreateCommandPool failed";
            return false;
        }
        VkCommandBufferAllocateInfo alloc{};
        alloc.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        alloc.commandPool = cmd_pool;
        alloc.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        alloc.commandBufferCount = 1;
        if (vkAllocateCommandBuffers(dev, &alloc, &cmd) != VK_SUCCESS) {
            error = "vkAllocateCommandBuffers failed";
            return false;
        }
        VkFenceCreateInfo fence_info{};
        fence_info.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        if (vkCreateFence(dev, &fence_info, nullptr, &fence) != VK_SUCCESS) {
            error = "vkCreateFence failed";
            return false;
        }
    }

    if (buffer != VK_NULL_HANDLE && buffer_size >= size) {
        return true;
    }
    if (buffer != VK_NULL_HANDLE) {
        if (mapped) {
            vkUnmapMemory(dev, memory);
            mapped = nullptr;
        }
        vkDestroyBuffer(dev, buffer, nullptr);
        vkFreeMemory(dev, memory, nullptr);
        buffer = VK_NULL_HANDLE;
        memory = VK_NULL_HANDLE;
        buffer_size = 0;
    }

    VkBufferCreateInfo buf_info{};
    buf_info.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    buf_info.size = size;
    buf_info.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    buf_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (vkCreateBuffer(dev, &buf_info, nullptr, &buffer) != VK_SUCCESS) {
        error = "vkCreateBuffer failed";
        return false;
    }
    VkMemoryRequirements req{};
    vkGetBufferMemoryRequirements(dev, buffer, &req);
    VkPhysicalDeviceMemoryProperties props{};
    vkGetPhysicalDeviceMemoryProperties(context.gpu, &props);

    auto pick = [&](VkMemoryPropertyFlags flags) -> int {
        for (uint32_t i = 0; i < props.memoryTypeCount; ++i) {
            if ((req.memoryTypeBits & (1u << i)) && (props.memoryTypes[i].propertyFlags & flags) == flags) {
                return static_cast<int>(i);
            }
        }
        return -1;
    };
    int type = pick(VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_CACHED_BIT);
    if (type < 0) {
        type = pick(VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    }
    if (type < 0) {
        error = "no host-visible memory type";
        return false;
    }
    memory_coherent = (props.memoryTypes[type].propertyFlags & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) != 0;

    VkMemoryAllocateInfo mem_info{};
    mem_info.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    mem_info.allocationSize = req.size;
    mem_info.memoryTypeIndex = static_cast<uint32_t>(type);
    if (vkAllocateMemory(dev, &mem_info, nullptr, &memory) != VK_SUCCESS) {
        error = "vkAllocateMemory failed";
        return false;
    }
    if (vkBindBufferMemory(dev, buffer, memory, 0) != VK_SUCCESS ||
        vkMapMemory(dev, memory, 0, VK_WHOLE_SIZE, 0, &mapped) != VK_SUCCESS) {
        error = "readback buffer bind/map failed";
        return false;
    }
    buffer_size = size;
    return true;
}

void LibretroVulkanFrontend::Impl::destroy_readback_resources() {
    VkDevice dev = context.device;
    if (dev == VK_NULL_HANDLE) {
        return;
    }
    if (mapped) {
        vkUnmapMemory(dev, memory);
        mapped = nullptr;
    }
    if (buffer) vkDestroyBuffer(dev, buffer, nullptr);
    if (memory) vkFreeMemory(dev, memory, nullptr);
    if (fence) vkDestroyFence(dev, fence, nullptr);
    if (cmd_pool) vkDestroyCommandPool(dev, cmd_pool, nullptr);
    buffer = VK_NULL_HANDLE;
    memory = VK_NULL_HANDLE;
    fence = VK_NULL_HANDLE;
    cmd_pool = VK_NULL_HANDLE;
    cmd = VK_NULL_HANDLE;
    buffer_size = 0;
    swizzled.clear();
    swizzled.shrink_to_fit();
}

// ---------------------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------------------

LibretroVulkanFrontend::LibretroVulkanFrontend() : impl_(new Impl()) {}

LibretroVulkanFrontend::~LibretroVulkanFrontend() {
    shutdown();
    delete impl_;
}

bool LibretroVulkanFrontend::is_moltenvk_available() {
    return moltenvk_gipa() != nullptr;
}

void LibretroVulkanFrontend::set_negotiation_interface(const void* iface) {
    const auto* neg = static_cast<const retro_hw_render_context_negotiation_interface_vulkan*>(iface);
    if (neg && neg->interface_type != RETRO_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_VULKAN) {
        neg = nullptr;
    }
    impl_->negotiation = neg;
}

bool LibretroVulkanFrontend::init() {
    if (impl_->ready) {
        return true;
    }
    if (!impl_->create_instance() || !impl_->create_surface() || !impl_->create_device() ||
        !impl_->load_device_functions()) {
        shutdown();
        return false;
    }
    impl_->fill_interface();
    impl_->ready = true;
    return true;
}

bool LibretroVulkanFrontend::is_ready() const {
    return impl_->ready;
}

const retro_hw_render_interface* LibretroVulkanFrontend::hw_render_interface() const {
    if (!impl_->ready) {
        return nullptr;
    }
    return reinterpret_cast<const retro_hw_render_interface*>(&impl_->iface);
}

bool LibretroVulkanFrontend::readback(unsigned width, unsigned height, const void** out_pixels, size_t* out_pitch) {
    Impl& s = *impl_;
    if (!s.ready || !s.has_image || width == 0 || height == 0 || !out_pixels || !out_pitch) {
        return false;
    }
    const VkDeviceSize size = static_cast<VkDeviceSize>(width) * height * 4u;
    if (!s.ensure_readback_resources(size)) {
        return false;
    }

    const VkImageLayout layout =
        s.image_layout == VK_IMAGE_LAYOUT_UNDEFINED ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : s.image_layout;
    VkImageSubresourceRange range = s.image_range;
    if (range.aspectMask == 0) {
        range.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    }
    range.levelCount = range.levelCount == 0 ? 1 : range.levelCount;
    range.layerCount = range.layerCount == 0 ? 1 : range.layerCount;

    s.vkResetCommandBuffer(s.cmd, 0);
    VkCommandBufferBeginInfo begin{};
    begin.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    begin.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    s.vkBeginCommandBuffer(s.cmd, &begin);

    VkImageMemoryBarrier to_src{};
    to_src.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    to_src.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT | VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
    to_src.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    to_src.oldLayout = layout;
    to_src.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    to_src.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    to_src.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    to_src.image = s.image;
    to_src.subresourceRange = range;
    s.vkCmdPipelineBarrier(s.cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0,
                           nullptr, 0, nullptr, 1, &to_src);

    VkBufferImageCopy region{};
    region.bufferOffset = 0;
    region.bufferRowLength = 0;
    region.bufferImageHeight = 0;
    region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.imageSubresource.mipLevel = range.baseMipLevel;
    region.imageSubresource.baseArrayLayer = range.baseArrayLayer;
    region.imageSubresource.layerCount = 1;
    region.imageExtent = {width, height, 1};
    s.vkCmdCopyImageToBuffer(s.cmd, s.image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, s.buffer, 1, &region);

    VkImageMemoryBarrier back = to_src;
    back.srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    back.dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
    back.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    back.newLayout = layout;
    s.vkCmdPipelineBarrier(s.cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0,
                           nullptr, 0, nullptr, 1, &back);

    VkBufferMemoryBarrier host_read{};
    host_read.sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER;
    host_read.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    host_read.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
    host_read.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    host_read.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    host_read.buffer = s.buffer;
    host_read.offset = 0;
    host_read.size = VK_WHOLE_SIZE;
    s.vkCmdPipelineBarrier(s.cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 0, nullptr, 1,
                           &host_read, 0, nullptr);
    s.vkEndCommandBuffer(s.cmd);

    std::vector<VkPipelineStageFlags> wait_stages(
        s.wait_semaphores.size(),
        VK_PIPELINE_STAGE_TRANSFER_BIT | VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT);
    VkSubmitInfo submit{};
    submit.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    submit.waitSemaphoreCount = static_cast<uint32_t>(s.wait_semaphores.size());
    submit.pWaitSemaphores = s.wait_semaphores.empty() ? nullptr : s.wait_semaphores.data();
    submit.pWaitDstStageMask = wait_stages.empty() ? nullptr : wait_stages.data();
    submit.commandBufferCount = 1;
    submit.pCommandBuffers = &s.cmd;
    if (s.signal_semaphore != VK_NULL_HANDLE) {
        submit.signalSemaphoreCount = 1u;
        submit.pSignalSemaphores = &s.signal_semaphore;
    }
    VkResult res;
    {
        std::lock_guard<std::mutex> guard(s.queue_mutex);
        res = s.vkQueueSubmit(s.context.queue, 1, &submit, s.fence);
    }
    s.wait_semaphores.clear();
    s.signal_semaphore = VK_NULL_HANDLE;
    if (res != VK_SUCCESS) {
        s.error = "readback vkQueueSubmit failed (" + std::to_string(res) + ")";
        return false;
    }
    const VkResult wait_res = s.vkWaitForFences(s.context.device, 1, &s.fence, VK_TRUE, UINT64_MAX);
    s.vkResetFences(s.context.device, 1, &s.fence);
    if (wait_res != VK_SUCCESS) {
        s.error = "readback vkWaitForFences failed (" + std::to_string(wait_res) + ")";
        return false;
    }

    if (!s.memory_coherent) {
        VkMappedMemoryRange mr{};
        mr.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE;
        mr.memory = s.memory;
        mr.offset = 0;
        mr.size = VK_WHOLE_SIZE;
        s.vkInvalidateMappedMemoryRanges(s.context.device, 1, &mr);
    }

    s.sync_index = (s.sync_index + 1u) & 0x1u;

    switch (s.image_format) {
        case VK_FORMAT_R8G8B8A8_UNORM:
        case VK_FORMAT_R8G8B8A8_SRGB:
        case VK_FORMAT_A8B8G8R8_UNORM_PACK32:
        case VK_FORMAT_A8B8G8R8_SRGB_PACK32: {
            // RGBA bytes -> XRGB8888 (little-endian BGRA bytes): swap R and B.
            const size_t pixels = static_cast<size_t>(width) * height;
            if (s.swizzled.size() < pixels) {
                s.swizzled.resize(pixels);
            }
            const auto* src = static_cast<const uint32_t*>(s.mapped);
            uint32_t* dst = s.swizzled.data();
            for (size_t i = 0; i < pixels; ++i) {
                const uint32_t p = src[i];
                dst[i] = (p & 0xFF00FF00u) | ((p & 0x000000FFu) << 16) | ((p & 0x00FF0000u) >> 16);
            }
            *out_pixels = dst;
            break;
        }
        default:
            // B8G8R8A8_* already matches XRGB8888 in memory.
            *out_pixels = s.mapped;
            break;
    }
    *out_pitch = static_cast<size_t>(width) * 4u;
    return true;
}

void LibretroVulkanFrontend::shutdown() {
    Impl& s = *impl_;
    if (s.context.device != VK_NULL_HANDLE && s.vkDeviceWaitIdle) {
        s.vkDeviceWaitIdle(s.context.device);
    }
    s.destroy_readback_resources();
    if (s.context.device != VK_NULL_HANDLE) {
        if (s.negotiation && s.negotiation->destroy_device) {
            s.negotiation->destroy_device();
        }
        // PPSSPP's libretro wrapper turns its own vkDestroyDevice into a no-op: the frontend
        // owns the device it helped create.
        PFN_vkDestroyDevice destroy = s.vkDestroyDevice;
        if (!destroy && s.gdpa) {
            destroy = reinterpret_cast<PFN_vkDestroyDevice>(s.gdpa(s.context.device, "vkDestroyDevice"));
        }
        if (destroy) {
            destroy(s.context.device, nullptr);
        }
    }
    if (s.surface != VK_NULL_HANDLE && s.vkDestroySurfaceKHR) {
        s.vkDestroySurfaceKHR(s.instance, s.surface, nullptr);
    }
    if (s.instance != VK_NULL_HANDLE && s.vkDestroyInstance) {
        s.vkDestroyInstance(s.instance, nullptr);
    }
    s.layer = nil;
    s.surface = VK_NULL_HANDLE;
    s.instance = VK_NULL_HANDLE;
    std::memset(&s.context, 0, sizeof(s.context));
    std::memset(&s.iface, 0, sizeof(s.iface));
    s.has_image = false;
    s.wait_semaphores.clear();
    s.signal_semaphore = VK_NULL_HANDLE;
    s.ready = false;
    s.sync_index = 0;
    s.negotiation = nullptr;
    // MoltenVK stays loaded for the process lifetime (dlclose of Metal-backed drivers is unsafe).
}

const char* LibretroVulkanFrontend::last_error() const {
    return impl_->error.c_str();
}

} // namespace kernelplay
