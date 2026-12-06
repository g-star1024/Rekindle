/* API 30 Android guest. Build with i686-linux-android30-clang -lEGL -lGLESv3 -landroid.
 * Run --save and --load from separate processes in the same private temporary
 * directory to measure a cold cache load. With no arguments it runs in-process.
 * --check-linked FILE loads a recorded program in a fresh ES3 context and
 * reports link status without assuming a particular set of uniforms or inputs.
 * Compare a source program with its own binary, using a distinct 2D texture as
 * a control for loss of the external sampler binding during binary loading. */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <GLES3/gl3.h>
#include <android/hardware_buffer.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const uint8_t external_color[] = {255, 0, 0, 255};
static const uint8_t ordinary_color[] = {0, 0, 255, 255};
static GLint sample_unit;
static int use_vector_uniform;

static GLuint shader(GLenum type, const char *source) {
    GLuint id = glCreateShader(type);
    glShaderSource(id, 1, &source, NULL);
    glCompileShader(id);
    GLint compiled = 0;
    glGetShaderiv(id, GL_COMPILE_STATUS, &compiled);
    if (!compiled) {
        char log[512] = {0};
        glGetShaderInfoLog(id, sizeof(log), NULL, log);
        fprintf(stderr, "shader compile: %s\n", log);
        glDeleteShader(id);
        return 0;
    }
    return id;
}

static EGLImageKHR attach_external(EGLDisplay display, AHardwareBuffer **buffer) {
    PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC client =
        (PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC)eglGetProcAddress("eglGetNativeClientBufferANDROID");
    PFNEGLCREATEIMAGEKHRPROC create = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC target =
        (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    AHardwareBuffer_Desc desc = {.width = 4,
                                 .height = 4,
                                 .layers = 1,
                                 .format = AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM,
                                 .usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
                                          AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN};
    if (!client || !create || !target || AHardwareBuffer_allocate(&desc, buffer))
        return EGL_NO_IMAGE_KHR;
    uint8_t *bytes = NULL;
    if (AHardwareBuffer_lock(*buffer, AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN, -1, NULL, (void **)&bytes))
        return EGL_NO_IMAGE_KHR;
    AHardwareBuffer_describe(*buffer, &desc);
    for (uint32_t y = 0; y < desc.height; y++)
        for (uint32_t x = 0; x < desc.width; x++)
            memcpy(bytes + 4 * (y * desc.stride + x), external_color, 4);
    if (AHardwareBuffer_unlock(*buffer, NULL))
        return EGL_NO_IMAGE_KHR;
    const EGLint attributes[] = {EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE};
    EGLImageKHR image =
        create(display, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID, client(*buffer), attributes);
    if (image != EGL_NO_IMAGE_KHR)
        target(GL_TEXTURE_EXTERNAL_OES, image);
    return image;
}

static int draw(GLuint program, const uint8_t expected[4], const char *name, const char *stage) {
    glUseProgram(program);
    GLint location = glGetUniformLocation(program, "image");
    if (location < 0)
        return 0;
    if (use_vector_uniform)
        glUniform1iv(location, 1, &sample_unit);
    else
        glUniform1i(location, sample_unit);
    glClearColor(0, 1, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    uint8_t pixel[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    GLenum error = glGetError();
    printf("%s %s rgba=%u,%u,%u,%u err=0x%x\n", name, stage, pixel[0], pixel[1], pixel[2], pixel[3],
           error);
    return error == GL_NO_ERROR && !memcmp(pixel, expected, 4);
}

static int replay_binary(GLenum format, const void *bytes, GLsizei actual, const uint8_t color[4],
                         const char *name) {
    GLuint replay = glCreateProgram();
    GLint linked = 0;
    glProgramBinary(replay, format, bytes, actual);
    glGetProgramiv(replay, GL_LINK_STATUS, &linked);
    GLenum error = glGetError();
    printf("%s binary_bytes=%d format=0x%x linked=%d err=0x%x\n", name, actual, format, linked, error);
    int ok = linked && !error && (!color || draw(replay, color, name, "replay"));
    glUseProgram(0);
    glDeleteProgram(replay);
    return ok;
}

static int read_and_replay(const char *file, const uint8_t color[4], const char *name) {
    FILE *f = fopen(file, "rb");
    if (!f)
        return 0;
    uint32_t fields[2];
    void *data = NULL;
    int passed = 0;
    if (fread(fields, sizeof(fields), 1, f) == 1 && fields[1] && fields[1] <= 4 * 1024 * 1024) {
        data = malloc(fields[1]);
        if (data && fread(data, 1, fields[1], f) == fields[1] && fgetc(f) == EOF && !ferror(f))
            passed = replay_binary(fields[0], data, fields[1], color, name);
    }
    free(data);
    fclose(f);
    return passed;
}

static int roundtrip(const char *file, GLuint vertex, const char *fragment, const uint8_t color[4],
                     const char *name) {
    GLuint frag = shader(GL_FRAGMENT_SHADER, fragment);
    if (!frag)
        return 0;
    GLuint original = glCreateProgram();
    void *bytes = NULL;
    int ok = 0;
    GLint linked = 0, length = 0;
    glAttachShader(original, vertex);
    glAttachShader(original, frag);
    glBindAttribLocation(original, 0, "position");
    glProgramParameteri(original, GL_PROGRAM_BINARY_RETRIEVABLE_HINT, GL_TRUE);
    glLinkProgram(original);
    glGetProgramiv(original, GL_LINK_STATUS, &linked);
    if (!linked || !draw(original, color, name, "source"))
        goto end;
    glGetProgramiv(original, GL_PROGRAM_BINARY_LENGTH, &length);
    if (glGetError() || length < 1 || length > 4 * 1024 * 1024)
        goto end;
    bytes = malloc((size_t)length);
    if (!bytes)
        goto end;
    GLsizei actual = 0;
    GLenum format = 0;
    glGetProgramBinary(original, length, &actual, &format, bytes);
    if (glGetError() || actual < 1 || actual > length)
        goto end;
    if (!file) {
        ok = replay_binary(format, bytes, actual, color, name);
    } else {
        FILE *f = fopen(file, "wbx");
        if (f) {
            const uint32_t fields[2] = {format, (uint32_t)actual};
            ok = fwrite(fields, sizeof(fields), 1, f) == 1 &&
                 fwrite(bytes, 1, (size_t)actual, f) == (size_t)actual;
            if (fclose(f))
                ok = 0;
        }
    }
end:
    free(bytes);
    glUseProgram(0);
    glDeleteProgram(original);
    glDeleteShader(frag);
    return ok;
}

int main(int argc, char **argv) {
    int save = argc == 2 && strcmp(argv[1], "--save") == 0;
    int load = argc == 2 && strcmp(argv[1], "--load") == 0;
    use_vector_uniform = argc == 2 && strcmp(argv[1], "--vector-unit") == 0;
    int scalar_unit = argc == 2 && strcmp(argv[1], "--scalar-unit") == 0;
    int check_linked = argc == 3 && strcmp(argv[1], "--check-linked") == 0;
    if (argc > 1 && !save && !load && !use_vector_uniform && !scalar_unit && !check_linked)
        return 2;
    sample_unit = use_vector_uniform || scalar_unit ? 1 : 0;
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint count;
    EGLConfig config;
    const EGLint selection[] = {EGL_RENDERABLE_TYPE,
                                EGL_OPENGL_ES3_BIT_KHR,
                                EGL_SURFACE_TYPE,
                                EGL_PBUFFER_BIT,
                                EGL_RED_SIZE,
                                8,
                                EGL_GREEN_SIZE,
                                8,
                                EGL_BLUE_SIZE,
                                8,
                                EGL_ALPHA_SIZE,
                                8,
                                EGL_NONE};
    const EGLint size[] = {EGL_WIDTH, 4, EGL_HEIGHT, 4, EGL_NONE};
    const EGLint version[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    if (!eglInitialize(display, NULL, NULL) ||
        !eglChooseConfig(display, selection, &config, 1, &count) || count != 1)
        return 2;
    EGLSurface surface = eglCreatePbufferSurface(display, config, size);
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, version);
    if (context == EGL_NO_CONTEXT || surface == EGL_NO_SURFACE ||
        !eglMakeCurrent(display, surface, surface, context))
        return 2;
    printf("renderer=%s\n", glGetString(GL_RENDERER));
    GLint formats = 0;
    glGetIntegerv(GL_NUM_PROGRAM_BINARY_FORMATS, &formats);
    printf("binary_formats=%d\n", formats);
    if (check_linked) {
        int passed = read_and_replay(argv[2], NULL, "recorded");
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglDestroySurface(display, surface);
        eglDestroyContext(display, context);
        eglTerminate(display);
        return passed ? 0 : 1;
    }
    const GLfloat triangle[] = {-1, -1, 3, -1, -1, 3};
    GLuint vbo, tex[2];
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof triangle, triangle, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);
    glViewport(0, 0, 4, 4);
    glGenTextures(2, tex);
    glActiveTexture(GL_TEXTURE0 + sample_unit);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, tex[0]);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    AHardwareBuffer *buffer = NULL;
    EGLImageKHR image = attach_external(display, &buffer);
    if (image == EGL_NO_IMAGE_KHR || glGetError())
        return 2;
    glBindTexture(GL_TEXTURE_2D, tex[1]);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, ordinary_color);
    int basic, external;
    if (load) {
        basic = read_and_replay("ordinary.bin", ordinary_color, "2D");
        external = read_and_replay("external.bin", external_color, "external");
    } else {
        GLuint vertex = shader(
            GL_VERTEX_SHADER, "attribute vec2 position;void main(){gl_Position=vec4(position,0.,1.);}");
        basic = roundtrip(save ? "ordinary.bin" : NULL, vertex,
                          "precision mediump float;uniform sampler2D image;void "
                          "main(){gl_FragColor=texture2D(image,vec2(.5));}",
                          ordinary_color, "2D");
        external =
            roundtrip(save ? "external.bin" : NULL, vertex,
                      "#extension GL_OES_EGL_image_external : require\nprecision mediump float;uniform "
                      "samplerExternalOES image;void main(){gl_FragColor=texture2D(image,vec2(.5));}",
                      external_color, "external");
        glDeleteShader(vertex);
    }
    glDeleteTextures(2, tex);
    glDeleteBuffers(1, &vbo);
    PFNEGLDESTROYIMAGEKHRPROC destroy =
        (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    if (destroy)
        destroy(display, image);
    AHardwareBuffer_release(buffer);
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroySurface(display, surface);
    eglDestroyContext(display, context);
    eglTerminate(display);
    return basic && external ? 0 : 1;
}
