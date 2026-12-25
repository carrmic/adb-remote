package com.adbremote;

import android.os.SystemClock;
import android.view.InputDevice;
import android.view.KeyEvent;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintWriter;
import java.lang.reflect.Method;

// Tiny on-device key injector for ADB Remote's Remote window.
// Pushed to /data/local/tmp and started with app_process only while the Remote
// is open. Reads one numeric Android keycode per line on stdin; "ping" replies
// PONG; "quit" (or closing stdin) exits. Injection uses the same hidden
// InputManager API that Android's own `input` command uses, so it runs as the
// adb shell user and needs no installed package or root.
public class AtRemote {
    public static void main(String[] args) {
        PrintWriter out = new PrintWriter(System.out, true);
        try {
            Object im = null;
            Method inject = null;
            try {
                Class<?> c = Class.forName("android.hardware.input.InputManager");
                Method gi = c.getDeclaredMethod("getInstance");
                gi.setAccessible(true);
                im = gi.invoke(null);
                inject = c.getDeclaredMethod("injectInputEvent", android.view.InputEvent.class, int.class);
                inject.setAccessible(true);
            } catch (Throwable t1) {
                Class<?> c = Class.forName("android.hardware.input.InputManagerGlobal");
                Method gi = c.getDeclaredMethod("getInstance");
                gi.setAccessible(true);
                im = gi.invoke(null);
                inject = c.getDeclaredMethod("injectInputEvent", android.view.InputEvent.class, int.class);
                inject.setAccessible(true);
            }
            if (im == null || inject == null) {
                out.println("ERR no input manager");
                return;
            }
            out.println("READY");
            BufferedReader in = new BufferedReader(new InputStreamReader(System.in));
            String line;
            while ((line = in.readLine()) != null) {
                line = line.trim();
                if (line.length() == 0) continue;
                if (line.equals("quit")) break;
                if (line.equals("ping")) { out.println("PONG"); continue; }
                int code;
                try {
                    code = Integer.parseInt(line);
                } catch (NumberFormatException e) {
                    out.println("ERR bad key " + line);
                    continue;
                }
                long now = SystemClock.uptimeMillis();
                int source = InputDevice.SOURCE_KEYBOARD;
                KeyEvent down = new KeyEvent(now, now, KeyEvent.ACTION_DOWN, code, 0, 0, -1, 0, 0, source);
                KeyEvent up = new KeyEvent(now, now, KeyEvent.ACTION_UP, code, 0, 0, -1, 0, 0, source);
                try {
                    // Mode 0 = INJECT_INPUT_EVENT_MODE_ASYNC. The input dispatcher keeps
                    // events in order, and async returns immediately instead of waiting
                    // ~170 ms per key for the system to finish handling it (which is
                    // what made rapid presses feel laggy even via a warm helper).
                    Object r1 = inject.invoke(im, down, 0);
                    Object r2 = inject.invoke(im, up, 0);
                    if (!Boolean.TRUE.equals(r1) && !Boolean.TRUE.equals(r2)) {
                        out.println("ERR inject returned false for " + code);
                    }
                } catch (Throwable t) {
                    out.println("ERR inject " + t.getClass().getSimpleName() + ": " + t.getMessage());
                    break;
                }
            }
        } catch (Throwable t) {
            out.println("ERR " + t.getClass().getSimpleName() + ": " + t.getMessage());
        }
        out.println("BYE");
        out.flush();
    }
}
