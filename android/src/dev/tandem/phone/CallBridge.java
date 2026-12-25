package dev.tandem.phone;

import android.content.*;
import android.media.*;
import android.util.Log;
import java.io.*;
import java.net.*;
import java.util.regex.*;

/**
 * Moves the sound of SIM calls between the phone network and the Tandem app. Android only lets the debugging user do this,
 * so it runs as its own process, started over adb by bridge.sh, until the phone restarts. It keeps nothing.
 * Frames both ways: 1 byte type, 2 bytes length, body. 'C' 1/0 start/stop, 'A' 20 ms of mu-law at 16 kHz, 'S' status text.
 */
public final class CallBridge {
    static final int RATE = 16000, BLOCK = 320;
    private static AudioManager am;
    private static android.net.LocalServerSocket only;
    private final DataOutputStream out;
    private volatile AudioRecord rec;
    private volatile AudioTrack track;
    private boolean listening;
    private int upPeak, upBlocks;

    private CallBridge(DataOutputStream o) { out = o; }

    public static void main(String[] args) throws Exception {
        android.os.Looper.prepareMainLooper();
        Class<?> at = Class.forName("android.app.ActivityThread");
        Context sys = (Context) at.getMethod("getSystemContext").invoke(at.getMethod("systemMain").invoke(null));
        Context shell = sys.createPackageContext("com.android.shell", 0);
        boolean check = args.length > 0 && args[0].equals("check");
        if (check) System.out.println("as android: " + tryRecorder());
        identify(at, shell);
        am = shell.getSystemService(AudioManager.class);
        if (check) { System.out.println("as shell: " + tryRecorder() + ", " + tryTrack()); System.exit(0); }
        try { only = new android.net.LocalServerSocket("tandem_calls"); } // freed by the system when this process ends
        catch (IOException e) { Log.i("Tandem", "call bridge already running"); System.exit(0); }
        Log.i("Tandem", "call bridge running");
        for (int wait = 2; ; wait = Math.min(wait * 2, 60)) {
            if (session()) wait = 1;
            Thread.sleep(wait * 1000L);
        }
    }

    /**
     * The audio service refuses a caller whose package doesn't belong to its user. A bare process like this one calls
     * itself "android", which is the system's, so give it the debugging user's own package.
     */
    private static void identify(Class<?> at, Context shell) throws Exception {
        android.app.Application app = new android.app.Application();
        java.lang.reflect.Method attach = ContextWrapper.class.getDeclaredMethod("attachBaseContext", Context.class);
        attach.setAccessible(true);
        attach.invoke(app, new ContextWrapper(shell) {
            @Override public String getPackageName() { return "com.android.shell"; }
            @Override public String getOpPackageName() { return "com.android.shell"; }
            @Override public AttributionSource getAttributionSource() {
                return new AttributionSource.Builder(android.os.Process.myUid()).setPackageName("com.android.shell").build();
            }
            @Override public Context getApplicationContext() { return this; }
        });
        java.lang.reflect.Field f = at.getDeclaredField("mInitialApplication");
        f.setAccessible(true);
        f.set(at.getMethod("currentActivityThread").invoke(null), app);
    }

    /** For "check": opens a recorder without starting it, and plays silence, so nothing is heard or recorded. */
    private static String tryRecorder() {
        try { recorder(MediaRecorder.AudioSource.MIC).release(); return "recorder ok"; } catch (Exception e) { return "recorder refused (" + e.getMessage() + ")"; }
    }
    private static String tryTrack() {
        try {
            AudioTrack t = player(AudioAttributes.USAGE_MEDIA);
            t.play();
            t.write(new short[BLOCK * 4], 0, BLOCK * 4);
            String s = "player ok on " + output(t);
            t.release();
            return s;
        } catch (Exception e) { return "player: " + e.getMessage(); }
    }

    /** Name of the phone's output that carries this track. Only one of the two that lead into a call really works. */
    private static String output(AudioTrack t) {
        try {
            Process p = new ProcessBuilder("dumpsys", "media.audio_policy").redirectErrorStream(true).start();
            String name = "?", session = "Session ID: " + t.getAudioSessionId() + ";";
            String found = null;
            for (String l : new String(p.getInputStream().readAllBytes()).split("\n")) {
                Matcher m = Pattern.compile("IOProfile name:([^;]+);").matcher(l);
                if (m.find()) name = m.group(1);
                if (found == null && l.contains(session)) found = name;
            }
            return found == null ? "unknown output" : found;
        } catch (IOException e) { return "" + e; }
    }

    private static AudioFormat format(int mask) { return new AudioFormat.Builder().setSampleRate(RATE).setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(mask).build(); }
    private static AudioRecord recorder(int source) {
        return new AudioRecord.Builder().setAudioSource(source).setAudioFormat(format(AudioFormat.CHANNEL_IN_MONO)).build();
    }
    /** Plays towards the other side of the call instead of a speaker. */
    private static AudioTrack player(int usage) throws IOException {
        for (AudioDeviceInfo d : am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            if (d.getType() != AudioDeviceInfo.TYPE_TELEPHONY) continue;
            AudioTrack t = new AudioTrack.Builder().setAudioFormat(format(AudioFormat.CHANNEL_OUT_MONO))
                .setAudioAttributes(new AudioAttributes.Builder().setUsage(usage).build()).build();
            if (t.setPreferredDevice(d)) return t;
            t.release();
        }
        throw new IOException("no call output on this phone");
    }
    private static Object hidden(String name, AudioFormat f) throws Exception {
        try { return AudioManager.class.getMethod(name, AudioFormat.class).invoke(am, f); }
        catch (java.lang.reflect.InvocationTargetException e) { throw e.getCause() instanceof Exception ? (Exception) e.getCause() : e; }
    }

    /** What the app's door says. Asked the way the "content" command does it, which itself takes a second to start. */
    private static String knock() throws Exception {
        try {
            Object m = Class.forName("android.app.ActivityManager").getMethod("getService").invoke(null);
            android.os.Binder token = new android.os.Binder();
            String door = "dev.tandem.phone.bridge";
            Object h = Class.forName("android.app.IActivityManager").getMethod("getContentProviderExternal", String.class, int.class, android.os.IBinder.class, String.class).invoke(m, door, 0, token, "tandem");
            Object p = h.getClass().getField("provider").get(h);
            AttributionSource me = new AttributionSource.Builder(android.os.Process.myUid()).setPackageName("com.android.shell").build();
            Object b = Class.forName("android.content.IContentProvider").getMethod("call", AttributionSource.class, String.class, String.class, String.class, android.os.Bundle.class).invoke(p, me, door, "join", null, null);
            Class.forName("android.app.IActivityManager").getMethod("removeContentProviderExternalAsUser", String.class, android.os.IBinder.class, int.class).invoke(m, door, token, 0);
            android.os.Bundle x = (android.os.Bundle) b;
            return x == null ? "" : "port=" + x.getInt("port") + " key=" + x.getString("key");
        } catch (ReflectiveOperationException | RuntimeException e) { Log.w("Tandem", "call bridge: asking the slow way", e); }
        Process p = new ProcessBuilder("content", "call", "--uri", "content://dev.tandem.phone.bridge", "--method", "join").redirectErrorStream(true).start();
        return new String(p.getInputStream().readAllBytes());
    }

    /** Asks the app for its door key; the app answers only the debugging user. */
    private static boolean session() {
        try {
            String s = knock();
            Matcher port = Pattern.compile("port=(\\d+)").matcher(s), key = Pattern.compile("key=([0-9a-f]+)").matcher(s);
            if (!port.find() || !key.find()) return false;
            try (Socket c = new Socket(InetAddress.getLoopbackAddress(), Integer.parseInt(port.group(1)))) {
                c.setTcpNoDelay(true);
                DataOutputStream o = new DataOutputStream(c.getOutputStream());
                o.writeUTF(key.group(1));
                CallBridge b = new CallBridge(o);
                try { b.serve(new DataInputStream(new BufferedInputStream(c.getInputStream()))); } finally { b.stop(); }
            }
            return true;
        } catch (Exception e) { Log.i("Tandem", "call bridge: " + e); return true; }
    }

    private void serve(DataInputStream in) throws IOException {
        while (true) {
            int t = in.readUnsignedByte();
            byte[] b = new byte[in.readUnsignedShort()];
            in.readFully(b);
            if (t == 'C') { if (b[0] == 1) start(); else { stop(); say("off"); } }
            else if (t == 'A') play(b);
        }
    }
    private synchronized void frame(int t, byte[] b, int n) throws IOException {
        byte[] f = new byte[n + 3];
        f[0] = (byte) t; f[1] = (byte) (n >> 8); f[2] = (byte) n;
        System.arraycopy(b, 0, f, 3, n);
        out.write(f); out.flush();
    }
    private void say(String s) throws IOException { byte[] b = s.getBytes("UTF-8"); frame('S', b, b.length); }

    /**
     * A player that reaches the other side. This phone has two outputs into a call, and the one Android's own method
     * picks ("voice_tx") drops everything, so look at where each player ended up and keep the first good one.
     */
    private AudioTrack speaker() throws Exception {
        AudioTrack spare = null;
        for (String way : new String[]{"media", "voice", "redirect"}) {
            AudioTrack t = null;
            try {
                t = way.equals("redirect") ? (AudioTrack) hidden("getCallUplinkInjectionAudioTrack", format(AudioFormat.CHANNEL_OUT_MONO))
                    : player(way.equals("media") ? AudioAttributes.USAGE_MEDIA : AudioAttributes.USAGE_VOICE_COMMUNICATION);
                t.setBufferSizeInFrames(RATE / 10);
                t.play();
                t.write(new short[RATE / 20], 0, RATE / 20); // a player only gets its output once it plays
                String where = output(t);
                Log.i("Tandem", "call bridge: " + way + " player goes to " + where);
                if (where.startsWith("incall_music")) { if (spare != null) spare.release(); return t; }
            } catch (Exception e) { Log.w("Tandem", "call bridge: no " + way + " player", e); if (t != null) t.release(); continue; }
            if (spare == null) spare = t; else t.release();
        }
        if (spare == null) throw new IOException("no way to send your voice into the call");
        Log.w("Tandem", "call bridge: no player reached the call output");
        return spare;
    }

    private void start() throws IOException {
        stop();
        try {
            for (int i = 0; i < 30 && am.getMode() != AudioManager.MODE_IN_CALL; i++) Thread.sleep(100);
            String way = "redirect";
            AudioRecord r;
            AudioTrack t;
            try { r = (AudioRecord) hidden("getCallDownlinkExtractionAudioRecord", format(AudioFormat.CHANNEL_IN_MONO)); }
            catch (Exception e) {
                Log.w("Tandem", "call bridge: no redirect recorder, trying the call source", e);
                r = recorder(MediaRecorder.AudioSource.VOICE_DOWNLINK);
                way = "call source";
            }
            rec = r; // so stop() cleans up if the rest fails
            t = speaker();
            track = t;
            r.startRecording();
            if (r.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) throw new IOException("recording refused");
            Log.i("Tandem", "call bridge on by " + way + ", mode " + am.getMode() + ", out buffer " + t.getBufferSizeInFrames());
            final AudioRecord live = r;
            new Thread(() -> listen(live), "tandem-downlink").start();
            listening = true;
            say("on");
        } catch (Exception e) {
            Log.w("Tandem", "call bridge failed, mode " + am.getMode(), e);
            stop();
            say("error " + e.getMessage());
        }
    }
    private void stop() {
        AudioRecord r = rec; AudioTrack t = track;
        rec = null; track = null;
        if (r != null) { try { r.stop(); } catch (IllegalStateException ignored) { } if (!listening) r.release(); } // else listen() releases it
        listening = false;
        if (t != null) { try { t.pause(); t.flush(); } catch (IllegalStateException ignored) { } t.release(); }
    }

    private void listen(AudioRecord r) {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO);
        short[] pcm = new short[BLOCK];
        byte[] b = new byte[BLOCK];
        int peak = 0, blocks = 0;
        try {
            while (rec == r) {
                int n = r.read(pcm, 0, BLOCK);
                if (n <= 0) break;
                for (int i = 0; i < n; i++) { b[i] = encode(pcm[i]); peak = Math.max(peak, Math.abs(pcm[i])); }
                frame('A', b, n);
                if (++blocks % 250 == 0) { Log.i("Tandem", "call bridge levels: from network " + peak + ", from Mac " + upPeak + " in " + upBlocks + " blocks"); peak = 0; upPeak = 0; upBlocks = 0; }
            }
        } catch (IOException ignored) { }
        finally { r.release(); }
    }
    private void play(byte[] b) {
        AudioTrack t = track;
        if (t == null) return;
        short[] pcm = new short[b.length];
        for (int i = 0; i < b.length; i++) { pcm[i] = decode(b[i]); upPeak = Math.max(upPeak, Math.abs(pcm[i])); }
        upBlocks++;
        t.write(pcm, 0, pcm.length, AudioTrack.WRITE_NON_BLOCKING); // what doesn't fit is late anyway
    }

    // G.711 mu-law: half the data of plain samples, no delay.
    static byte encode(short s) {
        int v = s, sign = 0;
        if (v < 0) { v = -v; sign = 0x80; }
        v = Math.min(v, 32635) + 132;
        int e = 7;
        for (int m = 0x4000; (v & m) == 0 && e > 0; m >>= 1) e--;
        return (byte) ~(sign | e << 4 | (v >> (e + 3)) & 15);
    }
    static short decode(byte b) {
        int u = ~b & 0xff, v = (((u & 15) << 3) + 132 << (u >> 4 & 7)) - 132;
        return (short) ((u & 0x80) != 0 ? -v : v);
    }
}
