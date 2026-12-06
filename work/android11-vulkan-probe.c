/* Minimal Vulkan capability probe for the isolated Android 11 guest. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define VK_USE_PLATFORM_ANDROID_KHR 1
#include <vulkan/vulkan.h>

static void print_version(const char *name, uint32_t version) {
    printf("%s=%u.%u.%u\n", name, VK_VERSION_MAJOR(version),
           VK_VERSION_MINOR(version), VK_VERSION_PATCH(version));
}

int main(void) {
    uint32_t loader = VK_API_VERSION_1_0;
    PFN_vkEnumerateInstanceVersion enumerate_instance_version =
        (PFN_vkEnumerateInstanceVersion)vkGetInstanceProcAddr(NULL, "vkEnumerateInstanceVersion");
    if (enumerate_instance_version) enumerate_instance_version(&loader);
    print_version("LOADER_API", loader);

    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "rekindle-vulkan-probe",
        .apiVersion = loader,
    };
    const char *instance_extensions[] = {
        VK_KHR_SURFACE_EXTENSION_NAME,
        VK_KHR_ANDROID_SURFACE_EXTENSION_NAME,
    };
    VkInstanceCreateInfo create = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
        .enabledExtensionCount = 2,
        .ppEnabledExtensionNames = instance_extensions,
    };
    VkInstance instance = VK_NULL_HANDLE;
    VkResult result = vkCreateInstance(&create, NULL, &instance);
    if (result != VK_SUCCESS) {
        printf("vkCreateInstance=%d\n", result);
        return 1;
    }
    uint32_t count = 0;
    result = vkEnumeratePhysicalDevices(instance, &count, NULL);
    if (result != VK_SUCCESS || count == 0) {
        printf("vkEnumeratePhysicalDevices=%d count=%u\n", result, count);
        vkDestroyInstance(instance, NULL);
        return 1;
    }
    VkPhysicalDevice device;
    count = 1;
    result = vkEnumeratePhysicalDevices(instance, &count, &device);
    if ((result != VK_SUCCESS && result != VK_INCOMPLETE) || count != 1) {
        vkDestroyInstance(instance, NULL);
        return 1;
    }
    VkPhysicalDeviceProperties properties;
    VkPhysicalDeviceFeatures features;
    vkGetPhysicalDeviceProperties(device, &properties);
    vkGetPhysicalDeviceFeatures(device, &features);
    print_version("DEVICE_API", properties.apiVersion);
    printf("DEVICE_NAME=%s\n", properties.deviceName);
    printf("FEATURE_logicOp=%u\n", features.logicOp);

    uint32_t extension_count = 0;
    VkExtensionProperties *extensions = NULL;
    do {
        free(extensions);
        extensions = NULL;
        result = vkEnumerateDeviceExtensionProperties(device, NULL, &extension_count, NULL);
        if (result != VK_SUCCESS || extension_count == 0)
            break;
        extensions = calloc(extension_count, sizeof(*extensions));
        if (!extensions) {
            result = VK_ERROR_OUT_OF_HOST_MEMORY;
            break;
        }
        result = vkEnumerateDeviceExtensionProperties(device, NULL, &extension_count, extensions);
    } while (result == VK_INCOMPLETE);
    if (result != VK_SUCCESS) {
        fprintf(stderr, "vkEnumerateDeviceExtensionProperties=%d\n", result);
        free(extensions);
        vkDestroyInstance(instance, NULL);
        return 1;
    }
    const char *wanted[] = {
        "VK_EXT_custom_border_color", "VK_KHR_timeline_semaphore",
        "VK_KHR_dynamic_rendering", "VK_KHR_maintenance1",
        VK_EXT_ROBUSTNESS_2_EXTENSION_NAME, "VK_KHR_robustness2",
    };
    int robustness2 = 0;
    for (unsigned i = 0; i < sizeof(wanted) / sizeof(wanted[0]); ++i) {
        int found = 0;
        for (uint32_t j = 0; j < extension_count; ++j)
            if (strcmp(wanted[i], extensions[j].extensionName) == 0) found = 1;
        printf("EXT_%s=%d\n", wanted[i], found);
        if (found && (strcmp(wanted[i], VK_EXT_ROBUSTNESS_2_EXTENSION_NAME) == 0 ||
                      strcmp(wanted[i], "VK_KHR_robustness2") == 0))
            robustness2 = 1;
    }
    if (robustness2 && loader >= VK_API_VERSION_1_1 && properties.apiVersion >= VK_API_VERSION_1_1) {
        PFN_vkGetPhysicalDeviceFeatures2 query = (PFN_vkGetPhysicalDeviceFeatures2)
                vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceFeatures2");
        if (query) {
            VkPhysicalDeviceRobustness2FeaturesEXT robust = {
                .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT
            };
            VkPhysicalDeviceFeatures2 caps = {
                .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &robust
            };
            query(device, &caps);
            printf("FEATURE_nullDescriptor=%u\n", robust.nullDescriptor);
        }
    }
    free(extensions);
    vkDestroyInstance(instance, NULL);
    return 0;
}
