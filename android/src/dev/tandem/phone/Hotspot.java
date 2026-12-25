package dev.tandem.phone;

import android.net.wifi.*;
import android.os.*;
import android.util.Log;
import java.io.IOException;
import java.net.*;

/** A private Wi-Fi network from the phone that only the Mac joins: router speed, no router. It carries no internet. */
final class Hotspot {
    static final int PORT = 47114;
    interface Accept { void link(Socket s) throws Exception; }
    private final TandemService svc;
    private final Accept accept;
    private final Handler main = new Handler(Looper.getMainLooper());
    private WifiManager.LocalOnlyHotspotReservation held;
    private ServerSocket server;
    private volatile int sessions;
    private volatile boolean closed;

    Hotspot(TandemService s, Accept a) { svc = s; accept = a; }

    @SuppressWarnings("deprecation") void start() {
        try {
            svc.getSystemService(WifiManager.class).startLocalOnlyHotspot(new WifiManager.LocalOnlyHotspotCallback() {
                @Override public void onStarted(WifiManager.LocalOnlyHotspotReservation r) {
                    held = r;
                    if (closed) { r.close(); return; }
                    SoftApConfiguration c = r.getSoftApConfiguration();
                    String ssid = c.getSsid();
                    if (Build.VERSION.SDK_INT >= 33 && c.getWifiSsid() != null) ssid = new String(c.getWifiSsid().getBytes(), java.nio.charset.StandardCharsets.UTF_8);
                    listen();
                    svc.send(TandemService.obj("t", "hotspot", "ssid", ssid, "pass", c.getPassphrase() == null ? "" : c.getPassphrase()));
                    main.postDelayed(check, 60_000);
                }
                @Override public void onStopped() { stop(); }
                @Override public void onFailed(int why) { fail("code " + why); }
            }, main);
        } catch (RuntimeException e) { fail(e.toString()); }
    }
    private void fail(String why) {
        Log.w(TandemService.TAG, "hotspot: " + why);
        svc.send(TandemService.obj("t", "hotspot", "error", "Your phone couldn't start a direct connection. Turn its own hotspot off, allow Nearby devices for Tandem, and try again."));
        stop();
    }

    private void listen() {
        new Thread(() -> {
            try (ServerSocket s = new ServerSocket(PORT)) {
                server = s;
                while (!closed) {
                    Socket c = s.accept();
                    new Thread(() -> {
                        synchronized (this) { sessions++; }
                        try { accept.link(c); } catch (Exception e) { Log.i(TandemService.TAG, "direct: " + e); }
                        finally { synchronized (this) { sessions--; } try { c.close(); } catch (IOException ignored) { } }
                    }, "tandem-direct").start();
                }
            } catch (IOException e) { if (!closed) Log.w(TandemService.TAG, "direct listen", e); }
        }, "tandem-direct-listen").start();
    }

    /** Never leave the hotspot on with nobody using it. */
    private final Runnable check = new Runnable() {
        @Override public void run() { if (closed) return; if (sessions == 0) stop(); else main.postDelayed(this, 60_000); }
    };

    void stop() {
        if (closed && held == null) return;
        closed = true;
        main.removeCallbacks(check);
        if (server != null) try { server.close(); } catch (IOException ignored) { }
        if (held != null) { held.close(); held = null; }
        svc.hotspotStopped(this);
    }
}
