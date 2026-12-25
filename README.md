# ADB Remote

A Windows desktop remote control and screen-mirroring front end for Android devices, built with PowerShell WinForms and powered by `adb` and `scrcpy`.

**Version 1.2.0**

## Screenshots

![ADB Remote handheld remote](docs/remote.png)

![ADB Remote settings window](docs/settings.png)

## Features

- Compact, resizable, always-on-top handheld remote: D-pad, OK, Back, Home (double-press for recent apps), Menu, volume rocker with press-and-hold repeat, media controls, status LED, and On top toggle. Opens at 244x392, can be resized down to 180x288, remembers its size/position, and can be reset with the small **Default size** button in settings or **Default size (244x392)** by right-clicking the remote.
- Screen mirroring via `scrcpy` with per-device video codec, max size, FPS, bitrate, audio mode, audio buffer, weak-link mode, and extra args.
- Compact dark graphite settings window with a sidebar device list and options, two-column device form, iconized preset buttons, Connected Device Info box, and an expandable full-width log below it.
- Per-device presets with a locked `(default)` preset, automatic apply on device switch/connect, and unsaved-settings detection.
- Multiple devices at once: each device keeps its own ADB connection and viewing session.
- Wireless debugging support: Pair and Find port helpers for Android 11+ TLS/mDNS debugging, plus direct `IP:port` connections.
- Fast Remote helper: a tiny on-device key injector pushed only while the remote is open, stopped and removed when the remote closes.
- Play/Pause button with a combined play/pause icon that sends the standard media play/pause key.
- Connection info strip in the settings window showing device model, Android version, native resolution/aspect ratio, stream size, codec, bitrate, and audio.
- Shield-friendly conveniences: double-press Home opens recent apps; if Shield's custom Menu button is configured to start an app (for example VPN Key for Windscribe), the remote Menu button triggers the same app action.
- Installer downloads official Android platform-tools and the latest `scrcpy` release (SHA256 verified), installs into `%LOCALAPPDATA%\Programs\ADB Remote`, and creates Desktop/Start Menu shortcuts plus an uninstaller.

## Requirements

- Windows 10 or 11 with Windows PowerShell 5.1.
- Android device(s) with USB debugging or wireless debugging enabled.
- Android 11+ on the device for wireless debugging pairing.

## Install

1. Download or clone this repository.
2. Run `Setup.bat`.

The installer:

- Copies ADB Remote to `%LOCALAPPDATA%\Programs\ADB Remote` (or `Program Files` with `-AllUsers`).
- Downloads Android platform-tools and the latest `scrcpy` release from their official sources into `%LOCALAPPDATA%\ADB Remote\tools`.
- Creates Desktop and Start Menu shortcuts and an uninstall entry.
- Launches ADB Remote when finished.

Useful Setup options (passed through to the installer):

- `Setup.bat -NoLaunch` — install without launching.
- `Setup.bat -SkipTools` — skip downloading ADB/scrcpy.
- `Setup.bat -AllUsers` — install for all users (requires elevation).
- `Setup.bat -ImportDataFrom "C:\path\to\old\folder"` — import existing `devices.json`, `presets.json`, and `settings.json`.

### Portable use

You can also run directly from the project folder without installing:

```powershell
wscript launch.vbs
```

or:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -STA -File "ADB Remote.ps1"
```

In portable mode, `devices.json`, `presets.json`, and `settings.json` are kept next to the script and are excluded from git. Installed builds keep user data in `%APPDATA%\ADB Remote`.

## Getting started

1. Start ADB Remote. The handheld remote window opens; click the small handle at its bottom to open the settings window.
2. Click **Add device**, then enter a name and connection address.
   - For Android 11+ wireless debugging, use **Pair...** and **Find port** to resolve the TLS port.
   - For USB or already-enabled TCP/IP ADB, enter the address directly (`IP:port`).
3. Select the device, click **Connected/Connect**, and adjust settings or presets as needed.
4. Click **Screen** to start `scrcpy` mirroring for the selected device.
5. Use the remote's title to switch devices; each device can be connected and viewed independently.

## Project layout

- `ADB Remote.ps1` — main application: WinForms settings window, custom-drawn remote control, ADB/scrcpy session management.
- `launch.vbs` — starts the app with no console window.
- `Setup.bat`, `installer/Install-ADBRemote.ps1`, `installer/Uninstall-ADBRemote.ps1` — installer and uninstaller.
- `helper/AtRemote.java`, `helper/at-remote.dex`, `helper/Build-Helper.ps1` — fast on-device key helper source, compiled DEX, and rebuild script.
- `icons/` — application icons.
- `devices.json`, `presets.json`, `settings.json` — created locally at runtime; not tracked in git.

## Rebuilding the fast helper

`helper/at-remote.dex` is included so no Android build tools are needed just to run the app. If you change `helper/AtRemote.java`, rebuild the DEX with:

```powershell
powershell -ExecutionPolicy Bypass -File helper\Build-Helper.ps1
```

The script currently expects the Android Studio JDK at `C:\Program Files\Android\Android Studio\jbr\bin\javac.exe`, Android SDK platform `android-33`, and build-tools `34.0.0`; adjust the paths in `Build-Helper.ps1` for your machine.

## Notes and limitations

- Audio duplication (`Audio: Duplicate`) requires Android 13+ playback capture support; some apps opt out of playback capture or protect content.
- `scrcpy` audio options and wireless debugging behavior vary by device and Android version.
- No telemetry or network services are used beyond local ADB connections and the installer's official downloads.
