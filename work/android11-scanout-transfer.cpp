#include <algorithm>
#include <charconv>
#include <chrono>
#include <string_view>
#ifdef __APPLE__
#include <libproc.h>
#include <sys/resource.h>
#include <unistd.h>
#endif
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "gfxstream/virtio-gpu-gfxstream-renderer.h"
#include "virtio_gpu_format_utils.h"

static void fence(void*, stream_renderer_fence*) {}
static void require(bool ok, const char* where) {
    if (!ok) {
        std::fprintf(stderr, "failed %s\n", where);
        std::exit(1);
    }
}

static void testTransfers(uint32_t handle, uint32_t format, unsigned width, unsigned height,
                          unsigned cycle = 0) {
    const size_t bytes = size_t(width) * height * 4;
    std::vector<unsigned char> input(bytes), output(bytes + 32, 0x9b), backing(bytes);
    struct iovec backingIov = {backing.data(), bytes};
    struct iovec inputIov = {input.data(), bytes}, outputIov = {output.data() + 16, bytes};
    stream_renderer_resource_create_args createArgs = {};
    createArgs.handle = handle;
    createArgs.target = 2;
    createArgs.format = format;
    createArgs.bind = VIRGL_BIND_RENDER_TARGET | VIRGL_BIND_SAMPLER_VIEW;
    createArgs.width = width;
    createArgs.height = height;
    createArgs.depth = 1;
    createArgs.array_size = 1;
    require(stream_renderer_resource_create(&createArgs, &backingIov, 1) == 0, "create");
    stream_renderer_box box = {0, 0, 0, width, height, 1};
    for (unsigned frame = 0; frame < 12; frame++) {
        for (unsigned y = 0; y < height; y++)
            for (unsigned x = 0; x < width; x++) {
                auto i = 4 * (size_t(y) * width + x);
                input[i] = x + 13 * frame + cycle;
                input[i + 1] = y + 17 * frame + 3 * cycle;
                input[i + 2] = (x ^ y) + 5 * frame + 7 * cycle;
                const bool hasAlpha =
                    format == VIRGL_FORMAT_R8G8B8A8_UNORM || format == VIRGL_FORMAT_B8G8R8A8_UNORM;
                input[i + 3] = hasAlpha ? (x + y + frame + cycle) & 255 : 255;
            }
        std::fill(output.begin() + 16, output.end() - 16, 0xba);
        require(stream_renderer_transfer_write_iov(handle, 0, 0, 0, 0, &box, 0, &inputIov, 1) == 0,
                "write");
        auto start = std::chrono::steady_clock::now();
        require(stream_renderer_transfer_read_iov(handle, 0, 0, 0, 0, &box, 0, &outputIov, 1) == 0,
                "read");
        auto elapsedMs =
            std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start)
                .count();
        const bool matches = std::memcmp(input.data(), output.data() + 16, bytes) == 0;
        bool guards =
            std::all_of(output.begin(), output.begin() + 16, [](auto x) { return x == 0x9b; }) &&
            std::all_of(output.end() - 16, output.end(), [](auto x) { return x == 0x9b; });
        std::printf("transfer %u %ux%u %u %.3f %d %d\n", format, width, height, frame, elapsedMs,
                    matches, guards);
        require(matches && guards, "pixels");
    }
    stream_renderer_resource_unref(handle);
}
static void reportCycle(unsigned cycle) {
#ifdef __APPLE__
    rusage_info_v4 usage{};
    require(
        proc_pid_rusage(getpid(), RUSAGE_INFO_V4, reinterpret_cast<rusage_info_t*>(&usage)) == 0,
        "process memory accounting");
    std::printf("cycle %u resident=%llu footprint=%llu\n", cycle,
                static_cast<unsigned long long>(usage.ri_resident_size),
                static_cast<unsigned long long>(usage.ri_phys_footprint));
#else
    std::printf("cycle %u\n", cycle);
#endif
    std::fflush(stdout);
}

int main(int argc, char** argv) {
    const bool resize = argc >= 2 && std::string_view(argv[1]) == "--resize";
    unsigned cycles = 3;
    if (argc == 3 && resize) {
        const std::string_view value(argv[2]);
        auto parsed = std::from_chars(value.data(), value.data() + value.size(), cycles);
        if (parsed.ec != std::errc() || parsed.ptr != value.data() + value.size() || !cycles)
            return 2;
    } else if (argc != 1 && !(argc == 2 && resize)) {
        return 2;
    }
    uint64_t cookie = 0;
    stream_renderer_param params[] = {
        {STREAM_RENDERER_PARAM_USER_DATA, reinterpret_cast<uintptr_t>(&cookie)},
        {STREAM_RENDERER_PARAM_FENCE_CALLBACK, reinterpret_cast<uintptr_t>(&fence)},
        {STREAM_RENDERER_PARAM_RENDERER_FLAGS, STREAM_RENDERER_FLAGS_USE_EGL_BIT |
                                                   STREAM_RENDERER_FLAGS_USE_SURFACELESS_BIT |
                                                   STREAM_RENDERER_FLAGS_USE_GLES_BIT},
        {STREAM_RENDERER_PARAM_WIN0_WIDTH, 64},
        {STREAM_RENDERER_PARAM_WIN0_HEIGHT, 64}};
    require(stream_renderer_init(params, sizeof(params) / sizeof(params[0])) == 0, "init");
    if (resize) {
        // Recreate the resource under the same handle, grow and shrink the
        // frame, and alternate X/A channel formats like a rotating scanout.
        for (unsigned i = 0; i < cycles; ++i) {
            testTransfers(120, VIRGL_FORMAT_R8G8B8A8_UNORM, 960, 540, i);
            testTransfers(120, VIRGL_FORMAT_B8G8R8X8_UNORM, 1920, 1080, i);
            testTransfers(120, VIRGL_FORMAT_R8G8B8X8_UNORM, 1280, 720, i);
            testTransfers(120, VIRGL_FORMAT_B8G8R8A8_UNORM, 2049, 1081, i);
            testTransfers(120, VIRGL_FORMAT_R8G8B8A8_UNORM, 67, 39, i);
            reportCycle(i + 1);
        }
    } else {
        testTransfers(101, VIRGL_FORMAT_R8G8B8A8_UNORM, 1920, 1080);
        testTransfers(102, VIRGL_FORMAT_B8G8R8A8_UNORM, 1920, 1080);
        testTransfers(103, VIRGL_FORMAT_R8G8B8A8_UNORM, 67, 39);
    }
    stream_renderer_teardown();
}
