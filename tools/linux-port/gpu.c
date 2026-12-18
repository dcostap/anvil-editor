/* Headless Vulkan 1.1 capability probe. No display connection or SDK loader at build time. */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan_core.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LOAD(fn) PFN_##fn fn = (PFN_##fn)lookup(instance, #fn); if (!fn) return 1
#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
  fprintf(stderr, "%s: %d\n", #call, r); return 1; } } while (0)

static int has(const VkExtensionProperties *extensions, uint32_t count, const char *name) {
  for (uint32_t i = 0; i < count; i++)
    if (!strcmp(extensions[i].extensionName, name)) return 1;
  return 0;
}

int main(void) {
  void *lib = dlopen("libvulkan.so.1", RTLD_NOW);
  if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
  PFN_vkGetInstanceProcAddr lookup = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr");
  if (!lookup) return 1;
  VkInstance instance = VK_NULL_HANDLE;
  LOAD(vkCreateInstance);
  VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1};
  VkInstanceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
  CHECK(vkCreateInstance(&info, NULL, &instance));
  LOAD(vkDestroyInstance);
  LOAD(vkEnumeratePhysicalDevices);
  LOAD(vkGetPhysicalDeviceProperties);
  LOAD(vkEnumerateDeviceExtensionProperties);
  LOAD(vkGetPhysicalDeviceImageFormatProperties2);
  LOAD(vkGetPhysicalDeviceExternalSemaphoreProperties);
  uint32_t count = 0;
  CHECK(vkEnumeratePhysicalDevices(instance, &count, NULL));
  if (!count) return 1;
  VkPhysicalDevice *devices = calloc(count, sizeof(*devices));
  if (!devices) return 1;
  CHECK(vkEnumeratePhysicalDevices(instance, &count, devices));
  for (uint32_t i = 0; i < count; i++) {
    VkPhysicalDevice dev = devices[i];
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(dev, &props);
    printf("%s (type %d%s)\n", props.deviceName, props.deviceType,
           props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU ? ", software" : "");
    if (props.apiVersion < VK_API_VERSION_1_1) { puts("  needs Vulkan 1.1"); continue; }
    uint32_t n = 0;
    CHECK(vkEnumerateDeviceExtensionProperties(dev, NULL, &n, NULL));
    VkExtensionProperties *ext = calloc(n, sizeof(*ext));
    if (!ext) return 1;
    CHECK(vkEnumerateDeviceExtensionProperties(dev, NULL, &n, ext));
    int memory = has(ext, n, VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME);
    int dma = has(ext, n, VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME);
    int modifiers = has(ext, n, VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME);
    int semaphore = has(ext, n, VK_KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME);
    printf("  memory_fd=%d dma_buf=%d drm_modifiers=%d semaphore_fd=%d\n", memory, dma, modifiers, semaphore);
    free(ext);
    if (memory) {
      VkPhysicalDeviceExternalImageFormatInfo handle = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
        .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT};
      VkPhysicalDeviceImageFormatInfo2 request = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2, .pNext = &handle,
        .format = VK_FORMAT_B8G8R8A8_UNORM, .type = VK_IMAGE_TYPE_2D, .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT};
      VkExternalImageFormatProperties external = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES};
      VkImageFormatProperties2 result = {.sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = &external};
      VkResult r = vkGetPhysicalDeviceImageFormatProperties2(dev, &request, &result);
      if (r != VK_SUCCESS && r != VK_ERROR_FORMAT_NOT_SUPPORTED) return 1;
      VkExternalMemoryFeatureFlags f = external.externalMemoryProperties.externalMemoryFeatures;
      printf("  BGRA optimal opaque fd: import=%d export=%d dedicated_only=%d\n",
             !!(f & VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT), !!(f & VK_EXTERNAL_MEMORY_FEATURE_EXPORTABLE_BIT),
             !!(f & VK_EXTERNAL_MEMORY_FEATURE_DEDICATED_ONLY_BIT));
    }
    if (semaphore) {
      VkPhysicalDeviceExternalSemaphoreInfo request = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO,
        .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_OPAQUE_FD_BIT};
      VkExternalSemaphoreProperties result = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES};
      vkGetPhysicalDeviceExternalSemaphoreProperties(dev, &request, &result);
      printf("  binary semaphore opaque fd: import=%d export=%d\n",
             !!(result.externalSemaphoreFeatures & VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT),
             !!(result.externalSemaphoreFeatures & VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT));
    }
  }
  free(devices);
  vkDestroyInstance(instance, NULL);
  dlclose(lib);
  return 0;
}
