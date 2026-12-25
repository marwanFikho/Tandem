package dev.tandem.phone;

import android.Manifest;
import android.content.*;
import android.content.pm.PackageManager;
import android.provider.Settings;
import android.util.Log;

/**
 * Turns Tandem's accessibility access on while the Mac controls the screen and off the rest of the time: banking apps
 * refuse to run next to an app that has it. Only Tandem's own entry is ever added or removed. Needs WRITE_SECURE_SETTINGS.
 */
final class ControlAccess {
    private static final String LIST = Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, MASTER = Settings.Secure.ACCESSIBILITY_ENABLED;

    static boolean canSwitch(Context c) { return c.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED; }
    static boolean on(Context c) { return !without(list(c)).equals(list(c)); }

    static void set(Context c, boolean on) {
        if (!canSwitch(c)) return;
        String was = list(c), others = without(was), now = !on ? others : others.isEmpty() ? me() : others + ":" + me();
        if (now.equals(was)) return;
        try {
            Settings.Secure.putString(c.getContentResolver(), LIST, now);
            Settings.Secure.putInt(c.getContentResolver(), MASTER, now.isEmpty() ? 0 : 1);
            Log.i(TandemService.TAG, "control access " + (on ? "on" : "off"));
        } catch (RuntimeException e) { Log.w(TandemService.TAG, "control access", e); }
    }
    static String me() { return "dev.tandem.phone/dev.tandem.phone.RemoteTouch"; }
    private static String list(Context c) { String s = Settings.Secure.getString(c.getContentResolver(), LIST); return s == null ? "" : s; }
    /** The list with Tandem's entry taken out, in either of the two ways Android writes it. */
    static String without(String list) {
        StringBuilder b = new StringBuilder();
        for (String s : list.split(":")) if (!s.isEmpty() && !s.equals(me()) && !s.equals("dev.tandem.phone/.RemoteTouch")) b.append(b.length() > 0 ? ":" : "").append(s);
        return b.toString();
    }
}
