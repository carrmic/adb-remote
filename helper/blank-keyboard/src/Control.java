package com.adbremote.blankkeyboard;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.SystemClock;

// Messages from ADB Remote (adb shell only, see the manifest permission).
//   --es previous <keyboard id>   sent just before switching to this keyboard
//   (nothing)                     check-in, every few seconds while the viewer is open
//   --ez release true             give the user's keyboard back now
public class Control extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        String previous = intent.getStringExtra("previous");
        if (previous != null && !previous.startsWith(context.getPackageName() + "/"))
            BlankKeyboard.prefs(context).edit().putString("previous", previous).commit();
        BlankKeyboard.lastPing = intent.getBooleanExtra("release", false)
                ? Long.MIN_VALUE / 2 : SystemClock.elapsedRealtime();
    }
}