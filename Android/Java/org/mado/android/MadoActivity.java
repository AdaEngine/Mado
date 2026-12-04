package org.mado.android;

import android.app.NativeActivity;
import android.content.Context;
import android.graphics.Color;
import android.os.Bundle;
import android.text.Editable;
import android.text.InputType;
import android.view.DragEvent;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.WindowManager;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputConnectionWrapper;
import android.view.inputmethod.InputMethodManager;
import android.view.inputmethod.TextAttribute;
import android.widget.EditText;
import android.widget.FrameLayout;

import java.nio.charset.StandardCharsets;

/** Connects Android view services to the Swift NativeActivity host. */
public class MadoActivity extends NativeActivity {
    private static final int PREEDIT = 1;
    private static final int COMMIT = 2;
    private static final int DELETE = 3;

    private long madoHost;
    private Editor editor;
    private MadoFileDrop fileDrop;
    private boolean imeEnabled;
    private boolean showRequested;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        editor = new Editor(this);
        editor.setVisibility(View.GONE);
        addContentView(editor, new FrameLayout.LayoutParams(1, 1, Gravity.TOP | Gravity.LEFT));
        fileDrop = new MadoFileDrop(this, paths -> madoHost != 0 && nativeFilesDropped(madoHost, paths));
        findViewById(android.R.id.content).setOnDragListener(fileDrop);
    }

    // Called through JNI on the Android UI thread.
    private void madoBindIme(long host) {
        if (host == 0) {
            if (editor != null && imeEnabled) madoSetImeEnabled(false);
            madoSetFileDropEnabled(false);
        }
        madoHost = host;
    }

    private void madoSetFileDropEnabled(boolean enabled) {
        if (fileDrop != null) fileDrop.setEnabled(enabled);
    }

    private void madoSetImeEnabled(boolean enabled) {
        if (editor == null) return;
        imeEnabled = enabled;
        showRequested = enabled;
        if (enabled) {
            editor.setVisibility(View.VISIBLE);
            editor.requestFocus();
            editor.post(this::showKeyboardWhenFocused);
        } else {
            getSystemService(InputMethodManager.class).hideSoftInputFromWindow(editor.getWindowToken(), 0);
            editor.cancelComposition();
            editor.clearFocus();
            editor.setVisibility(View.GONE);
        }
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused && showRequested && editor != null) editor.post(this::showKeyboardWhenFocused);
    }

    private void showKeyboardWhenFocused() {
        if (showRequested && editor.hasFocus() && editor.hasWindowFocus()) {
            InputMethodManager keyboard = getSystemService(InputMethodManager.class);
            if (keyboard.showSoftInput(editor, InputMethodManager.SHOW_IMPLICIT)) showRequested = false;
        }
    }

    private void madoSetImeCursorArea(int x, int y, int width, int height) {
        if (editor == null) return;
        FrameLayout.LayoutParams bounds = new FrameLayout.LayoutParams(Math.max(width, 1), Math.max(height, 1),
                Gravity.TOP | Gravity.LEFT);
        bounds.leftMargin = x;
        bounds.topMargin = y;
        editor.setLayoutParams(bounds);
    }

    private void madoSetImeSurroundingText(String text, int start, int end) {
        if (editor == null) return;
        Editable editable = editor.getText();
        int composingStart = BaseInputConnection.getComposingSpanStart(editable);
        int composingEnd = BaseInputConnection.getComposingSpanEnd(editable);
        if (composingStart >= 0 && composingEnd >= composingStart) {
            String committed = editable.subSequence(0, composingStart).toString()
                    + editable.subSequence(composingEnd, editable.length());
            if (committed.equals(text) && start == composingStart && end == start) return;
            BaseInputConnection.removeComposingSpans(editable);
            editor.composing = false;
            report(PREEDIT, "", -1, -1);
        }
        if (!text.contentEquals(editable)) editable.replace(0, editable.length(), text);
        editor.setSelection(start, end);
    }

    private static native void nativeImeEvent(long host, int kind, String text, int first, int last);
    private static native boolean nativeFilesDropped(long host, String[] paths);

    private void report(int kind, CharSequence text, int first, int last) {
        if (madoHost != 0 && imeEnabled) nativeImeEvent(madoHost, kind, text.toString(), first, last);
    }

    private final class Editor extends EditText {
        private boolean composing;

        Editor(Context context) {
            super(context);
            setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
            setImeOptions(EditorInfo.IME_FLAG_NO_EXTRACT_UI);
            setTextColor(Color.TRANSPARENT);
            setBackgroundColor(Color.TRANSPARENT);
            setCursorVisible(false);
            setFocusableInTouchMode(true);
            setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
            setContentDescription("Mado text input");
        }

        @Override public InputConnection onCreateInputConnection(EditorInfo attributes) {
            InputConnection connection = super.onCreateInputConnection(attributes);
            return connection == null ? null : new Connection(connection);
        }

        @Override public boolean onDragEvent(DragEvent event) {
            // The full window receives file drops even when the editor has focus.
            return false;
        }

        void cancelComposition() {
            Editable value = getText();
            int start = BaseInputConnection.getComposingSpanStart(value);
            int end = BaseInputConnection.getComposingSpanEnd(value);
            BaseInputConnection.removeComposingSpans(value);
            if (composing && start >= 0 && end > start) value.delete(start, end);
            composing = false;
        }

        private final class Connection extends InputConnectionWrapper {
            Connection(InputConnection target) { super(target, false); }

            @Override public boolean setComposingText(CharSequence text, int cursor) {
                boolean accepted = super.setComposingText(text, cursor);
                if (accepted) reportComposition();
                return accepted;
            }

            @Override @android.annotation.TargetApi(33)
            public boolean setComposingText(CharSequence text, int cursor, TextAttribute attributes) {
                boolean accepted = super.setComposingText(text, cursor, attributes);
                if (accepted) reportComposition();
                return accepted;
            }

            @Override public boolean setComposingRegion(int start, int end) {
                return acceptsRegion(start, end) && super.setComposingRegion(start, end);
            }

            @Override @android.annotation.TargetApi(33)
            public boolean setComposingRegion(int start, int end, TextAttribute attributes) {
                return acceptsRegion(start, end) && super.setComposingRegion(start, end, attributes);
            }

            private boolean acceptsRegion(int start, int end) {
                // A region may refine an active preedit. Selection changes in committed
                // text belong to the Swift editor and are reflected through surrounding text.
                Editable value = getText();
                return composing && Math.min(start, end) == BaseInputConnection.getComposingSpanStart(value)
                        && Math.max(start, end) == BaseInputConnection.getComposingSpanEnd(value);
            }

            @Override public boolean commitText(CharSequence text, int cursor) {
                boolean accepted = super.commitText(text, cursor);
                if (accepted) reportCommit(text);
                return accepted;
            }

            @Override @android.annotation.TargetApi(33)
            public boolean commitText(CharSequence text, int cursor, TextAttribute attributes) {
                boolean accepted = super.commitText(text, cursor, attributes);
                if (accepted) reportCommit(text);
                return accepted;
            }

            @Override public boolean finishComposingText() {
                Editable editable = getText();
                int start = BaseInputConnection.getComposingSpanStart(editable);
                int end = BaseInputConnection.getComposingSpanEnd(editable);
                String text = composing && start >= 0 && end > start ? editable.subSequence(start, end).toString() : "";
                boolean accepted = super.finishComposingText();
                if (accepted && composing) reportCommit(text);
                return accepted;
            }

            @Override public boolean setSelection(int start, int end) {
                boolean accepted = super.setSelection(start, end);
                if (accepted && BaseInputConnection.getComposingSpanStart(getText()) >= 0) reportComposition();
                return accepted;
            }

            @Override public boolean deleteSurroundingText(int before, int after) {
                return deleteText(before, after, false);
            }

            @Override public boolean deleteSurroundingTextInCodePoints(int before, int after) {
                return deleteText(before, after, true);
            }

            private boolean deleteText(int before, int after, boolean codePoints) {
                if (before < 0 || after < 0) return false;
                Editable text = getText();
                int start = Math.min(getSelectionStart(), getSelectionEnd());
                int end = Math.max(getSelectionStart(), getSelectionEnd());
                if (start < 0 || end > text.length()) return false;
                int composingStart = BaseInputConnection.getComposingSpanStart(text);
                int composingEnd = BaseInputConnection.getComposingSpanEnd(text);
                if (composingStart >= 0 && composingEnd >= composingStart) {
                    start = Math.min(start, composingStart);
                    end = Math.max(end, composingEnd);
                }
                int left = codePoints ? Character.offsetByCodePoints(text, start,
                        -Math.min(before, Character.codePointCount(text, 0, start))) : Math.max(0, start - before);
                int right = codePoints ? Character.offsetByCodePoints(text, end,
                        Math.min(after, Character.codePointCount(text, end, text.length())))
                        : end + Math.min(after, text.length() - end);
                if (splitsSurrogate(text, start) || splitsSurrogate(text, end)) return false;
                if (splitsSurrogate(text, left)) left--;
                if (splitsSurrogate(text, right)) right++;
                int beforeBytes = utf8Length(text.subSequence(left, start));
                int afterBytes = utf8Length(text.subSequence(end, right));
                boolean accepted = codePoints ? super.deleteSurroundingTextInCodePoints(before, after)
                        : super.deleteSurroundingText(start - left, right - end);
                if (accepted && (beforeBytes > 0 || afterBytes > 0)) report(DELETE, "", beforeBytes, afterBytes);
                return accepted;
            }

            @Override public boolean sendKeyEvent(KeyEvent event) {
                int key = event.getKeyCode();
                if (key == KeyEvent.KEYCODE_DEL || key == KeyEvent.KEYCODE_FORWARD_DEL) {
                    if (event.getAction() != KeyEvent.ACTION_DOWN) return true;
                    boolean backward = key == KeyEvent.KEYCODE_DEL;
                    return deletePreeditCharacter(backward) || deleteSurroundingTextInCodePoints(
                            backward ? 1 : 0, backward ? 0 : 1);
                }
                return super.sendKeyEvent(event);
            }

            private boolean deletePreeditCharacter(boolean backward) {
                if (!composing) return false;
                Editable text = getText();
                int composingStart = BaseInputConnection.getComposingSpanStart(text);
                int composingEnd = BaseInputConnection.getComposingSpanEnd(text);
                int start = Math.min(getSelectionStart(), getSelectionEnd());
                int end = Math.max(getSelectionStart(), getSelectionEnd());
                if (composingStart < 0 || start < composingStart || end > composingEnd) return false;
                if (splitsSurrogate(text, start) || splitsSurrogate(text, end)) return false;
                if (start == end) {
                    if (backward && start > composingStart) start = Character.offsetByCodePoints(text, start, -1);
                    if (!backward && end < composingEnd) end = Character.offsetByCodePoints(text, end, 1);
                }
                if (start == end) return false;
                text.delete(start, end);
                reportComposition();
                return true;
            }

            private void reportComposition() {
                Editable text = getText();
                int start = BaseInputConnection.getComposingSpanStart(text);
                int end = BaseInputConnection.getComposingSpanEnd(text);
                composing = start >= 0 && end > start;
                if (composing) {
                    int first = Math.max(0, Math.min(end, getSelectionStart()) - start);
                    int last = Math.max(0, Math.min(end, getSelectionEnd()) - start);
                    report(PREEDIT, text.subSequence(start, end), Math.min(first, last), Math.max(first, last));
                } else {
                    report(PREEDIT, "", -1, -1);
                }
            }

            private void reportCommit(CharSequence text) {
                composing = false;
                report(text.length() == 0 ? PREEDIT : COMMIT, text, -1, -1);
            }
        }
    }

    private static int utf8Length(CharSequence text) {
        return text.toString().getBytes(StandardCharsets.UTF_8).length;
    }

    private static boolean splitsSurrogate(CharSequence text, int offset) {
        return offset > 0 && offset < text.length() && Character.isHighSurrogate(text.charAt(offset - 1))
                && Character.isLowSurrogate(text.charAt(offset));
    }
}
