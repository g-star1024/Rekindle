import android.graphics.Rect;
import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.os.SystemClock;
import java.io.FileInputStream;
import java.nio.ByteBuffer;

/** Checks a 24-frame, 12 fps AVC High clip with red/blue halves that swap every six frames. */
public final class R11AvcProbe {
    private static final int FRAMES = 24;

    private static int sample(Image.Plane plane, int x, int y) {
        ByteBuffer data = plane.getBuffer();
        return data.get(data.position() + y * plane.getRowStride() + x * plane.getPixelStride()) & 255;
    }

    private static boolean matches(Image image, int x, int y, boolean red) {
        int[] expected = red ? new int[]{81, 90, 240} : new int[]{41, 240, 110};
        Image.Plane[] planes = image.getPlanes();
        if (planes.length != 3) return false;
        for (int i = 0; i < planes.length; ++i) {
            int shift = i == 0 ? 0 : 1;
            int value = sample(planes[i], x >> shift, y >> shift);
            if (Math.abs(value - expected[i]) > 8) return false;
        }
        return true;
    }

    private static boolean frameMatches(Image image, int frame) {
        Rect crop = image.getCropRect();
        if (crop.width() != 640 || crop.height() != 360) return false;
        int y = crop.top + crop.height() / 2;
        boolean redLeft = (frame / 6) % 2 == 0;
        return matches(image, crop.left + crop.width() / 4, y, redLeft)
                && matches(image, crop.left + 3 * crop.width() / 4, y, !redLeft);
    }

    private static void check(MediaExtractor extractor, MediaCodec codec, MediaFormat format)
            throws Exception {
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
        codec.configure(format, null, null, 0);
        codec.start();
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        boolean sentEnd = false;
        boolean receivedEnd = false;
        int frames = 0;
        int correct = 0;
        boolean[] seen = new boolean[FRAMES];
        long start = SystemClock.elapsedRealtime();
        while (!receivedEnd && SystemClock.elapsedRealtime() - start < 30000) {
            if (!sentEnd) {
                int input = codec.dequeueInputBuffer(10000);
                if (input >= 0) {
                    ByteBuffer buffer = codec.getInputBuffer(input);
                    int bytes = extractor.readSampleData(buffer, 0);
                    if (bytes < 0) {
                        codec.queueInputBuffer(input, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                        sentEnd = true;
                    } else {
                        codec.queueInputBuffer(input, 0, bytes, extractor.getSampleTime(), 0);
                        extractor.advance();
                    }
                }
            }
            int output = codec.dequeueOutputBuffer(info, 10000);
            if (output < 0) continue;
            try {
                if (info.size > 0 && (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                    int frame = Math.round(info.presentationTimeUs * 12f / 1000000f);
                    try (Image image = codec.getOutputImage(output)) {
                        if (frame >= 0 && frame < FRAMES && !seen[frame]) {
                            seen[frame] = true;
                            if (image != null && frameMatches(image, frame)) ++correct;
                        }
                        ++frames;
                    }
                }
                receivedEnd = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
            } finally {
                codec.releaseOutputBuffer(output, false);
            }
        }
        System.out.printf("decoder=%s frames=%d correct=%d eos=%s elapsed_ms=%d%n",
                codec.getName(), frames, correct, receivedEnd, SystemClock.elapsedRealtime() - start);
        if (!receivedEnd || frames != FRAMES || correct != FRAMES)
            throw new IllegalStateException("Decoded frames did not match the reference clip");
    }

    public static void main(String[] args) throws Exception {
        if (args.length != 2) throw new IllegalArgumentException("Expected fixture.mp4 and decoder or auto");
        MediaExtractor extractor = new MediaExtractor();
        try (FileInputStream input = new FileInputStream(args[0])) {
            extractor.setDataSource(input.getFD());
            extractor.selectTrack(0);
            MediaFormat format = extractor.getTrackFormat(0);
            if (!"video/avc".equals(format.getString(MediaFormat.KEY_MIME)))
                throw new IllegalArgumentException("Expected an AVC clip on track zero");
            MediaCodec codec = "auto".equals(args[1])
                    ? MediaCodec.createDecoderByType("video/avc") : MediaCodec.createByCodecName(args[1]);
            try {
                check(extractor, codec, format);
            } finally {
                codec.release();
            }
        } finally {
            extractor.release();
        }
    }
}
