package dev.tandem.phone;

import android.app.Activity;
import android.content.*;
import android.widget.Toast;

/** Android only lets a focused app read the clipboard, so this opens for a moment, reads it and closes. */
public class ClipActivity extends Activity {
    @Override public void onWindowFocusChanged(boolean focus) {
        if (!focus || isFinishing()) return;
        ClipData c = getSystemService(ClipboardManager.class).getPrimaryClip();
        android.net.Uri u = c == null || c.getItemCount() == 0 ? null : c.getItemAt(0).getUri();
        boolean picture = u != null && c.getDescription().hasMimeType("image/*");
        CharSequence s = c == null || c.getItemCount() == 0 ? null : c.getItemAt(0).coerceToText(this);
        TandemService t = TandemService.self;
        String msg = "Copied to your Mac";
        if (s == null || s.length() == 0) msg = "Clipboard is empty";
        else if (t == null || !TandemService.connected()) msg = "Your Mac isn't connected";
        else if (picture) t.sendClipImage(u, 0); // as text it would be a useless content:// address
        else t.send(TandemService.obj("t", "clip", "text", s.toString()));
        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show();
        finish();
    }
}
