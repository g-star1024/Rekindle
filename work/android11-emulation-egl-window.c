/* Android 11 test HAL. The original emulation HAL is a DT_NEEDED
 * dependency and supplies all the other EGL entry points. */
#include <EGL/egl.h>
#include <android/hardware_buffer.h>
#include <android/log.h>
#include <dlfcn.h>
#include <pthread.h>
#include <string.h>
#include <system/window.h>

static pthread_once_t init_original = PTHREAD_ONCE_INIT;
static __typeof__(&eglCreateWindowSurface) original_window;
static __typeof__(&eglGetProcAddress) original_proc;

static void load_original(void) {
#ifdef __LP64__
    const char *path = "/vendor/lib64/egl/libEGL_emulation.so";
#else
    const char *path = "/vendor/lib/egl/libEGL_emulation.so";
#endif
    void *hal = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (hal) {
        original_window = dlsym(hal, "eglCreateWindowSurface");
        original_proc = dlsym(hal, "eglGetProcAddress");
    }
}

EGLSurface eglCreateWindowSurface(EGLDisplay dpy, EGLConfig config,
                                  EGLNativeWindowType window, const EGLint *attrs) {
    pthread_once(&init_original, load_original);
    if (!original_window) return EGL_NO_SURFACE;
    if (window) {
        uint64_t consumer_usage;
        if (native_window_get_consumer_usage(window, &consumer_usage) == 0) {
            int status = native_window_set_usage(window,
                consumer_usage | AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT);
            if (status) __android_log_print(ANDROID_LOG_WARN, "R11EglWindow",
                                            "set native window usage failed (%d)", status);
        }
    }
    return original_window(dpy, config, window, attrs);
}

__eglMustCastToProperFunctionPointerType eglGetProcAddress(const char *name) {
    if (name && !strcmp(name, "eglCreateWindowSurface"))
        return (__eglMustCastToProperFunctionPointerType)eglCreateWindowSurface;
    pthread_once(&init_original, load_original);
    return original_proc ? original_proc(name) : NULL;
}
