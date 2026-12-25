package dev.tandem.phone;

import android.app.Activity;
import android.content.Intent;
import android.media.projection.*;
import android.os.*;

/** Shows Android's own "share your screen?" question. Android requires a yes for every session. */
public class MirrorActivity extends Activity {
    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        if (b != null) return;
        TandemService t = TandemService.self;
        if (t == null || !TandemService.connected()) {
            android.widget.Toast.makeText(this, "Your Mac isn't connected", android.widget.Toast.LENGTH_SHORT).show();
            finish();
            return;
        }
        MediaProjectionManager m = getSystemService(MediaProjectionManager.class);
        startActivityForResult(Build.VERSION.SDK_INT >= 34
            ? m.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay()) : m.createScreenCaptureIntent(), 1);
    }
    @Override protected void onActivityResult(int q, int result, Intent data) {
        TandemService t = TandemService.self;
        if (t != null) t.mirrorAnswer(result, data);
        finish();
    }
}
