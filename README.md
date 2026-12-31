# ADB Remote

A Windows remote control and screen viewer for Android TVs, phones and other Android devices. It uses `adb` for the remote and `scrcpy` for the screen.

**Version 1.3.0**

![ADB Remote handheld remote](docs/remote.png)

![ADB Remote settings window](docs/settings.png)

## What it does

- A small on-screen remote with D-pad, volume, media, Back, Home and Menu buttons
- Shows the device's screen on your PC, with mouse and keyboard control and optional sound
- Keeps several devices, each with its own settings and presets
- Pairs with Android 11+ devices by QR code or 6-digit code
- Hides the device's on-screen keyboard while you type on the PC
- Handles both screens and the pattern lock on a Galaxy Z Flip 5

## Requirements

- Windows 10 or 11 (Windows PowerShell 5.1, which is included)
- An Android device with USB debugging, Network debugging or Wireless debugging turned on
- Android 11 or newer for wireless pairing

## Install

1. Download `ADB-Remote-1.3.0.zip` from the [Releases page](https://github.com/carrmic/adb-remote/releases/latest) and extract it.
2. Run `Setup.bat`.

Setup copies the app to `%LOCALAPPDATA%\Programs\ADB Remote`, downloads ADB (from Google) and the latest scrcpy (from its official GitHub releases, checked against its published SHA256), adds Desktop and Start Menu shortcuts, and opens the app. To update, run the new version's `Setup.bat`; your devices and presets are kept.

| Setup option | What it does |
|---|---|
| `Setup.bat -NoLaunch` | Install without opening the app |
| `Setup.bat -SkipTools` | Don't download ADB and scrcpy |
| `Setup.bat -AllUsers` | Install for all users (needs administrator rights) |
| `Setup.bat -ImportDataFrom "C:\old\folder"` | Bring in `devices.json`, `presets.json` and `settings.json` from another copy |

To remove it, use **Uninstall ADB Remote** in the Start Menu.

**Without installing:** run `launch.vbs` from the extracted folder. Your devices and settings are then kept in that folder.

## Set up a device

1. Open ADB Remote and click the small **...** handle at the bottom of the remote to open the settings window.
2. Click **Add device** and give it a name.
3. Enter its address, or pair it:
   - **Android TV with Network debugging** (such as NVIDIA Shield): enter its IP address with port 5555, such as `192.168.1.50:5555`.
   - **Phone or tablet with Wireless debugging:** click **Pair...**, then see below.
4. Click **Connect**. If the device asks to allow debugging, accept it on the device.
5. Click **Screen** to see its screen.

### Pairing by Wireless debugging

On the device, open **Developer options > Wireless debugging**, then either:

- **QR code:** choose **Pair device with QR code** on the device, click **Pair with QR code** in ADB Remote, and scan the code.
- **6-digit code:** choose **Pair device with pairing code**, then enter the IP address, pairing port and code shown.

The address is filled in for you. The port can change later; **Find port** looks it up again.

## The remote

| Control | What it does |
|---|---|
| **Status light** (top left) | Opens or closes the screen viewer, connecting first if needed |
| **Device name** (top) | Click to switch devices |
| **D-pad and OK** | Move and select. Hold an arrow to repeat |
| **Menu** (three lines) | Menu key. On a Shield whose Menu button is set to open an app, opens that app |
| **+ / -** | Volume. Hold to repeat |
| **Back** | Back |
| **Home** | Home. Click twice quickly for recent apps |
| **Previous, Play/Pause, Next** | Media controls |
| **Switch** (bottom left) | Keeps the remote on top of other windows |
| **Status text** (bottom right) | Shows what the remote is doing. Click to cancel waiting button presses |
| **...** (bottom) | Opens or closes the settings window |

Drag the remote's edges to resize it. It remembers its size and position. Closing the remote closes the app.

### Right-click menu

| Item | What it does |
|---|---|
| **Screen Viewer** | Opens or closes the viewer |
| **Big screen / Small screen** | Galaxy Z Flip 5 only: opens or switches to that screen. Pick the checked one to close the viewer |
| **On-screen keyboard** | Lets the device's own keyboard show, or hides it. Shown while the viewer is open |
| **Disconnect ADB** | Ends the connection and closes the viewer |
| **Default size** | Returns the remote to 244x392 |

## The settings window

### Main buttons

| Button | What it does |
|---|---|
| **Connect** | Connects to the selected device. Shows **Connected** once connected, or **Apply settings** if you changed settings while the viewer is open; that reopens the viewer with the new settings |
| **Stop** | Disconnects the device and closes its viewer |
| **Screen** | Opens or closes the viewer |
| **Default size** | Returns the remote to its normal size |
| **Add device / Remove** | Adds a device, or removes one along with its presets |
| **Pair...** | Pairs a device that uses Wireless debugging |
| **ADB + scrcpy...** | Shows, installs or reinstalls the tools the app uses, or picks your own copy |
| **Show log / Clear log** | Shows or empties the log of what the app did |

### App options

| Option | What it does |
|---|---|
| **Fast Remote** | Makes button presses quicker with a tiny helper that runs on the device while the remote is open, then is deleted. Unchecked, the remote uses standard ADB key presses |
| **Stay connected** | Keeps the ADB connection when you close the app, so it opens faster next time |

### Device settings

| Setting | What it does |
|---|---|
| **Name** | The name shown in the list and on the remote |
| **Address (IP:port)** | Where to find the device. **Find port** looks up its current Wireless debugging port |
| **Audio** | **Off:** no sound on the PC. **AAC:** the sound plays on the PC. **AAC (duplicate):** it plays on both (Android 13+; some apps block this) |
| **Audio buffer (ms)** | Raise it if sound breaks up; lower it for less delay |
| **Video codec** | **Auto** suits most devices. **H.264** is the most compatible. **H.265** can look better at the same bitrate, if the device supports it |
| **Max size** | Limits the longer side of the picture, in pixels. 0 = the device's own size. Lower is lighter on a slow connection |
| **FPS** | Limits frames per second. 0 = no limit |
| **Video bitrate** | Picture quality against network use. The default is 8M |
| **Weak link** | For poor Wi-Fi: halves the bitrate and uses H.264 |
| **Use blank keyboard method** | Another way to hide the device's keyboard; see below |
| **Extra scrcpy args** | Any other [scrcpy options](https://github.com/Genymobile/scrcpy), such as `--no-control` |

### Presets

A preset saves a device's audio, video, keyboard method and extra settings under a name, so you can switch between, say, a sharp picture at home and a light one on slow Wi-Fi.

- Pick a preset from the list to use it.
- The buttons beside it **save**, **edit** and **delete** presets.
- Every device has a **(default)** preset, which can't be deleted.
- **(Unsaved settings)** means your current settings don't match the preset. Save them to keep them as one.

## The screen viewer

Click and type in the viewer to control the device. Right-click is Back. Other shortcuts are listed in the [scrcpy documentation](https://github.com/Genymobile/scrcpy/blob/master/doc/shortcuts.md). Each device has its own viewer, and several can be open at once.

### Hiding the device's keyboard

The **keyboard button** in the viewer's title bar hides the device's on-screen keyboard so you can type on your PC, or lets it show again. Each device remembers your choice; presets don't change it.

- **Normally,** the keyboard is closed as soon as it opens. It may flash for a moment. Nothing is installed.
- **Use blank keyboard method** switches to a keyboard that shows nothing, then back to yours afterward, so there is no flash. The first time, it installs a small app, **ADB Remote Blank Keyboard**, which has no icon and no permissions. If the PC disconnects, your keyboard comes back after about 15 seconds. It can't be used on the small screen of a closed Flip.

### Galaxy Z Flip 5

- Opening the viewer asks for the **Big screen** or **Small screen**, whether the phone is open or closed.
- The phone stays awake while you view it, and goes back to normal when the viewer closes or the connection is lost.
- Android hides the unlock pattern from screen viewers, so a small **pattern pad** opens when the phone is locked with one. Draw the pattern, or click the dots and press **OK**. It is sent straight to the phone and never saved.

Other folding phones have not been tested.

## If something doesn't work

- **Won't connect:** check that debugging is on and that the PC and device are on the same network. For Wireless debugging, click **Find port**.
- **"ADB/scrcpy not found":** click **ADB + scrcpy...**, then **Install**.
- **Picture stutters:** check **Weak link**, or lower Max size, FPS or bitrate.
- **Sound breaks up:** raise **Audio buffer**.
- **Black picture in some apps:** the app blocks screen capture, as many streaming apps do.
- **Anything else:** click **Show log** to see what happened.

## Privacy

There is no tracking. The app talks only to your devices, and goes online only to download ADB and scrcpy. Installed copies keep your settings in `%APPDATA%\ADB Remote`.

## For developers

| Path | What it is |
|---|---|
| `ADB Remote.ps1` | The app |
| `launch.vbs` | Starts it without a console window |
| `Setup.bat`, `installer/` | Installer and uninstaller |
| `helper/AtRemote.java`, `at-remote.dex` | Fast Remote helper |
| `helper/ScreenHold.java`, `screen-hold.dex` | Viewer helper: keyboard closing, staying awake, fold state and pattern unlock |
| `helper/blank-keyboard/`, `blank-keyboard.apk` | The blank keyboard app |
| `lib/QRCoder.dll` | Draws QR codes (MIT; see `lib/QRCoder.LICENSE.txt`) |

The built helpers are included. If you change their Java code, rebuild them with Android Studio installed:

```powershell
powershell -ExecutionPolicy Bypass -File helper\Build-Helper.ps1
```

`helper/blank-keyboard/Build.ps1` rebuilds the blank keyboard app.
