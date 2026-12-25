package dev.tandem.phone;

import android.hardware.display.*;
import android.media.*;
import android.media.projection.MediaProjection;
import android.os.*;
import android.util.*;
import android.view.*;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;

/**
 * Encodes the screen as H.264 and sends it as type 2 frames: one flag byte (1 = codec config, 2 = key frame) then Annex B data.
 * The Mac acknowledges each frame and only a few may be unacknowledged, so a slow link lowers the frame rate, not adds delay.
 */
@SuppressWarnings("deprecation")
final class Mirror {
    private final TandemService svc;
    private final MediaProjection projection;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Semaphore room = new Semaphore(0);
    private volatile boolean stopped, rebuild = true, wantKey;
    private VirtualDisplay display;
    private MediaCodec codec;
    private Surface surface;
    private volatile int w, h, fullW, fullH;

    Mirror(TandemService s, MediaProjection p) {
        svc = s; projection = p;
        p.registerCallback(new MediaProjection.Callback() {
            @Override public void onStop() { stop("Mirroring was stopped on the phone."); }
            @Override public void onCapturedContentResize(int a, int b) { checkSize(); }
        }, main);
        new Thread(this::run, "tandem-mirror").start();
    }

    int width() { return w; }
    int height() { return h; }
    void ack() { room.release(); }
    void key() { wantKey = true; }
    /** The link changed: pick quality for the new one and start with a fresh key frame. */
    void relink() { rebuild = true; }
    void checkSize() {
        DisplayMetrics m = metrics();
        if (m.widthPixels != fullW || m.heightPixels != fullH) rebuild = true;
    }
    private DisplayMetrics metrics() {
        DisplayMetrics m = new DisplayMetrics();
        svc.getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY).getRealMetrics(m);
        return m;
    }

    void stop(String why) {
        synchronized (this) { if (stopped) return; stopped = true; }
        main.post(() -> svc.mirrorStopped(this, why));
    }

    private void run() {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long lostSince = 0;
        try {
            while (!stopped) {
                Link l = svc.link();
                if (l == null) { // brief drops are normal when switching links
                    long now = SystemClock.elapsedRealtime();
                    if (lostSince == 0) lostSince = now;
                    if (now - lostSince > 15_000) { stop("The connection to your Mac was lost."); break; }
                    SystemClock.sleep(100);
                    continue;
                }
                lostSince = 0;
                if (rebuild) { rebuild = false; build(l); }
                if (wantKey) {
                    wantKey = false;
                    Bundle b = new Bundle();
                    b.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
                    codec.setParameters(b);
                }
                int i = codec.dequeueOutputBuffer(info, 100_000);
                if (i < 0) continue;
                byte[] out = new byte[info.size + 1];
                boolean config = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                out[0] = (byte) (config ? 1 : (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0 ? 2 : 0);
                ByteBuffer b = codec.getOutputBuffer(i);
                b.position(info.offset);
                b.get(out, 1, info.size);
                codec.releaseOutputBuffer(i, false);
                if (info.size == 0) continue;
                while (!config && !stopped && !rebuild && svc.link() == l && !room.tryAcquire(200, TimeUnit.MILLISECONDS)) { }
                if (stopped || rebuild || svc.link() != l) { if (svc.link() != l) rebuild = true; continue; }
                try { l.send(2, out, 0, out.length); } catch (IOException e) { l.close(); rebuild = true; }
            }
        } catch (Exception e) {
            Log.w(TandemService.TAG, "mirror", e);
            stop("Your phone couldn't record its screen.");
        } finally {
            release();
            if (display != null) display.release();
            projection.stop();
        }
    }

    private void build(Link l) throws IOException {
        release();
        DisplayMetrics m = metrics();
        fullW = m.widthPixels; fullH = m.heightPixels;
        int max = l.bluetooth ? 800 : 2400, fps = l.bluetooth ? 12 : 60, rate = l.bluetooth ? 600_000 : 10_000_000;
        for (int tries = 0; ; tries++) {
            float k = Math.min(1f, max / (float) Math.max(fullW, fullH));
            w = Math.round(fullW * k) & ~1; h = Math.round(fullH * k) & ~1;
            MediaFormat f = MediaFormat.createVideoFormat("video/avc", w, h);
            f.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            f.setInteger(MediaFormat.KEY_BIT_RATE, rate);
            f.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
            f.setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, fps);
            f.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 10);
            f.setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0);
            f.setInteger(MediaFormat.KEY_PRIORITY, 0);
            f.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 200_000);
            codec = MediaCodec.createEncoderByType("video/avc");
            try {
                codec.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                break;
            } catch (RuntimeException e) {
                codec.release(); codec = null;
                if (tries == 2) throw e;
                max = max * 2 / 3;
            }
        }
        surface = codec.createInputSurface();
        codec.start();
        if (display == null) display = projection.createVirtualDisplay("Tandem", w, h, m.densityDpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, surface, null, main);
        else { display.resize(w, h, m.densityDpi); display.setSurface(surface); }
        room.drainPermits();
        room.release(l.bluetooth ? 2 : 6);
        svc.mirrorInfo();
    }
    private void release() {
        if (display != null) display.setSurface(null);
        if (codec != null) { try { codec.stop(); } catch (RuntimeException ignored) { } codec.release(); codec = null; }
        if (surface != null) { surface.release(); surface = null; }
    }
}
