package com.adbremote.blankkeyboard;

import android.content.Context;
import android.content.SharedPreferences;
import android.inputmethodservice.InputMethodService;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.View;
import android.view.inputmethod.InputMethodInfo;
import android.view.inputmethod.InputMethodManager;

// A keyboard that shows nothing, used while ADB Remote's viewer is open.
// If the PC has not checked in for LIMIT ms it switches back to the user's own
// keyboard by itself, so a lost connection or a restart cannot leave it active.
public class BlankKeyboard extends InputMethodService {
    // Shorter than ScreenHold's 20 s, so a closed foldable gets its keyboard back
    // before it goes back to acting closed (the phone swaps keyboards then).
    private static final long LIMIT = 15000;
    static volatile long lastPing = Long.MIN_VALUE / 2;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable tick = new Runnable() {
        @Override public void run() {
            // elapsedRealtime also counts sleep, so this is right after a nap too.
            if (SystemClock.elapsedRealtime() - lastPing > LIMIT) giveBack();
            handler.postDelayed(this, 1000);
        }
    };

    static SharedPreferences prefs(Context c) { return c.getSharedPreferences("state", MODE_PRIVATE); }

    @Override public void onCreate() { super.onCreate(); handler.postDelayed(tick, 500); }
    @Override public void onDestroy() { handler.removeCallbacks(tick); super.onDestroy(); }

    @Override public boolean onEvaluateInputViewShown() { return false; }
    @Override public boolean onEvaluateFullscreenMode() { return false; }
    @Override public boolean onShowInputRequested(int flags, boolean configChange) { return false; }
    @Override public View onCreateInputView() { return null; }

    private void giveBack() {
        try {
            String previous = prefs(this).getString("previous", "");
            String system = null, any = null;
            InputMethodManager imm = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
            for (InputMethodInfo i : imm.getEnabledInputMethodList()) {
                if (i.getPackageName().equals(getPackageName())) continue;
                if (i.getId().equals(previous)) { switchInputMethod(previous); return; }
                boolean typing = false;
                for (int n = 0; n < i.getSubtypeCount(); n++) typing |= "keyboard".equals(i.getSubtypeAt(n).getMode());
                if (!typing) continue;
                if (any == null) any = i.getId();
                if (system == null && (i.getServiceInfo().applicationInfo.flags & 1) != 0) system = i.getId();
            }
            if (system != null) switchInputMethod(system);
            else if (any != null) switchInputMethod(any);
        } catch (RuntimeException e) {
            // Not bound yet; the next tick tries again.
        }
    }
}