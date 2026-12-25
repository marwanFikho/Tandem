package dev.tandem.phone;

import java.io.*;
import java.math.BigInteger;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.*;
import java.security.interfaces.ECPublicKey;
import java.security.spec.*;
import java.util.Arrays;
import javax.crypto.*;
import javax.crypto.spec.*;

/** Encrypted link to the Mac. Plain Java so it can be tested off-device. Mirrors mac/Sources/Secure.swift. */
public final class Link implements Closeable {
    public interface Handler { void frame(int type, byte[] body) throws Exception; }
    public static final class BadCode extends IOException { BadCode() { super("Pairing code does not match"); } }
    static final int MAX = 8 << 20;

    private final Closeable socket;
    private final java.util.Timer watchdog = new java.util.Timer("tandem-watchdog", true);
    private volatile long heard = System.nanoTime(); // does not advance while the phone sleeps
    private volatile int limit = 10;                 // seconds of silence allowed
    /** True for the direct Bluetooth link. */
    public final boolean bluetooth;
    private final DataInputStream in;
    private final OutputStream out;
    private final SecretKeySpec tx, rx;
    private long txN, rxN;

    public Link(Socket s, String code) throws IOException, GeneralSecurityException {
        this(s.getInputStream(), s.getOutputStream(), s, false, code);
        s.setTcpNoDelay(true);
    }

    /** Takes a connected pipe and runs the handshake. */
    public Link(InputStream i, OutputStream o, Closeable s, boolean bluetooth, String code) throws IOException, GeneralSecurityException {
        socket = s;
        this.bluetooth = bluetooth;
        in = new DataInputStream(new BufferedInputStream(i, 1 << 16));
        out = o;
        // Bluetooth sockets have no read timeout, so silence is policed here for both kinds.
        watchdog.schedule(new java.util.TimerTask() {
            @Override public void run() { if (System.nanoTime() - heard > limit * 1_000_000_000L) close(); }
        }, 5000, 5000);
        byte[] psk = MessageDigest.getInstance("SHA-256").digest(("tandem-psk" + code).getBytes(StandardCharsets.UTF_8));

        KeyPairGenerator g = KeyPairGenerator.getInstance("EC");
        g.initialize(new ECGenParameterSpec("secp256r1"));
        KeyPair me = g.generateKeyPair();
        ECPublicKey pub = (ECPublicKey) me.getPublic();
        byte[] mine = encode(pub.getW());
        raw(cat("TND1".getBytes(StandardCharsets.UTF_8), mine));

        byte[] r = readRaw(256);
        if (r.length != 97) throw new IOException("Unexpected reply");
        byte[] theirs = Arrays.copyOf(r, 65), both = cat(mine, theirs);
        if (!MessageDigest.isEqual(hmac(psk, cat(new byte[]{'S'}, both)), Arrays.copyOfRange(r, 65, 97))) throw new BadCode();
        raw(hmac(psk, cat(new byte[]{'C'}, both)));

        KeyAgreement ka = KeyAgreement.getInstance("ECDH");
        ka.init(me.getPrivate());
        ka.doPhase(decode(theirs, pub.getParams()), true);
        // HKDF-SHA256, 64 bytes of output.
        byte[] prk = hmac(MessageDigest.getInstance("SHA-256").digest(both), cat(ka.generateSecret(), psk));
        byte[] info = "tandem".getBytes(StandardCharsets.UTF_8);
        byte[] k1 = hmac(prk, cat(info, new byte[]{1})), k2 = hmac(prk, cat(cat(k1, info), new byte[]{2}));
        tx = new SecretKeySpec(k1, "AES");
        rx = new SecretKeySpec(k2, "AES");
        limit = 70; // the Mac pings every 20 s
    }

    /** Blocks, delivering frames until the link drops. */
    public void run(Handler h) throws Exception {
        while (true) {
            byte[] p = crypt(Cipher.DECRYPT_MODE, rx, rxN++, readRaw(MAX));
            if (p.length > 0) h.frame(p[0], Arrays.copyOfRange(p, 1, p.length));
        }
    }

    public synchronized void send(int type, byte[] body, int off, int len) throws IOException {
        try {
            byte[] p = new byte[len + 1];
            p[0] = (byte) type;
            System.arraycopy(body, off, p, 1, len);
            raw(crypt(Cipher.ENCRYPT_MODE, tx, txN++, p));
        } catch (GeneralSecurityException e) { throw new IOException(e); }
    }

    public void json(String s) throws IOException {
        byte[] b = s.getBytes(StandardCharsets.UTF_8);
        send(0, b, 0, b.length);
    }

    @Override public void close() { watchdog.cancel(); try { socket.close(); } catch (IOException ignored) { } }

    private void raw(byte[] b) throws IOException {
        out.write(cat(ByteBuffer.allocate(4).putInt(b.length).array(), b));
        out.flush();
    }
    private byte[] readRaw(int max) throws IOException {
        int n = in.readInt();
        if (n <= 0 || n > max) throw new IOException("Bad frame length");
        byte[] b = new byte[n];
        for (int at = 0; at < n; ) { // piecewise, so a slow large frame still counts as activity
            int r = in.read(b, at, n - at);
            if (r < 0) throw new EOFException();
            at += r;
            heard = System.nanoTime();
        }
        return b;
    }
    private static byte[] crypt(int mode, SecretKeySpec k, long n, byte[] d) throws GeneralSecurityException {
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(mode, k, new GCMParameterSpec(128, ByteBuffer.allocate(12).putInt(0).putLong(n).array()));
        return c.doFinal(d);
    }
    private static byte[] hmac(byte[] k, byte[] d) throws GeneralSecurityException {
        Mac m = Mac.getInstance("HmacSHA256");
        m.init(new SecretKeySpec(k, "HmacSHA256"));
        return m.doFinal(d);
    }
    static byte[] cat(byte[] a, byte[] b) {
        byte[] r = Arrays.copyOf(a, a.length + b.length);
        System.arraycopy(b, 0, r, a.length, b.length);
        return r;
    }
    private static byte[] encode(ECPoint p) {
        byte[] r = new byte[65];
        r[0] = 4;
        fixed(p.getAffineX(), r, 1);
        fixed(p.getAffineY(), r, 33);
        return r;
    }
    private static void fixed(BigInteger v, byte[] r, int at) {
        byte[] b = v.toByteArray();
        int skip = Math.max(0, b.length - 32), n = b.length - skip;
        System.arraycopy(b, skip, r, at + 32 - n, n);
    }
    private static PublicKey decode(byte[] b, ECParameterSpec ps) throws GeneralSecurityException {
        if (b[0] != 4) throw new InvalidKeyException("Bad key");
        ECPoint w = new ECPoint(new BigInteger(1, Arrays.copyOfRange(b, 1, 33)), new BigInteger(1, Arrays.copyOfRange(b, 33, 65)));
        return KeyFactory.getInstance("EC").generatePublic(new ECPublicKeySpec(w, ps));
    }
}
