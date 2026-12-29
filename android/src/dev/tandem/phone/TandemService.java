package dev.tandem.phone;

import android.Manifest;
import android.app.*;
import android.bluetooth.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.database.Cursor;
import android.media.*;
import android.net.*;
import android.net.nsd.*;
import android.os.*;
import android.provider.*;
import android.telecom.TelecomManager;
import android.telephony.TelephonyManager;
import android.util.Log;
import android.widget.Toast;
import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicInteger;
import org.json.*;

/** Keeps the link to the Mac alive and handles everything except reading notifications. */
public class TandemService extends Service {
    static final String TAG = "Tandem", ACTION_SHARE = "share", ACTION_RECONNECT = "reconnect", ACTION_TAKE = "take", ACTION_TAKE_SPEAKER = "takeSpeaker";
    static final int PORT = 47113;
    static final UUID BT_SERVICE = UUID.fromString("7a4e1c52-9b0d-4f6a-8e35-d16c20b743f9");
    static volatile TandemService self;
    static volatile String status = "Not running";
    static volatile Runnable onStatus;

    private final ExecutorService out = Executors.newSingleThreadExecutor(), sharing = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Object wake = new Object();
    private final AtomicInteger nextId = new AtomicInteger(1), noteId = new AtomicInteger(100);
    private final Set<String> found = Collections.synchronizedSet(new LinkedHashSet<>());
    private final Set<String> iconsSent = ConcurrentHashMap.newKeySet();
    private final Map<Integer, Incoming> incoming = new HashMap<>(); // guarded by itself
    private volatile Link link;
    private Bridge bridge;
    private volatile boolean macAudio; // the call is using, or moving to, the Mac's mic and speakers
    private CallDebug debug; // main thread, except able()
    private ClipReader clip;
    private boolean hadCall; // main thread
    private Runnable unsilence; // main thread: set while the ringer is off because the Mac said so
    private int handover; // counts requests to move the call, so a late timeout can tell it's out of date
    private boolean macLive; // main thread: the helper has said sound is flowing
    private volatile int btChannel;
    private volatile Link spare; // Bluetooth, open but idle while Wi-Fi does the work
    private volatile Network wifi;
    private volatile Link wifiLink;
    private volatile boolean stopped, poked, sharingNow;
    private volatile BluetoothServerSocket btServer;
    private ConnectivityManager cm;
    private NsdManager nsd;
    private Ringtone ringing;
    private String callState = "idle", callNumber = "", callName = "";
    private boolean callMuted, callSpeaker, callControl;

    private volatile Mirror mirror;
    private Hotspot hotspot; // main thread
    Link link() { return link; }

    static final class Incoming { File clip; /* a picture for the clipboard, not for the gallery */ Uri uri; OutputStream os; MessageDigest sha; String name, mime; }

    static SharedPreferences prefs(Context c) { return c.getSharedPreferences("tandem", MODE_PRIVATE); }
    static void start(Context c, String action) {
        c.startForegroundService(new Intent(c, TandemService.class).setAction(action));
    }
    static boolean connected() { TandemService s = self; return s != null && s.link != null; }

    // ---- lifecycle

    @Override public void onCreate() {
        self = this;
        NotificationManager nm = getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel("link", "Connection", NotificationManager.IMPORTANCE_MIN));
        nm.createNotificationChannel(new NotificationChannel("mirror", "Screen mirroring requests", NotificationManager.IMPORTANCE_HIGH));
        NotificationChannel onMac = new NotificationChannel("call", "Calls on your Mac", NotificationManager.IMPORTANCE_HIGH);
        onMac.setDescription("Lets you continue a call on this phone");
        onMac.setSound(null, null); // you're talking: show it, but quietly
        onMac.enableVibration(false);
        onMac.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
        nm.createNotificationChannel(onMac);
        nm.cancel(CALL_NOTE); // left over if Tandem was killed during a call
        nm.createNotificationChannel(new NotificationChannel("files", "Received files", NotificationManager.IMPORTANCE_DEFAULT));
        startForeground(1, statusNote(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        cm = getSystemService(ConnectivityManager.class);
        nsd = getSystemService(NsdManager.class);
        cm.registerNetworkCallback(new NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), net);
        registerReceiver(calls, new IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED), RECEIVER_EXPORTED);
        keepCrashes();
        bridge = new Bridge(this);
        debug = new CallDebug(this);
        clip = new ClipReader(this);
        ControlAccess.set(this, false); // nothing is being mirrored yet
        loud(); // in case Tandem was killed in the middle of a call
        new Thread(this::loop, "tandem-link").start();
        new Thread(this::bluetoothLoop, "tandem-bluetooth").start();
    }

    @Override public int onStartCommand(Intent i, int flags, int id) {
        String a = i == null ? null : i.getAction();
        if (ACTION_SHARE.equals(a)) {
            sharing.execute(() -> { sharingNow = true; try { share(i); } finally { sharingNow = false; } });
        } else if (ACTION_TAKE.equals(a) || ACTION_TAKE_SPEAKER.equals(a)) {
            takeCall(ACTION_TAKE_SPEAKER.equals(a));
        } else if (ACTION_RECONNECT.equals(a)) {
            found.clear();
            Link l = link, b = spare;
            if (b != null) b.close();
            if (l != null) l.close();
            poke();
        }
        return START_STICKY;
    }

    @Override public void onDestroy() {
        stopped = true; self = null;
        cm.unregisterNetworkCallback(net);
        unregisterReceiver(calls);
        Link l = link, b = spare;
        if (l != null) l.close();
        if (b != null) b.close();
        poke();
        Mirror mi = mirror;
        if (mi != null) mi.stop("Tandem was closed on the phone.");
        if (hotspot != null) hotspot.stop();
        closeServer();
        bridge.close();
        if (debug != null) debug.off();
        if (unsilence != null) unsilence.run();
        if (clip != null) clip.close();
        ControlAccess.set(this, false);
        out.shutdown(); sharing.shutdown();
        setStatus("Not running");
    }
    @Override public IBinder onBind(Intent i) { return null; }

    private Notification statusNote() {
        return new Notification.Builder(this, "link").setSmallIcon(R.drawable.ic_stat).setContentTitle(status).setOngoing(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class), PendingIntent.FLAG_IMMUTABLE)).build();
    }
    private void setStatus(String s) {
        if (s.equals(status)) return;
        status = s;
        if (!stopped) getSystemService(NotificationManager.class).notify(1, statusNote());
        Runnable r = onStatus;
        if (r != null) main.post(r);
    }

    // ---- connection

    private final ConnectivityManager.NetworkCallback net = new ConnectivityManager.NetworkCallback() {
        @Override public void onAvailable(Network n) { wifi = n; found.clear(); poke(); }
        @Override public void onLost(Network n) {
            if (!n.equals(wifi)) return;
            wifi = null;
            Link w = wifiLink;
            if (w == null) return;
            w.close(); // even if Bluetooth has taken over: a dead link left open would block the next one
            if (link == w) tellLost();
        }
    };

    /** Any thread. This phone's address on Wi-Fi, or null. */
    String wifiAddress() {
        Network n = wifi;
        LinkProperties p = n == null ? null : cm.getLinkProperties(n);
        if (p != null) for (LinkAddress a : p.getLinkAddresses()) if (a.getAddress() instanceof Inet4Address) return a.getAddress().getHostAddress();
        return null;
    }

    private void poke() { synchronized (wake) { poked = true; wake.notifyAll(); } }
    /** Returns true if something happened that makes another try worthwhile now. */
    private boolean pause(long ms) {
        synchronized (wake) {
            if (!poked) try { wake.wait(ms); } catch (InterruptedException ignored) { }
            boolean p = poked;
            poked = false;
            return p;
        }
    }

    /** Status while nothing is connected; ignored when a link is up. */
    private void idle(String s) { if (link == null) setStatus(s); }

    /** True while files are moving, when switching links would interrupt them. */
    private boolean busy() { synchronized (incoming) { return sharingNow || !incoming.isEmpty(); } }

    /**
     * Waits for the paired Mac to connect over Bluetooth. Works with no network at all. One listener serves every
     * connection, because Android gives each new listener a different channel and the Mac remembers the last one.
     */
    private void bluetoothLoop() {
        while (!stopped) {
            BluetoothAdapter a = getSystemService(BluetoothManager.class).getAdapter();
            if (prefs(this).getString("code", null) == null || a == null || checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED || !a.isEnabled()) {
                SystemClock.sleep(3000);
                continue;
            }
            try {
                btServer = a.listenUsingRfcommWithServiceRecord("Tandem", BT_SERVICE); // only bonded devices get through
                java.util.regex.Matcher m = java.util.regex.Pattern.compile("Channel: *(\\d+)").matcher(btServer.toString());
                btChannel = m.find() ? Integer.parseInt(m.group(1)) : 0;
                Log.i(TAG, "bluetooth listening on channel " + btChannel);
                send(info("info"));
                while (!stopped) {
                    final BluetoothSocket sock = btServer.accept();
                    String code = prefs(this).getString("code", "");
                    // Own thread, so a stale link never stops the Mac from reconnecting.
                    new Thread(() -> {
                        try { session(new Link(sock.getInputStream(), sock.getOutputStream(), sock, true, code), null); }
                        catch (Link.BadCode e) { idle("Wrong pairing code"); }
                        catch (Exception e) { Log.i(TAG, "bluetooth handshake: " + e); }
                        finally { try { sock.close(); } catch (IOException ignored) { } }
                    }, "tandem-bt-session").start();
                }
            } catch (IOException | SecurityException e) {
                Log.i(TAG, "bluetooth listen: " + e);
                btChannel = 0;
                if (!stopped) SystemClock.sleep(2000);
            } finally { closeServer(); }
        }
    }
    private void closeServer() {
        BluetoothServerSocket b = btServer;
        if (b != null) try { b.close(); } catch (IOException ignored) { }
    }

    private void loop() {
        long delay = 2000;
        while (!stopped) {
            String code = prefs(this).getString("code", null);
            Network n = wifi;
            if (code == null) { idle("Not paired"); pause(3600_000); delay = 2000; continue; }
            if (n == null) { idle("Waiting for your Mac"); pause(3600_000); delay = 2000; continue; }
            if (link != null && busy()) { pause(10_000); continue; }
            if (!status.startsWith("Wrong")) idle("Looking for your Mac");
            // The Mac is nearly always where it was, so try that before searching.
            String last = prefs(this).getString("host", null);
            if (last != null && wifiSession(n, last, code)) { delay = 2000; continue; }
            if (!n.equals(wifi)) continue;
            NsdManager.DiscoveryListener d = discover(n);
            pause(1500);
            Set<String> hosts = new LinkedHashSet<>();
            if (last != null) hosts.add(last);
            synchronized (found) { hosts.addAll(found); }
            boolean had = false;
            for (String h : hosts) if (wifiSession(n, h, code)) { had = true; break; }
            if (!had) pause(6000); // give discovery time to finish
            if (d != null) try { nsd.stopServiceDiscovery(d); } catch (IllegalArgumentException ignored) { }
            if (had) { delay = 2000; continue; }
            delay = pause(delay) ? 2000 : Math.min(delay * 2, 60_000);
        }
    }

    /** Returns true if a session was established (and has now ended). */
    private boolean wifiSession(Network n, String host, String code) {
        try (Socket s = n.getSocketFactory().createSocket()) {
            s.connect(new InetSocketAddress(InetAddress.getByName(host), PORT), 3000);
            Link l = new Link(s, code);
            wifiLink = l;
            if (!n.equals(wifi)) { l.close(); return false; }
            try { return session(l, host); } finally { wifiLink = null; }
        } catch (Link.BadCode e) {
            idle("Wrong pairing code");
        } catch (Exception e) { Log.i(TAG, "wifi: " + e); }
        return false;
    }

    /**
     * Runs a link until it drops. The Mac chooses which link is in use: "hello" makes this the one, "standby" means
     * keep it open but idle. Its first message also proves it accepted us.
     */
    private boolean session(Link l, String host) {
        boolean[] had = {false};
        try {
            l.run((type, body) -> {
                if (link == l && (type != 0 || body.length > 60)) { frame(type, body); return; }
                if (type != 0) return;
                String t = new JSONObject(new String(body, StandardCharsets.UTF_8)).optString("t");
                if (t.equals("standby")) { had[0] = true; spare = l; return; }
                if (link != l && t.equals("ping")) { l.json(info("pong").toString()); return; }
                if (link != l && t.equals("hello")) {
                    had[0] = true;
                    dropIncoming();
                    link = l;
                    if (spare == l) spare = null;
                    Link w = wifiLink;
                    if (l.bluetooth && w != null) w.close(); // the Mac has given up on it
                    if (host != null) prefs(this).edit().putString("host", host).apply();
                    opened(body);
                }
                if (link == l) frame(type, body);
            });
        } catch (Exception e) {
            Log.i(TAG, (l.bluetooth ? "bluetooth" : "wifi") + " link ended: " + e);
        } finally { l.close(); }
        if (spare == l) spare = null;
        if (link == l) {
            link = null;
            dropIncoming();
            if (!l.bluetooth) tellLost();
            idle("Looking for your Mac");
            // If no link takes over quickly, give the call back to the phone so the other side isn't left in silence.
            main.postDelayed(() -> { if (link == null && macAudio) callAudio(false); }, 4000);
            poke();
        }
        return had[0];
    }

    /** The Mac can't tell that this phone left Wi-Fi, so say so over Bluetooth. */
    private void tellLost() {
        Link s = spare;
        if (s != null && !out.isShutdown()) out.execute(() -> { try { s.json("{\"t\":\"wifiLost\"}"); } catch (IOException e) { s.close(); } });
    }

    private void opened(byte[] hello) throws JSONException {
        boolean resumed = new JSONObject(new String(hello, StandardCharsets.UTF_8)).optBoolean("resume");
        iconsSent.clear();
        setStatus("Connected to your Mac");
        send(info("info"));
        sendCrash();
        sendCall();
        Mirror m = mirror;
        if (m != null) m.relink();
        NotifListener nl = NotifListener.self;
        if (nl != null) nl.sync();
        if (!resumed) out.execute(this::sendContacts); // the Mac still has them after a switch
    }

    private NsdManager.DiscoveryListener discover(Network n) {
        NsdManager.DiscoveryListener l = new NsdManager.DiscoveryListener() {
            public void onDiscoveryStarted(String t) { }
            public void onDiscoveryStopped(String t) { }
            public void onStartDiscoveryFailed(String t, int e) { }
            public void onStopDiscoveryFailed(String t, int e) { }
            public void onServiceLost(NsdServiceInfo i) { }
            @SuppressWarnings("deprecation") public void onServiceFound(NsdServiceInfo i) {
                nsd.resolveService(i, new NsdManager.ResolveListener() {
                    public void onResolveFailed(NsdServiceInfo x, int e) { }
                    public void onServiceResolved(NsdServiceInfo x) {
                        if (x.getHost() != null && found.add(x.getHost().getHostAddress())) poke();
                    }
                });
            }
        };
        try { nsd.discoverServices("_tandem._tcp", NsdManager.PROTOCOL_DNS_SD, n, Runnable::run, l); return l; }
        catch (NoSuchMethodError | RuntimeException e) {
            try { nsd.discoverServices("_tandem._tcp", NsdManager.PROTOCOL_DNS_SD, l); return l; } catch (RuntimeException e2) { return null; }
        }
    }

    void send(JSONObject o) {
        Link l = link;
        if (l == null || out.isShutdown()) return;
        out.execute(() -> { try { l.json(o.toString()); } catch (IOException e) { l.close(); } });
    }
    static JSONObject obj(Object... kv) {
        JSONObject o = new JSONObject();
        try { for (int i = 0; i < kv.length; i += 2) o.put((String) kv[i], kv[i + 1]); } catch (JSONException ignored) { }
        return o;
    }
    boolean needsIcon(String pkg) { return iconsSent.add(pkg); }

    // ---- messages from the Mac

    private void frame(int type, byte[] b) throws Exception {
        if (type == 1) { chunk(b); return; }
        if (type == 3) { bridge.sound(b); return; }
        if (type != 0) return;
        JSONObject o = new JSONObject(new String(b, StandardCharsets.UTF_8));
        switch (o.optString("t")) {
            case "hello": { Link l = link; setStatus("Connected to " + o.optString("name", "your Mac") + (l != null && l.bluetooth ? " over Bluetooth" : " over Wi-Fi")); break; }
            case "ping": send(info("pong")); break;
            case "wifi": if (!o.optString("host").isEmpty()) found.add(o.optString("host")); poke(); break; // the Mac is on a network again
            case "clipAsk": main.post(() -> clip.look()); break;
            case "helper": main.post(() -> debug.on()); break;
            case "callAudio": main.post(() -> callAudio(o.optBoolean("on"))); break;
            case "clip":
                main.post(() -> {
                    getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText(ClipReader.FROM_MAC, o.optString("text")));
                    Log.i(TAG, "clipboard set from the Mac");
                    if (!o.optBoolean("auto")) Toast.makeText(this, "Copied from your Mac", Toast.LENGTH_SHORT).show();
                });
                break;
            case "notifDismiss": { NotifListener n = NotifListener.self; if (n != null) n.dismiss(o.optString("key")); break; }
            case "notifAction": { NotifListener n = NotifListener.self; if (n != null) n.act(o.optString("key"), o.optInt("i"), o.has("text") ? o.optString("text") : null); break; }
            case "dial": case "answer": case "hangup": case "silence": case "mute": case "speaker": case "tone": main.post(() -> callCommand(o)); break;
            case "mirrorStart": main.post(this::askMirror); break;
            case "mirrorStop": { Mirror m = mirror; if (m != null) m.stop(""); break; }
            case "control": main.post(() -> { ControlAccess.set(this, o.optBoolean("on") && mirror != null); }); break;
            case "mirrorAck": { Mirror m = mirror; if (m != null) m.ack(); break; }
            case "mirrorKey": { Mirror m = mirror; if (m != null) m.key(); break; }
            case "touch": case "nav": case "type": // only while the screen is being shown on the Mac
                main.post(() -> { RemoteTouch r = RemoteTouch.self; if (r != null && mirror != null) r.handle(o); });
                break;
            case "hotspot": main.post(() -> {
                if (o.optBoolean("on")) {
                    if (hotspot != null) hotspot.stop();
                    hotspot = new Hotspot(this, c -> session(new Link(c, prefs(this).getString("code", "")), null));
                    hotspot.start();
                } else if (hotspot != null) hotspot.stop();
            }); break;
            case "ring": main.post(this::ring); break;
            case "fileStart": begin(o.getInt("id"), o.optString("name", "file"), o.optBoolean("clip")); break;
            case "fileEnd": end(o.getInt("id"), o.optString("sha")); break;
            case "fileCancel": discard(o.getInt("id")); break;
        }
    }

    private String version() {
        try { return getPackageManager().getPackageInfo(getPackageName(), 0).versionName; } catch (PackageManager.NameNotFoundException e) { return "?"; }
    }

    /** Keeps the last crash so the Mac's log can show it. It holds code locations, not content. */
    private void keepCrashes() {
        File f = new File(getFilesDir(), "crash.txt");
        Thread.UncaughtExceptionHandler was = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((t, e) -> {
            try (PrintWriter w = new PrintWriter(f)) { w.println(version() + " on " + t.getName()); e.printStackTrace(w); } catch (IOException ignored) { }
            if (was != null) was.uncaughtException(t, e);
        });
    }
    private void sendCrash() {
        File f = new File(getFilesDir(), "crash.txt");
        if (!f.exists()) return;
        try {
            String s = new String(java.nio.file.Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8);
            send(obj("t", "crash", "text", s.substring(0, Math.min(3000, s.length()))));
            f.delete();
        } catch (IOException ignored) { }
    }

    private JSONObject info(String t) {
        BatteryManager b = getSystemService(BatteryManager.class);
        String name = Settings.Global.getString(getContentResolver(), Settings.Global.DEVICE_NAME);
        return obj("t", t, "v", 7, "app", version(), "bridge", bridge != null && bridge.up(), "wireless", debug != null && debug.able(), "touch", ControlAccess.on(this), "clip", clip != null && clip.able(), "btChannel", btChannel, "name", name == null ? Build.MODEL : name, "battery", b.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY), "charging", b.isCharging());
    }

    private void ring() {
        if (ringing != null) ringing.stop();
        ringing = RingtoneManager.getRingtone(this, RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE));
        if (ringing == null) return;
        ringing.setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build());
        ringing.play();
        Ringtone r = ringing;
        main.postDelayed(r::stop, 10_000);
    }

    // ---- mirroring (main thread)

    /** Android only lets a tap on the phone open the screen-sharing question, so ask with a notification. */
    private void askMirror() {
        if (mirror != null) { mirror.relink(); return; }
        Intent i = new Intent(this, MirrorActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        if (MainActivity.visible) { startActivity(i); return; }
        getSystemService(NotificationManager.class).notify(2, new Notification.Builder(this, "mirror").setSmallIcon(R.drawable.ic_stat)
            .setContentTitle("Show this screen on your Mac?").setContentText("Tap to choose. If you didn't ask for this, ignore it.")
            .setAutoCancel(true).setTimeoutAfter(60_000).setCategory(Notification.CATEGORY_CALL)
            .setContentIntent(PendingIntent.getActivity(this, 2, i, PendingIntent.FLAG_IMMUTABLE)).build());
    }

    void mirrorAnswer(int result, Intent data) {
        if (result != Activity.RESULT_OK || data == null) { send(obj("t", "mirrorEnd", "why", "Screen sharing was declined on the phone.")); return; }
        try {
            startForeground(1, statusNote(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE | ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION);
            mirror = new Mirror(this, getSystemService(android.media.projection.MediaProjectionManager.class).getMediaProjection(result, data));
        } catch (RuntimeException e) {
            Log.w(TAG, "mirror start", e);
            send(obj("t", "mirrorEnd", "why", "Your phone refused to share its screen."));
        }
    }
    void mirrorInfo() {
        Mirror m = mirror;
        if (m != null) send(obj("t", "mirrorInfo", "w", m.width(), "h", m.height(), "control", RemoteTouch.self != null, "canSwitch", ControlAccess.canSwitch(this)));
    }
    void mirrorStopped(Mirror m, String why) {
        if (mirror != m) return;
        mirror = null;
        ControlAccess.set(this, false);
        send(obj("t", "mirrorEnd", "why", why));
        if (!stopped) startForeground(1, statusNote(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
    }
    void hotspotStopped(Hotspot h) { if (hotspot == h) hotspot = null; }
    @Override public void onConfigurationChanged(android.content.res.Configuration c) {
        super.onConfigurationChanged(c);
        Mirror m = mirror;
        if (m != null) m.checkSize();
    }

    // ---- calls

    @SuppressWarnings("deprecation") private final BroadcastReceiver calls = new BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) {
            String st = i.getStringExtra(TelephonyManager.EXTRA_STATE), num = i.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER);
            if (st == null || CallControl.self != null) return; // CallControl knows more
            callState = st.toLowerCase(Locale.ROOT);
            // WhatsApp and similar calls set the same state, but only that app can control them.
            if (!callState.equals("idle") && !simCall()) callState = "idle";
            if (callState.equals("idle")) { callNumber = ""; callName = ""; }
            else if (num != null && !num.isEmpty() && !num.equals(callNumber)) { callNumber = num; callName = lookup(num); }
            sendCall();
        }
    };
    void callUpdate(String state, String number, String name, boolean muted, boolean speaker, boolean control) {
        if (number == null) number = "";
        if (name == null || name.isEmpty()) name = number.isEmpty() ? "" : number.equals(callNumber) ? callName : lookup(number);
        if (state.equals(callState) && number.equals(callNumber) && name.equals(callName) && muted == callMuted && speaker == callSpeaker && control == callControl) return;
        callState = state; callNumber = number; callName = name; callMuted = muted; callSpeaker = speaker; callControl = control;
        sendCall();
    }

    private boolean simCall() {
        try { return getSystemService(TelecomManager.class).isInManagedCall(); }
        catch (SecurityException e) { return true; }
    }
    private void sendCall() {
        if (callState.equals("idle")) main.post(() -> {
            if (macAudio) callAudio(false);
            if (unsilence != null) unsilence.run(); // the next call must ring
            if (hadCall) { hadCall = false; debug.offSoon(); }
        });
        else main.post(() -> hadCall = true);
        send(obj("t", "call", "state", callState, "number", callNumber, "name", callName,
            "muted", callMuted, "speaker", callSpeaker, "control", callControl));
    }

    // ---- call sound on the Mac

    void bridgeState() {
        send(obj("t", "bridge", "up", bridge.up()));
        if (!bridge.up()) main.post(() -> { if (macAudio) callAudio(false); });
    }
    void callSound(byte[] b) {
        Link l = link;
        if (l != null && macAudio) try { l.send(3, b, 0, b.length); } catch (IOException e) { l.close(); }
    }
    void bridgeSays(String s) {
        Log.i(TAG, "bridge says " + s);
        if (s.startsWith("error")) main.post(() -> callAudio(false));
        else if (s.equals("on")) main.post(() -> { if (macAudio) { macLive = true; quiet(true); } });
        send(obj("t", "callAudio", "on", s.equals("on"), "why", s.startsWith("error") ? s.substring(6) : ""));
    }
    /**
     * Main thread. Asks the helper to start or stop. The phone's own mic goes off at once and stays off (see holdMic);
     * its earpiece is turned down once sound is flowing. Every way this can fail ends in callAudio(false), which turns
     * both back on, so the call is never left without a mic.
     */
    private void callAudio(boolean on) {
        if (!on && !macAudio) return;
        macAudio = on;
        macLive = false;
        int mine = ++handover;
        if (on) {
            CallControl c = CallControl.self;
            if (c != null) c.holdMic();
            main.postDelayed(() -> {
                if (mine != handover || macLive && inCall()) return;
                if (macLive) { callAudio(false); return; } // the call ended just as the Mac asked for it
                Log.w(TAG, "call helper didn't answer");
                callAudio(false);
                send(obj("t", "callAudio", "on", false, "why", "the helper didn't answer"));
            }, 8000);
        } else quiet(false);
        bridge.run(on);
        callNote(on);
    }
    private static final int CALL_NOTE = 3;
    /** While the Mac has the call, a notification (also on the lock screen) offers to continue it here. */
    private void callNote(boolean show) {
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (show) nm.notify(CALL_NOTE, new Notification.Builder(this, "call").setSmallIcon(R.drawable.ic_stat)
            .setContentTitle("This call is on your Mac").setContentText("This phone's mic is off.")
            .setOngoing(true).setCategory(Notification.CATEGORY_STATUS).setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class), PendingIntent.FLAG_IMMUTABLE))
            .addAction(takeAction("Continue on phone", ACTION_TAKE)).addAction(takeAction("Phone speaker", ACTION_TAKE_SPEAKER)).build());
        else nm.cancel(CALL_NOTE);
        Runnable r = onStatus;
        if (r != null) r.run(); // the app's own screen has the same buttons
    }
    private Notification.Action takeAction(String label, String action) {
        PendingIntent p = PendingIntent.getForegroundService(this, 0, new Intent(this, TandemService.class).setAction(action), PendingIntent.FLAG_IMMUTABLE);
        return new Notification.Action.Builder(null, label, p).setAuthenticationRequired(false).build();
    }
    /** Main thread. The person picked up this phone: bring the call here and tell the Mac to close its mic. */
    private void takeCall(boolean speaker) {
        if (!macAudio) { callNote(false); return; }
        Log.i(TAG, "call taken on the phone");
        send(obj("t", "callTaken"));
        callAudio(false);
        CallControl c = CallControl.self;
        if (speaker && c != null) c.command("speaker", true, "");
    }
    boolean inCall() { return !callState.equals("idle"); }
    boolean onMac() { return macAudio; }
    /** Main thread. */
    private void quiet(boolean on) {
        try {
            CallControl c = CallControl.self;
            if (c != null) c.quiet(on);
            AudioManager a = getSystemService(AudioManager.class);
            if (on && !prefs(this).contains("callVolume")) {
                prefs(this).edit().putInt("callVolume", a.getStreamVolume(AudioManager.STREAM_VOICE_CALL)).commit();
                a.setStreamVolume(AudioManager.STREAM_VOICE_CALL, a.getStreamMinVolume(AudioManager.STREAM_VOICE_CALL), 0);
            } else if (!on) loud();
        } catch (RuntimeException e) { Log.w(TAG, "call volume", e); }
    }
    private void loud() {
        int v = prefs(this).getInt("callVolume", -1);
        if (v < 0) return;
        prefs(this).edit().remove("callVolume").apply();
        try { getSystemService(AudioManager.class).setStreamVolume(AudioManager.STREAM_VOICE_CALL, v, 0); } catch (RuntimeException e) { Log.w(TAG, "volume", e); }
    }

    private String lookup(String number) {
        Uri u = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number));
        try (Cursor c = getContentResolver().query(u, new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
            return c != null && c.moveToFirst() && c.getString(0) != null ? c.getString(0) : "";
        } catch (SecurityException e) { return ""; }
    }

    @SuppressWarnings("deprecation") private void callCommand(JSONObject o) {
        String what = o.optString("t"), number = o.optString("number");
        TelecomManager t = getSystemService(TelecomManager.class);
        CallControl live = CallControl.self;
        if (what.equals("mute") && macAudio) return; // the Mac mutes its own mic; this phone's is already off
        if (what.equals("answer") || what.equals("dial")) CallControl.wantSpeaker(o.optBoolean("speaker"));
        if (live != null && !what.equals("dial") && live.command(what, o.optBoolean("on"), o.optString("digit"))) return;
        try {
            switch (what) {
                case "dial": {
                    Bundle x = new Bundle();
                    if (o.optBoolean("speaker") && !canControlCalls(this)) x.putBoolean(TelecomManager.EXTRA_START_CALL_WITH_SPEAKERPHONE, true);
                    t.placeCall(Uri.fromParts("tel", number, null), x);
                    break;
                }
                case "answer": t.acceptRingingCall(); break;
                case "hangup": t.endCall(); break;
                case "silence": {
                    // Only the default dialer may silence the ringer directly; muting the ring stream does the same job.
                    AudioManager a = getSystemService(AudioManager.class);
                    // On vibrate or silent there is no ringer to turn off, and "unmuting" would turn it on for good.
                    if (unsilence != null || a.getRingerMode() != AudioManager.RINGER_MODE_NORMAL) break;
                    a.adjustStreamVolume(AudioManager.STREAM_RING, AudioManager.ADJUST_MUTE, 0);
                    unsilence = () -> {
                        main.removeCallbacks(unsilence);
                        unsilence = null;
                        try { a.adjustStreamVolume(AudioManager.STREAM_RING, AudioManager.ADJUST_UNMUTE, 0); } catch (RuntimeException e) { Log.w(TAG, "ringer", e); }
                    };
                    main.postDelayed(unsilence, 40_000);
                }
            }
        } catch (SecurityException e) {
            Log.w(TAG, what + " refused", e);
            if (!what.equals("silence")) send(obj("t", "error", "text", "Allow phone access in the Tandem app on your phone."));
        }
    }

    static boolean canControlCalls(Context c) {
        return c.getSystemService(AppOpsManager.class).unsafeCheckOpNoThrow("android:manage_ongoing_calls", android.os.Process.myUid(), c.getPackageName()) == AppOpsManager.MODE_ALLOWED;
    }

    private void sendContacts() {
        JSONArray a = new JSONArray();
        Set<String> seen = new HashSet<>();
        try (Cursor c = getContentResolver().query(ContactsContract.CommonDataKinds.Phone.CONTENT_URI, new String[]{
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME, ContactsContract.CommonDataKinds.Phone.NUMBER}, null, null,
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME)) {
            while (c != null && c.moveToNext() && a.length() < 10_000) {
                String n = c.getString(0), p = c.getString(1);
                if (n != null && p != null && seen.add(n + p.replaceAll("[^0-9+]", ""))) a.put(obj("n", n, "p", p));
            }
        } catch (SecurityException e) { return; }
        send(obj("t", "contacts", "list", a));
    }

    // ---- phone -> Mac sharing (sharing thread)

    private void share(Intent i) {
        for (int w = 0; w < 30 && link == null; w++) SystemClock.sleep(500);
        if (link == null) { toast("Your Mac isn't connected"); return; }
        ClipData cd = i.getClipData();
        boolean files = false;
        for (int k = 0; cd != null && k < cd.getItemCount(); k++) {
            Uri u = cd.getItemAt(k).getUri();
            if (u == null) continue;
            files = true;
            if (!sendFile(u, -1)) { toast("Couldn't send the file"); return; }
        }
        String text = i.getStringExtra(Intent.EXTRA_TEXT);
        if (!files && text != null) send(obj("t", "clip", "text", text));
        toast("Sent to your Mac");
    }

    /** A picture that was copied; the Mac puts it on its clipboard rather than in Downloads. */
    void sendClipImage(Uri u, long age) {
        sharing.execute(() -> {
            if (link == null) return;
            sharingNow = true;
            try { if (!sendFile(u, age)) send(obj("t", "clipProblem", "why", "couldn't read the picture")); } finally { sharingNow = false; }
        });
    }

    /**
     * `age` is how long ago the user copied this, or -1 for a file they shared. The Mac forgets half a file when the link
     * changes, and ignores the rest of it on the old one, so then it's sent again from the start.
     */
    private boolean sendFile(Uri u, long age) {
        for (int tries = 0; tries < 3; tries++) {
            Link l = link;
            if (l != null && sendFile(l, u, age) && link == l) return true;
            for (int w = 0; w < 10 && (link == null || link == l); w++) SystemClock.sleep(200); // a broken link is replaced within moments, if at all
            if (link == null || link == l) return false;
            Log.i(TAG, "link changed while sending a file; starting it again");
        }
        return false;
    }
    private boolean sendFile(Link l, Uri u, long age) {
        String name = "file"; long size = 0;
        try (Cursor c = getContentResolver().query(u, new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE}, null, null, null)) {
            if (c != null && c.moveToFirst()) { if (c.getString(0) != null) name = c.getString(0); size = c.getLong(1); }
        } catch (RuntimeException ignored) { }
        int id = nextId.getAndIncrement();
        try (InputStream is = getContentResolver().openInputStream(u)) {
            if (is == null) return false;
            l.json(obj("t", "fileStart", "id", id, "name", name, "size", size, "clipAge", age).toString());
            MessageDigest sha = MessageDigest.getInstance("SHA-256");
            byte[] b = new byte[4 + (l.bluetooth ? 8 << 10 : 64 << 10)]; // small pieces keep calls and messages moving on the slower link
            ByteBuffer.wrap(b).putInt(id);
            try {
                for (int n; link == l && (n = is.read(b, 4, b.length - 4)) > 0; ) { sha.update(b, 4, n); l.send(1, b, 0, n + 4); }
            } catch (IOException e) { l.json(obj("t", "fileCancel", "id", id).toString()); return false; }
            l.json(obj("t", "fileEnd", "id", id, "sha", hex(sha.digest())).toString());
            return true;
        } catch (Exception e) { Log.w(TAG, "send failed", e); return false; }
    }

    static String hex(byte[] d) {
        StringBuilder s = new StringBuilder();
        for (byte x : d) s.append(String.format("%02x", x));
        return s.toString();
    }
    private void toast(String s) { main.post(() -> Toast.makeText(this, s, Toast.LENGTH_SHORT).show()); }

    // ---- Mac -> phone files (link thread)

    private void begin(int id, String name, boolean clip) throws Exception {
        Incoming f = new Incoming();
        if (clip) {
            f.name = "The picture you copied"; f.mime = "image/png";
            f.clip = new File(ClipImages.dir(this), System.currentTimeMillis() + ".png");
            try { f.os = new FileOutputStream(f.clip); } catch (IOException e) { Log.w(TAG, "no room for a picture", e); saved(id, false); return; }
            f.sha = MessageDigest.getInstance("SHA-256");
            synchronized (incoming) { incoming.put(id, f); }
            return;
        }
        f.name = name.replaceAll("[/\\\\\\p{Cntrl}]", "_");
        int dot = f.name.lastIndexOf('.');
        String m = dot < 0 ? null : android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(f.name.substring(dot + 1).toLowerCase(Locale.ROOT));
        f.mime = m == null ? "application/octet-stream" : m;
        boolean img = f.mime.startsWith("image/");
        ContentValues v = new ContentValues();
        v.put(MediaStore.MediaColumns.DISPLAY_NAME, f.name);
        v.put(MediaStore.MediaColumns.MIME_TYPE, f.mime);
        v.put(MediaStore.MediaColumns.RELATIVE_PATH, (img ? Environment.DIRECTORY_PICTURES : Environment.DIRECTORY_DOWNLOADS) + "/Tandem");
        v.put(MediaStore.MediaColumns.IS_PENDING, 1);
        try {
            f.uri = getContentResolver().insert(img ? MediaStore.Images.Media.EXTERNAL_CONTENT_URI : MediaStore.Downloads.EXTERNAL_CONTENT_URI, v);
            f.os = getContentResolver().openOutputStream(f.uri);
            f.sha = MessageDigest.getInstance("SHA-256");
            synchronized (incoming) { incoming.put(id, f); }
        } catch (Exception e) {
            Log.w(TAG, "cannot store " + f.mime, e);
            if (f.uri != null) getContentResolver().delete(f.uri, null, null);
            send(obj("t", "error", "text", "Your phone couldn't save " + f.name));
            saved(id, false);
        }
    }
    private void chunk(byte[] b) {
        Incoming f = lookupIn(ByteBuffer.wrap(b).getInt());
        if (f == null) return;
        try { f.os.write(b, 4, b.length - 4); f.sha.update(b, 4, b.length - 4); }
        catch (IOException e) {
            int id = ByteBuffer.wrap(b).getInt();
            discard(id);
            send(obj("t", "error", "text", "Your phone couldn't save " + f.name + ". It may be out of space."));
            saved(id, false);
        }
    }
    private void end(int id, String sha) throws IOException {
        Incoming f = lookupIn(id);
        if (f == null) return;
        try { f.os.close(); } catch (IOException e) { // the last piece didn't fit; this must not take the link down
            discard(id);
            send(obj("t", "error", "text", "Your phone couldn't save " + f.name + ". It may be out of space."));
            saved(id, false);
            return;
        }
        if (!hex(f.sha.digest()).equals(sha)) { discard(id); send(obj("t", "error", "text", f.name + " arrived damaged and was deleted.")); saved(id, false); return; }
        if (f.clip != null) {
            synchronized (incoming) { incoming.remove(id); }
            main.post(() -> ClipImages.copy(this, f.clip, f.mime));
            saved(id, true);
            return;
        }
        ContentValues v = new ContentValues();
        v.put(MediaStore.MediaColumns.IS_PENDING, 0);
        try { getContentResolver().update(f.uri, v, null, null); } catch (RuntimeException e) { // nor may this take the link down
            Log.w(TAG, "cannot finish " + f.mime, e);
            discard(id);
            send(obj("t", "error", "text", "Your phone couldn't save " + f.name));
            saved(id, false);
            return;
        }
        synchronized (incoming) { incoming.remove(id); }
        saved(id, true);
        Intent view = new Intent(Intent.ACTION_VIEW).setDataAndType(f.uri, f.mime).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        int n = noteId.getAndIncrement();
        getSystemService(NotificationManager.class).notify(n, new Notification.Builder(this, "files").setSmallIcon(R.drawable.ic_stat)
            .setContentTitle("Received from your Mac").setContentText(f.name).setAutoCancel(true)
            .setContentIntent(PendingIntent.getActivity(this, n, view, PendingIntent.FLAG_IMMUTABLE)).build());
    }
    /** The Mac shows a file as sent only once it hears this. */
    private void saved(int id, boolean ok) { send(obj("t", "fileSaved", "id", id, "ok", ok)); }
    private void discard(int id) {
        Incoming f;
        synchronized (incoming) { f = incoming.remove(id); }
        if (f == null) return;
        try { f.os.close(); } catch (IOException ignored) { }
        if (f.clip != null) { f.clip.delete(); return; }
        getContentResolver().delete(f.uri, null, null);
    }
    private Incoming lookupIn(int id) { synchronized (incoming) { return incoming.get(id); } }
    private void dropIncoming() {
        List<Integer> ids;
        synchronized (incoming) { ids = new ArrayList<>(incoming.keySet()); }
        for (Integer id : ids) discard(id);
    }
}
