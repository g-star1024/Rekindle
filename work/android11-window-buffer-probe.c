/* Android 11 guest. Link with -lEGL -lGLESv3 -lmediandk -landroid. */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <android/hardware_buffer.h>
#include <media/NdkImageReader.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int check_import(EGLDisplay display, AHardwareBuffer *buffer, const uint8_t expected[4]) {
    PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC native_buffer =
        (PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC)eglGetProcAddress("eglGetNativeClientBufferANDROID");
    PFNEGLCREATEIMAGEKHRPROC create =
        (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    PFNEGLDESTROYIMAGEKHRPROC destroy =
        (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC target =
        (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    if (!native_buffer || !create || !destroy || !target) {
        fprintf(stderr, "missing EGL native buffer import entry point\n");
        return 0;
    }
    const EGLint attrs[] = {EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE};
    EGLImageKHR image = create(display, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID,
                               native_buffer(buffer), attrs);
    if (image == EGL_NO_IMAGE_KHR) {
        fprintf(stderr, "EGL native buffer import failed: 0x%x\n", eglGetError());
        return 0;
    }
    GLuint texture, fbo;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    target(GL_TEXTURE_2D, image);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    uint8_t pixel[4] = {0};
    if (status == GL_FRAMEBUFFER_COMPLETE) {
        glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    }
    GLenum error = glGetError();
    printf("GL imported image=%u,%u,%u,%u framebuffer=0x%x gl_error=0x%x\n",
           pixel[0], pixel[1], pixel[2], pixel[3], status, error);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &texture);
    destroy(display, image);
    return status == GL_FRAMEBUFFER_COMPLETE && error == GL_NO_ERROR && !memcmp(expected, pixel, 4);
}

static int check_frame(AImageReader *reader, EGLDisplay display, int gpu_sampled,
                       const uint8_t expected[4]) {
    AImage *image = NULL;
    media_status_t status = AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE;
    for (int i = 0; i < 100 && status == AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE; ++i) {
        status = AImageReader_acquireNextImage(reader, &image);
        if (status == AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE) usleep(10000);
    }
    if (status != AMEDIA_OK) {
        fprintf(stderr, "acquireNextImage status=%d\n", status);
        return 0;
    }
    AHardwareBuffer *buffer = NULL;
    void *pixels = NULL;
    int matched = 0;
    if (AImage_getHardwareBuffer(image, &buffer) != AMEDIA_OK) {
        AImage_delete(image);
        return 0;
    }
    const int gpu_ok = !gpu_sampled || check_import(display, buffer, expected);
    if (AHardwareBuffer_lock(buffer, AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN,
                             -1, NULL, &pixels) == 0) {
        AHardwareBuffer_Desc desc;
        AHardwareBuffer_describe(buffer, &desc);
        uint8_t first[4] = {0};
        if (desc.format == AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM &&
            desc.width == 32 && desc.height == 32 && desc.stride >= desc.width) {
            memcpy(first, pixels, sizeof(first));
            for (unsigned y = 0; y < desc.height; ++y) {
                for (unsigned x = 0; x < desc.width; ++x) {
                    const uint8_t *pixel = (const uint8_t *)pixels + 4 * (y * desc.stride + x);
                    if (!memcmp(pixel, expected, 4)) ++matched;
                }
            }
        }
        AHardwareBuffer_unlock(buffer, NULL);
        printf("frame rgba=%u,%u,%u,%u first=%u,%u,%u,%u format=%u stride=%u matched=%d/1024\n",
               expected[0], expected[1], expected[2], expected[3], first[0], first[1], first[2],
               first[3], desc.format, desc.stride, matched);
    } else {
        fprintf(stderr, "could not lock image buffer for reading\n");
    }
    AImage_delete(image);
    return matched == 32 * 32 && gpu_ok;
}

int main(int argc, char **argv) {
    int inspect_gl = 0, samples = 0, unsupported = 0;
    const char *swap_state = "default";
    uint64_t usage = AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--read-before-swap")) inspect_gl = 1;
        else if (!strcmp(argv[i], "--gpu-sampled")) usage |= AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE;
        else if (!strcmp(argv[i], "--msaa4")) samples = 4;
        else if (!strcmp(argv[i], "--swap-state") && i + 1 < argc) {
            swap_state = argv[++i];
            if (strcmp(swap_state, "default") && strcmp(swap_state, "read-none") &&
                strcmp(swap_state, "unpack-buffer") && strcmp(swap_state, "scissor")) return 2;
        } else {
            fprintf(stderr, "Usage: %s [--read-before-swap] [--gpu-sampled] [--msaa4] [--swap-state default|read-none|unpack-buffer|scissor]\n", argv[0]);
            return 2;
        }
    }
    setbuf(stdout, NULL);
    AImageReader *reader = NULL;
    ANativeWindow *window = NULL;
    EGLDisplay display = EGL_NO_DISPLAY;
    EGLSurface surface = EGL_NO_SURFACE;
    EGLContext context = EGL_NO_CONTEXT;
    EGLConfig config;
    EGLint count;
    int ok = 0;
    int frames_ok = 1;
    const char *stage = "create image reader";
    const EGLint config_attrs[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_SAMPLES, samples, EGL_NONE
    };
    const EGLint ctx_attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    if (AImageReader_newWithUsage(32, 32, AIMAGE_FORMAT_RGBA_8888, usage, 2, &reader) != AMEDIA_OK ||
        AImageReader_getWindow(reader, &window) != AMEDIA_OK) goto done;
    stage = "initialize EGL";
    display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (display == EGL_NO_DISPLAY || !eglInitialize(display, NULL, NULL)) goto done;
    stage = "choose ES3 window config";
    if (!eglChooseConfig(display, config_attrs, &config, 1, &count)) goto done;
    if (count != 1) {
        unsupported = samples > 0;
        goto done;
    }
    stage = "create ES3 context";
    context = eglCreateContext(display, config, EGL_NO_CONTEXT, ctx_attrs);
    if (context == EGL_NO_CONTEXT) goto done;
    stage = "create window surface";
    surface = eglCreateWindowSurface(display, config, window, NULL);
    if (surface == EGL_NO_SURFACE) goto done;
    stage = "bind window surface";
    if (!eglMakeCurrent(display, surface, surface, context)) goto done;
    printf("GL_RENDERER=%s\nGL_VERSION=%s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));

    EGLint actual_samples = -1;
    if (!eglGetConfigAttrib(display, config, EGL_SAMPLES, &actual_samples)) goto done;
    printf("SWAP_STATE=%s samples=%d\n", swap_state, actual_samples);
    GLuint unpack_buffer = 0;
    if (!strcmp(swap_state, "unpack-buffer")) {
        glGenBuffers(1, &unpack_buffer);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, unpack_buffer);
        glBufferData(GL_PIXEL_UNPACK_BUFFER, 4, NULL, GL_STATIC_DRAW);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
    }
    const uint8_t colors[][4] = {{255, 0, 0, 255}, {0, 255, 0, 255}};
    stage = "present and acquire color buffer";
    for (unsigned i = 0; i < 2; ++i) {
        glClearColor(colors[i][0] / 255.f, colors[i][1] / 255.f, 0.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);
        if (inspect_gl) {
            uint8_t first[4] = {0};
            glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, first);
            printf("GL before swap=%u,%u,%u,%u\n", first[0], first[1], first[2], first[3]);
            if (memcmp(first, colors[i], sizeof(first))) frames_ok = 0;
        }
        if (!strcmp(swap_state, "scissor")) {
            glScissor(2, 3, 4, 5);
            glEnable(GL_SCISSOR_TEST);
        } else if (!strcmp(swap_state, "read-none")) {
            glReadBuffer(GL_NONE);
        } else if (unpack_buffer) {
            glBindBuffer(GL_PIXEL_UNPACK_BUFFER, unpack_buffer);
        }
        if (glGetError() != GL_NO_ERROR || !eglSwapBuffers(display, surface)) goto done;
        GLint state = 0;
        if (!strcmp(swap_state, "scissor")) {
            GLint rect[4] = {0};
            const GLint expected[] = {2, 3, 4, 5};
            glGetIntegerv(GL_SCISSOR_BOX, rect);
            if (!glIsEnabled(GL_SCISSOR_TEST) || memcmp(rect, expected, sizeof(rect))) frames_ok = 0;
            glDisable(GL_SCISSOR_TEST);
        } else if (!strcmp(swap_state, "read-none")) {
            glGetIntegerv(GL_READ_BUFFER, &state);
            if (state != GL_NONE) frames_ok = 0;
            glReadBuffer(GL_BACK);
        } else if (unpack_buffer) {
            glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &state);
            if ((GLuint)state != unpack_buffer) frames_ok = 0;
            glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
        }
        GLenum swap_error = glGetError();
        if (swap_error != GL_NO_ERROR) {
            printf("GL after swap error=0x%x\n", swap_error);
            frames_ok = 0;
        }
        if (!check_frame(reader, display, usage & AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE,
                         colors[i])) frames_ok = 0;
    }
    if (unpack_buffer) glDeleteBuffers(1, &unpack_buffer);
    ok = frames_ok;
done:
    if (unsupported) fprintf(stderr, "No ES3 window config with %d samples\n", samples);
    else if (!ok) fprintf(stderr, "failed during %s, EGL error 0x%x\n", stage, eglGetError());
    if (display != EGL_NO_DISPLAY) {
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (surface != EGL_NO_SURFACE) eglDestroySurface(display, surface);
        if (context != EGL_NO_CONTEXT) eglDestroyContext(display, context);
        eglTerminate(display);
    }
    if (reader) AImageReader_delete(reader);
    if (unsupported) {
        puts("WINDOW_BUFFER_READBACK=unsupported");
        return 77;
    }
    printf("WINDOW_BUFFER_READBACK=%s\n", ok ? "pass" : "failed");
    return ok ? 0 : 1;
}
