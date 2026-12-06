/* Android 11 gfxstream guest test. Build with the API 30 NDK and -lvulkan. */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <vulkan/vulkan.h>

enum { word_count = 1024 };
static const VkDeviceSize bytes = word_count * sizeof(uint32_t);

typedef struct {
    VkBuffer handle;
    VkDeviceMemory memory;
} Buffer;

static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static VkResult make_buffer(VkDevice device, const VkPhysicalDeviceMemoryProperties *props,
                            VkBufferUsageFlags usage, VkMemoryPropertyFlags required, Buffer *b) {
    VkBufferCreateInfo info = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = bytes,
                               .usage = usage, .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
    VkResult result = vkCreateBuffer(device, &info, NULL, &b->handle);
    if (result != VK_SUCCESS)
        return result;
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(device, b->handle, &req);
    uint32_t i = 0;
    for (; i < props->memoryTypeCount; ++i) {
        if ((req.memoryTypeBits & (1u << i)) &&
            (props->memoryTypes[i].propertyFlags & required) == required)
            break;
    }
    if (i == props->memoryTypeCount)
        return VK_ERROR_FEATURE_NOT_PRESENT;
    VkMemoryAllocateInfo alloc = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                  .allocationSize = req.size, .memoryTypeIndex = i};
    result = vkAllocateMemory(device, &alloc, NULL, &b->memory);
    if (result == VK_SUCCESS)
        result = vkBindBufferMemory(device, b->handle, b->memory, 0);
    return result;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    char *end = NULL;
    const long frames = strtol(argv[1], &end, 10);
    if (*end || frames < 1 || frames > 500) return 2;
    uint64_t times[500];
    VkInstance instance = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    Buffer src = {0}, dst = {0};
    void *mapped = NULL;
    VkQueueFamilyProperties *queues = NULL;
    int ok = 0;
    VkResult r;
#define CHECK(call) do { r = (call); if (r != VK_SUCCESS) { \
    fprintf(stderr, "%s failed (%d)\n", #call, r); goto done; } } while (0)

    const char *extensions[] = {"VK_KHR_surface", "VK_KHR_android_surface"};
    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "Rekindle transfer test", .apiVersion = VK_API_VERSION_1_1};
    VkInstanceCreateInfo ii = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app, .enabledExtensionCount = 2, .ppEnabledExtensionNames = extensions};
    CHECK(vkCreateInstance(&ii, NULL, &instance));
    uint32_t n = 1;
    VkPhysicalDevice gpu;
    r = vkEnumeratePhysicalDevices(instance, &n, &gpu);
    if (!n || (r != VK_SUCCESS && r != VK_INCOMPLETE)) {
        fprintf(stderr, "no physical device (%d)\n", r);
        goto done;
    }
    VkPhysicalDeviceProperties properties;
    vkGetPhysicalDeviceProperties(gpu, &properties);
    printf("DEVICE_NAME=%s\n", properties.deviceName);
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &n, NULL);
    if (!n || !(queues = calloc(n, sizeof(*queues)))) goto done;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &n, queues);
    uint32_t family = 0;
    for (; family < n; ++family) {
        if (queues[family].queueCount && (queues[family].queueFlags &
                (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT))) break;
    }
    if (family == n) goto done;
    float priority = 1.f;
    VkDeviceQueueCreateInfo qi = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = family, .queueCount = 1, .pQueuePriorities = &priority};
    VkDeviceCreateInfo di = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi};
    CHECK(vkCreateDevice(gpu, &di, NULL, &device));
    VkQueue queue;
    vkGetDeviceQueue(device, family, 0, &queue);
    VkPhysicalDeviceMemoryProperties props;
    vkGetPhysicalDeviceMemoryProperties(gpu, &props);
    CHECK(make_buffer(device, &props, VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, 0, &src));
    CHECK(make_buffer(device, &props, VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT, &dst));
    CHECK(vkMapMemory(device, dst.memory, 0, VK_WHOLE_SIZE, 0, &mapped));
    VkCommandPoolCreateInfo pi = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, .queueFamilyIndex = family};
    CHECK(vkCreateCommandPool(device, &pi, NULL, &pool));
    VkCommandBuffer cmd;
    VkCommandBufferAllocateInfo ci = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = pool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1};
    CHECK(vkAllocateCommandBuffers(device, &ci, &cmd));
    VkFenceCreateInfo fi = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    CHECK(vkCreateFence(device, &fi, NULL, &fence));
    VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
    VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1, .pCommandBuffers = &cmd};
    VkBufferCopy copy = {.size = bytes};
    VkMemoryBarrier read_src = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT};
    VkMemoryBarrier read_dst = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT};
    VkMappedMemoryRange range = {.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
        .memory = dst.memory, .size = VK_WHOLE_SIZE};
    struct rusage before, after;
    if (getrusage(RUSAGE_SELF, &before)) goto done;
    for (unsigned i = 0; i < (unsigned)frames; ++i) {
        const uint32_t expected = UINT32_C(0x71264a3b) + i * UINT32_C(0x19660d);
        uint64_t start = now_ns();
        CHECK(vkResetCommandBuffer(cmd, 0));
        CHECK(vkBeginCommandBuffer(cmd, &begin));
        vkCmdFillBuffer(cmd, src.handle, 0, bytes, expected);
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                             0, 1, &read_src, 0, NULL, 0, NULL);
        vkCmdCopyBuffer(cmd, src.handle, dst.handle, 1, &copy);
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                             0, 1, &read_dst, 0, NULL, 0, NULL);
        CHECK(vkEndCommandBuffer(cmd));
        CHECK(vkResetFences(device, 1, &fence));
        CHECK(vkQueueSubmit(queue, 1, &submit, fence));
        CHECK(vkWaitForFences(device, 1, &fence, VK_TRUE, UINT64_C(5000000000)));
        CHECK(vkInvalidateMappedMemoryRanges(device, 1, &range));
        const uint32_t *words = mapped;
        for (unsigned j = 0; j < word_count; ++j) {
            if (words[j] != expected) {
                fprintf(stderr, "mismatch at submission %u, word %u\n", i, j);
                goto done;
            }
        }
        times[i] = now_ns() - start;
    }
    if (getrusage(RUSAGE_SELF, &after)) goto done;
    int64_t cpu_us = ((after.ru_utime.tv_sec - before.ru_utime.tv_sec) +
                      (after.ru_stime.tv_sec - before.ru_stime.tv_sec)) * INT64_C(1000000)
                    + after.ru_utime.tv_usec - before.ru_utime.tv_usec
                    + after.ru_stime.tv_usec - before.ru_stime.tv_usec;
    printf("transfer_verified=%ld words_per_submission=%d cpu_us=%" PRId64
           " voluntary=%ld involuntary=%ld\n", frames, word_count, cpu_us,
           after.ru_nvcsw - before.ru_nvcsw, after.ru_nivcsw - before.ru_nivcsw);
    printf("transfer_ns");
    for (int i = 0; i < frames; ++i) printf(" %" PRIu64, times[i]);
    putchar('\n');
    ok = 1;
done:
    free(queues);
    if (device) {
        vkDeviceWaitIdle(device);
        if (mapped) vkUnmapMemory(device, dst.memory);
        if (fence) vkDestroyFence(device, fence, NULL);
        if (pool) vkDestroyCommandPool(device, pool, NULL);
        if (src.handle) vkDestroyBuffer(device, src.handle, NULL);
        if (dst.handle) vkDestroyBuffer(device, dst.handle, NULL);
        if (src.memory) vkFreeMemory(device, src.memory, NULL);
        if (dst.memory) vkFreeMemory(device, dst.memory, NULL);
        vkDestroyDevice(device, NULL);
    }
    if (instance) vkDestroyInstance(instance, NULL);
    return ok ? 0 : 1;
}
