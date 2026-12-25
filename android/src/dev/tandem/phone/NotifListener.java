package dev.tandem.phone;

import android.app.*;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.graphics.drawable.Drawable;
import android.os.Bundle;
import android.service.notification.*;
import android.telecom.TelecomManager;
import android.util.Base64;
import android.util.Log;
import java.io.ByteArrayOutputStream;
import java.util.HashMap;
import java.util.Map;
import org.json.*;

/** Mirrors phone notifications to the Mac and carries out dismissals and replies. */
public class NotifListener extends NotificationListenerService {
    static volatile NotifListener self;
    private final Map<String, String> last = new HashMap<>(); // key -> content already sent; guarded by this

    @Override public void onListenerConnected() {
        self = this;
        try { TandemService.start(this, null); } catch (RuntimeException e) { Log.w("Tandem", "service start refused", e); }
        if (TandemService.connected()) sync();
    }
    @Override public void onListenerDisconnected() { self = null; }

    synchronized void sync() {
        last.clear();
        StatusBarNotification[] all;
        try { all = getActiveNotifications(); } catch (RuntimeException e) { return; }
        if (all == null) return;
        for (StatusBarNotification s : all) push(s, true);
        TandemService t = TandemService.self;
        if (t != null) t.send(TandemService.obj("t", "synced"));
    }
    @Override public void onNotificationPosted(StatusBarNotification s) { synchronized (this) { push(s, false); } }
    @Override public void onNotificationRemoved(StatusBarNotification s) {
        synchronized (this) { if (last.remove(s.getKey()) == null) return; }
        TandemService t = TandemService.self;
        if (t != null) t.send(TandemService.obj("t", "notifRemoved", "key", s.getKey()));
    }

    private boolean skip(StatusBarNotification s) {
        Notification n = s.getNotification();
        if (s.getPackageName().equals(getPackageName()) || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0) return true;
        if (Notification.CATEGORY_CALL.equals(n.category)) { // app calls (WhatsApp etc.) yes; the phone app has its own path
            String p = s.getPackageName();
            return p.contains("incallui") || p.contains("telecom") || p.contains("dialer") || p.equals(getSystemService(TelecomManager.class).getDefaultDialerPackage());
        }
        return s.isOngoing() || Notification.CATEGORY_TRANSPORT.equals(n.category) || Notification.CATEGORY_SERVICE.equals(n.category)
            || n.extras.getInt(Notification.EXTRA_PROGRESS_MAX) > 0;
    }

    private static String str(CharSequence c) { return c == null ? "" : c.toString().trim(); }

    private void push(StatusBarNotification s, boolean sync) {
        TandemService t = TandemService.self;
        if (t == null || !TandemService.connected() || skip(s)) return;
        Notification n = s.getNotification();
        Bundle x = n.extras;
        String title = str(x.getCharSequence(Notification.EXTRA_TITLE)), text = str(x.getCharSequence(Notification.EXTRA_BIG_TEXT));
        if (text.isEmpty()) text = str(x.getCharSequence(Notification.EXTRA_TEXT));
        if (title.isEmpty() && text.isEmpty()) return;
        if (text.length() > 2000) text = text.substring(0, 2000);
        String was = last.put(s.getKey(), title + "\n" + text);
        if ((title + "\n" + text).equals(was)) return;

        String pkg = s.getPackageName(), app = pkg;
        PackageManager pm = getPackageManager();
        try {
            app = pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString();
            if (t.needsIcon(pkg)) t.send(TandemService.obj("t", "icon", "pkg", pkg, "png", png(pm.getApplicationIcon(pkg))));
        } catch (PackageManager.NameNotFoundException ignored) { }

        JSONArray acts = new JSONArray();
        for (int i = 0; n.actions != null && i < n.actions.length && acts.length() < 4; i++) {
            if (str(n.actions[i].title).isEmpty() || n.actions[i].actionIntent == null) continue;
            acts.put(TandemService.obj("i", i, "title", str(n.actions[i].title), "reply", input(n.actions[i]) != null));
        }
        Ranking r = new Ranking();
        boolean quiet = getCurrentRanking().getRanking(s.getKey(), r) && r.getImportance() < NotificationManager.IMPORTANCE_DEFAULT;
        boolean repeat = was != null && (n.flags & Notification.FLAG_ONLY_ALERT_ONCE) != 0;
        t.send(TandemService.obj("t", "notif", "key", s.getKey(), "pkg", pkg, "app", app, "title", title, "text", text,
            "time", s.getPostTime(), "actions", acts, "silent", quiet || repeat, "sync", sync));
    }

    private static RemoteInput input(Notification.Action a) {
        if (a.getRemoteInputs() != null) for (RemoteInput r : a.getRemoteInputs()) if (r.getAllowFreeFormInput()) return r;
        return null;
    }
    private static String png(Drawable d) {
        Bitmap b = Bitmap.createBitmap(96, 96, Bitmap.Config.ARGB_8888);
        d.setBounds(0, 0, 96, 96);
        d.draw(new Canvas(b));
        ByteArrayOutputStream o = new ByteArrayOutputStream();
        b.compress(Bitmap.CompressFormat.PNG, 100, o);
        return Base64.encodeToString(o.toByteArray(), Base64.NO_WRAP);
    }

    void dismiss(String key) { try { cancelNotification(key); } catch (RuntimeException e) { Log.w("Tandem", "dismiss", e); } }

    void act(String key, int i, String text) {
        try {
            StatusBarNotification[] hit = getActiveNotifications(new String[]{key});
            if (hit == null || hit.length == 0) { gone(); return; }
            Notification.Action[] as = hit[0].getNotification().actions;
            if (as == null || i < 0 || i >= as.length) { gone(); return; }
            Intent fill = new Intent();
            RemoteInput in = input(as[i]);
            if (text != null && in != null) {
                Bundle b = new Bundle();
                b.putCharSequence(in.getResultKey(), text);
                RemoteInput.addResultsToIntent(as[i].getRemoteInputs(), fill, b);
            }
            as[i].actionIntent.send(this, 0, fill);
        } catch (PendingIntent.CanceledException | RuntimeException e) { Log.w("Tandem", "action", e); gone(); }
    }
    private void gone() {
        TandemService t = TandemService.self;
        if (t != null) t.send(TandemService.obj("t", "error", "text", "That notification is no longer on your phone, so nothing was sent."));
    }
}
