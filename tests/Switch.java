import dev.tandem.phone.Link;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.*;

/** Checks that Bluetooth waits behind Wi-Fi and takes over at once: java Switch port code */
public class Switch {
    static final class Side {
        final Link l; final BlockingQueue<String> got = new LinkedBlockingQueue<>(); final CountDownLatch ended = new CountDownLatch(1);
        Side(int port, String code) throws Exception {
            l = new Link(new Socket("127.0.0.1", port), code);
            new Thread(() -> { try { l.run((t, b) -> got.add(new String(b, StandardCharsets.UTF_8))); } catch (Exception e) { } ended.countDown(); }).start();
        }
        /** Milliseconds until a message of this type, or -1. */
        long await(String t, long max) throws Exception {
            long t0 = System.nanoTime(), end = t0 + max * 1_000_000;
            for (String s; (s = got.poll(Math.max(0, end - System.nanoTime()), TimeUnit.NANOSECONDS)) != null; )
                if (s.contains("\"t\":\"" + t + "\"")) { last = s; return (System.nanoTime() - t0) / 1_000_000; }
            return -1;
        }
        String last = "";
    }
    static void check(String what, boolean ok) { System.out.println((ok ? "PASS " : "FAIL ") + what); }
    public static void main(String[] a) throws Exception {
        int port = Integer.parseInt(a[0]); String code = a[1];
        Side wifi = new Side(port, code);
        check("Wi-Fi link greeted", wifi.await("hello", 3000) >= 0);
        wifi.l.json("{\"t\":\"info\",\"v\":6,\"name\":\"Switch test\",\"battery\":50}");
        wifi.l.json("{\"t\":\"contacts\",\"list\":[]}"); // without these a switch is treated as a fresh start
        wifi.l.json("{\"t\":\"call\",\"state\":\"offhook\",\"number\":\"5550100\",\"control\":true}");
        Thread.sleep(500);
        Side bt = new Side(port + 1, code);
        check("Bluetooth waits in reserve", bt.await("standby", 3000) >= 0);
        check("Wi-Fi link stays in use", wifi.ended.getCount() == 1);
        bt.l.json("{\"t\":\"wifiLost\"}");
        long ms = bt.await("hello", 3000);
        check("Bluetooth takes over after Wi-Fi loss (" + ms + " ms), resumed", ms >= 0 && bt.last.contains("\"resume\":true"));
        bt.l.json("{\"t\":\"call\",\"state\":\"offhook\",\"number\":\"5550100\",\"control\":true}");
        Side again = new Side(port, code);
        check("Wi-Fi takes back over", again.await("hello", 3000) >= 0);
        check("Bluetooth returns to reserve", bt.await("standby", 3000) >= 0 && bt.ended.getCount() == 1);
        again.l.close();
        check("Closed Wi-Fi also hands over", bt.await("hello", 3000) >= 0);
        Side mute = new Side(port, code); // stays open but never answers pings, like a phone carried out of range
        mute.await("hello", 3000);
        ms = bt.await("hello", 40_000);
        check("Silent Wi-Fi hands over (" + ms / 1000 + " s)", ms >= 0);
        System.exit(0);
    }
}
