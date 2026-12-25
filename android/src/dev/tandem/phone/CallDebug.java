package dev.tandem.phone;

import android.Manifest;
import android.content.pm.PackageManager;
import android.net.*;
import android.net.nsd.*;
import android.os.*;
import android.provider.Settings;
import android.util.Log;
import java.net.*;

/**
 * Turns Android's wireless debugging on for a call and off after it, so the Mac can start the call sound helper with no
 * cable and Developer options stay off the rest of the time. Needs WRITE_SECURE_SETTINGS (granted once over USB) and
 * Wi-Fi. Only ever turns off what it turned on. Main thread, except where noted.
 */
final class CallDebug {
    private static final String KEY = "adb_wifi_enabled", OURS = "debugOn";
    private final TandemService svc;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final NsdManager nsd;
    private NsdManager.DiscoveryListener seeking;
    private long since; // when on() last ran
    private int again;
    /**
     * While its Developer options page is open, Android's Settings app answers our turning this off by turning it off once
     * more, a second later. If a new call began meanwhile that would cut it off, so turn it back on. Only right after on():
     * someone who switches it off later means it.
     */
    private final android.database.ContentObserver watch = new android.database.ContentObserver(main) {
        @Override public void onChange(boolean self) {
            if (Settings.Global.getInt(svc.getContentResolver(), KEY, 0) == 1 || !TandemService.prefs(svc).getBoolean(OURS, false)) return;
            if (SystemClock.elapsedRealtime() - since > 3000 || again++ >= 2) return;
            try { Settings.Global.putInt(svc.getContentResolver(), KEY, 1); } catch (RuntimeException e) { Log.w(TandemService.TAG, "wireless debugging", e); return; }
            Log.i(TandemService.TAG, "wireless debugging was turned off by something else; on again");
            stopSeeking();
            seek(turn); // it gets a new port
        }
    };
    private int turn; // counts on/off, so late timers and answers can tell they're out of date

    CallDebug(TandemService s) {
        svc = s; nsd = s.getSystemService(NsdManager.class);
        off(); // in case Tandem was killed during a call
    }
    /** Any thread. */
    boolean able() { return svc.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED && svc.wifiAddress() != null; }

    void on() {
        if (!able()) return;
        int mine = ++turn;
        stopSeeking();
        since = SystemClock.elapsedRealtime(); again = 0;
        svc.getContentResolver().unregisterContentObserver(watch);
        svc.getContentResolver().registerContentObserver(Settings.Global.getUriFor(KEY), false, watch);
        try {
            if (Settings.Global.getInt(svc.getContentResolver(), KEY, 0) != 1) {
                TandemService.prefs(svc).edit().putBoolean(OURS, true).commit(); // first, so it's undone even after a crash
                Settings.Global.putInt(svc.getContentResolver(), KEY, 1);
                Log.i(TandemService.TAG, "wireless debugging on for a call");
            }
        } catch (RuntimeException e) { Log.w(TandemService.TAG, "wireless debugging", e); off(); return; }
        seek(mine);
        main.postDelayed(() -> { if (mine == turn && !svc.inCall()) off(); }, 30000); // the call never came to anything
    }
    /** After a call. Not at once: another may follow, and then on() makes this out of date. */
    void offSoon() {
        int mine = turn;
        main.postDelayed(() -> { if (mine == turn && !svc.inCall()) off(); }, 3000);
    }
    void off() {
        turn++;
        stopSeeking();
        svc.getContentResolver().unregisterContentObserver(watch);
        if (!TandemService.prefs(svc).getBoolean(OURS, false)) return;
        try {
            Settings.Global.putInt(svc.getContentResolver(), KEY, 0);
            TandemService.prefs(svc).edit().remove(OURS).commit();
            Log.i(TandemService.TAG, "wireless debugging off");
        } catch (RuntimeException e) { Log.w(TandemService.TAG, "wireless debugging off", e); }
    }

    /** Android picks a new port each time and announces it on the network; listen for our own announcement. */
    private void seek(int mine) {
        NsdManager.DiscoveryListener l = new NsdManager.DiscoveryListener() {
            public void onDiscoveryStarted(String t) { }
            public void onDiscoveryStopped(String t) { }
            public void onStartDiscoveryFailed(String t, int e) { Log.w(TandemService.TAG, "looking for debugging port failed: " + e); }
            public void onStopDiscoveryFailed(String t, int e) { }
            public void onServiceLost(NsdServiceInfo i) { }
            public void onServiceFound(NsdServiceInfo i) { resolve(i, mine, 5); }
        };
        seeking = l;
        try { nsd.discoverServices("_adb-tls-connect._tcp", NsdManager.PROTOCOL_DNS_SD, l); }
        catch (RuntimeException e) { Log.w(TandemService.TAG, "looking for debugging port", e); seeking = null; }
    }
    private void stopSeeking() {
        if (seeking != null) try { nsd.stopServiceDiscovery(seeking); } catch (RuntimeException ignored) { }
        seeking = null;
    }
    @SuppressWarnings("deprecation") private void resolve(NsdServiceInfo i, int mine, int tries) {
        nsd.resolveService(i, new NsdManager.ResolveListener() {
            public void onResolveFailed(NsdServiceInfo x, int e) { if (tries > 0) main.postDelayed(() -> { if (mine == turn) resolve(i, mine, tries - 1); }, 300); }
            public void onServiceResolved(NsdServiceInfo x) { new Thread(() -> offer(x.getPort(), mine)).start(); }
        });
    }
    /** Other phones and old ports get announced too, so only pass on a port that is open on this phone. */
    private void offer(int port, int mine) {
        String host = svc.wifiAddress();
        if (host == null) return;
        try (Socket s = new Socket()) { s.connect(new InetSocketAddress(host, port), 1000); } catch (java.io.IOException | RuntimeException e) { return; }
        main.post(() -> {
            if (mine != turn) return;
            stopSeeking();
            svc.send(TandemService.obj("t", "adb", "host", host, "port", port));
        });
    }
}
