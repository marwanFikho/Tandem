package dev.tandem.phone;

import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.os.*;
import android.os.Process;
import android.util.Log;
import java.io.*;
import java.net.*;
import java.security.*;

/** The app's end of CallBridge: lets the helper in and passes call sound between it and the Mac. */
final class Bridge {
    private static volatile Bridge self;
    private final TandemService svc;
    private final String key;
    private ServerSocket server;
    private volatile DataOutputStream helper;
    private volatile boolean closed;

    Bridge(TandemService s) {
        svc = s;
        byte[] k = new byte[16];
        new SecureRandom().nextBytes(k);
        StringBuilder b = new StringBuilder();
        for (byte x : k) b.append(String.format("%02x", x));
        key = b.toString();
        new Thread(this::listen, "tandem-bridge").start();
    }
    boolean up() { return helper != null; }

    private void listen() {
        try (ServerSocket s = new ServerSocket(0, 2, InetAddress.getLoopbackAddress())) {
            server = s; self = this;
            while (!closed) {
                try (Socket c = s.accept()) { talk(c); } catch (IOException e) { if (!closed) Log.i(TandemService.TAG, "bridge: " + e); }
                if (helper != null) { helper = null; svc.bridgeState(); }
            }
        } catch (IOException e) { if (!closed) Log.w(TandemService.TAG, "bridge", e); }
    }
    private void talk(Socket c) throws IOException {
        c.setTcpNoDelay(true);
        c.setSoTimeout(3000); // any app on the phone can reach this port, but only the helper knows the key
        DataInputStream in = new DataInputStream(new BufferedInputStream(c.getInputStream()));
        if (!MessageDigest.isEqual(in.readUTF().getBytes(), key.getBytes())) return;
        c.setSoTimeout(0);
        helper = new DataOutputStream(c.getOutputStream());
        svc.bridgeState();
        while (true) {
            int t = in.readUnsignedByte();
            byte[] b = new byte[in.readUnsignedShort()];
            in.readFully(b);
            if (t == 'A') svc.callSound(b); else if (t == 'S') svc.bridgeSays(new String(b, "UTF-8"));
        }
    }
    private final java.util.concurrent.ExecutorService io = java.util.concurrent.Executors.newSingleThreadExecutor();
    /** Callable from the main thread, where Android kills the app for touching a socket. */
    void run(boolean on) { if (!closed) io.execute(() -> command(on)); }
    private void command(boolean on) { write('C', new byte[]{(byte) (on ? 1 : 0)}); }
    void sound(byte[] b) { write('A', b); }
    private synchronized void write(int t, byte[] b) {
        DataOutputStream o = helper;
        if (o == null) return;
        byte[] f = new byte[b.length + 3];
        f[0] = (byte) t; f[1] = (byte) (b.length >> 8); f[2] = (byte) b.length;
        System.arraycopy(b, 0, f, 3, b.length);
        try { o.write(f); o.flush(); } catch (IOException | RuntimeException ignored) { } // the reading side notices and cleans up
    }
    void close() {
        closed = true; self = null;
        io.shutdown();
        if (server != null) try { server.close(); } catch (IOException ignored) { }
    }

    /** Gives the helper its key. Guarded twice: a permission ordinary apps can't hold, and the debugging user's ID. */
    public static final class Door extends ContentProvider {
        @Override public Bundle call(String method, String arg, Bundle extras) {
            if (Binder.getCallingUid() != Process.SHELL_UID) throw new SecurityException("Not allowed");
            Bundle b = new Bundle();
            Bridge x = self;
            if (x == null) TandemService.start(getContext(), null);
            else if (x.server != null) { b.putInt("port", x.server.getLocalPort()); b.putString("key", x.key); }
            return b;
        }
        @Override public boolean onCreate() { return true; }
        @Override public Cursor query(Uri u, String[] p, String s, String[] a, String o) { return null; }
        @Override public String getType(Uri u) { return null; }
        @Override public Uri insert(Uri u, ContentValues v) { return null; }
        @Override public int delete(Uri u, String s, String[] a) { return 0; }
        @Override public int update(Uri u, ContentValues v, String s, String[] a) { return 0; }
    }
}
