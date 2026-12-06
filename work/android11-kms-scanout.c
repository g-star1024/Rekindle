// Diskless initramfs test for the Android 11 kernel and gfxstream GPU.
#include <drm/drm.h>
#include <drm/drm_fourcc.h>
#include <drm/virtgpu_drm.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <time.h>
#include <unistd.h>

static void stop(int success) {
    printf("R11_END %s\n", success ? "pass" : "fail");
    fflush(stdout);
    sleep(success ? 8 : 1);
    reboot(RB_POWER_OFF);
    for (;;) pause();
}
static void must(int ok, const char *phase) {
    if (!ok) {
        printf("R11_ERROR %s errno=%d\n", phase, errno);
        stop(0);
    }
}
static double ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return 1000.0 * t.tv_sec + t.tv_nsec / 1000000.0;
}
static uint32_t pattern(unsigned i, unsigned frame) {
    return 0xff000000U | ((((i >> 8) + frame) & 255) << 16) | (((i * 13U + frame) & 255) << 8) |
           ((i * 7U + frame) & 255);
}
static int ready(const char *path) {
    int fd = -1;
    for (int i = 0; fd < 0 && i < 120; i++) {
        fd = open(path, O_RDWR | O_CLOEXEC);
        if (fd < 0) usleep(100000);
    }
    return fd;
}
enum {
    gfxstream_gles_capset = 8,
    pipe_texture_2d = 2,
    virgl_bgrx8 = 2,
    bind_render_target = 1 << 1,
    bind_sampler_view = 1 << 3,
    bind_scanout = 1 << 18
};
enum { width = 1920, height = 1080, bytes = width * height * 4 };
struct surface {
    uint32_t handle;
    uint32_t fb;
    uint32_t *pixels;
};

static struct surface make_surface(int card) {
    struct drm_virtgpu_resource_create res = {
        .target = pipe_texture_2d,
        .format = virgl_bgrx8,
        .bind = bind_render_target | bind_sampler_view | bind_scanout,
        .width = width,
        .height = height,
        .depth = 1,
        .array_size = 1,
        .size = bytes,
        .stride = width * 4};
    must(!ioctl(card, DRM_IOCTL_VIRTGPU_RESOURCE_CREATE, &res), "create scanout");
    struct drm_virtgpu_map map = {.handle = res.bo_handle};
    must(!ioctl(card, DRM_IOCTL_VIRTGPU_MAP, &map), "map resource offset");
    uint32_t *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, card, map.offset);
    must(p != MAP_FAILED, "map resource");
    struct drm_mode_fb_cmd2 fb = {.width = width,
                                  .height = height,
                                  .pixel_format = DRM_FORMAT_XRGB8888,
                                  .handles = {res.bo_handle},
                                  .pitches = {width * 4}};
    must(!ioctl(card, DRM_IOCTL_MODE_ADDFB2, &fb), "register framebuffer");
    return (struct surface){.handle = res.bo_handle, .pixels = p, .fb = fb.fb_id};
}

int main(void) {
    if (getpid() != 1) return 2;
    mount("devtmpfs", "/dev", "devtmpfs", 0, "");
    int console = open("/dev/ttyS0", O_RDWR);
    if (console >= 0) {
        dup2(console, 0);
        dup2(console, 1);
        dup2(console, 2);
    }
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("R11_INIT\n");
    int card = ready("/dev/dri/card0");
    must(card >= 0, "virtio DRM primary node");
    struct drm_virtgpu_context_set_param param = {.param = VIRTGPU_CONTEXT_PARAM_CAPSET_ID,
                                                  .value = gfxstream_gles_capset};
    struct drm_virtgpu_context_init init = {.num_params = 1, .ctx_set_params = (uintptr_t)&param};
    must(!ioctl(card, DRM_IOCTL_VIRTGPU_CONTEXT_INIT, &init), "guest GLES transport context");
    uint32_t id = 0, connector = 0;
    struct drm_mode_card_res ids = {.crtc_id_ptr = (uintptr_t)&id,
                                    .connector_id_ptr = (uintptr_t)&connector,
                                    .count_crtcs = 1,
                                    .count_connectors = 1};
    must(!ioctl(card, DRM_IOCTL_MODE_GETRESOURCES, &ids) && ids.count_crtcs == 1 &&
             ids.count_connectors == 1,
         "single display");
    struct drm_mode_crtc crtc = {.crtc_id = id};
    must(!ioctl(card, DRM_IOCTL_MODE_GETCRTC, &crtc), "get initial mode");
    struct drm_mode_get_connector output = {.connector_id = connector};
    must(!ioctl(card, DRM_IOCTL_MODE_GETCONNECTOR, &output) && output.count_modes > 0,
         "connector modes");
    unsigned capacity = output.count_modes;
    struct drm_mode_modeinfo *modes = calloc(capacity, sizeof(*modes));
    must(modes != NULL, "allocate modes");
    output.modes_ptr = (uintptr_t)modes;
    output.count_props = 0;
    output.count_encoders = 0;
    must(!ioctl(card, DRM_IOCTL_MODE_GETCONNECTOR, &output) && output.count_modes <= capacity,
         "read modes");
    crtc.mode_valid = 0;
    for (unsigned i = 0; i < output.count_modes; i++) {
        if (modes[i].hdisplay == width && modes[i].vdisplay == height) {
            crtc.mode = modes[i];
            crtc.mode_valid = 1;
            break;
        }
    }
    free(modes);
    must(crtc.mode_valid, "1920x1080 mode available");
    crtc.set_connectors_ptr = (uintptr_t)&connector;
    crtc.count_connectors = 1;
    struct surface planes[2] = {make_surface(card), make_surface(card)};
    for (unsigned n = 0; n < 32; n++) {
        struct surface surf = planes[n % 2];
        struct drm_virtgpu_3d_wait wait = {.handle = surf.handle};
        struct drm_virtgpu_3d_transfer_to_host to = {.bo_handle = surf.handle,
                                                     .box = {.w = width, .h = height, .d = 1}};
        struct drm_virtgpu_3d_transfer_from_host from = {.bo_handle = surf.handle,
                                                         .box = {.w = width, .h = height, .d = 1}};
        double start = ms();
        for (unsigned i = 0; i < width * height; i++) surf.pixels[i] = pattern(i, n);
        must(!ioctl(card, DRM_IOCTL_VIRTGPU_TRANSFER_TO_HOST, &to) &&
                 !ioctl(card, DRM_IOCTL_VIRTGPU_WAIT, &wait),
             "upload");
        double begin_flip = ms();
        if (n == 0) {
            crtc.fb_id = surf.fb;
            must(!ioctl(card, DRM_IOCTL_MODE_SETCRTC, &crtc), "initial modeset");
        } else {
            struct drm_mode_crtc_page_flip flip = {
                .crtc_id = id, .fb_id = surf.fb, .flags = DRM_MODE_PAGE_FLIP_EVENT, .user_data = n};
            must(!ioctl(card, DRM_IOCTL_MODE_PAGE_FLIP, &flip), "page flip");
            struct pollfd pollfd = {.fd = card, .events = POLLIN};
            must(poll(&pollfd, 1, 4000) == 1, "flip event timeout");
            struct drm_event_vblank ev = {0};
            must(read(card, &ev, sizeof(ev)) == sizeof(ev) &&
                     ev.base.type == DRM_EVENT_FLIP_COMPLETE && ev.user_data == n,
                 "flip completion");
        }
        double flip_ms = ms() - begin_flip;
        // Invalidate the guest copy so only a real transfer from the host can pass.
        memset(surf.pixels, 0xba, bytes);
        must(!ioctl(card, DRM_IOCTL_VIRTGPU_TRANSFER_FROM_HOST, &from) &&
                 !ioctl(card, DRM_IOCTL_VIRTGPU_WAIT, &wait),
             "guest download");
        for (unsigned i = 0; i < width * height; i++)
            must(surf.pixels[i] == pattern(i, n), "matching guest pixels");
        printf("R11_FRAME %u %.2f flip %.2f\n", n, ms() - start, flip_ms);
    }
    stop(1);
}
