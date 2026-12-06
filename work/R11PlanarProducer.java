import android.graphics.Rect;
import android.media.Image;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES20;
import android.view.Surface;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Software-decoded I420 upload on a separate ES2 producer thread. */
final class R11PlanarProducer implements AutoCloseable {
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Surface output;
    private EGLDisplay display;
    private EGLContext context;
    private EGLSurface window;
    private int program;
    private final int[] textures = new int[3];
    private final ByteBuffer[] packed = new ByteBuffer[3];

    R11PlanarProducer(Surface output) {
        this.output = output;
    }

    private void initialize() {
        display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        int[] version = new int[2], count = new int[1];
        R11MovieSurfaceProbe.require(
            EGL14.eglInitialize(display, version, 0, version, 1), "producer EGL");
        int[] attrs = {EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT, EGL14.EGL_SURFACE_TYPE,
            EGL14.EGL_WINDOW_BIT, EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_ALPHA_SIZE, 8, EGL14.EGL_NONE};
        EGLConfig[] configs = new EGLConfig[1];
        R11MovieSurfaceProbe.require(
            EGL14.eglChooseConfig(display, attrs, 0, configs, 0, 1, count, 0) && count[0] == 1,
            "producer config");
        context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
            new int[] {EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE}, 0);
        window =
            EGL14.eglCreateWindowSurface(display, configs[0], output, new int[] {EGL14.EGL_NONE}, 0);
        R11MovieSurfaceProbe.require(
            EGL14.eglMakeCurrent(display, window, window, context), "producer window");
        program = GLES20.glCreateProgram();
        int vs = R11MovieSurfaceProbe.shader(GLES20.GL_VERTEX_SHADER,
            "attribute vec2 p; varying vec2 uv; void "
            + "main(){gl_Position=vec4(p,0.,1.);uv=vec2(p.x,-p.y)*.5+.5;}");
        int fs = R11MovieSurfaceProbe.shader(GLES20.GL_FRAGMENT_SHADER,
            "precision mediump float; varying vec2 uv;uniform sampler2D Y,U,V;uniform vec4 coeff;"
                + "void main(){float y=1.16438*(texture2D(Y,uv).r-16./255.);"
                + "float u=texture2D(U,uv).r-128./255.,v=texture2D(V,uv).r-128./255.;"
                + "gl_FragColor=vec4(y+coeff.x*v,y-coeff.y*u-coeff.z*v,y+coeff.w*u,1.);}");
        GLES20.glAttachShader(program, vs);
        GLES20.glAttachShader(program, fs);
        GLES20.glLinkProgram(program);
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, count, 0);
        R11MovieSurfaceProbe.require(count[0] != 0, GLES20.glGetProgramInfoLog(program));
        GLES20.glUseProgram(program);
        GLES20.glDeleteShader(vs);
        GLES20.glDeleteShader(fs);
        FloatBuffer vertices =
            ByteBuffer.allocateDirect(24).order(ByteOrder.nativeOrder()).asFloatBuffer();
        vertices.put(new float[] {-1, -1, 3, -1, -1, 3}).position(0);
        int[] buffer = new int[1];
        GLES20.glGenBuffers(1, buffer, 0);
        GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, buffer[0]);
        GLES20.glBufferData(GLES20.GL_ARRAY_BUFFER, 24, vertices, GLES20.GL_STATIC_DRAW);
        int pos = GLES20.glGetAttribLocation(program, "p");
        GLES20.glEnableVertexAttribArray(pos);
        GLES20.glVertexAttribPointer(pos, 2, GLES20.GL_FLOAT, false, 0, 0);
        GLES20.glGenTextures(3, textures, 0);
        GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 1);
        for (int n = 0; n < 3; n++) {
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + n);
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textures[n]);
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR);
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR);
            GLES20.glTexParameteri(
                GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE);
            GLES20.glTexParameteri(
                GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE);
            GLES20.glUniform1i(GLES20.glGetUniformLocation(program, new String[] {"Y", "U", "V"}[n]), n);
        }
        R11MovieSurfaceProbe.require(GLES20.glGetError() == 0, "initialize I420 upload");
    }

    void render(Image image, boolean bt709) throws Exception {
        worker
            .submit(() -> {
                if (window == null)
                    initialize();
                Rect crop = image.getCropRect();
                Image.Plane[] planes = image.getPlanes();
                for (int n = 0; n < 3; n++) {
                    int shift = n == 0 ? 0 : 1;
                    int width = crop.width() >> shift, height = crop.height() >> shift;
                    ByteBuffer data = planes[n].getBuffer().duplicate();
                    int step = planes[n].getPixelStride(), stride = planes[n].getRowStride();
                    int origin =
                        data.position() + (crop.top >> shift) * stride + (crop.left >> shift) * step;
                    if (packed[n] == null || packed[n].capacity() < width * height)
                        packed[n] = ByteBuffer.allocateDirect(width * height);
                    ByteBuffer dest = packed[n];
                    dest.clear();
                    if (step == 1) {
                        for (int y = 0; y < height; y++) {
                            int row = origin + y * stride;
                            data.limit(data.capacity()).position(row).limit(row + width);
                            dest.put(data);
                        }
                    } else {
                        for (int y = 0; y < height; y++)
                            for (int x = 0; x < width; x++)
                                dest.put(data.get(origin + y * stride + x * step));
                    }
                    dest.flip();
                    GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + n);
                    GLES20.glTexImage2D(GLES20.GL_TEXTURE_2D, 0, GLES20.GL_LUMINANCE, width, height, 0,
                        GLES20.GL_LUMINANCE, GLES20.GL_UNSIGNED_BYTE, dest);
                }
                int coeff = GLES20.glGetUniformLocation(program, "coeff");
                if (bt709)
                    GLES20.glUniform4f(coeff, 1.793f, .213f, .533f, 2.112f);
                else
                    GLES20.glUniform4f(coeff, 1.596f, .392f, .813f, 2.017f);
                GLES20.glViewport(0, 0, crop.width(), crop.height());
                GLES20.glDrawArrays(GLES20.GL_TRIANGLES, 0, 3);
                R11MovieSurfaceProbe.require(GLES20.glGetError() == 0, "upload and draw I420");
                R11MovieSurfaceProbe.require(EGL14.eglSwapBuffers(display, window), "post I420 frame");
            })
            .get();
    }

    public void close() throws Exception {
        try {
            worker
                .submit(() -> {
                    if (display != null && display != EGL14.EGL_NO_DISPLAY) {
                        EGL14.eglMakeCurrent(
                            display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
                        if (window != null)
                            EGL14.eglDestroySurface(display, window);
                        if (context != null)
                            EGL14.eglDestroyContext(display, context);
                        EGL14.eglReleaseThread();
                    }
                })
                .get();
        } finally {
            worker.shutdown();
        }
    }
}
