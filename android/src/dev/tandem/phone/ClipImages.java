package dev.tandem.phone;

import android.content.*;
import android.database.*;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;
import java.io.*;

/** Hands out the last picture copied on the Mac. Not exported: Android lets in only the app the user pastes into. */
public class ClipImages extends ContentProvider {
    static File dir(Context c) { File d = new File(c.getCacheDir(), "clip"); d.mkdirs(); return d; }
    /** Puts the picture on the clipboard and forgets earlier ones. */
    static void copy(Context c, File f, String mime) {
        File[] all = dir(c).listFiles();
        if (all != null) for (File o : all) if (!o.equals(f)) o.delete();
        c.getSystemService(ClipboardManager.class).setPrimaryClip(new ClipData(ClipReader.FROM_MAC, new String[]{mime},
            new ClipData.Item(Uri.parse("content://dev.tandem.phone.clip/" + f.getName()))));
    }
    private File file(Uri u) {
        String n = u.getLastPathSegment();
        File f = n == null || !n.matches("[0-9]+\\.png") ? null : new File(dir(getContext()), n);
        return f != null && f.isFile() ? f : null;
    }
    @Override public boolean onCreate() { return true; }
    @Override public String getType(Uri u) { return "image/png"; }
    @Override public ParcelFileDescriptor openFile(Uri u, String mode) throws FileNotFoundException {
        File f = file(u);
        if (f == null || !"r".equals(mode)) throw new FileNotFoundException();
        return ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY);
    }
    @Override public Cursor query(Uri u, String[] cols, String s, String[] a, String o) {
        if (cols == null) cols = new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        MatrixCursor m = new MatrixCursor(cols);
        File f = file(u);
        if (f == null) return m;
        Object[] row = new Object[cols.length];
        for (int i = 0; i < cols.length; i++) row[i] = cols[i].equals(OpenableColumns.DISPLAY_NAME) ? "Copied from Mac.png" : cols[i].equals(OpenableColumns.SIZE) ? (Object) f.length() : null;
        m.addRow(row);
        return m;
    }
    @Override public Uri insert(Uri u, ContentValues v) { return null; }
    @Override public int update(Uri u, ContentValues v, String s, String[] a) { return 0; }
    @Override public int delete(Uri u, String s, String[] a) { return 0; }
}
