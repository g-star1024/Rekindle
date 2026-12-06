import android.graphics.SurfaceTexture;
import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.opengl.*;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.view.Surface;
import java.io.FileInputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;

/**
 * Decode selected AVC frames into a SurfaceTexture and measure their displayed RGB values.
 * Run in a new app_process32, passing a local movie and a comma-separated list of frame indices.
 */
public class R11MovieSurfaceProbe implements AutoCloseable {
    private static final int WIDTH = 128, HEIGHT = 72;
    private final HandlerThread callback = new HandlerThread("r11-frame");
    private final Semaphore frames = new Semaphore(0);
    private final ByteBuffer pixels = ByteBuffer.allocateDirect(WIDTH * HEIGHT * 4);
    private final float[] matrix = new float[16];
    private EGLDisplay display;
    private EGLContext context;
    private EGLSurface pbuffer;
    private SurfaceTexture texture;
    private Surface surface;
    private int program;

    static void require(boolean ok, String message) {
        if (!ok)
            throw new IllegalStateException(message);
    }

    static int shader(int type, String text) {
        int shader = GLES20.glCreateShader(type);
        GLES20.glShaderSource(shader, text);
        GLES20.glCompileShader(shader);
        int[] status = new int[1];
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, status, 0);
        require(status[0] != 0, GLES20.glGetShaderInfoLog(shader));
        return shader;
    }

    private void open() {
        display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        int[] version = new int[2], count = new int[1];
        require(EGL14.eglInitialize(display, version, 0, version, 1), "initialize EGL");
        int[] attrs = {EGL14.EGL_RENDERABLE_TYPE, 0x40, EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT,
            EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8, EGL14.EGL_ALPHA_SIZE,
            8, EGL14.EGL_NONE};
        EGLConfig[] configs = new EGLConfig[1];
        require(EGL14.eglChooseConfig(display, attrs, 0, configs, 0, 1, count, 0) && count[0] == 1,
            "choose ES3 config");
        context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
            new int[] {EGL14.EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE}, 0);
        pbuffer = EGL14.eglCreatePbufferSurface(display, configs[0],
            new int[] {EGL14.EGL_WIDTH, WIDTH, EGL14.EGL_HEIGHT, HEIGHT, EGL14.EGL_NONE}, 0);
        require(EGL14.eglMakeCurrent(display, pbuffer, pbuffer, context), "bind ES3 pbuffer");
        System.out.println("renderer=" + GLES20.glGetString(GLES20.GL_RENDERER));
        program = GLES20.glCreateProgram();
        int vs = shader(GLES20.GL_VERTEX_SHADER,
            "attribute vec2 p; uniform mat4 m; varying vec2 uv; void "
            + "main(){gl_Position=vec4(p,0.,1.);uv=(m*vec4(p*.5+.5,0.,1.)).xy;}");
        int fs = shader(GLES20.GL_FRAGMENT_SHADER,
            "#extension GL_OES_EGL_image_external : require\nprecision mediump float; varying vec2 uv; "
            + "uniform samplerExternalOES video; void main(){gl_FragColor=texture2D(video,uv);}");
        GLES20.glAttachShader(program, vs);
        GLES20.glAttachShader(program, fs);
        GLES20.glLinkProgram(program);
        int[] status = new int[1];
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, status, 0);
        require(status[0] != 0, GLES20.glGetProgramInfoLog(program));
        GLES20.glDeleteShader(vs);
        GLES20.glDeleteShader(fs);
        GLES20.glUseProgram(program);
        int pos = GLES20.glGetAttribLocation(program, "p");
        FloatBuffer triangle =
            ByteBuffer.allocateDirect(24).order(ByteOrder.nativeOrder()).asFloatBuffer();
        triangle.put(new float[] {-1, -1, 3, -1, -1, 3}).position(0);
        int[] vbo = new int[1];
        GLES20.glGenBuffers(1, vbo, 0);
        GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, vbo[0]);
        GLES20.glBufferData(GLES20.GL_ARRAY_BUFFER, 24, triangle, GLES20.GL_STATIC_DRAW);
        GLES20.glVertexAttribPointer(pos, 2, GLES20.GL_FLOAT, false, 0, 0);
        GLES20.glEnableVertexAttribArray(pos);
        GLES20.glUniform1i(GLES20.glGetUniformLocation(program, "video"), 0);
        GLES20.glViewport(0, 0, WIDTH, HEIGHT);
        int[] name = new int[1];
        GLES20.glGenTextures(1, name, 0);
        int target = GLES11Ext.GL_TEXTURE_EXTERNAL_OES;
        GLES20.glBindTexture(target, name[0]);
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR);
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR);
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE);
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE);
        texture = new SurfaceTexture(name[0]);
        callback.start();
        texture.setOnFrameAvailableListener(t -> frames.release(), new Handler(callback.getLooper()));
        surface = new Surface(texture);
        require(GLES20.glGetError() == GLES20.GL_NO_ERROR, "configure external sampler");
    }

    private void measure(int frame, long pts) throws Exception {
        require(frames.tryAcquire(5, TimeUnit.SECONDS),
            "SurfaceTexture callback deadline on frame " + frame);
        texture.updateTexImage();
        texture.getTransformMatrix(matrix);
        GLES20.glUniformMatrix4fv(GLES20.glGetUniformLocation(program, "m"), 1, false, matrix, 0);
        GLES20.glClearColor(1, 0, 1, 1);
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT);
        GLES20.glDrawArrays(GLES20.GL_TRIANGLES, 0, 3);
        pixels.clear();
        GLES20.glReadPixels(0, 0, WIDTH, HEIGHT, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pixels);
        require(GLES20.glGetError() == GLES20.GL_NO_ERROR, "draw and read external texture");
        // Print RGB block averages in top-to-bottom order. Do not retain frames.
        StringBuilder row = new StringBuilder();
        for (int by = 0; by < 4; by++)
            for (int bx = 0; bx < 8; bx++) {
                int[] sums = new int[3];
                for (int y = by * 18; y < (by + 1) * 18; y++)
                    for (int x = bx * 16; x < (bx + 1) * 16; x++) {
                        int i = ((HEIGHT - 1 - y) * WIDTH + x) * 4;
                        for (int c = 0; c < 3; c++) sums[c] += pixels.get(i + c) & 255;
                    }
                for (int sum : sums) row.append(' ').append(Math.round(sum / 288f));
            }
        System.out.println("frame=" + frame + " pts_us=" + pts + " surface_ns=" + texture.getTimestamp()
            + " rgb=" + row);
    }

    private void decode(String path, int[] targets, boolean planar) throws Exception {
        MediaExtractor extractor = new MediaExtractor();
        try (FileInputStream input = new FileInputStream(path)) {
            extractor.setDataSource(input.getFD());
            int track = 0;
            while (track < extractor.getTrackCount()
                && !"video/avc".equals(
                    extractor.getTrackFormat(track).getString(MediaFormat.KEY_MIME)))
                track++;
            require(track < extractor.getTrackCount(), "AVC track missing");
            extractor.selectTrack(track);
            MediaFormat format = extractor.getTrackFormat(track);
            MediaCodec codec = MediaCodec.createDecoderByType("video/avc");
            try (R11PlanarProducer producer = planar ? new R11PlanarProducer(surface) : null) {
                boolean bt709 = format.containsKey(MediaFormat.KEY_COLOR_STANDARD)
                    && format.getInteger(MediaFormat.KEY_COLOR_STANDARD)
                        == MediaFormat.COLOR_STANDARD_BT709;
                if (planar) {
                    format.setInteger(MediaFormat.KEY_COLOR_FORMAT,
                        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
                    texture.setDefaultBufferSize(format.getInteger(MediaFormat.KEY_WIDTH),
                        format.getInteger(MediaFormat.KEY_HEIGHT));
                }
                codec.configure(format, planar ? null : surface, null, 0);
                codec.start();
                System.out.println("decoder=" + codec.getName());
                MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                boolean sentEnd = false, receivedEnd = false;
                int frame = 0, next = 0;
                long start = SystemClock.elapsedRealtime();
                while (next < targets.length && !receivedEnd
                    && SystemClock.elapsedRealtime() - start < 60000) {
                    if (!sentEnd) {
                        int i = codec.dequeueInputBuffer(10000);
                        if (i >= 0) {
                            int size = extractor.readSampleData(codec.getInputBuffer(i), 0);
                            if (size < 0) {
                                codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                                sentEnd = true;
                            } else {
                                codec.queueInputBuffer(i, 0, size, extractor.getSampleTime(), 0);
                                extractor.advance();
                            }
                        }
                    }
                    int o = codec.dequeueOutputBuffer(info, 10000);
                    if (o < 0)
                        continue;
                    boolean picture =
                        info.size > 0 && (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0;
                    boolean render = picture && frame == targets[next];
                    if (planar && render) {
                        try (Image image = codec.getOutputImage(o)) {
                            require(image != null, "missing decoded image");
                            producer.render(image, bt709);
                        }
                    }
                    codec.releaseOutputBuffer(o, render && !planar);
                    if (render) {
                        measure(frame, info.presentationTimeUs);
                        next++;
                    }
                    if (picture)
                        frame++;
                    receivedEnd = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                }
                require(next == targets.length, "did not receive every requested frame, count=" + next);
            } finally {
                codec.release();
            }
        } finally {
            extractor.release();
        }
    }

    public void close() {
        if (surface != null)
            surface.release();
        if (texture != null)
            texture.release();
        if (callback.isAlive())
            callback.quitSafely();
        if (display != null && display != EGL14.EGL_NO_DISPLAY) {
            EGL14.eglMakeCurrent(
                display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
            if (pbuffer != null)
                EGL14.eglDestroySurface(display, pbuffer);
            if (context != null)
                EGL14.eglDestroyContext(display, context);
            EGL14.eglTerminate(display);
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 2 || args.length > 3 || (args.length == 3 && !"--planar".equals(args[2])))
            throw new IllegalArgumentException(
                "Expected movie, increasing frame numbers, and optional --planar");
        String[] parts = args[1].split(",");
        int[] targets = new int[parts.length];
        for (int i = 0; i < targets.length; i++) {
            targets[i] = Integer.parseInt(parts[i]);
            require(targets[i] >= 0 && (i == 0 || targets[i] > targets[i - 1]), "invalid frame order");
        }
        try (R11MovieSurfaceProbe check = new R11MovieSurfaceProbe()) {
            check.open();
            check.decode(args[0], targets, args.length == 3);
        }
    }
}
