package com.adbremote;

import android.os.IBinder;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.KeyEvent;
import android.view.MotionEvent;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.PrintWriter;
import java.lang.reflect.Method;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

// Runs on the phone (as the adb shell user) only while ADB Remote's screen
// viewer is open on a folded or locked phone.
//   args: <mode> <displayId> <width> <height> [closekb]
//   mode: "big"  = make the closed phone act as open (undone on exit)
//         "both" = light the big and small screens together (undone on exit), for the
//                  small screen of an open phone, which is off otherwise. The phone
//                  only allows that while unlocked, so it waits for that.
//   displayId, width, height: the screen the lock screen is on
//         "small", "hold" = leave the fold state alone
//         "kb" = only look after the keyboard; don't keep the screen awake
//   closekb: close the on-screen keyboard whenever it opens. For the small screen of
//         a shut phone, where the phone won't accept any keyboard but Samsung's.
// It keeps the screen awake, reports lock changes, and draws an unlock pattern
// sent by the PC. Closing stdin (viewer closed, app crash, lost connection)
// ends it, and ending it undoes the fold override (a watchdog does so if this
// process is killed).
//
// stdin:  "pattern 0 1 2 5"  dots numbered 0-8, left to right, top to bottom
//         "ping"             sent every few seconds; 20 s of silence also ends it
//         "locate"           finds the pattern grid without drawing (for testing)
//         "kb hide", "kb show"  start or stop closing the on-screen keyboard
//         "quit"
//         "quit stay"        the same, but a closed phone stays awake (switching screens)
// stdout: READY, LOCKED <type>, UNLOCKED, BOTH (both screens are now on), SMALL <id> (the viewer now gets the small screen), RESULT <OK|LOCKED|NOGRID>, ERR <text>
// The pattern itself is never printed, stored or passed on a command line.
public class ScreenHold {
    private static final String DUMP = "/data/local/tmp/adb-remote-ui.xml";
    private static final PrintWriter out = new PrintWriter(System.out, true);
    private static Object im, power, wm;
    private static Method inject, setDisplay, userActivity, isInteractive, isKeyguardLocked;
    private static int display, width, height;
    private static volatile boolean stop = false;
    private static volatile long lastInput;
    private static boolean both, stay;
    private static volatile boolean hideKeyboard;
    private static Thread keyboard;
    private static volatile String state = ""; // the phone's fold state, kept by watch()
    private static volatile long stateChanged; // when it last changed
    // Where the grid was found ahead of time, so a drawn pattern goes out at once.
    // Only set on phones whose pattern screen is its own "Bouncer" window.
    private static int[] known;

    public static void main(String[] args) {
        String mode = args.length > 0 ? args[0] : "";
        both = mode.equals("both");
        boolean big = mode.equals("big");
        try {
            display = Integer.parseInt(args[1]);
            width = Integer.parseInt(args[2]);
            height = Integer.parseInt(args[3]);
            setup();
            if (big || both) startWatchdog();
            if (big) run("cmd", "device_state", "state", "3");
            lastInput = SystemClock.uptimeMillis();
            out.println("READY");
            final boolean awake = !mode.equals("kb");
            Thread t = new Thread(new Runnable() { public void run() { watch(awake); } });
            t.setDaemon(true);
            t.start();
            if (both) {
                Thread f = new Thread(new Runnable() { public void run() { followViewer(); } });
                f.setDaemon(true);
                f.start();
            }
            if (args.length > 4 && args[4].equals("closekb")) hideKeyboard(true);
            BufferedReader in = new BufferedReader(new InputStreamReader(System.in));
            String line;
            while ((line = in.readLine()) != null) {
                lastInput = SystemClock.uptimeMillis();
                line = line.trim();
                if (line.equals("quit")) break;
                if (line.equals("quit stay")) { stay = true; break; }
                if (line.equals("kb hide")) hideKeyboard(true);
                if (line.equals("kb show")) hideKeyboard(false);
                if (line.equals("locate")) out.println("LOCATE " + java.util.Arrays.toString(findGrid()));
                if (line.startsWith("pattern ")) {
                    try { out.println("RESULT " + drawPattern(line.substring(8).trim().split(" "))); }
                    catch (Throwable e) { out.println("ERR pattern " + e.getClass().getSimpleName()); out.println("RESULT NOGRID"); }
                }
            }
        } catch (Throwable e) {
            out.println("ERR " + e.getClass().getSimpleName() + ": " + e.getMessage());
        } finally {
            stop = true;
            new File(DUMP).delete();
            if (big || both) try {
                // Going straight from the big screen to closed counts as folding the
                // phone, which puts it to sleep and locks it. By way of "tent" (only the
                // small screen on) it stays awake.
                if (stay) { run("cmd", "device_state", "state", "1"); SystemClock.sleep(700); }
                run("cmd", "device_state", "state", "reset");
            } catch (Throwable e) { }
            out.println("BYE");
            out.flush();
        }
        System.exit(0);
    }

    // adbd kills this process outright when the connection is cut, so the undo has
    // to live in its own detached process. [S] keeps pgrep from matching itself.
    private static void startWatchdog() throws Exception {
        String sh = "sleep 2; while pgrep -f '[S]creenHold b' >/dev/null; do sleep 1; done; cmd device_state state reset; rm -f " + DUMP;
        run("sh", "-c", "setsid sh -c \"" + sh + "\" </dev/null >/dev/null 2>&1 &");
    }

    private static Object service(String name, String iface) throws Exception {
        IBinder b = (IBinder) Class.forName("android.os.ServiceManager").getMethod("getService", String.class).invoke(null, name);
        return Class.forName(iface + "$Stub").getMethod("asInterface", IBinder.class).invoke(null, b);
    }

    private static Method find(Object o, String name, int params) {
        for (Method m : o.getClass().getMethods())
            if (m.getName().equals(name) && m.getParameterTypes().length == params) { m.setAccessible(true); return m; }
        return null;
    }

    private static void setup() throws Exception {
        Class<?> c;
        try { c = Class.forName("android.hardware.input.InputManagerGlobal"); }
        catch (ClassNotFoundException e) { c = Class.forName("android.hardware.input.InputManager"); }
        Method gi = c.getDeclaredMethod("getInstance");
        gi.setAccessible(true);
        im = gi.invoke(null);
        inject = c.getDeclaredMethod("injectInputEvent", InputEvent.class, int.class);
        inject.setAccessible(true);
        setDisplay = InputEvent.class.getMethod("setDisplayId", int.class);
        power = service("power", "android.os.IPowerManager");
        userActivity = find(power, "userActivity", 4);
        isInteractive = find(power, "isInteractive", 0);
        wm = service("window", "android.view.IWindowManager");
        isKeyguardLocked = find(wm, "isKeyguardLocked", 0);
    }

    private static boolean locked() throws Exception { return Boolean.TRUE.equals(isKeyguardLocked.invoke(wm)); }
    private static boolean awake() throws Exception { return Boolean.TRUE.equals(isInteractive.invoke(power)); }

    // The lock screen has its own 3 second timeout, so signal once a second.
    private static void watch(boolean keepAwake) {
        long wakeUntil = SystemClock.uptimeMillis() + 8000;
        Boolean last = null;
        while (!stop) {
            // The PC pings every few seconds. Silence means Wi-Fi dropped without
            // closing the connection; quit so the phone doesn't stay lit.
            if (SystemClock.uptimeMillis() - lastInput > 20000) Runtime.getRuntime().halt(3);
            if (!keepAwake) { SystemClock.sleep(1000); continue; }
            try {
                // Only force the screen on while the viewer is starting; later the
                // user may turn it off on purpose (right-click wakes it again).
                if (!awake()) { if (SystemClock.uptimeMillis() < wakeUntil) wake(); }
                else if (userActivity != null) userActivity.invoke(power, display, SystemClock.uptimeMillis(), 0, 0);
                boolean now = locked();
                if (last == null || now != last) {
                    last = now;
                    String type = now ? credentialType() : "";
                    out.println(now ? "LOCKED " + type : "UNLOCKED");
                    if (type.equals("PATTERN")) prepare();
                }
                // Locking or sleeping cancels this mode, so keep checking.
                if (both) {
                    setState(run("cmd", "device_state", "print-state").trim());
                    if (!now && awake() && !state.equals("4") && !stop) {
                        setState("4"); // first, so the small screen's copy is in place
                        SystemClock.sleep(300);
                        run("cmd", "device_state", "state", "4");
                        stateChanged = SystemClock.uptimeMillis();
                        out.println("BOTH");
                    }
                }
            } catch (Throwable e) {
                out.println("ERR watch " + e.getClass().getSimpleName() + ": " + e.getMessage());
                return;
            }
            SystemClock.sleep(1000);
        }
    }

    private static void hideKeyboard(boolean on) {
        hideKeyboard = on;
        if (!on || keyboard != null) return;
        keyboard = new Thread(new Runnable() { public void run() { closeKeyboard(); } });
        keyboard.setDaemon(true);
        keyboard.start();
    }

    // Closes the device's own keyboard whenever it opens. Samsung phones have a command
    // for that; after Android's hideSoftInputFromServerForTest the keyboard comes straight
    // back. Elsewhere Back closes it, pressed only while the keyboard is showing, since
    // Back would otherwise leave the page.
    private static void closeKeyboard() {
        try {
            IBinder binder = (IBinder) Class.forName("android.os.ServiceManager").getMethod("getService", String.class).invoke(null, "input_method");
            Object ime = service("input_method", "com.android.internal.view.IInputMethodManager");
            Method shown = find(ime, "isInputMethodShown", 0), hide = find(ime, "forceHideSoftInput", 0);
            boolean direct = shown != null && hide != null, told = false;
            int tries = 0;
            while (!stop) {
                boolean up = hideKeyboard && (direct ? Boolean.TRUE.equals(shown.invoke(ime)) : keyboardShown(binder));
                if (up && !direct) { // let it finish opening, or Back could miss it
                    SystemClock.sleep(120);
                    up = hideKeyboard && keyboardShown(binder);
                }
                if (up && !locked()) {
                    if (direct) hide.invoke(ime);
                    else {
                        key(KeyEvent.KEYCODE_BACK);
                        for (int i = 0; i < 20 && keyboardShown(binder); i++) SystemClock.sleep(50);
                    }
                    if (!told) { told = true; out.println("KB-CLOSED"); }
                    // An app may insist on its keyboard: don't fight it flat out.
                    SystemClock.sleep(++tries < 10 ? 40 : 1000);
                } else {
                    tries = 0;
                    SystemClock.sleep(direct ? 40 : 100);
                }
            }
        } catch (Throwable e) {
            if (e.getCause() != null) e = e.getCause();
            out.println("ERR keyboard: " + e.getClass().getSimpleName() + ": " + e.getMessage());
        }
    }

    // What "dumpsys input_method" says, without starting a program each time.
    private static boolean keyboardShown(IBinder binder) throws Exception {
        android.os.ParcelFileDescriptor[] pipe = android.os.ParcelFileDescriptor.createPipe();
        InputStream in = new android.os.ParcelFileDescriptor.AutoCloseInputStream(pipe[0]);
        try {
            try { binder.dumpAsync(pipe[1].getFileDescriptor(), new String[0]); } finally { pipe[1].close(); }
            return readAll(in).contains("mInputShown=true");
        } finally { in.close(); }
    }

    private static void setState(String s) {
        if (s.equals(state)) return;
        state = s;
        stateChanged = SystemClock.uptimeMillis();
    }

    // With both screens lit, the phone sends the big screen to a viewer that asked
    // for the small one. So lay a live copy of the small screen over what the viewer
    // (scrcpy's virtual display) shows. Touches land on the copy, and so on the small
    // screen. The phone drops the copy by itself when this process ends.
    private static void followViewer() {
        try {
            Class<?> dmg = Class.forName("android.hardware.display.DisplayManagerGlobal");
            Object dm = dmg.getMethod("getInstance").invoke(null);
            Method ids = dmg.getMethod("getDisplayIds"), info = dmg.getMethod("getDisplayInfo", int.class);
            Object copy = null;
            int on = -1, renewed = 0;
            long seen = 0;
            while (!stop) {
                int viewer = -1;
                float sx = 1, sy = 1;
                // In any other state the viewer already gets the right screen.
                if (state.equals("4")) {
                    Object small = info.invoke(dm, 1);
                    for (int id : (int[]) ids.invoke(dm)) {
                        Object i = id > 1 ? info.invoke(dm, id) : null;
                        if (i == null || small == null || !"scrcpy".equals(field(i, "name"))) continue;
                        viewer = id;
                        sx = (Integer) field(i, "logicalWidth") / (float) (Integer) field(small, "logicalWidth");
                        sy = (Integer) field(i, "logicalHeight") / (float) (Integer) field(small, "logicalHeight");
                    }
                }
                // The small screen restarts during a change, so renew the copy as it settles.
                if (seen != stateChanged) { seen = stateChanged; renewed = 0; }
                long since = SystemClock.uptimeMillis() - seen;
                boolean renew = renewed < 3 && since > new int[] { 300, 1000, 2500 }[renewed];
                if (viewer != on || (renew && viewer >= 0)) {
                    Object old = copy;
                    copy = viewer >= 0 ? copySmallScreen(viewer, sx, sy) : null;
                    if (old != null) removeLayer(old);
                    if (viewer != on && viewer >= 0) out.println("SMALL " + viewer);
                    on = viewer;
                }
                if (renew) renewed++;
                SystemClock.sleep(100);
            }
        } catch (Throwable e) {
            if (e.getCause() != null) e = e.getCause();
            out.println("ERR small screen picture: " + e.getClass().getSimpleName() + ": " + e.getMessage());
        }
    }

    private static Object field(Object o, String name) throws Exception { return o.getClass().getField(name).get(o); }

    private static Object copySmallScreen(int viewer, float sx, float sy) throws Exception {
        Class<?> sc = Class.forName("android.view.SurfaceControl");
        Class<?> tc = Class.forName("android.view.SurfaceControl$Transaction");
        Class<?> bc = Class.forName("android.view.SurfaceControl$Builder");
        java.lang.reflect.Constructor<?> make = sc.getDeclaredConstructor();
        make.setAccessible(true);
        Object mirror = make.newInstance();
        if (!Boolean.TRUE.equals(find(wm, "mirrorDisplay", 2).invoke(wm, 1, mirror))) throw new IllegalStateException("not available");
        Object b = bc.getConstructor().newInstance();
        bc.getMethod("setName", String.class).invoke(b, "adb-remote-small");
        bc.getMethod("setContainerLayer").invoke(b);
        Object root = bc.getMethod("build").invoke(b);
        Object t = tc.getConstructor().newInstance();
        tc.getMethod("reparent", sc, sc).invoke(t, mirror, root);
        tc.getMethod("show", sc).invoke(t, mirror);
        tc.getMethod("setLayerStack", sc, int.class).invoke(t, root, viewer);
        tc.getMethod("setLayer", sc, int.class).invoke(t, root, 2000000000);
        tc.getMethod("setMatrix", sc, float.class, float.class, float.class, float.class).invoke(t, root, sx, 0f, 0f, sy);
        tc.getMethod("show", sc).invoke(t, root);
        tc.getMethod("apply").invoke(t);
        sc.getMethod("release").invoke(mirror);
        return root;
    }

    private static void removeLayer(Object root) throws Exception {
        Class<?> sc = root.getClass(), tc = Class.forName("android.view.SurfaceControl$Transaction");
        Object t = tc.getConstructor().newInstance();
        tc.getMethod("remove", sc).invoke(t, root);
        tc.getMethod("apply").invoke(t);
    }

    private static String credentialType() throws Exception {
        Matcher m = Pattern.compile("CredentialType: (\\w+)").matcher(run("dumpsys", "lock_settings"));
        return m.find() ? m.group(1) : "UNKNOWN";
    }

    private static void wake() throws Exception { key(KeyEvent.KEYCODE_WAKEUP); }
    private static void key(int code) throws Exception {
        long now = SystemClock.uptimeMillis();
        inject.invoke(im, new KeyEvent(now, now, KeyEvent.ACTION_DOWN, code, 0, 0, -1, 0, 0, InputDevice.SOURCE_KEYBOARD), 0);
        inject.invoke(im, new KeyEvent(now, now, KeyEvent.ACTION_UP, code, 0, 0, -1, 0, 0, InputDevice.SOURCE_KEYBOARD), 0);
    }

    private static void touch(long down, int action, float x, float y) throws Exception {
        MotionEvent e = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, x, y, 1f, 1f, 0, 1f, 1f, 0, 0);
        e.setSource(InputDevice.SOURCE_TOUCHSCREEN);
        setDisplay.invoke(e, display);
        inject.invoke(im, e, 2); // wait until handled, so dots arrive in order
        e.recycle();
    }

    private static void swipeUp() throws Exception {
        float x = width / 2f, y0 = height * 0.82f, y1 = height * 0.2f;
        long down = SystemClock.uptimeMillis();
        touch(down, MotionEvent.ACTION_DOWN, x, y0);
        for (int i = 1; i <= 16; i++) {
            SystemClock.sleep(14);
            touch(down, MotionEvent.ACTION_MOVE, x, y0 + (y1 - y0) * i / 16f);
        }
        touch(down, MotionEvent.ACTION_UP, x, y1);
    }

    // Where the pattern grid is on our display right now, or null if not showing.
    private static int[] grid() throws Exception {
        new File(DUMP).delete();
        run("uiautomator", "dump", "--windows", DUMP);
        String xml;
        try { InputStream s = new FileInputStream(DUMP); try { xml = readAll(s); } finally { s.close(); } }
        catch (java.io.FileNotFoundException e) { return null; }
        new File(DUMP).delete();
        int from = xml.indexOf("<display id=\"" + display + "\"");
        if (from < 0) return null;
        int to = xml.indexOf("<display id=", from + 5);
        if (to < 0) to = xml.length();
        Matcher m = Pattern.compile("id/(?:lock_pattern_view|lockPatternView)\"[^>]*bounds=\"\\[(\\d+),(\\d+)\\]\\[(\\d+),(\\d+)\\]\"")
                .matcher(xml.substring(from, to));
        if (!m.find()) return null;
        int[] r = new int[4];
        for (int i = 0; i < 4; i++) r[i] = Integer.parseInt(m.group(i + 1));
        return r;
    }

    // The window with focus, e.g. "Bouncer" (big screen) or "CoverBouncer" (small).
    private static String focused() throws Exception {
        Matcher m = Pattern.compile("mCurrentFocus=Window\\{\\S+ \\S+ ([^}\\s]+)").matcher(run("dumpsys", "window"));
        return m.find() ? m.group(1) : "";
    }
    private static boolean bouncer() throws Exception { return focused().endsWith("Bouncer"); }

    // Reading the screen takes over 2 s, so do it while the user is still drawing.
    private static void prepare() {
        Thread t = new Thread(new Runnable() { public void run() {
            try { findGrid(); } catch (Throwable e) { } // drawPattern looks again itself
        } });
        t.setDaemon(true);
        t.start();
    }

    // Brings up the pattern grid if needed. Null if it can't be found.
    private static synchronized int[] findGrid() throws Exception {
        if (!locked()) return null;
        if (!awake()) { wake(); SystemClock.sleep(600); }
        if (known != null) {
            if (bouncer() || swipeToBouncer()) return known;
            if (!locked()) return null;
        }
        // A phone changing screens needs a moment before its lock screen is there.
        String f = focused();
        for (int i = 0; i < 40 && f.equals(display == 0 ? "SubScreenLockWindow" : "NotificationShade"); i++) {
            SystemClock.sleep(75);
            f = focused();
        }
        // Never swipe blind: a swipe across a visible grid can count as a try.
        // These two Samsung windows never contain the grid, so skip the slow look.
        boolean hidden = f.equals("SubScreenLockWindow")
                || f.equals("NotificationShade") && "samsung".equalsIgnoreCase(android.os.Build.MANUFACTURER);
        int[] g = hidden ? null : grid();
        for (int i = 0; g == null && i < 3; i++) {
            if (!awake()) { wake(); SystemClock.sleep(600); }
            boolean up = swipeToBouncer();
            if (!locked()) return null; // the swipe alone was enough (e.g. Smart Lock)
            if (up || !hidden) g = grid();
        }
        known = g != null && bouncer() ? g : null;
        return g;
    }

    private static boolean swipeToBouncer() throws Exception {
        swipeUp();
        for (int i = 0; i < 12; i++) {
            if (bouncer()) { SystemClock.sleep(300); return true; } // let it finish sliding in
            SystemClock.sleep(50);
        }
        return false;
    }
    private static synchronized String drawPattern(String[] dots) throws Exception {
        if (!locked()) return "OK";
        if (dots.length < 4) return "NOGRID";
        int[] g = findGrid();
        if (g == null) return locked() ? "NOGRID" : "OK";
        long down = SystemClock.uptimeMillis();
        float x = 0, y = 0;
        for (int i = 0; i < dots.length; i++) {
            int d = Integer.parseInt(dots[i]);
            x = g[0] + (g[2] - g[0]) * (2 * (d % 3) + 1) / 6f;
            y = g[1] + (g[3] - g[1]) * (2 * (d / 3) + 1) / 6f;
            touch(down, i == 0 ? MotionEvent.ACTION_DOWN : MotionEvent.ACTION_MOVE, x, y);
            SystemClock.sleep(25);
        }
        touch(down, MotionEvent.ACTION_UP, x, y);
        for (int i = 0; i < 50; i++) { SystemClock.sleep(50); if (!locked()) return "OK"; }
        known = null; // the error message can move the grid
        prepare();
        return "LOCKED";
    }

    private static String readAll(InputStream s) throws Exception {
        java.io.ByteArrayOutputStream b = new java.io.ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = s.read(buf)) > 0) b.write(buf, 0, n);
        return b.toString("UTF-8");
    }

    private static String run(String... cmd) throws Exception {
        Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
        p.getOutputStream().close();
        String s = readAll(p.getInputStream());
        p.waitFor();
        return s;
    }
}
