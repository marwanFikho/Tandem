package dev.tandem.phone;

import android.app.KeyguardManager;
import android.content.*;
import android.graphics.PixelFormat;
import android.net.Uri;
import android.os.*;
import android.provider.Settings;
import android.util.Log;
import android.view.*;

/**
 * Sends what was copied on this phone to the Mac without a tap. Android shows the clipboard only to the app that has the
 * focus, and tells nobody else that something was copied. So the Mac asks when its user turns to it, and this takes the
 * focus with an invisible 1-pixel window for the moment it takes to look. Needs "Appear on top". Main thread, except able().
 */
final class ClipReader {
    static final String FROM_MAC = "From Mac";
    private static final String SEEN = "clipAt";
    private static final long OLD = 10 * 60_000; // anything copied longer ago isn't what the user is about to paste
    private final TandemService svc;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final WindowManager wm;
    private View window;

    ClipReader(TandemService s) { svc = s; wm = s.getSystemService(WindowManager.class); }

    boolean able() { return Settings.canDrawOverlays(svc); }

    void look() {
        if (window != null || !able() || !TandemService.connected()) return;
        // Nobody copies with the screen off, and Android refuses while locked.
        if (!svc.getSystemService(PowerManager.class).isInteractive() || svc.getSystemService(KeyguardManager.class).isKeyguardLocked()) return;
        View v = new View(svc) {
            // Posted, not called: Android still needs the window after this returns, and crashes if it's gone by then.
            @Override public void onWindowFocusChanged(boolean focus) { if (focus) main.post(() -> read(this, 3)); }
        };
        // ALT_FOCUSABLE_IM leaves an open keyboard alone.
        WindowManager.LayoutParams p = new WindowManager.LayoutParams(1, 1, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE | WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM, PixelFormat.TRANSLUCENT);
        p.gravity = Gravity.TOP | Gravity.START;
        p.setTitle("Tandem clipboard");
        window = v;
        try { wm.addView(v, p); } catch (RuntimeException e) { window = null; Log.w(TandemService.TAG, "clipboard window", e); return; }
        // The clipboard opens up a little before the window hears that it has the focus, so try from the start.
        for (int ms = 10; ms <= 60; ms += 10) main.postDelayed(() -> read(v, -1), ms);
        main.postDelayed(() -> { if (window == v) { close(); problem("no focus"); } }, 800); // some apps don't allow windows on top
    }
    void close() {
        View v = window;
        window = null;
        if (v != null) try { wm.removeViewImmediate(v); } catch (RuntimeException ignored) { }
    }

    private void read(View v, int tries) {
        if (window != v) return;
        ClipboardManager cb = svc.getSystemService(ClipboardManager.class);
        ClipDescription d = null;
        try { d = cb.getPrimaryClipDescription(); } catch (RuntimeException e) { Log.w(TandemService.TAG, "clipboard", e); }
        if (d == null) { // empty, or the focus hasn't quite arrived
            if (tries < 0) return; // too early
            if (tries > 0) main.postDelayed(() -> read(v, tries - 1), 30); else close();
            return;
        }
        // The description alone is enough to skip what was already sent; asking for more makes Android show a message.
        long at = d.getTimestamp(), age = Math.max(0, System.currentTimeMillis() - at);
        SharedPreferences prefs = TandemService.prefs(svc);
        if (at == prefs.getLong(SEEN, 0) || age > OLD || FROM_MAC.contentEquals(d.getLabel() == null ? "" : d.getLabel())) { close(); return; }
        ClipData c = null;
        try { c = cb.getPrimaryClip(); } catch (RuntimeException e) { Log.w(TandemService.TAG, "clipboard", e); }
        close();
        if (c == null || c.getItemCount() == 0) { problem("unreadable"); return; }
        prefs.edit().putLong(SEEN, at).apply();
        boolean secret = d.getExtras() != null && d.getExtras().getBoolean(ClipDescription.EXTRA_IS_SENSITIVE);
        Uri u = c.getItemAt(0).getUri();
        CharSequence s = c.getItemAt(0).getText();
        if (u != null && d.hasMimeType("image/*")) svc.sendClipImage(u, age);
        else if (s != null || u == null) {
            if (s == null) s = c.getItemAt(0).coerceToText(svc);
            if (s != null && s.length() > 0) svc.send(TandemService.obj("t", "clip", "text", s.toString(), "auto", true, "age", age, "secret", secret));
        } else problem("can't send " + (d.getMimeTypeCount() > 0 ? d.getMimeType(0) : "this"));
    }
    private void problem(String why) { svc.send(TandemService.obj("t", "clipProblem", "why", why)); }
}
