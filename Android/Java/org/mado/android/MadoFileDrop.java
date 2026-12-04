package org.mado.android;

import android.app.Activity;
import android.content.ClipData;
import android.content.ContentResolver;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import android.view.DragAndDropPermissions;
import android.view.DragEvent;
import android.view.View;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;

/** Copies Android content URIs to local files before handing them to the window. */
final class MadoFileDrop implements View.OnDragListener {
    interface Receiver { boolean receive(String[] paths); }

    private static final Executor COPIES = Executors.newSingleThreadExecutor();
    private final Activity activity;
    private final Receiver receiver;
    private boolean enabled;
    private long generation;

    MadoFileDrop(Activity activity, Receiver receiver) {
        this.activity = activity;
        this.receiver = receiver;
    }

    void setEnabled(boolean enabled) {
        if (this.enabled != enabled) generation++;
        this.enabled = enabled;
    }

    @Override public boolean onDrag(View view, DragEvent event) {
        switch (event.getAction()) {
            case DragEvent.ACTION_DRAG_STARTED:
                // Android supplies the description at drag start and the URIs at drop.
                return enabled && event.getClipDescription() != null;
            case DragEvent.ACTION_DROP:
                return enabled && importDrop(event);
            default:
                return true;
        }
    }

    private boolean importDrop(DragEvent event) {
        ClipData data = event.getClipData();
        if (data == null) return false;
        List<Uri> uris = new ArrayList<>();
        for (int i = 0; i < data.getItemCount(); i++) {
            Uri uri = data.getItemAt(i).getUri();
            if (uri != null && ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) uris.add(uri);
        }
        if (uris.isEmpty()) return false;

        final DragAndDropPermissions permission;
        try {
            permission = activity.requestDragAndDropPermissions(event);
        } catch (SecurityException denied) {
            return false;
        }
        long target = generation;
        ContentResolver resolver = activity.getContentResolver();
        Path cache = activity.getCacheDir().toPath();
        COPIES.execute(() -> {
            List<Path> copies = new ArrayList<>();
            try {
                for (Uri uri : uris) {
                    Path path = copyFile(resolver, cache, uri);
                    if (path != null) copies.add(path);
                }
            } finally {
                if (permission != null) permission.release();
            }
            if (copies.isEmpty()) return;

            String[] paths = copies.stream().map(Path::toString).toArray(String[]::new);
            activity.runOnUiThread(() -> {
                if (!enabled || generation != target || !receiver.receive(paths)) {
                    COPIES.execute(() -> copies.forEach(MadoFileDrop::discard));
                }
            });
        });
        return true;
    }

    private static Path copyFile(ContentResolver resolver, Path cache, Uri uri) {
        String name = fileName(resolver, uri);
        Path directory = null;
        Path path = null;
        try (InputStream input = resolver.openInputStream(uri)) {
            if (input == null) return null;
            directory = Files.createTempDirectory(cache, "mado-drop-");
            path = directory.resolve(name);
            Files.copy(input, path);
            return path;
        } catch (IOException | RuntimeException unavailable) {
            if (path != null) discard(path);
            else if (directory != null) delete(directory);
            return null;
        }
    }

    private static String fileName(ContentResolver resolver, Uri uri) {
        try (Cursor metadata = resolver.query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (metadata != null && metadata.moveToFirst() && metadata.getColumnCount() > 0) {
                String name = metadata.getString(0);
                if (name != null && !name.isEmpty() && !name.equals(".") && !name.equals("..")
                        && name.indexOf('/') < 0 && name.indexOf('\\') < 0 && name.indexOf('\0') < 0
                        && name.getBytes(StandardCharsets.UTF_8).length <= 255) return name;
            }
        } catch (RuntimeException unavailable) {
            // Some providers offer a stream without metadata.
        }
        return "file";
    }

    private static void discard(Path path) {
        delete(path);
        delete(path.getParent());
    }

    private static void delete(Path path) {
        try { Files.deleteIfExists(path); } catch (IOException ignored) {}
    }
}
