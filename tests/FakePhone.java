import dev.tandem.phone.Link;
import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.*;
import java.util.*;
import java.util.regex.*;

/** Pretends to be the phone, using the real Link.java, so the Mac app can be tested without one. Args: port code seconds */
public class FakePhone {
    static int clips;
    static String hex(byte[] d) { StringBuilder s = new StringBuilder(); for (byte x : d) s.append(String.format("%02x", x)); return s.toString(); }
    static void check(String what, boolean ok) { System.out.println((ok ? "PASS " : "FAIL ") + what); }
    static Socket dial(int port) throws IOException { return new Socket("127.0.0.1", port); }

    static final java.util.concurrent.Semaphore acks = new java.util.concurrent.Semaphore(6);
    static volatile boolean streaming, toning;
    /** 440 Hz at half volume in 20 ms blocks, with one 150 ms stall a second to exercise the cushion. */
    static void tone(Link l) {
        try {
            long t0 = System.nanoTime();
            for (int n = 0; toning; n++) {
                byte[] b = new byte[320];
                for (int i = 0; i < 320; i++) b[i] = ulaw((int) (16384 * Math.sin(2 * Math.PI * 440 * (n * 320 + i) / 16000)));
                l.send(3, b, 0, 320);
                long due = t0 + (n + 1) * 20_000_000L + (n % 50 > 42 ? 150_000_000L : 0), ms = (due - System.nanoTime()) / 1_000_000;
                if (ms > 0) Thread.sleep(ms);
            }
        } catch (Exception e) { }
    }
    static byte ulaw(int v) {
        int s = v < 0 ? 0x80 : 0; v = Math.min(Math.abs(v), 32635) + 132;
        int e = 7; for (int m = 0x4000; (v & m) == 0 && e > 0; m >>= 1) e--;
        return (byte) ~(s | e << 4 | (v >> (e + 3)) & 15);
    }
    /** Plays an Annex B file with access unit delimiters, in a loop, like the phone's encoder would. */
    static volatile boolean access; // like ControlAccess on the real phone
    static String mirrorInfo() { return "{\"t\":\"mirrorInfo\",\"w\":540,\"h\":1170,\"control\":" + access + ",\"canSwitch\":true}"; }
    static void stream(Link l, String file) {
        try {
            byte[] d = java.nio.file.Files.readAllBytes(new File(file).toPath());
            List<Integer> at = new ArrayList<>();
            for (int i = 0; i + 4 < d.length; i++) if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 0 && d[i + 3] == 1 && (d[i + 4] & 31) == 9) at.add(i);
            at.add(d.length);
            streaming = true;
            l.json(mirrorInfo());
            int sent = 0; long t0 = System.currentTimeMillis();
            while (streaming) for (int i = 0; streaming && i + 1 < at.size(); i++) {
                if (!acks.tryAcquire(3, java.util.concurrent.TimeUnit.SECONDS)) { check("video frames acknowledged", false); return; }
                int n = at.get(i + 1) - at.get(i);
                byte[] f = new byte[n + 1];
                f[0] = (byte) (i == 0 ? 2 : 0);
                System.arraycopy(d, at.get(i), f, 1, n);
                l.send(2, f, 0, f.length);
                if (++sent == 90) { check("video frames acknowledged", true); System.out.println("90 frames in " + (System.currentTimeMillis() - t0) + " ms"); }
                Thread.sleep(16);
            }
        } catch (Exception e) { System.out.println("stream ended " + e); }
    }

    static volatile boolean onMac;
    static final java.util.concurrent.ExecutorService io = java.util.concurrent.Executors.newSingleThreadExecutor();
    static boolean muted, speaker;
    static String number = "+15550100199";
    static void call(Link l, String state) throws IOException {
        l.json("{\"t\":\"call\",\"state\":\"" + state + "\",\"number\":\"" + number + "\",\"name\":\"\",\"muted\":" + muted + ",\"speaker\":" + speaker + ",\"control\":true}");
    }

    static byte[] file(Link l, int id, String name, int size, String sha) throws Exception {
        byte[] data = new byte[size]; new Random(id).nextBytes(data);
        l.json("{\"t\":\"fileStart\",\"id\":" + id + ",\"name\":\"" + name + "\",\"size\":" + size + "}");
        for (int o = 0; o < size; o += 65536) {
            int n = Math.min(65536, size - o);
            ByteBuffer b = ByteBuffer.allocate(n + 4).putInt(id).put(data, o, n);
            l.send(1, b.array(), 0, n + 4);
        }
        l.json("{\"t\":\"fileEnd\",\"id\":" + id + ",\"sha\":\"" + (sha != null ? sha : hex(MessageDigest.getInstance("SHA-256").digest(data))) + "\"}");
        return data;
    }

    public static void main(String[] a) throws Exception {
        int port = Integer.parseInt(a[0]);
        try { new Link(dial(port), "AAAAAAAAAAAAAAAAAAAA"); check("wrong code refused", false); }
        catch (Link.BadCode e) { check("wrong code refused", true); }
        try (Socket s = dial(port)) { // garbage instead of a handshake
            s.setSoTimeout(3000); s.getOutputStream().write(new byte[]{0, 0, 0, 4, 1, 2, 3, 4});
            check("garbage disconnected", s.getInputStream().read() == -1);
        }
        Link l = new Link(dial(port), a[1]);
        File dl = new File(System.getenv("TANDEM_DOWNLOADS"));
        MessageDigest got = MessageDigest.getInstance("SHA-256");
        new Thread(() -> { try { Thread.sleep(Long.parseLong(a[2]) * 1000); } catch (Exception e) { } System.exit(0); }).start();
        final boolean[] first = {true};
        l.run((type, b) -> {
            if (new String(b, StandardCharsets.UTF_8).contains("mirrorAck")) { acks.release(); return; }
            if (type == 1) { got.update(b, 4, b.length - 4); return; }
            String s = new String(b, StandardCharsets.UTF_8);
            System.out.println("mac says " + s);
            if (s.contains("fileEnd")) check("Mac to phone file hash", s.contains(hex(got.digest())));
            // Behave like a phone with call control, so the Mac's call panel can be tried by hand.
            if (s.contains("\"answer\"") || s.contains("\"dial\"")) {
                muted = false; speaker = s.contains("\"speaker\":true");
                // Out loud only when the Mac can't be used to talk.
                String lid = System.getenv("TANDEM_TEST_LID");
                boolean loud = "Bluetooth".equals(System.getenv("TANDEM_TEST_VIA")) || lid != null && new File(lid).exists();
                check("call starts " + (loud ? "on the phone's speaker" : "without the phone's speaker"), speaker == loud);
                if (s.contains("\"dial\"")) { number = s.replaceAll(".*\"number\":\"([^\"]*)\".*", "$1"); call(l, "dialing"); Thread.sleep(3000); }
                call(l, "offhook");
            }
            if (s.contains("\"mute\"")) { if (onMac) check("Mac left the phone's mic alone during its call", false); else { muted = s.contains("\"on\":true"); call(l, "offhook"); } }
            if (s.contains("\"t\":\"speaker\"")) { speaker = s.contains("\"on\":true"); call(l, "offhook"); }
            if (s.contains("\"tone\"") && s.contains("9") && onMac) {
                onMac = false; toning = false; muted = false;
                l.json("{\"t\":\"callTaken\"}"); call(l, "offhook"); l.json("{\"t\":\"callAudio\",\"on\":false,\"why\":\"\"}");
            }
            if (s.contains("callAudio")) {
                boolean on = s.contains("true");
                boolean had = onMac;
                onMac = on; toning = false;
                if (on || had) { muted = on; call(l, "offhook"); }
                if (on || had) io.execute(() -> { try { // in order, like the real helper
                    if (on) Thread.sleep(1500);
                    l.json("{\"t\":\"callAudio\",\"on\":" + on + ",\"why\":\"\"}");
                    if (on && onMac) { toning = true; new Thread(() -> tone(l)).start(); }
                } catch (Exception e) { } });
            }
            if (s.contains("clipAsk")) switch (clips++) {
                case 0 -> l.json("{\"t\":\"clip\",\"auto\":true,\"age\":2000,\"secret\":false,\"text\":\"copied on phone\"}");
                case 1 -> l.json("{\"t\":\"clip\",\"auto\":true,\"age\":60000,\"secret\":false,\"text\":\"OLD, must not appear\"}");
                case 2 -> l.json("{\"t\":\"clip\",\"auto\":true,\"age\":0,\"secret\":true,\"text\":\"a password\"}");
                default -> {
                    ByteArrayOutputStream png = new ByteArrayOutputStream();
                    javax.imageio.ImageIO.write(new java.awt.image.BufferedImage(120, 80, 1), "png", png);
                    byte[] d = png.toByteArray();
                    l.json("{\"t\":\"fileStart\",\"id\":900,\"name\":\"copied.png\",\"size\":" + d.length + ",\"clipAge\":0}");
                    l.send(1, java.nio.ByteBuffer.allocate(4 + d.length).putInt(900).put(d).array(), 0, 4 + d.length);
                    l.json("{\"t\":\"fileEnd\",\"id\":900,\"sha\":\"" + hex(MessageDigest.getInstance("SHA-256").digest(d)) + "\"}");
                }
            }
            if (s.contains("mirrorStart") && a.length > 3) new Thread(() -> stream(l, a[3])).start();
            if (s.contains("mirrorStop")) { streaming = false; access = false; }
            if (s.contains("\"t\":\"control\"")) { boolean on = s.contains("\"on\":true"); if (on) Thread.sleep(500); access = on; l.json(mirrorInfo()); }
            if (s.contains("\"t\":\"touch\"") && !access) check("no taps sent while view only", false);
            if (s.contains("\"hangup\"")) call(l, "idle");
            if (!first[0]) return;
            first[0] = false;
            long now = System.currentTimeMillis();
            l.json("{\"t\":\"info\",\"name\":\"Galaxy A36 (test)\",\"battery\":76,\"charging\":true,\"bridge\":true,\"clip\":true}");
            l.json("{\"t\":\"contacts\",\"list\":[{\"n\":\"Test Contact\",\"p\":\"+1 555 010 0199\"}]}");
            l.json("{\"t\":\"notif\",\"key\":\"k1\",\"pkg\":\"x.chat\",\"app\":\"Chat\",\"title\":\"Test sender\",\"text\":\"Are we still on for lunch?\",\"time\":" + now + ",\"actions\":[{\"i\":0,\"title\":\"Reply\",\"reply\":true},{\"i\":1,\"title\":\"Mark as read\",\"reply\":false}]}");
            l.json("{\"t\":\"notif\",\"key\":\"k2\",\"pkg\":\"x.mail\",\"app\":\"Mail\",\"title\":\"Delivery update\",\"text\":\"Your parcel arrives tomorrow.\",\"time\":" + (now - 600000) + ",\"actions\":[],\"sync\":true}");
            byte[] data = file(l, 1, "../../evil/photo.bin", 5_000_001, null);
            file(l, 2, "damaged.bin", 100_000, "00");
            Thread.sleep(1500);
            File f = new File(dl, "photo.bin");
            check("phone to Mac file arrives intact, path stripped", f.exists() && Arrays.equals(java.nio.file.Files.readAllBytes(f.toPath()), data));
            check("damaged file discarded", dl.list().length == 1);
            if (!"dial".equals(System.getenv("TANDEM_TEST_CALL"))) // else the Mac makes the call
                l.json("{\"t\":\"call\",\"state\":\"ringing\",\"number\":\"+15550100199\",\"name\":\"Test Contact\"}");
        });
    }
}
