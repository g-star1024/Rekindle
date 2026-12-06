/* Minimal on-device EGL probe for the isolated Android 11 gfxstream guest.
 * Build this for the guest ABI and execute over adb.  It deliberately does
 * not use Mesa environment overrides, wrappers, or the game process. */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl31.h>
#include <string.h>
#include <stdio.h>

static int fail(const char *stage) {
    fprintf(stderr, "%s: eglError=0x%04x\n", stage, eglGetError());
    return 1;
}

/* Capture a vertex shader output, then read it back through a real GL buffer. */
static int check_feedback(void) {
    /* Keep the ordinary probe linkable with libGLESv2 on older guest builds. */
    PFNGLTRANSFORMFEEDBACKVARYINGSPROC set_varyings =
        (PFNGLTRANSFORMFEEDBACKVARYINGSPROC)eglGetProcAddress("glTransformFeedbackVaryings");
    PFNGLBINDBUFFERBASEPROC bind_base =
        (PFNGLBINDBUFFERBASEPROC)eglGetProcAddress("glBindBufferBase");
    PFNGLBEGINTRANSFORMFEEDBACKPROC begin_feedback =
        (PFNGLBEGINTRANSFORMFEEDBACKPROC)eglGetProcAddress("glBeginTransformFeedback");
    PFNGLENDTRANSFORMFEEDBACKPROC end_feedback =
        (PFNGLENDTRANSFORMFEEDBACKPROC)eglGetProcAddress("glEndTransformFeedback");
    PFNGLMAPBUFFERRANGEPROC map_range =
        (PFNGLMAPBUFFERRANGEPROC)eglGetProcAddress("glMapBufferRange");
    PFNGLUNMAPBUFFERPROC unmap_buffer =
        (PFNGLUNMAPBUFFERPROC)eglGetProcAddress("glUnmapBuffer");
    if (!set_varyings || !bind_base || !begin_feedback || !end_feedback ||
        !map_range || !unmap_buffer) {
        fprintf(stderr, "ES3 transform feedback entry points unavailable\n");
        return 0;
    }
    const char *vs = "#version 300 es\nout float captured; void main() {"
                     "captured = 7.25; gl_Position = vec4(0,0,0,1); }";
    const char *fs = "#version 300 es\nprecision mediump float; out vec4 color;"
                     "void main() { color = vec4(1); }";
    const char *varying = "captured";
    GLuint vertex = glCreateShader(GL_VERTEX_SHADER);
    GLuint fragment = glCreateShader(GL_FRAGMENT_SHADER);
    GLuint program = glCreateProgram();
    GLuint buffer = 0;
    GLint linked = GL_FALSE;
    int ok = 0;
    glShaderSource(vertex, 1, &vs, NULL);
    glShaderSource(fragment, 1, &fs, NULL);
    glCompileShader(vertex);
    glCompileShader(fragment);
    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    set_varyings(program, 1, &varying, GL_SEPARATE_ATTRIBS);
    glLinkProgram(program);
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[1024] = {0};
        glGetShaderInfoLog(vertex, sizeof(log), NULL, log);
        fprintf(stderr, "feedback vertex shader: %s\n", log);
        glGetShaderInfoLog(fragment, sizeof(log), NULL, log);
        fprintf(stderr, "feedback fragment shader: %s\n", log);
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "feedback program link: %s\n", log);
    }
    if (linked) {
        glUseProgram(program);
        glGenBuffers(1, &buffer);
        glBindBuffer(GL_TRANSFORM_FEEDBACK_BUFFER, buffer);
        glBufferData(GL_TRANSFORM_FEEDBACK_BUFFER, sizeof(GLfloat), NULL, GL_STREAM_READ);
        bind_base(GL_TRANSFORM_FEEDBACK_BUFFER, 0, buffer);
        glEnable(GL_RASTERIZER_DISCARD);
        begin_feedback(GL_POINTS);
        glDrawArrays(GL_POINTS, 0, 1);
        end_feedback();
        glDisable(GL_RASTERIZER_DISCARD);
        const GLfloat *value = map_range(GL_TRANSFORM_FEEDBACK_BUFFER, 0,
                                                 sizeof(GLfloat), GL_MAP_READ_BIT);
        if (value) {
            ok = (*value == 7.25f);
            if (!unmap_buffer(GL_TRANSFORM_FEEDBACK_BUFFER)) ok = 0;
        }
    }
    GLenum error = glGetError();
    if (!ok || error != GL_NO_ERROR)
        fprintf(stderr, "feedback capture failed (linked=%d, GL error=0x%x)\n", linked, error);
    glDeleteBuffers(1, &buffer);
    glUseProgram(0);
    glDeleteProgram(program);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    return ok && error == GL_NO_ERROR;
}

/* An incomplete ordinary sampler must return opaque black. Exercise the same
 * linked program across binds, deletion and restoration of texture storage. */
static int check_texture_rebind(void) {
    const char *vs = "attribute vec2 pos; void main(){gl_Position=vec4(pos,0.,1.);}";
    const char *fs = "precision mediump float; uniform sampler2D tex;"
                     "void main(){gl_FragColor=texture2D(tex,vec2(0.5));}";
    const GLfloat vertices[] = {-1.f,-1.f, 3.f,-1.f, -1.f,3.f};
    const GLubyte red[] = {255,0,0,255}, green[] = {0,255,0,255}, black[] = {0,0,0,255};
    GLuint vertex = glCreateShader(GL_VERTEX_SHADER), fragment = glCreateShader(GL_FRAGMENT_SHADER);
    GLuint program = glCreateProgram(), vbo = 0, textures[2] = {0};
    GLint linked = 0;
    unsigned verified = 0;
    glShaderSource(vertex, 1, &vs, NULL);
    glShaderSource(fragment, 1, &fs, NULL);
    glCompileShader(vertex);
    glCompileShader(fragment);
    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    glBindAttribLocation(program, 0, "pos");
    glLinkProgram(program);
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) goto done;
    glUseProgram(program);
    GLint sampler = glGetUniformLocation(program, "tex");
    if (sampler < 0) goto done;
    glUniform1i(sampler, 0);
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);
    glEnableVertexAttribArray(0);
    glViewport(0, 0, 16, 16);
    glGenTextures(2, textures);
    for (unsigned i = 0; i < 2; ++i) {
        glBindTexture(GL_TEXTURE_2D, textures[i]);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    }
    glBindTexture(GL_TEXTURE_2D, textures[0]);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, red);
    for (unsigned stage = 0; stage < 7; ++stage) {
        /* Red, empty object, restored red, newly populated green, deleted
         * binding, explicit default, then the first complete texture again. */
        const GLubyte *expected = black;
        switch (stage) {
        case 0: case 2: case 6:
            glBindTexture(GL_TEXTURE_2D, textures[0]);
            expected = red;
            break;
        case 1:
            glBindTexture(GL_TEXTURE_2D, textures[1]);
            break;
        case 3:
            glBindTexture(GL_TEXTURE_2D, textures[1]);
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, green);
            expected = green;
            break;
        case 4:
            glDeleteTextures(1, &textures[1]);
            textures[1] = 0;
            break;
        case 5:
            glBindTexture(GL_TEXTURE_2D, 0);
            break;
        }
        GLubyte pixels[16 * 16 * 4];
        glClearColor(1.f, 0.f, 1.f, 0.f);
        glClear(GL_COLOR_BUFFER_BIT);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        glReadPixels(0, 0, 16, 16, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
        GLenum error = glGetError();
        if (error != GL_NO_ERROR) {
            fprintf(stderr, "texture rebind stage %u GL error 0x%x\n", stage, error);
            goto done;
        }
        for (unsigned i = 0; i < sizeof(pixels); i += 4) {
            if (memcmp(pixels + i, expected, 4)) {
                fprintf(stderr, "texture rebind stage %u mismatched pixel %u\n", stage, i / 4);
                goto done;
            }
        }
        ++verified;
    }
done:
    glDeleteTextures(2, textures);
    glDeleteBuffers(1, &vbo);
    glDeleteProgram(program);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    printf("TEXTURE_REBIND=%u/7 pixels_per_stage=256\n", verified);
    return verified == 7;
}

/* Test writes from vertex shaders on this hardware before considering their
 * use for transform feedback. The two draws touch disjoint output slots. */
static int check_vertex_storage(void) {
    GLint major = 0, minor = 0, blocks = 0;
    glGetIntegerv(GL_MAJOR_VERSION, &major);
    glGetIntegerv(GL_MINOR_VERSION, &minor);
    if (major < 3 || (major == 3 && minor < 1)) {
        fprintf(stderr, "Vertex shader storage requires OpenGL ES 3.1.\n");
        return 0;
    }
    glGetIntegerv(GL_MAX_VERTEX_SHADER_STORAGE_BLOCKS, &blocks);
    printf("VERTEX_STORAGE_BLOCKS=%d\n", blocks);
    if (glGetError() != GL_NO_ERROR || blocks < 1) return 0;
    PFNGLBINDBUFFERBASEPROC bind_base =
        (PFNGLBINDBUFFERBASEPROC)eglGetProcAddress("glBindBufferBase");
    PFNGLDRAWARRAYSINSTANCEDPROC draw =
        (PFNGLDRAWARRAYSINSTANCEDPROC)eglGetProcAddress("glDrawArraysInstanced");
    PFNGLMEMORYBARRIERPROC barrier =
        (PFNGLMEMORYBARRIERPROC)eglGetProcAddress("glMemoryBarrier");
    PFNGLMAPBUFFERRANGEPROC map =
        (PFNGLMAPBUFFERRANGEPROC)eglGetProcAddress("glMapBufferRange");
    PFNGLUNMAPBUFFERPROC unmap =
        (PFNGLUNMAPBUFFERPROC)eglGetProcAddress("glUnmapBuffer");
    if (!bind_base || !draw || !barrier || !map || !unmap) return 0;
    const char *vs = "#version 310 es\nprecision highp int; uniform int first, offset;"
        "layout(std430,binding=0) buffer Results {uvec4 values[];};"
        "void main(){int index=offset+gl_InstanceID*3+gl_VertexID-first;"
        "values[index]=uvec4(uint(gl_VertexID),uint(gl_InstanceID),uint(index),0xa53bc924u);"
        "gl_Position=vec4(0.,0.,0.,1.);gl_PointSize=1.;}";
    const char *fs = "#version 310 es\nprecision mediump float;out vec4 color;"
                     "void main(){color=vec4(1.);}";
    GLuint vertex = glCreateShader(GL_VERTEX_SHADER), fragment = glCreateShader(GL_FRAGMENT_SHADER);
    GLuint program = glCreateProgram(), buffer = 0;
    GLint linked = 0;
    unsigned passed = 0;
    glShaderSource(vertex, 1, &vs, NULL);
    glShaderSource(fragment, 1, &fs, NULL);
    glCompileShader(vertex);
    glCompileShader(fragment);
    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    glLinkProgram(program);
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[512];
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "vertex storage link: %s\n", log);
        goto done;
    }
    glUseProgram(program);
    GLint first = glGetUniformLocation(program, "first");
    GLint offset = glGetUniformLocation(program, "offset");
    if (first < 0 || offset < 0) goto done;
    glGenBuffers(1, &buffer);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, buffer);
    for (unsigned discard = 0; discard < 2; ++discard) {
        GLuint initial[16][4], expected[16][4];
        memset(initial, 0x6d, sizeof(initial));
        memcpy(expected, initial, sizeof(initial));
        glBufferData(GL_SHADER_STORAGE_BUFFER, sizeof(initial), initial, GL_STREAM_READ);
        bind_base(GL_SHADER_STORAGE_BUFFER, 0, buffer);
        if (discard) glEnable(GL_RASTERIZER_DISCARD);
        for (unsigned batch = 0; batch < 2; ++batch) {
            const GLuint start = batch ? 2 : 0, base = batch ? 9 : 1, instances = batch ? 1 : 2;
            glUniform1i(first, (GLint)start);
            glUniform1i(offset, (GLint)base);
            draw(GL_POINTS, (GLint)start, 3, (GLsizei)instances);
            for (GLuint inst = 0; inst < instances; ++inst) {
                for (GLuint v = 0; v < 3; ++v) {
                    GLuint i = base + inst * 3 + v;
                    expected[i][0] = start + v;
                    expected[i][1] = inst;
                    expected[i][2] = i;
                    expected[i][3] = 0xa53bc924u;
                }
            }
        }
        if (discard) glDisable(GL_RASTERIZER_DISCARD);
        barrier(GL_BUFFER_UPDATE_BARRIER_BIT);
        const void *data = map(GL_SHADER_STORAGE_BUFFER, 0, sizeof(initial), GL_MAP_READ_BIT);
        if (!data) goto done;
        int good = memcmp(data, expected, sizeof(expected)) == 0;
        if (!unmap(GL_SHADER_STORAGE_BUFFER) || glGetError() != GL_NO_ERROR || !good) goto done;
        ++passed;
    }
done:
    glUseProgram(0);
    glDeleteBuffers(1, &buffer);
    glDeleteProgram(program);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    printf("VERTEX_STORAGE_READBACK=%u/2\n", passed);
    return passed == 2;
}

struct test_format {
    GLenum id;
    GLsizei width, height, bytes;
    const GLubyte *red, *green;
};

enum upload_mode { FULL_IMAGE, MUTABLE_UPDATE, IMMUTABLE_UPDATE };

/* Read the rendered texture, including after replacing its initial contents. */
static int sample_texture(const struct test_format *f, enum upload_mode mode, PFNGLTEXSTORAGE2DPROC storage) {
    GLuint texture = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    if (mode == IMMUTABLE_UPDATE)
        storage(GL_TEXTURE_2D, 1, f->id, f->width, f->height);
    else if (f->id == GL_RGBA8)
        glTexImage2D(GL_TEXTURE_2D, 0, f->id, f->width, f->height, 0, GL_RGBA, GL_UNSIGNED_BYTE, f->red);
    else
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, f->id, f->width, f->height, 0, f->bytes, f->red);
    GLenum allocation = glGetError();
    if (mode != FULL_IMAGE && allocation == GL_NO_ERROR) {
        if (f->id == GL_RGBA8)
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, f->width, f->height, GL_RGBA, GL_UNSIGNED_BYTE, f->green);
        else
            glCompressedTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, f->width, f->height, f->id, f->bytes, f->green);
    }
    GLenum upload = glGetError();
    GLubyte pixel[4] = {0};
    glClearColor(0, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    GLenum draw = glGetError();
    int right_color = mode == FULL_IMAGE ? (pixel[0] >= 250 && pixel[1] <= 5)
                                         : (pixel[1] >= 250 && pixel[0] <= 5);
    int ok = !allocation && !upload && !draw && right_color && pixel[2] <= 5 && pixel[3] == 255;
    if (!ok)
        fprintf(stderr, "format=0x%x mode=%s alloc=0x%x upload=0x%x draw=0x%x pixel=%u,%u,%u,%u\n",
                f->id, mode == FULL_IMAGE ? "image" : mode == MUTABLE_UPDATE ? "subimage" : "storage+subimage",
                allocation, upload, draw, pixel[0], pixel[1], pixel[2], pixel[3]);
    glDeleteTextures(1, &texture);
    return ok;
}

static int check_compressed(void) {
    PFNGLTEXSTORAGE2DPROC storage =
        (PFNGLTEXSTORAGE2DPROC)eglGetProcAddress("glTexStorage2D");
    GLint count = 0, formats[512];
    glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &count);
    if (!storage || count < 0 || count > (int)(sizeof(formats) / sizeof(formats[0]))) return 0;
    glGetIntegerv(GL_COMPRESSED_TEXTURE_FORMATS, formats);
    if (glGetError() != GL_NO_ERROR) return 0;

    const char *vs = "#version 300 es\nvoid main(){vec2 v=vec2(float((gl_VertexID<<1)&2),"
                     "float(gl_VertexID&2));gl_Position=vec4(v*2.-1.,0.,1.);}";
    const char *fs = "#version 300 es\nprecision highp float;uniform sampler2D tex;"
                     "out vec4 color;void main(){color=texelFetch(tex,ivec2(0),0);}";
    GLuint vertex = glCreateShader(GL_VERTEX_SHADER), fragment = glCreateShader(GL_FRAGMENT_SHADER);
    GLuint program = glCreateProgram();
    glShaderSource(vertex, 1, &vs, NULL);
    glShaderSource(fragment, 1, &fs, NULL);
    glCompileShader(vertex);
    glCompileShader(fragment);
    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);

    static const GLubyte red[] = {255,0,0,255}, green[] = {0,255,0,255};
    static const GLubyte etc_red[8] = {255,0}, etc_green[8] = {0,255};
    /* ASTC LDR void-extent blocks encode one 16-bit RGBA value. */
    static const GLubyte astc_red[] = {0xfc,0xfd,255,255,255,255,255,255,255,255,0,0,0,0,255,255};
    static const GLubyte astc_green[] = {0xfc,0xfd,255,255,255,255,255,255,0,0,255,255,0,0,255,255};
    static const GLubyte sizes[][2] = {
        {4,4},{5,4},{5,5},{6,5},{6,6},{8,5},{8,6},{8,8},{10,5},{10,6},{10,8},{10,10},{12,10},{12,12}
    };
    int astc = 0, passed = 0, total = 0;
    if (linked) {
        glUseProgram(program);
        glViewport(0, 0, 4, 4);
        struct test_format cases[30] = {
            {GL_RGBA8,1,1,4,red,green}, {GL_COMPRESSED_RGB8_ETC2,4,4,8,etc_red,etc_green}
        };
        for (int srgb = 0; srgb < 2; ++srgb) {
            for (int size = 0; size < 14; ++size) {
                GLenum id = (srgb ? 0x93d0 : 0x93b0) + size;
                for (int i = 0; i < count; ++i) {
                    if ((GLenum)formats[i] != id) continue;
                    struct test_format entry = {id,sizes[size][0],sizes[size][1],16,astc_red,astc_green};
                    cases[2 + astc++] = entry;
                    break;
                }
            }
        }
        static const enum upload_mode modes[] = {FULL_IMAGE, MUTABLE_UPDATE, IMMUTABLE_UPDATE};
        for (int i = 0; i < 2 + astc; ++i) {
            for (size_t j = 0; j < sizeof(modes) / sizeof(modes[0]); ++j) {
                passed += sample_texture(&cases[i], modes[j], storage);
                ++total;
            }
        }
    } else {
        char log[512] = {0};
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "texture shader link failed: %s\n", log);
    }
    glUseProgram(0);
    glDeleteProgram(program);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    printf("TEXTURE_SAMPLES=%d/%d advertised_astc=%d listed_formats=%d\n", passed, total, astc, count);
    return linked && total == passed;
}

static int check_split_read(void) {
    enum { COMPLETE, EMPTY };
    const struct {
        int read_fb, draw_fb;
    } cases[] = {{COMPLETE, COMPLETE}, {COMPLETE, EMPTY}, {EMPTY, COMPLETE}};
    GLuint fb[2] = {0}, color = 0;
    glGenFramebuffers(2, fb);
    glGenRenderbuffers(1, &color);
    glBindRenderbuffer(GL_RENDERBUFFER, color);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, 2, 2);
    glBindFramebuffer(GL_FRAMEBUFFER, fb[0]);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, color);
    glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    int ok = glGetError() == GL_NO_ERROR;
    for (int test = 0; test < (int)(sizeof(cases) / sizeof(cases[0])); ++test) {
        glBindFramebuffer(GL_READ_FRAMEBUFFER, fb[cases[test].read_fb]);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, fb[cases[test].draw_fb]);
        GLenum read_status = glCheckFramebufferStatus(GL_READ_FRAMEBUFFER);
        GLenum draw_status = glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER);
        GLenum setup = glGetError();
        GLubyte pixel[4] = {63, 63, 63, 63};
        glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
        GLenum error = glGetError();
        int valid = setup == GL_NO_ERROR &&
                    read_status == (cases[test].read_fb == EMPTY ? GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT : GL_FRAMEBUFFER_COMPLETE) &&
                    draw_status == (cases[test].draw_fb == EMPTY ? GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT : GL_FRAMEBUFFER_COMPLETE);
        if (cases[test].read_fb == EMPTY) {
            valid = valid && error == GL_INVALID_FRAMEBUFFER_OPERATION;
        } else {
            valid = valid && error == GL_NO_ERROR && pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255;
        }
        printf("SPLIT_READ case=%d read=0x%x draw=0x%x setup=0x%x error=0x%x rgba=%u,%u,%u,%u pass=%d\n",
               test, read_status, draw_status, setup, error, pixel[0], pixel[1], pixel[2], pixel[3], valid);
        ok = ok && valid;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(2, fb);
    glDeleteRenderbuffers(1, &color);
    return ok;
}

int main(int argc, char **argv) {
    int split = argc == 2 && strcmp(argv[1], "--check-split-read") == 0;
    int verify = argc == 2 && strcmp(argv[1], "--check-feedback") == 0;
    int textures = argc == 2 && strcmp(argv[1], "--check-compressed") == 0;
    int storage = argc == 2 && strcmp(argv[1], "--check-vertex-storage") == 0;
    int rebind = argc == 2 && strcmp(argv[1], "--check-texture-rebind") == 0;
    if (argc > 1 && !verify && !textures && !split && !rebind && !storage) {
        fprintf(stderr, "Usage: %s [--check-feedback|--check-compressed|--check-split-read|--check-texture-rebind|--check-vertex-storage]\n", argv[0]);
        return 1;
    }
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint major = 0, minor = 0, count = 0;
    EGLConfig config = NULL;
    EGLint es3_config_attrs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR,
        EGL_RED_SIZE, (textures || rebind) ? 8 : 0, EGL_GREEN_SIZE, (textures || rebind) ? 8 : 0,
        EGL_BLUE_SIZE, (textures || rebind) ? 8 : 0, EGL_ALPHA_SIZE, (textures || rebind) ? 8 : 0,
        EGL_NONE
    };
    EGLint es2_config_attrs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, rebind ? 8 : 0, EGL_GREEN_SIZE, rebind ? 8 : 0,
        EGL_BLUE_SIZE, rebind ? 8 : 0, EGL_ALPHA_SIZE, rebind ? 8 : 0,
        EGL_NONE
    };
    EGLint pbuffer_attrs[] = {EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE};
    EGLint context_attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};

    if (display == EGL_NO_DISPLAY) return fail("eglGetDisplay");
    if (!eglInitialize(display, &major, &minor)) return fail("eglInitialize");
    printf("EGL %d.%d vendor=%s\n", major, minor,
           eglQueryString(display, EGL_VENDOR));
    printf("EGL extensions=%s\n", eglQueryString(display, EGL_EXTENSIONS));
    if (!eglChooseConfig(display, es3_config_attrs, &config, 1, &count))
        return fail("eglChooseConfig(ES3)");
    printf("ES3_CONFIG_COUNT=%d\n", count);
    if (count != 1) {
        if (!eglChooseConfig(display, es2_config_attrs, &config, 1, &count))
            return fail("eglChooseConfig(ES2)");
        printf("ES2_CONFIG_COUNT=%d\n", count);
        if (count != 1) return 1;
        context_attrs[1] = 2;
    }
    EGLSurface surface = eglCreatePbufferSurface(display, config, pbuffer_attrs);
    if (surface == EGL_NO_SURFACE) return fail("eglCreatePbufferSurface");
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, context_attrs);
    if (context == EGL_NO_CONTEXT) return fail("eglCreateContext");
    if (!eglMakeCurrent(display, surface, surface, context)) return fail("eglMakeCurrent");
    printf("GL_VERSION=%s\n", glGetString(GL_VERSION));
    printf("GLSL_VERSION=%s\n", glGetString(GL_SHADING_LANGUAGE_VERSION));
    printf("GL_RENDERER=%s\n", glGetString(GL_RENDERER));
    printf("GL_EXTENSIONS=%s\n", glGetString(GL_EXTENSIONS));
    int result = context_attrs[1] == 3 ? 0 : 2;
    if (!result && argc == 1) {
        GLint formats = 0;
        glGetIntegerv(GL_NUM_PROGRAM_BINARY_FORMATS, &formats);
        if (formats == 1) {
            GLint format = 0;
            glGetIntegerv(GL_PROGRAM_BINARY_FORMATS, &format);
            printf("GL_SOLE_PROGRAM_BINARY_FORMAT=0x%x\n", (unsigned)format);
        }
    }
    if (verify && result == 0) {
        GLint attributes = 0;
        glGetIntegerv(GL_MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS, &attributes);
        printf("MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS=%d\n", attributes);
        if (attributes < 4) {
            puts("FEEDBACK_DRAW=skipped_below_es3_minimum");
            result = 3;
        } else if (!check_feedback()) {
            result = 3;
        }
        printf("FEEDBACK_READBACK=%s\n", result == 0 ? "pass" : "failed");
    }
    if (storage && result == 0 && !check_vertex_storage()) result = 3;
    if (rebind) result = check_texture_rebind() ? 0 : 3;
    if (split && result == 0 && !check_split_read()) result = 3;
    if (textures && result == 0 && !check_compressed()) result = 3;
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(display, context);
    eglDestroySurface(display, surface);
    eglTerminate(display);
    return result;
}
