import dev.tandem.phone.Link;
import java.io.File;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.regex.*;

/**
 * Sends files from the Mac while the phone goes from Bluetooth to Wi-Fi in the middle of one: java FileSwitch port code app folder mac.log
 * The file must arrive whole on the new link, and count as sent only once the phone says so.
 */
public class FileSwitch {
    static void check(String what, boolean ok) { System.out.println((ok ? "PASS " : "FAIL ") + what); }
    static final class Side {
        final Link l; final int nap; volatile long bytes; volatile boolean greeted, whole, ended; volatile int id = -1;
        MessageDigest sha;
        Side(int port, String code, int nap) throws Exception {
            l = new Link(new Socket("127.0.0.1", port), code);
            this.nap = nap;
            new Thread(() -> { try { l.run(this::frame); } catch (Exception e) { } }).start();
        }
        void frame(int type, byte[] b) throws Exception {
            if (type == 1) { if (sha != null) sha.update(b, 4, b.length - 4); bytes += b.length - 4; if (nap > 0) Thread.sleep(nap); return; }
            String s = new String(b, StandardCharsets.UTF_8);
            if (s.contains("\"hello\"")) { greeted = true; l.json("{\"t\":\"info\",\"v\":7,\"app\":\"test\",\"name\":\"File test\",\"battery\":50}"); }
            Matcher m = Pattern.compile("\"id\":(\\d+)").matcher(s);
            if (s.contains("fileStart") && m.find()) { check("nothing about a file before the greeting", greeted); sha = MessageDigest.getInstance("SHA-256"); bytes = 0; ended = false; id = Integer.parseInt(m.group(1)); }
            if (s.contains("fileEnd")) { StringBuilder h = new StringBuilder(); if (sha != null) for (byte x : sha.digest()) h.append(String.format("%02x", x)); whole = s.contains(h) && h.length() > 0; ended = true; }
        }
    }
    interface Test { boolean ok() throws Exception; }
    static boolean within(int ms, Test t) throws Exception { for (long end = System.currentTimeMillis() + ms; System.currentTimeMillis() < end; Thread.sleep(20)) if (t.ok()) return true; return t.ok(); }
    static int count(String log, String what) throws Exception { return java.nio.file.Files.readString(new File(log).toPath()).split(what, -1).length - 1; }
    static void send(String app, File f) throws Exception { new ProcessBuilder("open", "-a", app, f.getPath()).start().waitFor(); }
    public static void main(String[] a) throws Exception {
        int port = Integer.parseInt(a[0]); String code = a[1], app = a[2], log = a[4];
        File f = new File(a[3], "to phone.bin"), g = new File(a[3], "refused.bin");
        byte[] d = new byte[30_000_000]; new java.util.Random(5).nextBytes(d); java.nio.file.Files.write(f.toPath(), d);
        java.nio.file.Files.write(g.toPath(), new byte[1000]);
        Side bt = new Side(port + 1, code, 2);
        check("Bluetooth link greeted", within(3000, () -> bt.greeted));
        Thread.sleep(300);
        send(app, f);
        check("file starts over Bluetooth", within(5000, () -> bt.bytes > 1_000_000));
        Side wifi = new Side(port, code, 0);
        check("Wi-Fi takes over", within(3000, () -> wifi.greeted));
        check("whole file arrives on Wi-Fi", within(8000, () -> wifi.ended) && wifi.whole && wifi.bytes == d.length);
        Thread.sleep(1000);
        check("not called sent before the phone says so", count(log, "file to phone: saved") == 0 && wifi.ended);
        wifi.l.json("{\"t\":\"fileSaved\",\"id\":" + wifi.id + ",\"ok\":true}");
        check("sent once the phone says so", within(2000, () -> count(log, "file to phone: saved") == 1));
        wifi.ended = false;
        send(app, g);
        check("next file follows", within(5000, () -> wifi.ended) && wifi.whole);
        wifi.l.json("{\"t\":\"fileSaved\",\"id\":" + wifi.id + ",\"ok\":false}");
        check("a file the phone can't save counts as failed", within(2000, () -> count(log, "file to phone: failed") == 1));
        System.exit(0);
    }
}
