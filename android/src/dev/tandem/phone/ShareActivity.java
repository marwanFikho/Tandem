package dev.tandem.phone;

import android.app.Activity;
import android.content.*;
import android.net.Uri;
import android.os.Bundle;
import android.widget.Toast;
import java.util.ArrayList;

/** Share sheet target. Hands the content, with read permission, to the service. */
public class ShareActivity extends Activity {
    @SuppressWarnings("deprecation") @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        Intent in = getIntent();
        ArrayList<Uri> uris = new ArrayList<>();
        if (Intent.ACTION_SEND_MULTIPLE.equals(in.getAction())) {
            ArrayList<Uri> l = in.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
            if (l != null) uris.addAll(l);
        } else if (in.getParcelableExtra(Intent.EXTRA_STREAM) instanceof Uri) uris.add(in.getParcelableExtra(Intent.EXTRA_STREAM));
        // Only accept content other apps granted us; never our own private files.
        uris.removeIf(u -> u == null || !ContentResolver.SCHEME_CONTENT.equals(u.getScheme()));
        String text = in.getStringExtra(Intent.EXTRA_TEXT);
        if (uris.isEmpty() && text == null) { Toast.makeText(this, "Nothing to send", Toast.LENGTH_SHORT).show(); finish(); return; }
        Intent s = new Intent(this, TandemService.class).setAction(TandemService.ACTION_SHARE).putExtra(Intent.EXTRA_TEXT, text);
        if (!uris.isEmpty()) {
            ClipData c = ClipData.newRawUri("files", uris.get(0));
            for (int i = 1; i < uris.size(); i++) c.addItem(new ClipData.Item(uris.get(i)));
            s.setClipData(c);
            s.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        }
        try { startForegroundService(s); Toast.makeText(this, "Sending to your Mac…", Toast.LENGTH_SHORT).show(); }
        catch (SecurityException e) { Toast.makeText(this, "That app didn't allow sharing this file", Toast.LENGTH_LONG).show(); }
        finish();
    }
}
