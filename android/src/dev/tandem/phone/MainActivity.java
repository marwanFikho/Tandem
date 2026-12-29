package dev.tandem.phone;

import android.Manifest;
import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.*;
import android.provider.Settings;
import android.text.InputType;
import android.view.*;
import android.widget.*;
import java.util.Locale;

public class MainActivity extends Activity {
    private static final String[] PERMS = java.util.Arrays.stream(new String[]{Manifest.permission.POST_NOTIFICATIONS, Manifest.permission.READ_PHONE_STATE, Manifest.permission.READ_CALL_LOG,
        Manifest.permission.ANSWER_PHONE_CALLS, Manifest.permission.CALL_PHONE, Manifest.permission.READ_CONTACTS, Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.NEARBY_WIFI_DEVICES})
        // Android 12 has no such permissions, so it would say no to them for ever.
        .filter(p -> Build.VERSION.SDK_INT >= 33 || !p.equals(Manifest.permission.POST_NOTIFICATIONS) && !p.equals(Manifest.permission.NEARBY_WIFI_DEVICES)).toArray(String[]::new);
    static volatile boolean visible;
    private LinearLayout col;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        ScrollView sv = new ScrollView(this);
        col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        sv.addView(col);
        sv.setClipToPadding(false);
        sv.setOnApplyWindowInsetsListener((v, in) -> {
            android.graphics.Insets i = in.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.ime() | WindowInsets.Type.displayCutout());
            v.setPadding(i.left + dp(24), i.top + dp(24), i.right + dp(24), i.bottom + dp(24));
            return WindowInsets.CONSUMED;
        });
        setContentView(sv);
        if (b == null) link(getIntent());
    }
    @Override protected void onNewIntent(Intent i) { super.onNewIntent(i); link(i); }
    @Override protected void onResume() {
        super.onResume();
        visible = true;
        TandemService.onStatus = this::draw;
        if (TandemService.prefs(this).contains("code")) TandemService.start(this, null);
        draw();
    }
    @Override protected void onPause() { super.onPause(); visible = false; TandemService.onStatus = null; }
    @Override public void onRequestPermissionsResult(int c, String[] p, int[] r) {
        draw();
        if (TandemService.connected()) TandemService.start(this, TandemService.ACTION_RECONNECT); // resend contacts and call state
    }

    /** tandem://pair links can come from any app or web page, so always ask. */
    private void link(Intent i) {
        Uri u = i == null ? null : i.getData();
        if (u == null || !"tandem".equals(u.getScheme()) || !u.isHierarchical()) return;
        String code = clean(u.getQueryParameter("code")), host = u.getQueryParameter("host");
        if (code.length() != 20) return;
        new AlertDialog.Builder(this).setTitle("Link to this Mac?")
            .setMessage("It will see your notifications, contacts and calls. Only continue if you just started pairing on your own Mac.")
            .setPositiveButton("Link", (d, w) -> pair(code, host)).setNegativeButton("Cancel", null).show();
    }
    static String clean(String s) { return s == null ? "" : s.toUpperCase(Locale.ROOT).replaceAll("[^A-Z2-9]", ""); }

    private void pair(String code, String host) {
        SharedPreferences.Editor e = TandemService.prefs(this).edit().putString("code", code);
        if (host != null && !host.trim().isEmpty()) e.putString("host", host.trim()); else e.remove("host");
        e.apply();
        TandemService.start(this, TandemService.ACTION_RECONNECT);
        draw();
    }

    // ---- screen

    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }
    private TextView text(String s, int sp, boolean bold) {
        TextView t = new TextView(this);
        t.setText(s); t.setTextSize(sp);
        if (bold) t.setTypeface(null, android.graphics.Typeface.BOLD);
        t.setPadding(0, 0, 0, dp(8));
        col.addView(t);
        return t;
    }
    private void button(String s, Runnable r) {
        Button b = new Button(this);
        b.setText(s); b.setAllCaps(false);
        b.setOnClickListener(v -> r.run());
        col.addView(b, new LinearLayout.LayoutParams(-1, -2));
    }
    private EditText field(String hint, int type) {
        EditText e = new EditText(this);
        e.setHint(hint); e.setInputType(type); e.setSingleLine();
        col.addView(e, new LinearLayout.LayoutParams(-1, -2));
        return e;
    }
    private void step(String title, String why, boolean ok, String action, Runnable r) {
        text((ok ? "✓  " : "") + title, 17, true).setPadding(0, dp(20), 0, dp(2));
        if (ok) return;
        text(why, 15, false);
        button(action, r);
    }
    private void open(Intent i) { try { startActivity(i); } catch (ActivityNotFoundException e) { startActivity(new Intent(Settings.ACTION_SETTINGS)); } }

    private void draw() {
        View f = getCurrentFocus();
        if (f instanceof EditText && ((EditText) f).length() > 0) return; // don't wipe a half-typed code
        col.removeAllViews();
        SharedPreferences p = TandemService.prefs(this);
        boolean paired = p.contains("code");
        text("Tandem", 28, true);
        text(paired ? TandemService.status : "Not paired", 17, false);

        TandemService live = TandemService.self;
        if (live != null && live.onMac()) {
            text("This call is on your Mac", 20, true).setPadding(0, dp(20), 0, dp(4));
            button("Continue on phone", () -> TandemService.start(this, TandemService.ACTION_TAKE));
            button("Phone speaker", () -> TandemService.start(this, TandemService.ACTION_TAKE_SPEAKER));
        }

        if (!paired) {
            text("On your Mac, open Tandem and choose Show pairing code.", 15, false);
            EditText code = field("Pairing code", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
            EditText host = field("Mac address (optional)", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
            button("Link to Mac", () -> {
                String c = clean(code.getText().toString());
                if (c.length() != 20) { code.setError("The code has 20 letters and numbers"); return; }
                String h = host.getText().toString();
                code.setText(""); host.setText(""); code.clearFocus(); host.clearFocus();
                pair(c, h);
            });
        }

        ComponentName me = new ComponentName(this, NotifListener.class);
        step("Notifications", "Lets Tandem show your phone's notifications on your Mac. If the switch is greyed out, open App info, tap the three dots and choose Allow restricted settings.",
            getSystemService(NotificationManager.class).isNotificationListenerAccessGranted(me), "Allow notification access",
            () -> open(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS).putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, me.flattenToString())));
        boolean all = true;
        for (String s : PERMS) all &= checkSelfPermission(s) == PackageManager.PERMISSION_GRANTED;
        step("Calls, contacts and Bluetooth", "Shows who is calling, lets you answer and dial from your Mac, and connects without Wi-Fi.", all, "Allow access", () -> {
            boolean blocked = getPreferences(0).getBoolean("asked", false);
            for (String s : PERMS) if (checkSelfPermission(s) != PackageManager.PERMISSION_GRANTED && shouldShowRequestPermissionRationale(s)) blocked = false;
            getPreferences(0).edit().putBoolean("asked", true).apply();
            if (blocked) open(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", getPackageName(), null)));
            else requestPermissions(PERMS, 1);
        });
        step("Stay connected", "Stops Samsung's battery saver from closing the link.", getSystemService(PowerManager.class).isIgnoringBatteryOptimizations(getPackageName()),
            "Allow in background", () -> open(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.fromParts("package", getPackageName(), null))));

        step("Copy on phone, paste on Mac", "Optional. Things you copy here reach your Mac by themselves when you start using it. Android only allows this to apps that can appear on top: find Tandem in the list and turn it on.",
            Settings.canDrawOverlays(this), "Allow Appear on top", () -> open(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.fromParts("package", getPackageName(), null))));

        if (!ControlAccess.canSwitch(this)) step("Control from your Mac", "Optional. Lets your Mac's mouse and keyboard work on this phone while mirroring. In Accessibility, open Installed apps and turn on Tandem.",
            RemoteTouch.self != null, "Open Accessibility settings", () -> open(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)));

        if (paired) {
            button("Show this screen on your Mac", () -> startActivity(new Intent(this, MirrorActivity.class)));
            text("To send photos, files or links, use Share and pick Tandem. For copied text, add the Clipboard to Mac tile to Quick Settings.", 15, false).setPadding(0, dp(20), 0, dp(8));
            button("Send clipboard to Mac", () -> startActivity(new Intent(this, ClipActivity.class)));
            button("Unlink this Mac", () -> new AlertDialog.Builder(this).setTitle("Unlink this Mac?").setMessage("You'll need the pairing code to link again.")
                .setPositiveButton("Unlink", (d, w) -> { p.edit().clear().apply(); TandemService.start(this, TandemService.ACTION_RECONNECT); draw(); })
                .setNegativeButton("Cancel", null).show());
        }
    }
}
