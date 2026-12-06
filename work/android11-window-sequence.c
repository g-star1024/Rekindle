/* Android API 30 window sequence regression.
 * Build with i686-linux-android30-clang and -lEGL -lGLESv3 -lmediandk -landroid.
 * Usage: window-sequence LANES FRAMES_PER_LANE FINISH_AFTER_SWAP [--profile-es2]
 */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <android/hardware_buffer.h>
#include <dirent.h>
#include <errno.h>
#include <media/NdkImageReader.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

enum { side = 32 };
enum { max_frames = 500 };
typedef struct {
    EGLDisplay display;
    EGLConfig config;
    pthread_barrier_t *start;
    unsigned index, count, posted, good_source, good_consumer, good_fences, total_fences, api_errors;
    int wait_gpu;
    int profile_es2;
    uint64_t frame_ns[max_frames];
} Worker;

static uint64_t monotonic_ns(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

static int zink_flush_workers(void) {
    DIR *tasks = opendir("/proc/self/task");
    if (!tasks)
        return -1;
    int count = 0;
    struct dirent *task;
    while ((task = readdir(tasks))) {
        if (!strchr("0123456789", task->d_name[0]))
            continue;
        char path[300], name[64];
        snprintf(path, sizeof(path), "/proc/self/task/%s/comm", task->d_name);
        FILE *comm = fopen(path, "r");
        if (comm) {
            if (fgets(name, sizeof(name), comm) && strstr(name, ":zfq"))
                ++count;
            fclose(comm);
        }
    }
    closedir(tasks);
    return count;
}

static void color_for(unsigned lane, unsigned frame, uint8_t color[4]) {
    color[0] = (frame * 73 + lane * 67) & 255;
    color[1] = (frame * 31 + lane * 97 + 17) & 255;
    color[2] = (frame * 59 + lane * 13 + 43) & 255;
    color[3] = 255;
}

static int wait_fence(int fd) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    int status;
    do {
        status = poll(&p, 1, 1500);
    } while (status < 0 && errno == EINTR);
    close(fd);
    return status > 0 && (p.revents & POLLIN) && !(p.revents & (POLLERR | POLLNVAL));
}

static int verify_image(AImageReader *reader, const uint8_t expected[4], Worker *worker) {
    AImage *image = NULL;
    int fence = -1;
    media_status_t status = AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE;
    for (int i = 0; i < 100 && status == AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE; i++) {
        status = AImageReader_acquireNextImageAsync(reader, &image, &fence);
        if (status == AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE)
            usleep(2000);
    }
    if (status != AMEDIA_OK || !image)
        return -1;
    int good = -1;
    AHardwareBuffer *buffer;
    void *pixels;
    if (fence >= 0) {
        worker->total_fences++;
        if (!wait_fence(fence))
            goto done;
        worker->good_fences++;
    }
    if (AImage_getHardwareBuffer(image, &buffer) != AMEDIA_OK ||
        AHardwareBuffer_lock(buffer, AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN, -1, NULL, &pixels))
        goto done;
    AHardwareBuffer_Desc desc;
    AHardwareBuffer_describe(buffer, &desc);
    if (desc.width == side && desc.height == side && desc.stride >= side &&
        desc.format == AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM) {
        good = 1;
        for (unsigned y = 0; good && y < side; ++y)
            for (unsigned x = 0; x < side; ++x)
                if (memcmp((const uint8_t *)pixels + 4 * (y * desc.stride + x), expected, 4)) {
                    good = 0;
                    break;
                }
    }
    if (AHardwareBuffer_unlock(buffer, NULL))
        good = -1;
done:
    AImage_delete(image);
    return good;
}

static void *draw(void *arg) {
    Worker *w = arg;
    AImageReader *reader = NULL;
    ANativeWindow *window = NULL;
    EGLSurface surface = EGL_NO_SURFACE;
    EGLContext ctx = EGL_NO_CONTEXT;
    EGLint attrs[] = {EGL_CONTEXT_CLIENT_VERSION, w->profile_es2 ? 2 : 3, EGL_NONE};
    uint64_t usage = AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN | AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE;
    int initialized = AImageReader_newWithUsage(side, side, AIMAGE_FORMAT_RGBA_8888, usage, 2,
                                                &reader) == AMEDIA_OK &&
                      AImageReader_getWindow(reader, &window) == AMEDIA_OK;
    if (initialized) {
        ctx = eglCreateContext(w->display, w->config, EGL_NO_CONTEXT, attrs);
        surface = eglCreateWindowSurface(w->display, w->config, window, NULL);
        initialized = ctx != EGL_NO_CONTEXT && surface != EGL_NO_SURFACE &&
                      eglMakeCurrent(w->display, surface, surface, ctx);
    }
    pthread_barrier_wait(w->start);
    if (!initialized)
        w->api_errors++;
    for (unsigned n = 0; initialized && n < w->count; ++n) {
        uint64_t begin = w->profile_es2 ? monotonic_ns() : 0;
        uint8_t expected[4], source[4] = {0};
        color_for(w->index, n, expected);
        glClearColor(expected[0] / 255.f, expected[1] / 255.f, expected[2] / 255.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);
        glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, source);
        w->good_source += !memcmp(source, expected, 4);
        if (glGetError() != GL_NO_ERROR || !eglSwapBuffers(w->display, surface)) {
            w->api_errors++;
            break;
        }
        w->posted++;
        if (w->wait_gpu) {
            glFinish();
            if (glGetError() != GL_NO_ERROR) {
                w->api_errors++;
                break;
            }
        }
        int good = verify_image(reader, expected, w);
        if (good < 0) {
            w->api_errors++;
            break;
        }
        w->good_consumer += (unsigned)good;
        if (w->profile_es2) {
            w->frame_ns[n] = monotonic_ns() - begin;
            if (n == 0 && w->index == 0)
                printf("renderer=%s version=%s flush_workers=%d\n",
                       glGetString(GL_RENDERER), glGetString(GL_VERSION), zink_flush_workers());
        }
    }
    if (initialized)
        eglMakeCurrent(w->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    if (surface != EGL_NO_SURFACE)
        eglDestroySurface(w->display, surface);
    if (ctx != EGL_NO_CONTEXT)
        eglDestroyContext(w->display, ctx);
    if (reader)
        AImageReader_delete(reader);
    eglReleaseThread();
    return NULL;
}

static int number(const char *arg, int minimum, int maximum) {
    char *end;
    errno = 0;
    long value = strtol(arg, &end, 10);
    return (end == arg || *end || errno || value < minimum || value > maximum) ? -1 : (int)value;
}

int main(int argc, char **argv) {
    int profile_es2 = argc == 5 && !strcmp(argv[4], "--profile-es2");
    if (argc != 4 && !profile_es2) {
        fputs("usage: window-sequence LANES FRAMES_PER_LANE FINISH_AFTER_SWAP [--profile-es2]\n", stderr);
        return 2;
    }
    int lanes = number(argv[1], 1, 2), frames = number(argv[2], 1, max_frames),
        finish = number(argv[3], 0, 1);
    if (lanes < 0 || frames < 0 || finish < 0)
        return 2;
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig cfg;
    EGLint count;
    EGLint a[] = {EGL_SURFACE_TYPE,
                  EGL_WINDOW_BIT,
                  EGL_RENDERABLE_TYPE,
                  profile_es2 ? EGL_OPENGL_ES2_BIT : EGL_OPENGL_ES3_BIT_KHR,
                  EGL_RED_SIZE,
                  8,
                  EGL_GREEN_SIZE,
                  8,
                  EGL_BLUE_SIZE,
                  8,
                  EGL_ALPHA_SIZE,
                  8,
                  EGL_DEPTH_SIZE,
                  16,
                  EGL_STENCIL_SIZE,
                  8,
                  EGL_NONE};
    if (d == EGL_NO_DISPLAY || !eglInitialize(d, NULL, NULL) ||
        !eglChooseConfig(d, a, &cfg, 1, &count) || count != 1)
        return 3;
    pthread_t threads[2];
    Worker workers[2] = {0};
    pthread_barrier_t start;
    if (pthread_barrier_init(&start, NULL, lanes))
        return 4;
    struct rusage before;
    if (profile_es2 && getrusage(RUSAGE_SELF, &before))
        return 4;
    for (int i = 0; i < lanes; ++i) {
        workers[i] = (Worker){.display = d,
                              .config = cfg,
                              .start = &start,
                              .index = (unsigned)i,
                              .count = (unsigned)frames,
                              .wait_gpu = finish,
                              .profile_es2 = profile_es2};
        if (pthread_create(&threads[i], NULL, draw, &workers[i]))
            return 5;
    }
    int ok = 1;
    for (int i = 0; i < lanes; ++i) {
        pthread_join(threads[i], NULL);
        Worker *w = &workers[i];
        printf("lane=%u requested=%u posted=%u source_ok=%u consumer_ok=%u fences=%u signaled=%u "
               "api_errors=%u\n",
               w->index, w->count, w->posted, w->good_source, w->good_consumer, w->total_fences,
               w->good_fences, w->api_errors);
        if (profile_es2) {
            printf("frame_ns lane=%u", w->index);
            for (unsigned n = 0; n < w->count && w->frame_ns[n]; ++n)
                printf(" %llu", (unsigned long long)w->frame_ns[n]);
            putchar('\n');
        }
        ok &= w->count == w->posted && w->count == w->good_source && w->count == w->good_consumer &&
              w->good_fences == w->total_fences && !w->api_errors;
    }
    pthread_barrier_destroy(&start);
    if (profile_es2) {
        struct rusage after;
        if (getrusage(RUSAGE_SELF, &after))
            return 4;
        int64_t user_us = (after.ru_utime.tv_sec - before.ru_utime.tv_sec) * INT64_C(1000000)
                        + after.ru_utime.tv_usec - before.ru_utime.tv_usec;
        int64_t system_us = (after.ru_stime.tv_sec - before.ru_stime.tv_sec) * INT64_C(1000000)
                          + after.ru_stime.tv_usec - before.ru_stime.tv_usec;
        printf("process_cpu_us=%lld voluntary_switches=%ld involuntary_switches=%ld\n",
               (long long)(user_us + system_us), after.ru_nvcsw - before.ru_nvcsw,
               after.ru_nivcsw - before.ru_nivcsw);
    }
    eglTerminate(d);
    return ok ? 0 : 1;
}
