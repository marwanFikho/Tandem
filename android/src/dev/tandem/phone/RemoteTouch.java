package dev.tandem.phone;

import android.accessibilityservice.*;
import android.graphics.*;
import android.hardware.display.DisplayManager;
import android.os.Build;
import android.util.DisplayMetrics;
import android.view.*;
import android.view.accessibility.AccessibilityEvent;
import java.util.ArrayDeque;
import org.json.JSONObject;

/** Plays the Mac's mouse and keyboard on the phone while mirroring. The user turns this on in Accessibility settings. Main thread only. */
public class RemoteTouch extends AccessibilityService {
    static volatile RemoteTouch self;
    private static final class Ev { final char a; final float x, y; Ev(char a, float x, float y) { this.a = a; this.x = x; this.y = y; } }
    private final ArrayDeque<Ev> queue = new ArrayDeque<>();
    private GestureDescription.StrokeDescription stroke; // finger currently down
    private float lx, ly;
    private boolean busy;

    @Override protected void onServiceConnected() { self = this; TandemService t = TandemService.self; if (t != null) t.mirrorInfo(); }
    @Override public boolean onUnbind(android.content.Intent i) { self = null; TandemService t = TandemService.self; if (t != null) t.mirrorInfo(); return super.onUnbind(i); }
    @Override public void onAccessibilityEvent(AccessibilityEvent e) { }
    @Override public void onInterrupt() { }

    void handle(JSONObject o) {
        switch (o.optString("t")) {
            case "touch": {
                DisplayMetrics m = new DisplayMetrics();
                getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY).getRealMetrics(m);
                float x = clamp((float) o.optDouble("x"), m.widthPixels), y = clamp((float) o.optDouble("y"), m.heightPixels);
                char a = (o.optString("a") + "?").charAt(0);
                // Only the newest position matters while the finger moves.
                if (a == 'm' && !queue.isEmpty() && queue.peekLast().a == 'm') queue.pollLast();
                queue.add(new Ev(a, x, y));
                pump();
                break;
            }
            case "nav":
                switch (o.optString("k")) {
                    case "back": performGlobalAction(GLOBAL_ACTION_BACK); break;
                    case "home": performGlobalAction(GLOBAL_ACTION_HOME); break;
                    case "recents": performGlobalAction(GLOBAL_ACTION_RECENTS); break;
                }
                break;
            case "type": type(o); break;
        }
    }
    private static float clamp(float v, int size) { return Float.isNaN(v) ? 0 : Math.max(0, Math.min(v, 1)) * (size - 1); }

    private void pump() {
        while (!busy && !queue.isEmpty()) {
            Ev e = queue.poll();
            Path p = new Path();
            if (e.a == 'd') {
                p.moveTo(e.x, e.y);
                stroke = new GestureDescription.StrokeDescription(p, 0, 20, true);
            } else {
                if (stroke == null) continue;
                p.moveTo(lx, ly);
                if (e.x != lx || e.y != ly) p.lineTo(e.x, e.y);
                stroke = stroke.continueStroke(p, 0, 25, e.a != 'u');
            }
            lx = e.x; ly = e.y;
            boolean last = e.a == 'u';
            busy = dispatchGesture(new GestureDescription.Builder().addStroke(stroke).build(), new GestureResultCallback() {
                @Override public void onCompleted(GestureDescription g) { busy = false; if (last) stroke = null; pump(); }
                @Override public void onCancelled(GestureDescription g) { busy = false; stroke = null; pump(); }
            }, null);
            if (!busy) stroke = null;
        }
    }

    private void type(JSONObject o) {
        if (Build.VERSION.SDK_INT < 33) return;
        InputMethod im = getInputMethod();
        InputMethod.AccessibilityInputConnection c = im == null ? null : im.getCurrentInputConnection();
        if (c == null) return;
        String text = o.optString("text");
        if (!text.isEmpty()) { c.commitText(text, 1, null); return; }
        int k = 0;
        switch (o.optString("k")) {
            case "enter": k = KeyEvent.KEYCODE_ENTER; break;
            case "delete": k = KeyEvent.KEYCODE_DEL; break;
            case "tab": k = KeyEvent.KEYCODE_TAB; break;
            case "left": k = KeyEvent.KEYCODE_DPAD_LEFT; break;
            case "right": k = KeyEvent.KEYCODE_DPAD_RIGHT; break;
            case "up": k = KeyEvent.KEYCODE_DPAD_UP; break;
            case "down": k = KeyEvent.KEYCODE_DPAD_DOWN; break;
        }
        if (k == 0) return;
        c.sendKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, k));
        c.sendKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, k));
    }
}
