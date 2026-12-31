# ADB Remote - WinForms frontend for adb + scrcpy
# Saved devices live in devices.json next to this script.

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# Give this process its own taskbar identity so Windows groups its windows under
# the ADB Remote shortcut (same AppID, toolbox icon) instead of the default
# PowerShell icon. Must run before any window is created.
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ToolboxAppId {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appID);
}
'@
[void][ToolboxAppId]::SetCurrentProcessExplicitAppUserModelID('ClaudeGeneral.ADBRemote')

# ADB and scrcpy paths are resolved by Initialize-Tooling after settings load.
$script:ScrcpyDir  = ''
$script:AdbExe     = ''
$script:ScrcpyExe  = ''
$script:AdbPathSaved = ''
$script:ScrcpyDirSaved = ''
$script:ToolPromptTimer = $null
$script:ScriptDir  = $PSScriptRoot
if (-not $script:ScriptDir) { $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:IconDir    = Join-Path $script:ScriptDir 'icons'
$script:HelperDex  = Join-Path $script:ScriptDir 'helper\at-remote.dex'
$script:HoldDex    = Join-Path $script:ScriptDir 'helper\screen-hold.dex'
$script:QrLib      = Join-Path $script:ScriptDir 'lib\QRCoder.dll'
try { if (Test-Path -LiteralPath $script:QrLib) { Add-Type -Path $script:QrLib } } catch { }
# Installed copies (marked with a .installed file by the installer) keep user
# data in %APPDATA%\ADB Remote; the portable/dev folder keeps data next to the script.
$script:DataDir = $script:ScriptDir
$script:InstalledMode = $false
if (Test-Path -LiteralPath (Join-Path $script:ScriptDir '.installed')) {
    $script:InstalledMode = $true
    $script:DataDir = Join-Path $env:APPDATA 'ADB Remote'
    try { if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null } } catch { }
}
$script:DataFile   = Join-Path $script:DataDir 'devices.json'
$script:SettingsFile = Join-Path $script:DataDir 'settings.json'
$script:PresetsFile = Join-Path $script:DataDir 'presets.json'
$script:FastKeys   = $true
$script:LogExpanded = $false
$script:StayConnected = $true
$script:Exiting    = $false
$script:AppVersion = '1.3.0'
$script:RemoteDefaultW = 244
$script:RemoteDefaultH = 392
$script:RemoteMinW     = 180
$script:RemoteMinH     = 288
$script:RemoteW    = 0
$script:RemoteH    = 0
$script:RemoteX    = $null
$script:RemoteY    = $null

$script:Devices      = New-Object System.Collections.ArrayList
$script:Presets      = New-Object System.Collections.ArrayList
$script:CurrentIndex = -1
$script:Loading      = $false
$script:LoadingPresets = $false
$script:SelectedPresetName = ''
$script:AppliedSettingsKeys = @{}
$script:UiConnected = $false
$script:ScrcpySessions = New-Object System.Collections.ArrayList
$script:RemoteForm   = $null
$script:RemoteView   = $null
$script:RemoteHitHooks = $null

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Write-Log {
    param([string]$Text)
    if ($null -eq $Text) { return }
    $ts = Get-Date -Format 'HH:mm:ss'
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -eq '') { continue }
        $script:LogBox.AppendText("[$ts] $line`r`n")
    }
    $script:LogBox.SelectionStart = $script:LogBox.TextLength
    $script:LogBox.ScrollToCaret()
}

function Quote-Arg {
    param([string]$Arg)
    if ($Arg -match '^[A-Za-z0-9_./:=+\-]+$') { return $Arg }
    return '"' + ($Arg -replace '"', '\"') + '"'
}

function Invoke-Adb {
    param([string[]]$Arguments, [int]$TimeoutMs = 12000)
    if (-not (Test-Path -LiteralPath $script:AdbExe)) {
        return @{ exit = -2; text = 'adb.exe not found. Open ADB + scrcpy... in the settings window to install it.' }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:AdbExe
    $psi.Arguments = (($Arguments | ForEach-Object { Quote-Arg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutMs)) {
        try { $p.Kill() } catch { }
        return @{ exit = -1; text = "adb timed out after $TimeoutMs ms" }
    }
    $out = ''
    $err = ''
    try { $out = $outTask.Result } catch { }
    try { $err = $errTask.Result } catch { }
    $text = (($out + "`n" + $err) -replace "`r`n", "`n").Trim()
    return @{ exit = $p.ExitCode; text = $text }
}

function Get-HalfBitrate {
    param([string]$Bitrate)
    if ($Bitrate -match '^\s*(\d+(?:\.\d+)?)\s*([KkMmGg])?\s*$') {
        $val = [double]$matches[1]
        $unit = ''
        if ($matches[2]) { $unit = $matches[2].ToUpper() }
        $bps = $val
        if ($unit -eq 'K') { $bps = $val * 1000 }
        elseif ($unit -eq 'M') { $bps = $val * 1000000 }
        elseif ($unit -eq 'G') { $bps = $val * 1000000000 }
        $half = $bps / 2
        if ($half -ge 1000000 -and ($half % 1000000) -eq 0) { return ("{0}M" -f ($half / 1000000)) }
        if ($half -ge 1000) { return ("{0}K" -f [math]::Round($half / 1000)) }
        return [string][math]::Round($half)
    }
    return $Bitrate
}

function Get-ScrcpyOptions {
    param($Device)
    $opts = New-Object System.Collections.Generic.List[string]
    $weak = [bool]$Device.weak

    $codec = [string]$Device.codec
    if ($weak) { $codec = 'h264' }
    if ($codec -eq 'h264') { $opts.Add('--video-codec=h264') }
    elseif ($codec -eq 'h265') { $opts.Add('--video-codec=h265') }

    if ([int]$Device.maxsize -gt 0) {
        $opts.Add('-m')
        $opts.Add([string][int]$Device.maxsize)
    }
    if ([int]$Device.fps -gt 0) {
        $opts.Add('--max-fps')
        $opts.Add([string][int]$Device.fps)
    }

    $br = ([string]$Device.bitrate).Trim()
    if (-not $br) { $br = '8M' }
    if ($weak) { $br = Get-HalfBitrate $br }
    $opts.Add('--video-bit-rate')
    $opts.Add($br)

    switch ([string]$Device.audio) {
        'aac' {
            $opts.Add('--audio-codec=aac')
            $opts.Add('--audio-buffer')
            $opts.Add([string][int]$Device.buffer)
        }
        'dup' {
            $opts.Add('--audio-source=playback')
            $opts.Add('--audio-codec=aac')
            $opts.Add('--audio-buffer')
            $opts.Add([string][int]$Device.buffer)
            $opts.Add('--audio-dup')
        }
        default {
            $opts.Add('--no-audio')
        }
    }

    $extra = ([string]$Device.extra).Trim()
    if ($extra) {
        foreach ($m in [regex]::Matches($extra, '"([^"]*)"|(\S+)')) {
            if ($m.Groups[1].Success) { $opts.Add($m.Groups[1].Value) }
            else { $opts.Add($m.Groups[2].Value) }
        }
    }
    return $opts.ToArray()
}

function Read-ScrcpyLogChunk {
    param($Session)
    # Tails the log file a scrcpy session writes to and copies new lines into the log.
    try {
        if (-not $Session -or -not $Session.LogPath) { return }
        $path = [string]$Session.LogPath
        if (-not (Test-Path -LiteralPath $path)) { return }
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $len = [long]$fs.Length
            $pos = [long]$Session.LogPos
            if ($len -le $pos) { return }
            [void]$fs.Seek($pos, [System.IO.SeekOrigin]::Begin)
            $count = [int]($len - $pos)
            $buf = New-Object byte[] $count
            $read = $fs.Read($buf, 0, $count)
            if ($read -le 0) { return }
            $Session.LogPos = $pos + $read
            $text = [string]$Session.LogPartial + [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
            $parts = $text.Split("`n")
            $Session.LogPartial = $parts[$parts.Count - 1]
            $ansi = ([string][char]27) + '\[[0-9;]*[A-Za-z]'
            for ($i = 0; $i -lt $parts.Count - 1; $i++) {
                $line = $parts[$i].TrimEnd("`r")
                $line = $line -replace $ansi, ''
                if ($line -ne '') { Write-Log ('scrcpy: ' + $line) }
            }
        } finally {
            $fs.Close()
        }
    } catch { }
}

# ---------------------------------------------------------------------------
# Device storage
# ---------------------------------------------------------------------------

function Get-DefaultDevices {
    # Start with no saved devices so a fresh install never ships personal entries.
    return @()
}

function Normalize-Device {
    param($raw)
    $name = 'Device'
    if ($raw.name) { $name = [string]$raw.name }
    $address = ''
    if ($raw.address) { $address = [string]$raw.address }
    $codec = [string]$raw.codec
    if ($codec -notin @('auto', 'h264', 'h265')) { $codec = 'auto' }
    $audio = [string]$raw.audio
    if ($audio -notin @('off', 'aac', 'dup')) { $audio = 'off' }
    $maxsize = 0; try { $maxsize = [int]$raw.maxsize } catch { }
    $fps = 0; try { $fps = [int]$raw.fps } catch { }
    $buffer = 200; try { $buffer = [int]$raw.buffer } catch { }
    $bitrate = '8M'; if ($raw.bitrate) { $bitrate = ([string]$raw.bitrate).Trim() }; if (-not $bitrate) { $bitrate = '8M' }
    $extra = ''; if ($raw.extra) { $extra = [string]$raw.extra }
    $weak = $false; try { $weak = [bool]$raw.weak } catch { }
    # hidekb is where the keyboard button was left; it belongs to the device, not to presets.
    $hidekb = $false; try { $hidekb = [bool]$raw.hidekb } catch { }
    $blankkb = $false; try { $blankkb = [bool]$raw.blankkb } catch { }
    $activePreset = ''; if ($raw.activePreset) { $activePreset = ([string]$raw.activePreset).Trim() }
    $nativeWidth = 0; try { $nativeWidth = [int]$raw.nativeWidth } catch { }
    $nativeHeight = 0; try { $nativeHeight = [int]$raw.nativeHeight } catch { }
    if ($nativeWidth -lt 0) { $nativeWidth = 0 }
    if ($nativeHeight -lt 0) { $nativeHeight = 0 }
    $deviceModel = ''; if ($raw.deviceModel) { $deviceModel = ([string]$raw.deviceModel).Trim() }
    $deviceManufacturer = ''; if ($raw.deviceManufacturer) { $deviceManufacturer = ([string]$raw.deviceManufacturer).Trim() }
    $androidVersion = ''; if ($raw.androidVersion) { $androidVersion = ([string]$raw.androidVersion).Trim() }
    return [pscustomobject]@{
        name = $name; address = $address; codec = $codec; maxsize = $maxsize; fps = $fps;
        bitrate = $bitrate; audio = $audio; buffer = $buffer; weak = $weak; hidekb = $hidekb; blankkb = $blankkb; extra = $extra;
        activePreset = $activePreset; nativeWidth = $nativeWidth; nativeHeight = $nativeHeight;
        deviceModel = $deviceModel; deviceManufacturer = $deviceManufacturer; androidVersion = $androidVersion
    }
}

function Load-Devices {
    $list = @()
    if (Test-Path -LiteralPath $script:DataFile) {
        try {
            $json = Get-Content -LiteralPath $script:DataFile -Raw | ConvertFrom-Json
            foreach ($item in @($json)) { $list += (Normalize-Device $item) }
        } catch {
            $list = @()
        }
    }
    if ($list.Count -eq 0) { $list = Get-DefaultDevices }
    return $list
}

function Save-Devices {
    try {
        $json = ConvertTo-Json -InputObject @($script:Devices) -Depth 4
        Set-Content -LiteralPath $script:DataFile -Value $json -Encoding UTF8
    } catch {
        Write-Log ("Could not save devices: " + $_.Exception.Message)
    }
}

function Load-Settings {
    try {
        if (Test-Path -LiteralPath $script:SettingsFile) {
            $s = Get-Content -LiteralPath $script:SettingsFile -Raw | ConvertFrom-Json
            if ($null -ne $s.fastKeys) { $script:FastKeys = [bool]$s.fastKeys }
            if ($null -ne $s.logExpanded) { $script:LogExpanded = [bool]$s.logExpanded }
            if ($null -ne $s.stayConnected) { $script:StayConnected = [bool]$s.stayConnected }
            elseif ($null -ne $s.disconnectOnClose) { $script:StayConnected = -not [bool]$s.disconnectOnClose }
            if ($s.adbPath) { $script:AdbPathSaved = [string]$s.adbPath }
            if ($s.scrcpyDir) { $script:ScrcpyDirSaved = [string]$s.scrcpyDir }
            try { if ($null -ne $s.remoteWidth -and [int]$s.remoteWidth -gt 0) { $script:RemoteW = [int]$s.remoteWidth } } catch { }
            try { if ($null -ne $s.remoteHeight -and [int]$s.remoteHeight -gt 0) { $script:RemoteH = [int]$s.remoteHeight } } catch { }
            try {
                if ($null -ne $s.remoteLeft -and $null -ne $s.remoteTop) {
                    $script:RemoteX = [int]$s.remoteLeft
                    $script:RemoteY = [int]$s.remoteTop
                }
            } catch { }
        }
    } catch {
        $script:FastKeys = $true
    }
}

function Save-Settings {
    try {
        $obj = [ordered]@{ fastKeys = [bool]$script:FastKeys; logExpanded = [bool]$script:LogExpanded; stayConnected = [bool]$script:StayConnected }
        if ($script:AdbExe) { $obj.adbPath = [string]$script:AdbExe }
        if ($script:ScrcpyDir) { $obj.scrcpyDir = [string]$script:ScrcpyDir }
        if ($script:RemoteW -gt 0 -and $script:RemoteH -gt 0) {
            $obj.remoteWidth = [int]$script:RemoteW
            $obj.remoteHeight = [int]$script:RemoteH
        }
        if ($null -ne $script:RemoteX -and $null -ne $script:RemoteY) {
            $obj.remoteLeft = [int]$script:RemoteX
            $obj.remoteTop = [int]$script:RemoteY
        }
        Set-Content -LiteralPath $script:SettingsFile -Value ($obj | ConvertTo-Json -Depth 3) -Encoding UTF8
    } catch { }
}

# ---------------------------------------------------------------------------
# Presets data (stored in presets.json; there are no built-in presets)
# ---------------------------------------------------------------------------

function Normalize-Preset {
    param($raw)
    $name = ''
    if ($raw.name) { $name = ([string]$raw.name).Trim() }
    $audio = [string]$raw.audio
    if ($audio -notin @('off', 'aac', 'dup')) { $audio = 'off' }
    $codec = [string]$raw.codec
    if ($codec -notin @('auto', 'h264', 'h265')) { $codec = 'auto' }
    $maxsize = 0; try { $maxsize = [int]$raw.maxsize } catch { }
    if ($maxsize -lt 0) { $maxsize = 0 }
    if ($maxsize -gt 4096) { $maxsize = 4096 }
    $fps = 0; try { $fps = [int]$raw.fps } catch { }
    if ($fps -lt 0) { $fps = 0 }
    if ($fps -gt 240) { $fps = 240 }
    $buffer = 200; try { $buffer = [int]$raw.buffer } catch { }
    if ($buffer -lt 0) { $buffer = 0 }
    if ($buffer -gt 5000) { $buffer = 5000 }
    $bitrate = '8M'; if ($raw.bitrate) { $bitrate = ([string]$raw.bitrate).Trim() }; if (-not $bitrate) { $bitrate = '8M' }
    $extra = ''; if ($raw.extra) { $extra = [string]$raw.extra }
    $weak = $false; try { $weak = [bool]$raw.weak } catch { }
    $blankkb = $false; try { $blankkb = [bool]$raw.blankkb } catch { }
    $isDefault = $false; try { $isDefault = [bool]$raw.isDefault } catch { }
    $device = ''
    if ($raw.device) { $device = ([string]$raw.device).Trim() }
    if (-not $device) {
        # Legacy presets had no device; infer it from names like "Boombox: Quality".
        if ($name -match '^(.*?):\s') { $device = $Matches[1].Trim() }
        else { $device = $name }
    }
    return [pscustomobject]@{
        name = $name; device = $device; isDefault = $isDefault; audio = $audio; codec = $codec; maxsize = $maxsize; fps = $fps;
        bitrate = $bitrate; buffer = $buffer; weak = $weak; blankkb = $blankkb; extra = $extra
    }
}

function Load-Presets {
    $script:Presets.Clear()
    if (-not (Test-Path -LiteralPath $script:PresetsFile)) { return }
    try {
        $json = Get-Content -LiteralPath $script:PresetsFile -Raw | ConvertFrom-Json
        foreach ($item in @($json)) {
            if ($null -eq $item) { continue }
            $p = Normalize-Preset $item
            if ($p.name) { [void]$script:Presets.Add($p) }
        }
    } catch {
        $script:Presets.Clear()
    }
}

function Save-Presets {
    try {
        $arr = @()
        foreach ($p in $script:Presets) {
            $arr += [ordered]@{
                name = [string]$p.name; device = [string]$p.device; isDefault = [bool]$p.isDefault; audio = [string]$p.audio; codec = [string]$p.codec;
                maxsize = [int]$p.maxsize; fps = [int]$p.fps; bitrate = [string]$p.bitrate;
                buffer = [int]$p.buffer; weak = [bool]$p.weak; blankkb = [bool]$p.blankkb; extra = [string]$p.extra
            }
        }
        $json = ConvertTo-Json -InputObject @($arr) -Depth 4
        Set-Content -LiteralPath $script:PresetsFile -Value $json -Encoding UTF8
    } catch {
        Write-Log ("Could not save presets: " + $_.Exception.Message)
    }
}

function Find-PresetIndex {
    param([string]$Name, [string]$Device = '')
    $n = ([string]$Name).Trim()
    $dev = ([string]$Device).Trim()
    for ($i = 0; $i -lt $script:Presets.Count; $i++) {
        if (([string]$script:Presets[$i].name).Trim() -ine $n) { continue }
        if ($dev -and (([string]$script:Presets[$i].device).Trim() -ine $dev)) { continue }
        return $i
    }
    return -1
}

function Find-PresetByName {
    param([string]$Name, [string]$Device = '')
    $i = Find-PresetIndex $Name $Device
    if ($i -ge 0) { return $script:Presets[$i] }
    return $null
}

function Get-CurrentDeviceName {
    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        $n = ([string]$script:Devices[$script:CurrentIndex].name).Trim()
        if ($n) { return $n }
    }
    return ''
}

function Get-DefaultPresetForDevice {
    param([string]$DeviceName)
    $dev = ([string]$DeviceName).Trim()
    if (-not $dev) { return $null }
    for ($i = 0; $i -lt $script:Presets.Count; $i++) {
        $p = $script:Presets[$i]
        if (([string]$p.device).Trim() -ine $dev) { continue }
        if ([bool]$p.isDefault) { return $p }
    }
    $fallback = "$dev (default)"
    $idx = Find-PresetIndex $fallback $dev
    if ($idx -ge 0) { return $script:Presets[$idx] }
    return $null
}

function Ensure-DeviceDefaults {
    $changedP = $false
    $changedD = $false
    foreach ($d in $script:Devices) {
        $devName = ([string]$d.name).Trim()
        if (-not $devName) { continue }
        if (-not ($d.PSObject.Properties.Name -contains 'activePreset')) {
            $d | Add-Member -NotePropertyName activePreset -NotePropertyValue '' -Force
            $changedD = $true
        }
        $defaultPreset = Get-DefaultPresetForDevice $devName
        if ($defaultPreset) {
            if (-not [bool]$defaultPreset.isDefault) { $defaultPreset.isDefault = $true; $changedP = $true }
        }
        if (-not $defaultPreset) {
            $defaultName = "$devName (default)"
            $vals = [ordered]@{
                name = $defaultName; device = $devName; isDefault = $true
                audio = ([string]$d.audio); codec = ([string]$d.codec)
                maxsize = [int]$d.maxsize; fps = [int]$d.fps
                bitrate = $(if (([string]$d.bitrate).Trim()) { ([string]$d.bitrate).Trim() } else { '8M' })
                buffer = [int]$d.buffer; weak = [bool]$d.weak; blankkb = [bool]$d.blankkb; extra = ([string]$d.extra)
            }
            $defaultPreset = Normalize-Preset ([pscustomobject]$vals)
            [void]$script:Presets.Add($defaultPreset)
            $changedP = $true
        }
        $defName = [string]$defaultPreset.name
        $ap = ([string]$d.activePreset).Trim()
        $valid = $false
        if ($ap) {
            $p = Find-PresetByName $ap $devName
            if ($p) { $valid = $true }
        }
        if (-not $valid) {
            $d.activePreset = $defName
            $changedD = $true
        }
    }
    if ($changedP) { Save-Presets }
    if ($changedD) { Save-Devices }
}

# ---------------------------------------------------------------------------
# ADB and scrcpy tooling (official downloads, managed per-user install)
# ---------------------------------------------------------------------------

function Get-ManagedToolsRoot {
    return (Join-Path $env:LOCALAPPDATA 'ADB Remote\tools')
}

function Test-AdbPath {
    param([string]$Path)
    if (-not $Path) { return $false }
    $p = ([string]$Path).Trim()
    if (-not $p) { return $false }
    return (Test-Path -LiteralPath $p -PathType Leaf)
}

function Test-ScrcpyDir {
    param([string]$Dir)
    if (-not $Dir) { return $false }
    $d = ([string]$Dir).Trim()
    if (-not $d) { return $false }
    return (Test-Path -LiteralPath (Join-Path $d 'scrcpy.exe') -PathType Leaf)
}

function Test-ToolsDir {
    param([string]$Dir)
    if (-not $Dir) { return $false }
    $d = ([string]$Dir).Trim()
    if (-not $d) { return $false }
    return ((Test-Path -LiteralPath (Join-Path $d 'adb.exe') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $d 'scrcpy.exe') -PathType Leaf))
}

function Resolve-ToolingPaths {
    $adb = ''
    $scrcpyDir = ''
    if (Test-AdbPath $script:AdbPathSaved) { $adb = $script:AdbPathSaved }
    if (Test-ScrcpyDir $script:ScrcpyDirSaved) { $scrcpyDir = $script:ScrcpyDirSaved }
    $root = Get-ManagedToolsRoot
    if (-not $adb -and (Test-Path -LiteralPath $root)) {
        try {
            $pt = Get-ChildItem -LiteralPath $root -Directory -Filter 'platform-tools-*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'adb.exe' } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
            if ($pt) { $adb = [string]$pt }
        } catch { }
    }
    if (-not $scrcpyDir -and (Test-Path -LiteralPath $root)) {
        try {
            $sd = Get-ChildItem -LiteralPath $root -Directory -Filter 'scrcpy-*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Where-Object { Test-ScrcpyDir $_.FullName } | Select-Object -First 1
            if ($sd) { $scrcpyDir = [string]$sd.FullName }
        } catch { }
    }
    if (-not $adb -or -not $scrcpyDir) {
        $candidates = New-Object System.Collections.ArrayList
        if ($script:ScrcpyDirSaved) { [void]$candidates.Add($script:ScrcpyDirSaved) }
        [void]$candidates.Add((Join-Path $script:ScriptDir 'tools\scrcpy'))
        [void]$candidates.Add($script:ScriptDir)
        try {
            $cmd = Get-Command 'scrcpy.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($cmd -and $cmd.Source) { [void]$candidates.Add((Split-Path -Parent $cmd.Source)) }
        } catch { }
        try {
            Get-ChildItem -Path 'C:\' -Directory -Filter 'scrcpy-win*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object { [void]$candidates.Add($_.FullName) }
        } catch { }
        foreach ($c in $candidates) {
            if (Test-ToolsDir $c) {
                if (-not $adb) { $adb = Join-Path $c 'adb.exe' }
                if (-not $scrcpyDir) { $scrcpyDir = [string]$c }
                break
            }
        }
    }
    if (-not $adb) {
        try {
            $cmd = Get-Command 'adb.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($cmd -and $cmd.Source -and (Test-AdbPath $cmd.Source)) { $adb = [string]$cmd.Source }
        } catch { }
    }
    return @{ AdbExe = $adb; ScrcpyDir = $scrcpyDir }
}

function Apply-ToolingPaths {
    param([string]$AdbExe, [string]$ScrcpyDir, [switch]$Persist)
    $a = [string]$AdbExe
    $s = [string]$ScrcpyDir
    if ($a -and -not (Test-AdbPath $a)) { $a = '' }
    if ($s -and -not (Test-ScrcpyDir $s)) { $s = '' }
    if ($a) {
        $script:AdbExe = $a
        $script:AdbPathSaved = $a
        if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
            try { $script:RemoteView.AdbExePath = $script:AdbExe } catch { }
        }
    }
    if ($s) {
        $script:ScrcpyDir = $s
        $script:ScrcpyExe = Join-Path $s 'scrcpy.exe'
        $script:ScrcpyDirSaved = $s
    }
    if ($Persist) { Save-Settings }
}

function Initialize-Tooling {
    $script:AdbExe = ''
    $script:ScrcpyDir = ''
    $script:ScrcpyExe = ''
    $r = Resolve-ToolingPaths
    Apply-ToolingPaths $r.AdbExe $r.ScrcpyDir
    return ((Test-AdbPath $script:AdbExe) -and (Test-ScrcpyDir $script:ScrcpyDir))
}

function Save-UrlToFileWithProgress {
    param([string]$Url, [string]$Path, [string]$Label, [scriptblock]$OnStatus)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.UserAgent = 'ADB Remote'
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 30000
    $req.AllowAutoRedirect = $true
    $resp = $req.GetResponse()
    try {
        $total = [long]$resp.ContentLength
        $inS = $resp.GetResponseStream()
        try {
            $outS = [System.IO.File]::Create($Path)
            try {
                $buf = New-Object byte[] 65536
                $got = [long]0
                $last = Get-Date
                while (($read = $inS.Read($buf, 0, $buf.Length)) -gt 0) {
                    $outS.Write($buf, 0, $read)
                    $got += $read
                    $now = Get-Date
                    if (($now - $last).TotalMilliseconds -ge 150) {
                        $last = $now
                        if ($OnStatus) {
                            if ($total -gt 0) { & $OnStatus ($Label + ' ' + [math]::Round($got / 1MB, 1) + ' of ' + [math]::Round($total / 1MB, 1) + ' MB') }
                            else { & $OnStatus ($Label + ' ' + [math]::Round($got / 1MB, 1) + ' MB') }
                        }
                    }
                }
            } finally { $outS.Close() }
        } finally { $inS.Close() }
    } finally { $resp.Close() }
}

function Expand-ZipToDir {
    param([string]$Zip, [string]$Dest)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Recurse -Force -ErrorAction SilentlyContinue }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Dest)
}

function Install-AdbScrcpyBundle {
    param([scriptblock]$OnStatus)
    $say = { param($t) if ($OnStatus) { try { & $OnStatus $t } catch { } }; try { Write-Log $t } catch { } }
    $stage = $null
    $newTargets = @()
    try {
        $root = Get-ManagedToolsRoot
        if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
        $stage = Join-Path $env:TEMP ('adb-remote-tools-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $stage -Force | Out-Null

        # 1) ADB from Google's official platform-tools (permanent latest-Windows URL).
        $adbUrl = 'https://dl.google.com/android/repository/platform-tools-latest-windows.zip'
        $adbZip = Join-Path $stage 'platform-tools.zip'
        & $say 'Downloading ADB (Google Android platform-tools)...'
        Save-UrlToFileWithProgress $adbUrl $adbZip 'Downloading ADB...' $OnStatus
        & $say 'Extracting ADB...'
        try { if ($OnStatus) { & $OnStatus 'Extracting ADB...' } } catch { }
        [System.Windows.Forms.Application]::DoEvents()
        $adbExtract = Join-Path $stage 'pt'
        Expand-ZipToDir $adbZip $adbExtract
        $adbFound = Get-ChildItem -LiteralPath $adbExtract -Recurse -Filter 'adb.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $adbFound) { throw 'The platform-tools package did not contain adb.exe.' }
        $ptSrc = $adbFound.Directory.FullName
        $rev = ''
        $srcProps = Join-Path $ptSrc 'source.properties'
        if (Test-Path -LiteralPath $srcProps) {
            foreach ($line in (Get-Content -LiteralPath $srcProps -ErrorAction SilentlyContinue)) {
                if ($line -match '^\s*Pkg\.Revision\s*=\s*(.+?)\s*$') { $rev = $Matches[1] }
            }
        }
        $safeRev = ($rev -replace '[^A-Za-z0-9._-]', '_')
        if (-not $safeRev) { $safeRev = 'latest' }
        $adbTarget = Join-Path $root ('platform-tools-' + $safeRev)
        if (Test-Path -LiteralPath $adbTarget) {
            try { Remove-Item -LiteralPath $adbTarget -Recurse -Force -ErrorAction Stop }
            catch { $adbTarget = Join-Path $root ('platform-tools-' + $safeRev + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)) }
        }
        try { [System.IO.Directory]::Move($ptSrc, $adbTarget) }
        catch {
            New-Item -ItemType Directory -Path $adbTarget -Force | Out-Null
            Copy-Item -Path (Join-Path $ptSrc '*') -Destination $adbTarget -Recurse -Force
        }
        if (-not (Test-AdbPath (Join-Path $adbTarget 'adb.exe'))) { throw 'Installed ADB files are missing.' }
        $newTargets += $adbTarget

        # 2) scrcpy from the official Genymobile GitHub releases.
        & $say 'Checking latest scrcpy release...'
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/Genymobile/scrcpy/releases/latest' -Headers @{ 'User-Agent' = 'ADB Remote'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 25
        $arch = 'win64'
        if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { $arch = 'winarm64' }
        $asset = $rel.assets | Where-Object { $_.name -match ('^scrcpy-' + $arch + '-v.*\.zip$') } | Select-Object -First 1
        if (-not $asset) { $asset = $rel.assets | Where-Object { $_.name -match '^scrcpy-win64-v.*\.zip$' } | Select-Object -First 1 }
        if (-not $asset) { throw 'Could not find a Windows scrcpy package in the latest GitHub release.' }
        $ver = [string]$rel.tag_name
        if (-not $ver) { $ver = 'unknown' }
        $scrcpyZip = Join-Path $stage 'scrcpy.zip'
        $sizeTxt = ''
        if ($asset.size) { $sizeTxt = ' (' + [math]::Round([double]$asset.size / 1MB, 1) + ' MB)' }
        & $say ('Downloading scrcpy ' + $ver + $sizeTxt + '...')
        Save-UrlToFileWithProgress ([string]$asset.browser_download_url) $scrcpyZip ('Downloading scrcpy ' + $ver + '...') $OnStatus
        try {
            $sumsAsset = $rel.assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
            if ($sumsAsset) {
                $sumsText = [string](Invoke-RestMethod -Uri ([string]$sumsAsset.browser_download_url) -Headers @{ 'User-Agent' = 'ADB Remote' } -TimeoutSec 20)
                $expected = ''
                foreach ($line in ($sumsText -split "`n")) {
                    if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
                        if ($Matches[2].Trim() -eq [string]$asset.name) { $expected = $Matches[1].ToLowerInvariant(); break }
                    }
                }
                if ($expected) {
                    $sha = (Get-FileHash -LiteralPath $scrcpyZip -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($sha -ne $expected) { throw 'Downloaded scrcpy package failed SHA-256 verification.' }
                }
            }
        } catch {
            if ($_.Exception.Message -like '*failed SHA-256*') { throw }
        }
        & $say 'Extracting scrcpy...'
        try { if ($OnStatus) { & $OnStatus 'Extracting scrcpy...' } } catch { }
        [System.Windows.Forms.Application]::DoEvents()
        $scExtract = Join-Path $stage 'sc'
        Expand-ZipToDir $scrcpyZip $scExtract
        $scExe = Get-ChildItem -LiteralPath $scExtract -Recurse -Filter 'scrcpy.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $scExe) { throw 'The scrcpy package did not contain scrcpy.exe.' }
        $scSrc = $scExe.Directory.FullName
        $safeVer = ($ver -replace '[^A-Za-z0-9._-]', '_')
        $scTarget = Join-Path $root ('scrcpy-' + $safeVer)
        if (Test-Path -LiteralPath $scTarget) {
            try { Remove-Item -LiteralPath $scTarget -Recurse -Force -ErrorAction Stop }
            catch { $scTarget = Join-Path $root ('scrcpy-' + $safeVer + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)) }
        }
        try { [System.IO.Directory]::Move($scSrc, $scTarget) }
        catch {
            New-Item -ItemType Directory -Path $scTarget -Force | Out-Null
            Copy-Item -Path (Join-Path $scSrc '*') -Destination $scTarget -Recurse -Force
        }
        if (-not (Test-ScrcpyDir $scTarget)) { throw 'Installed scrcpy files are missing.' }
        # Use Google's platform-tools ADB with scrcpy too, so every process shares
        # one ADB version (the scrcpy bundle also works from paths with spaces).
        foreach ($f in @('adb.exe', 'AdbWinApi.dll', 'AdbWinUsbApi.dll')) {
            $srcF = Join-Path $adbTarget $f
            if (Test-Path -LiteralPath $srcF) {
                try { Copy-Item -LiteralPath $srcF -Destination (Join-Path $scTarget $f) -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
        $newTargets += $scTarget

        # Remove older managed copies (locked ones are skipped silently).
        try {
            Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object {
                ($_.Name -like 'platform-tools-*' -or $_.Name -like 'scrcpy-*') -and ($newTargets -notcontains $_.FullName)
            } | ForEach-Object {
                try { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            }
        } catch { }
        try { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        return @{
            Success = $true
            AdbExe = (Join-Path $adbTarget 'adb.exe')
            ScrcpyDir = $scTarget
            ScrcpyVersion = $ver
            AdbRevision = $rev
        }
    } catch {
        $err = $_.Exception.Message
        try { if ($stage -and (Test-Path -LiteralPath $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
        foreach ($t in @($newTargets)) { try { Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
        return @{ Success = $false; Error = $err }
    }
}

function Refresh-ToolsDialogControls {
    param($Dlg, $LblAdb, $LblScrcpy, $LblWhere, $LblStatus, $BtnInstall, $BtnOpen)
    if ($script:AdbExe -and (Test-AdbPath $script:AdbExe)) { $LblAdb.Text = $script:AdbExe } else { $LblAdb.Text = 'Not found' }
    if ($script:ScrcpyDir -and (Test-ScrcpyDir $script:ScrcpyDir)) { $LblScrcpy.Text = $script:ScrcpyDir } else { $LblScrcpy.Text = 'Not found' }
    $LblWhere.Text = Get-ManagedToolsRoot
    if ((Test-AdbPath $script:AdbExe) -and (Test-ScrcpyDir $script:ScrcpyDir)) {
        $BtnInstall.Text = 'Reinstall ADB + scrcpy'
    } else {
        $BtnInstall.Text = 'Install ADB + scrcpy'
    }
    $folder = ''
    if ($script:ScrcpyDir -and (Test-Path -LiteralPath $script:ScrcpyDir)) { $folder = $script:ScrcpyDir }
    elseif ($script:AdbExe -and (Test-Path -LiteralPath $script:AdbExe)) { $folder = Split-Path -Parent $script:AdbExe }
    elseif (Test-Path -LiteralPath (Get-ManagedToolsRoot)) { $folder = Get-ManagedToolsRoot }
    if ($folder) { $BtnOpen.Enabled = $true } else { $BtnOpen.Enabled = $false }
}

function Show-ToolsDialog {
    param([bool]$AutoInstall = $false)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'ADB and scrcpy'
    $dlg.ClientSize = New-Object System.Drawing.Size(620, 258)
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.StartPosition = 'CenterScreen'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.Font = $fontUI
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)

    $lblAdbCap = New-FieldLabel 'ADB:' 14 14 76
    $lblAdbCap.Font = $fontBold
    $dlg.Controls.Add($lblAdbCap)
    $lblAdb = New-FieldLabel '' 94 14 506
    $lblAdb.AutoEllipsis = $true
    $dlg.Controls.Add($lblAdb)

    $lblScrcpyCap = New-FieldLabel 'scrcpy:' 14 42 76
    $lblScrcpyCap.Font = $fontBold
    $dlg.Controls.Add($lblScrcpyCap)
    $lblScrcpy = New-FieldLabel '' 94 42 506
    $lblScrcpy.AutoEllipsis = $true
    $dlg.Controls.Add($lblScrcpy)

    $lblWhereCap = New-FieldLabel 'Default install folder:' 14 76 145
    $dlg.Controls.Add($lblWhereCap)
    $lblWhere = New-FieldLabel '' 162 76 438
    $lblWhere.AutoEllipsis = $true
    $dlg.Controls.Add($lblWhere)

    $lblToolsStatus = New-Object System.Windows.Forms.Label
    $lblToolsStatus.Text = 'ADB is downloaded from Google Android platform-tools. scrcpy is downloaded from the official Genymobile GitHub releases.'
    $lblToolsStatus.Location = New-Object System.Drawing.Point(14, 104)
    $lblToolsStatus.Size = New-Object System.Drawing.Size(592, 42)
    $lblToolsStatus.ForeColor = [System.Drawing.Color]::DimGray
    $dlg.Controls.Add($lblToolsStatus)

    $pbTools = New-Object System.Windows.Forms.ProgressBar
    $pbTools.Location = New-Object System.Drawing.Point(14, 154)
    $pbTools.Size = New-Object System.Drawing.Size(592, 16)
    $pbTools.Style = 'Marquee'
    $pbTools.Visible = $false
    $dlg.Controls.Add($pbTools)

    $btnInstallTools = New-Object System.Windows.Forms.Button
    $btnInstallTools.Location = New-Object System.Drawing.Point(14, 196)
    $btnInstallTools.Size = New-Object System.Drawing.Size(196, 32)
    $dlg.Controls.Add($btnInstallTools)

    $btnBrowseTools = New-Object System.Windows.Forms.Button
    $btnBrowseTools.Text = 'Browse...'
    $btnBrowseTools.Location = New-Object System.Drawing.Point(218, 196)
    $btnBrowseTools.Size = New-Object System.Drawing.Size(96, 32)
    $dlg.Controls.Add($btnBrowseTools)

    $btnOpenTools = New-Object System.Windows.Forms.Button
    $btnOpenTools.Text = 'Open folder'
    $btnOpenTools.Location = New-Object System.Drawing.Point(322, 196)
    $btnOpenTools.Size = New-Object System.Drawing.Size(100, 32)
    $dlg.Controls.Add($btnOpenTools)

    $btnCloseTools = New-Object System.Windows.Forms.Button
    $btnCloseTools.Text = 'Close'
    $btnCloseTools.Location = New-Object System.Drawing.Point(514, 196)
    $btnCloseTools.Size = New-Object System.Drawing.Size(92, 32)
    $btnCloseTools.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($btnCloseTools)
    $dlg.CancelButton = $btnCloseTools

    $refreshTools = {
        Refresh-ToolsDialogControls $dlg $lblAdb $lblScrcpy $lblWhere $lblToolsStatus $btnInstallTools $btnOpenTools
    }

    $btnInstallTools.Add_Click({
        $haveTools = ((Test-AdbPath $script:AdbExe) -and (Test-ScrcpyDir $script:ScrcpyDir))
        if ($haveTools) {
            $ans = [System.Windows.Forms.MessageBox]::Show($dlg, "Reinstall ADB + scrcpy?`n`nThis downloads the latest official packages into:`n$((Get-ManagedToolsRoot))`n`nViewing sessions may need to reconnect afterwards.", 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }
        $btnInstallTools.Enabled = $false
        $btnBrowseTools.Enabled = $false
        $btnOpenTools.Enabled = $false
        $btnCloseTools.Enabled = $false
        $pbTools.Visible = $true
        $lblToolsStatus.ForeColor = [System.Drawing.Color]::DimGray
        $lblToolsStatus.Text = 'Starting...'
        $dlg.Refresh()
        [System.Windows.Forms.Application]::DoEvents()
        $statusCb = {
            param($t)
            try {
                $lblToolsStatus.Text = [string]$t
                $lblToolsStatus.Refresh()
                [System.Windows.Forms.Application]::DoEvents()
            } catch { }
        }
        $res = Install-AdbScrcpyBundle $statusCb
        $pbTools.Visible = $false
        $btnCloseTools.Enabled = $true
        $btnBrowseTools.Enabled = $true
        $btnInstallTools.Enabled = $true
        if ($res.Success) {
            Apply-ToolingPaths $res.AdbExe $res.ScrcpyDir -Persist
            Write-Log ("ADB + scrcpy installed: ADB revision $($res.AdbRevision), scrcpy $($res.ScrcpyVersion) in $($res.ScrcpyDir)")
            $lblToolsStatus.ForeColor = [System.Drawing.Color]::FromArgb(40, 120, 50)
            $lblToolsStatus.Text = "Installed scrcpy $($res.ScrcpyVersion) and ADB platform-tools revision $($res.AdbRevision)."
            & $refreshTools
            if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
                try {
                    $script:RemoteView.AdbExePath = $script:AdbExe
                    $script:RemoteView.RefreshConnection()
                    $script:RemoteView.EnsureHelper()
                } catch { }
            }
            [void][System.Windows.Forms.MessageBox]::Show($dlg, "ADB and scrcpy installed.`n`nscrcpy $($res.ScrcpyVersion)`nADB platform-tools $($res.AdbRevision)`n`nFolder: $((Get-ManagedToolsRoot))", 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        } else {
            $lblToolsStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
            $lblToolsStatus.Text = 'Install failed: ' + [string]$res.Error
            Write-Log ('ADB + scrcpy install failed: ' + [string]$res.Error)
            [void][System.Windows.Forms.MessageBox]::Show($dlg, "Could not install ADB + scrcpy:`n`n$($res.Error)", 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        }
        & $refreshTools
    })

    $btnBrowseTools.Add_Click({
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        $fbd.Description = 'Select the folder containing adb.exe and scrcpy.exe'
        if ($script:ScrcpyDir -and (Test-Path -LiteralPath $script:ScrcpyDir)) { $fbd.SelectedPath = $script:ScrcpyDir }
        if ($fbd.ShowDialog($dlg) -eq [System.Windows.Forms.DialogResult]::OK) {
            $dir = [string]$fbd.SelectedPath
            if (Test-ToolsDir $dir) {
                Apply-ToolingPaths (Join-Path $dir 'adb.exe') $dir -Persist
                Write-Log "Using ADB/scrcpy folder: $dir"
                $lblToolsStatus.ForeColor = [System.Drawing.Color]::DimGray
                $lblToolsStatus.Text = "Using folder: $dir"
                & $refreshTools
            } else {
                [void][System.Windows.Forms.MessageBox]::Show($dlg, 'That folder does not contain both adb.exe and scrcpy.exe.', 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
            }
        }
    })

    $btnOpenTools.Add_Click({
        $folder = ''
        if ($script:ScrcpyDir -and (Test-Path -LiteralPath $script:ScrcpyDir)) { $folder = $script:ScrcpyDir }
        elseif ($script:AdbExe -and (Test-Path -LiteralPath $script:AdbExe)) { $folder = Split-Path -Parent $script:AdbExe }
        elseif (Test-Path -LiteralPath (Get-ManagedToolsRoot)) { $folder = Get-ManagedToolsRoot }
        if ($folder) { try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $folder + '"') } catch { } }
    })

    $dlg.Add_Shown({
        & $refreshTools
        if ($AutoInstall -and -not ((Test-AdbPath $script:AdbExe) -and (Test-ScrcpyDir $script:ScrcpyDir))) {
            try { $btnInstallTools.PerformClick() } catch { }
        }
    })
    [void]$dlg.ShowDialog($form)
}

function Request-InstallTooling {
    param([string]$What = 'ADB and scrcpy')
    $ans = [System.Windows.Forms.MessageBox]::Show($script:RemoteForm, "No $What found.`n`nADB Remote needs ADB and scrcpy to connect to and view devices. Would you like to download and install them now?`n`nADB is downloaded from Google Android platform-tools; scrcpy is downloaded from the official Genymobile GitHub releases. They will be saved to:`n$((Get-ManagedToolsRoot))", 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return $false }
    Show-ToolsDialog $true
    return ((Test-AdbPath $script:AdbExe) -and (Test-ScrcpyDir $script:ScrcpyDir))
}

# ---------------------------------------------------------------------------
# Form and controls
# ---------------------------------------------------------------------------

$fontUI    = New-Object System.Drawing.Font('Segoe UI', 9)
$fontBold  = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
$fontTitle = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$fontBig   = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
$fontMono  = New-Object System.Drawing.Font('Consolas', 9)
$fontSmall = New-Object System.Drawing.Font('Segoe UI', 8)
$fontSmallBold = New-Object System.Drawing.Font('Segoe UI', 8, [System.Drawing.FontStyle]::Bold)
$script:UiFont = $fontUI
$script:UiBold = $fontBold
$script:UiSmall = $fontSmall
$script:UiSmallBold = $fontSmallBold
$script:UiCollapsedH = 438
$script:UiExpandedH = 626
$script:UiWidth = 656

if (-not ('DarkTitleBar' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DarkTitleBar {
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);
    public static void Apply(IntPtr h) {
        try { int v = 1; DwmSetWindowAttribute(h, 20, ref v, sizeof(int)); } catch { }
        try { int v2 = 1; DwmSetWindowAttribute(h, 19, ref v2, sizeof(int)); } catch { }
    }
}
'@
}

if (-not ('DarkCheckBox' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;
public class DarkCheckBox : CheckBox {
    public DarkCheckBox() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        ForeColor = Color.FromArgb(217, 222, 230);
    }
    private static GraphicsPath RoundRect(Rectangle r, float rad) {
        GraphicsPath p = new GraphicsPath();
        float d = Math.Min(rad * 2f, Math.Min(r.Width, r.Height));
        if (d <= 0.01f) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color bg = Color.FromArgb(31, 34, 40);
        try { if (Parent != null && Parent.BackColor.A > 0) bg = Parent.BackColor; } catch { }
        g.Clear(bg);
        int box = 14;
        int by = Math.Max(0, (Height - box) / 2);
        Rectangle br = new Rectangle(0, by, box, box);
        using (GraphicsPath p = RoundRect(br, 3f)) {
            Color fill = Checked ? Color.FromArgb(232, 138, 63) : Color.FromArgb(31, 34, 40);
            Color border = Enabled ? (Checked ? Color.FromArgb(232, 138, 63) : Color.FromArgb(74, 82, 97)) : Color.FromArgb(55, 61, 71);
            using (SolidBrush b = new SolidBrush(fill)) g.FillPath(b, p);
            using (Pen pen = new Pen(border, 1f)) g.DrawPath(pen, p);
        }
        if (Checked) {
            using (Pen pen = new Pen(Color.FromArgb(27, 30, 36), 1.8f)) {
                pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
                g.DrawLines(pen, new PointF[] { new PointF(box * 0.24f, by + box * 0.52f), new PointF(box * 0.43f, by + box * 0.72f), new PointF(box * 0.77f, by + box * 0.28f) });
            }
        }
        Color fg = Enabled ? Color.FromArgb(217, 222, 230) : Color.FromArgb(110, 118, 132);
        Rectangle tr = new Rectangle(20, 0, Math.Max(0, Width - 20), Height);
        TextRenderer.DrawText(g, Text, Font, tr, fg, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis);
        if (Focused) ControlPaint.DrawFocusRectangle(g, new Rectangle(0, 0, Width, Height), fg, bg);
    }
}
'@
}

if (-not ('DarkComboBox' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class DarkComboBox : ComboBox {
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] private struct PAINTSTRUCT { public IntPtr hdc; public int fErase; public RECT rcPaint; public int fRestore; public int fIncUpdate; [MarshalAs(UnmanagedType.ByValArray, SizeConst = 32)] public byte[] rgbReserved; }
    [DllImport("user32.dll")] private static extern IntPtr BeginPaint(IntPtr hwnd, out PAINTSTRUCT ps);
    [DllImport("user32.dll")] private static extern bool EndPaint(IntPtr hwnd, ref PAINTSTRUCT ps);
    public DarkComboBox() {
        FlatStyle = FlatStyle.Flat;
        DrawMode = DrawMode.OwnerDrawFixed;
        BackColor = Color.FromArgb(26, 29, 35);
        ForeColor = Color.FromArgb(232, 236, 242);
        Font = new Font("Segoe UI", 9);
        IntegralHeight = false;
        ItemHeight = 22;
    }
    protected override void OnDrawItem(DrawItemEventArgs e) {
        if (e.Index < 0) return;
        Graphics g = e.Graphics;
        bool sel = (e.State & DrawItemState.Selected) != 0;
        using (SolidBrush b = new SolidBrush(sel ? Color.FromArgb(49, 55, 66) : Color.FromArgb(26, 29, 35))) g.FillRectangle(b, e.Bounds);
        string t = GetItemText(Items[e.Index]);
        Rectangle r = new Rectangle(e.Bounds.X + 6, e.Bounds.Y, Math.Max(0, e.Bounds.Width - 10), e.Bounds.Height);
        TextRenderer.DrawText(g, t, Font, r, Enabled ? ForeColor : Color.FromArgb(110, 118, 132), TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis);
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x000F) {
            PAINTSTRUCT ps;
            IntPtr hdc = BeginPaint(Handle, out ps);
            using (Graphics g = Graphics.FromHdc(hdc)) {
                int w = Width, h = Height, aw = 22;
                using (SolidBrush b = new SolidBrush(Color.FromArgb(26, 29, 35))) g.FillRectangle(b, 0, 0, w, h);
                using (Pen p = new Pen(Color.FromArgb(59, 66, 80), 1f)) g.DrawRectangle(p, 0, 0, Math.Max(0, w - 1), Math.Max(0, h - 1));
                using (Pen cp = new Pen(Enabled ? Color.FromArgb(152, 162, 179) : Color.FromArgb(80, 88, 102), 1.6f)) {
                    cp.StartCap = LineCap.Round; cp.EndCap = LineCap.Round; cp.LineJoin = LineJoin.Round;
                    float cx = w - aw / 2f - 0.5f, cy = h / 2f;
                    g.DrawLines(cp, new PointF[] { new PointF(cx - 4f, cy - 2f), new PointF(cx, cy + 2f), new PointF(cx + 4f, cy - 2f) });
                }
                if (DropDownStyle == ComboBoxStyle.DropDownList) {
                    string txt = SelectedIndex >= 0 ? GetItemText(Items[SelectedIndex]) : Text;
                    Rectangle tr = new Rectangle(6, 1, Math.Max(0, w - aw - 8), h - 2);
                    TextRenderer.DrawText(g, txt, Font, tr, Enabled ? ForeColor : Color.FromArgb(110, 118, 132), TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis);
                }
            }
            EndPaint(Handle, ref ps);
            return;
        }
        base.WndProc(ref m);
    }
}
public class DarkSpinButtons : Control {
    public NumericUpDown Target;
    public DarkSpinButtons() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Color.FromArgb(26, 29, 35);
        Cursor = Cursors.Hand;
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Color.FromArgb(26, 29, 35));
        using (Pen p = new Pen(Color.FromArgb(59, 66, 80), 1f)) g.DrawLine(p, 0, 1, 0, Height - 2);
        float cx = Width / 2f, ty = Height * 0.30f, by = Height * 0.70f;
        using (SolidBrush b = new SolidBrush(Enabled ? Color.FromArgb(152, 162, 179) : Color.FromArgb(80, 88, 102))) {
            g.FillPolygon(b, new PointF[] { new PointF(cx - 3.5f, ty + 2.5f), new PointF(cx + 3.5f, ty + 2.5f), new PointF(cx, ty - 2.5f) });
            g.FillPolygon(b, new PointF[] { new PointF(cx - 3.5f, by - 2.5f), new PointF(cx + 3.5f, by - 2.5f), new PointF(cx, by + 2.5f) });
        }
    }
    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (e.Button != MouseButtons.Left || Target == null) return;
        decimal v = Target.Value + (e.Y < Height / 2 ? 1 : -1);
        if (v < Target.Minimum) v = Target.Minimum;
        if (v > Target.Maximum) v = Target.Maximum;
        if (v != Target.Value) Target.Value = v;
    }
}
'@
}

if (-not ('DarkLogBox' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class DarkLogBox : TextBox {
    [StructLayout(LayoutKind.Sequential)] private struct SCROLLINFO { public uint cbSize; public uint fMask; public int nMin; public int nMax; public uint nPage; public int nPos; public int nTrackPos; }
    [DllImport("user32.dll")] private static extern IntPtr GetWindowDC(IntPtr h);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr h, IntPtr hdc);
    [DllImport("user32.dll")] private static extern bool GetScrollInfo(IntPtr h, int bar, ref SCROLLINFO si);
    private static GraphicsPath RoundRect(Rectangle r, float rad) {
        GraphicsPath p = new GraphicsPath();
        float d = Math.Min(rad * 2f, Math.Min(r.Width, r.Height));
        if (d <= 0.01f) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    private void PaintScrollbar() {
        if (!IsHandleCreated || !Visible) return;
        SCROLLINFO si = new SCROLLINFO();
        si.cbSize = (uint)Marshal.SizeOf(typeof(SCROLLINFO));
        si.fMask = 0x17; // SIF_RANGE | SIF_PAGE | SIF_POS | SIF_TRACKPOS
        if (!GetScrollInfo(Handle, 1, ref si)) return;
        int fullW = Width, fullH = Height;
        int sb = SystemInformation.VerticalScrollBarWidth;
        IntPtr dc = GetWindowDC(Handle);
        if (dc == IntPtr.Zero) return;
        try {
            using (Graphics g = Graphics.FromHdc(dc)) {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                Rectangle track = new Rectangle(fullW - sb, 0, sb, fullH);
                using (SolidBrush b = new SolidBrush(Color.FromArgb(31, 34, 40))) g.FillRectangle(b, track);
                // subtle arrow hints
                using (SolidBrush ab = new SolidBrush(Color.FromArgb(110, 120, 134))) {
                    float cx = track.X + track.Width / 2f;
                    g.FillPolygon(ab, new PointF[] { new PointF(cx - 3.5f, 9f), new PointF(cx + 3.5f, 9f), new PointF(cx, 5f) });
                    g.FillPolygon(ab, new PointF[] { new PointF(cx - 3.5f, fullH - 9f), new PointF(cx + 3.5f, fullH - 9f), new PointF(cx, fullH - 5f) });
                }
                int range = Math.Max(1, si.nMax - si.nMin + 1);
                if ((int)si.nPage >= range) return;
                Rectangle tr = new Rectangle(track.X + 4, 17, Math.Max(4, track.Width - 8), Math.Max(8, fullH - 34));
                int thumbH = Math.Max(24, (int)(tr.Height * Math.Min(1.0, (double)si.nPage / range)));
                int maxPos = Math.Max(1, si.nMax - (int)si.nPage + 1);
                int pos = Math.Max(0, Math.Min(maxPos, si.nPos - si.nMin));
                int thumbY = tr.Y + (int)((tr.Height - thumbH) * ((double)pos / maxPos));
                using (GraphicsPath p = RoundRect(new Rectangle(tr.X, thumbY, tr.Width, thumbH), 3.5f))
                using (SolidBrush tb = new SolidBrush(Color.FromArgb(120, 132, 150))) g.FillPath(tb, p);
            }
        } finally { ReleaseDC(Handle, dc); }
    }
    protected override void WndProc(ref Message m) {
        base.WndProc(ref m);
        if (m.Msg == 0x0085 || m.Msg == 0x0115 || m.Msg == 0x020A || m.Msg == 0x0100 || m.Msg == 0x0101) {
            try { PaintScrollbar(); } catch { }
        }
    }
}
'@
}

if (-not ('DarkLogView' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class DarkLogView : UserControl {
    [DllImport("user32.dll")] private static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
    private const int EM_GETLINECOUNT = 0x00BA;
    private const int EM_GETFIRSTVISIBLELINE = 0x00CE;
    private const int EM_LINESCROLL = 0x00B6;
    private const int SB_W = 14;
    private TextBox inner;
    private Timer sync;
    private bool dragging = false;
    private int dragOffset = 0;
    public DarkLogView() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Color.FromArgb(20, 23, 28);
        inner = new TextBox();
        inner.Multiline = true;
        inner.WordWrap = true;
        inner.ScrollBars = ScrollBars.None;
        inner.BorderStyle = BorderStyle.None;
        inner.ReadOnly = true;
        inner.BackColor = Color.FromArgb(20, 23, 28);
        inner.ForeColor = Color.FromArgb(207, 227, 255);
        inner.Font = new Font("Consolas", 9);
        inner.Location = new Point(0, 0);
        inner.Size = new Size(100, 100);
        inner.MouseWheel += delegate(object s, MouseEventArgs e) {
            int lines = -(e.Delta / 120) * 3;
            ScrollBy(lines);
            HandledMouseEventArgs h = e as HandledMouseEventArgs;
            if (h != null) h.Handled = true;
        };
        Controls.Add(inner);
        sync = new Timer();
        sync.Interval = 120;
        sync.Tick += delegate { Invalidate(); };
        sync.Start();
    }
    public bool Multiline { get { return inner.Multiline; } set { inner.Multiline = value; } }
    public bool ReadOnly { get { return inner.ReadOnly; } set { inner.ReadOnly = value; } }
    public ScrollBars ScrollBars { get { return ScrollBars.None; } set { } }
    public bool WordWrap { get { return inner.WordWrap; } set { inner.WordWrap = value; Invalidate(); } }
    public new BorderStyle BorderStyle { get { return BorderStyle.None; } set { } }
    public new Font Font { get { return inner.Font; } set { inner.Font = value; Invalidate(); } }
    public new Color BackColor { get { return inner.BackColor; } set { if (inner != null) inner.BackColor = value; base.BackColor = value; } }
    public new Color ForeColor { get { return inner.ForeColor; } set { if (inner != null) inner.ForeColor = value; } }
    public int TextLength { get { return inner.TextLength; } }
    public int SelectionStart { get { return inner.SelectionStart; } set { inner.SelectionStart = value; } }
    public void AppendText(string s) { inner.AppendText(s); Invalidate(); }
    public void Clear() { inner.Clear(); Invalidate(); }
    public void ScrollToCaret() { inner.ScrollToCaret(); Invalidate(); }
    protected override void OnResize(EventArgs e) {
        base.OnResize(e);
        if (inner != null) inner.Bounds = new Rectangle(0, 0, Math.Max(0, Width - SB_W), Height);
        Invalidate();
    }
    private int GetLineCount() { return inner.IsHandleCreated ? SendMessage(inner.Handle, EM_GETLINECOUNT, IntPtr.Zero, IntPtr.Zero).ToInt32() : 0; }
    private int GetFirstVisible() { return inner.IsHandleCreated ? SendMessage(inner.Handle, EM_GETFIRSTVISIBLELINE, IntPtr.Zero, IntPtr.Zero).ToInt32() : 0; }
    private int GetPageLines() { int h = Math.Max(1, inner.Font.Height + 1); return Math.Max(1, inner.ClientSize.Height / h); }
    private void ScrollBy(int lines) {
        if (!inner.IsHandleCreated || lines == 0) return;
        SendMessage(inner.Handle, EM_LINESCROLL, IntPtr.Zero, new IntPtr(lines));
        Invalidate();
    }
    private void ScrollToFirst(int target) {
        if (!inner.IsHandleCreated) return;
        int delta = target - GetFirstVisible();
        if (delta != 0) ScrollBy(delta);
    }
    private void GetMetrics(out int total, out int page, out int first, out int maxFirst) {
        total = Math.Max(0, GetLineCount());
        page = GetPageLines();
        maxFirst = Math.Max(0, total - page);
        first = Math.Max(0, Math.Min(maxFirst, GetFirstVisible()));
    }
    private Rectangle ThumbRect(int total, int page, int first, int maxFirst, out Rectangle track) {
        track = new Rectangle(Width - SB_W + 4, 3, SB_W - 8, Math.Max(1, Height - 6));
        if (total <= page) return Rectangle.Empty;
        int h = Math.Max(22, (int)(track.Height * ((double)page / Math.Max(1, total))));
        if (h > track.Height) h = track.Height;
        int maxTop = Math.Max(0, track.Height - h);
        int y = track.Y + (maxFirst <= 0 ? 0 : (int)Math.Round(maxTop * ((double)first / maxFirst)));
        return new Rectangle(track.X, y, track.Width, h);
    }
    private static GraphicsPath RoundRect(Rectangle r, float rad) {
        GraphicsPath p = new GraphicsPath();
        float d = Math.Min(rad * 2f, Math.Min(r.Width, r.Height));
        if (d <= 0.01f) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        int total, page, first, maxFirst;
        GetMetrics(out total, out page, out first, out maxFirst);
        Rectangle track;
        Rectangle thumb = ThumbRect(total, page, first, maxFirst, out track);
        if (thumb.IsEmpty) return;
        using (GraphicsPath tp = RoundRect(track, 3.5f))
        using (SolidBrush tb = new SolidBrush(Color.FromArgb(42, 47, 56))) e.Graphics.FillPath(tb, tp);
        using (GraphicsPath hp = RoundRect(thumb, 3.5f))
        using (SolidBrush hb = new SolidBrush(dragging ? Color.FromArgb(232, 138, 63) : Color.FromArgb(120, 132, 150))) e.Graphics.FillPath(hb, hp);
    }
    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (e.Button != MouseButtons.Left || e.X < Width - SB_W) return;
        int total, page, first, maxFirst;
        GetMetrics(out total, out page, out first, out maxFirst);
        Rectangle track;
        Rectangle thumb = ThumbRect(total, page, first, maxFirst, out track);
        if (thumb.IsEmpty) return;
        if (thumb.Contains(e.X, e.Y)) { dragging = true; dragOffset = e.Y - thumb.Y; Capture = true; Invalidate(); }
        else if (e.Y < thumb.Y) ScrollToFirst(Math.Max(0, first - page));
        else ScrollToFirst(Math.Min(maxFirst, first + page));
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        base.OnMouseMove(e);
        if (!dragging) return;
        int total, page, first, maxFirst;
        GetMetrics(out total, out page, out first, out maxFirst);
        Rectangle track;
        Rectangle thumb = ThumbRect(total, page, first, maxFirst, out track);
        int maxTop = Math.Max(1, track.Height - thumb.Height);
        double rel = (e.Y - dragOffset - track.Y) / (double)maxTop;
        rel = Math.Max(0.0, Math.Min(1.0, rel));
        int target = (int)Math.Round(rel * maxFirst);
        ScrollToFirst(target);
    }
    protected override void OnMouseUp(MouseEventArgs e) {
        base.OnMouseUp(e);
        if (dragging) { dragging = false; Capture = false; Invalidate(); }
    }
    protected override void Dispose(bool disposing) {
        if (disposing && sync != null) { sync.Stop(); sync.Dispose(); }
        base.Dispose(disposing);
    }
}
'@
}

function New-DarkTextBox {
    param($Parent, [int]$X, [int]$Y, [int]$W, [int]$H)
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point($X, $Y)
    $panel.Size = New-Object System.Drawing.Size($W, $H)
    $panel.BackColor = [System.Drawing.Color]::FromArgb(26, 29, 35)
    $panel.Add_Paint({
        param($s, $e)
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(59, 66, 80), 1)
        try { $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1)) } finally { $pen.Dispose() }
    })
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.BorderStyle = 'None'
    $tb.BackColor = [System.Drawing.Color]::FromArgb(26, 29, 35)
    $tb.ForeColor = [System.Drawing.Color]::FromArgb(232, 236, 242)
    $tb.Font = $script:UiFont
    $tb.Location = New-Object System.Drawing.Point(6, 4)
    $tb.Size = New-Object System.Drawing.Size(($W - 12), ($H - 8))
    $panel.Controls.Add($tb)
    $Parent.Controls.Add($panel)
    return $tb
}

function New-DarkNumeric {
    param($Parent, [int]$X, [int]$Y, [int]$W, [int]$H)
    $wrap = New-Object System.Windows.Forms.Panel
    $wrap.Location = New-Object System.Drawing.Point($X, $Y)
    $wrap.Size = New-Object System.Drawing.Size($W, $H)
    $wrap.BackColor = [System.Drawing.Color]::FromArgb(26, 29, 35)
    $wrap.Add_Paint({
        param($s, $e)
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(59, 66, 80), 1)
        try { $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1)) } finally { $pen.Dispose() }
    })
    $nud = New-Object System.Windows.Forms.NumericUpDown
    $nud.BorderStyle = 'None'
    $nud.BackColor = [System.Drawing.Color]::FromArgb(26, 29, 35)
    $nud.ForeColor = [System.Drawing.Color]::FromArgb(232, 236, 242)
    $nud.Font = $script:UiFont
    $nud.Location = New-Object System.Drawing.Point(2, 2)
    $nud.Size = New-Object System.Drawing.Size(($W - 4), ($H - 4))
    $wrap.Controls.Add($nud)
    $spin = New-Object DarkSpinButtons
    $spin.Target = $nud
    $spin.Location = New-Object System.Drawing.Point(($W - 19), 1)
    $spin.Size = New-Object System.Drawing.Size(17, ($H - 2))
    $wrap.Controls.Add($spin)
    $spin.BringToFront()
    $Parent.Controls.Add($wrap)
    return $nud
}

function Style-DarkButton {
    param($Button, [int]$Height = 26, [bool]$Icon = $false)
    $Button.FlatStyle = 'Flat'
    $Button.UseVisualStyleBackColor = $false
    $Button.BackColor = [System.Drawing.Color]::FromArgb(42, 47, 56)
    $Button.ForeColor = [System.Drawing.Color]::FromArgb(217, 222, 230)
    $Button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(59, 66, 80)
    $Button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(52, 58, 69)
    $Button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(70, 53, 38)
    if (-not $Icon) { $Button.Font = $script:UiFont }
    if ($Height -gt 0) { $Button.Size = New-Object System.Drawing.Size($Button.Width, $Height) }
}

function Style-DarkInput {
    param($Control, [int]$Height = 24)
    $Control.BackColor = [System.Drawing.Color]::FromArgb(26, 29, 35)
    $Control.ForeColor = [System.Drawing.Color]::FromArgb(232, 236, 242)
    if ($Control -is [System.Windows.Forms.ComboBox]) {
        $Control.FlatStyle = 'Flat'
        $Control.Font = $script:UiFont
    } elseif ($Control -is [System.Windows.Forms.TextBox]) {
        $Control.BorderStyle = 'FixedSingle'
        $Control.Font = $script:UiFont
    } elseif ($Control -is [System.Windows.Forms.NumericUpDown]) {
        $Control.BorderStyle = 'FixedSingle'
        $Control.Font = $script:UiFont
    }
    if ($Height -gt 0) { $Control.Height = $Height }
}

function Style-DarkCheck {
    param($Check)
    $Check.ForeColor = [System.Drawing.Color]::FromArgb(217, 222, 230)
    $Check.Font = $script:UiFont
    if ($Check -is [DarkCheckBox]) { return }
    $Check.FlatStyle = 'Flat'
    $Check.UseVisualStyleBackColor = $false
    $Check.BackColor = [System.Drawing.Color]::Transparent
    try { $Check.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(74, 82, 97) } catch { }
    try { $Check.FlatAppearance.CheckedBackColor = [System.Drawing.Color]::FromArgb(232, 138, 63) } catch { }
    try { $Check.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(52, 58, 69) } catch { }
}

function New-DarkLabel {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 13, $Font = $null, $Color = $null)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.AutoSize = $false
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.Size = New-Object System.Drawing.Size($W, $H)
    $l.TextAlign = 'MiddleLeft'
    if ($Font) { $l.Font = $Font } else { $l.Font = $script:UiSmall }
    if ($Color) { $l.ForeColor = $Color } else { $l.ForeColor = [System.Drawing.Color]::FromArgb(152, 162, 179) }
    $l.BackColor = [System.Drawing.Color]::Transparent
    return $l
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "ADB Remote $($script:AppVersion)"
$form.ClientSize = New-Object System.Drawing.Size($script:UiWidth, $script:UiCollapsedH)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = $fontUI
$form.BackColor = [System.Drawing.Color]::FromArgb(31, 34, 40)
$form.ForeColor = [System.Drawing.Color]::FromArgb(232, 236, 242)

$appIconFile = Join-Path $script:IconDir 'toolbox.ico'
if (Test-Path -LiteralPath $appIconFile) {
    try { $form.Icon = New-Object System.Drawing.Icon($appIconFile) } catch { }
}

# --- Left: device list ------------------------------------------------------

# --- Left sidebar -----------------------------------------------------------

$lblList = New-DarkLabel 'DEVICES' 12 12 140 13 $fontSmallBold ([System.Drawing.Color]::FromArgb(127, 138, 155))
$form.Controls.Add($lblList)

$lstDevices = New-Object System.Windows.Forms.ListBox
$lstDevices.Location = New-Object System.Drawing.Point(12, 28)
$lstDevices.Size = New-Object System.Drawing.Size(150, 204)
$lstDevices.Font = $fontUI
$lstDevices.IntegralHeight = $false
$lstDevices.HorizontalScrollbar = $false
$lstDevices.BorderStyle = 'None'
$lstDevices.BackColor = [System.Drawing.Color]::FromArgb(31, 34, 40)
$lstDevices.ForeColor = [System.Drawing.Color]::FromArgb(199, 206, 217)
$lstDevices.DrawMode = 'OwnerDrawFixed'
$lstDevices.ItemHeight = 30
$lstDevices.Add_DrawItem({
    param($sender, $e)
    if ($e.Index -lt 0 -or $e.Index -ge $sender.Items.Count) { return }
    $g = $e.Graphics
    $g.SmoothingMode = 'AntiAlias'
    $r = $e.Bounds
    $selected = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
    if ($selected) {
        $bg = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(49, 55, 66))
        $g.FillRectangle($bg, $r.X + 1, $r.Y + 1, $r.Width - 2, $r.Height - 2)
        $bg.Dispose()
        $bar = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(232, 138, 63))
        $g.FillRectangle($bar, $r.X + 1, $r.Y + 3, 3, $r.Height - 6)
        $bar.Dispose()
    }
    $isConn = $false
    try { $isConn = ($script:UiConnected -and $e.Index -eq $script:CurrentIndex) } catch { }
    $dotBrush = New-Object System.Drawing.SolidBrush($(if ($isConn) { [System.Drawing.Color]::FromArgb(82, 183, 136) } else { [System.Drawing.Color]::FromArgb(90, 100, 114) }))
    $g.FillEllipse($dotBrush, $r.X + 9, $r.Y + 12, 6, 6)
    $dotBrush.Dispose()
    $txt = [string]$sender.Items[$e.Index]
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.LineAlignment = 'Center'
    $fmt.Trimming = 'EllipsisCharacter'
    $fmt.FormatFlags = 'NoWrap'
    $tr = New-Object System.Drawing.RectangleF(($r.X + 21), $r.Y, ($r.Width - 25), $r.Height)
    $tb = New-Object System.Drawing.SolidBrush($(if ($selected) { [System.Drawing.Color]::FromArgb(242, 244, 248) } else { [System.Drawing.Color]::FromArgb(199, 206, 217) }))
    $tf = if ($selected) { $script:UiBold } else { $script:UiFont }
    $g.DrawString($txt, $tf, $tb, $tr, $fmt)
    $tb.Dispose()
    $fmt.Dispose()
})
$form.Controls.Add($lstDevices)

$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text = 'Add device'
$btnAdd.Location = New-Object System.Drawing.Point(12, 236)
$btnAdd.Size = New-Object System.Drawing.Size(84, 26)
Style-DarkButton $btnAdd
$form.Controls.Add($btnAdd)

$btnRemove = New-Object System.Windows.Forms.Button
$btnRemove.Text = 'Remove'
$btnRemove.Location = New-Object System.Drawing.Point(102, 236)
$btnRemove.Size = New-Object System.Drawing.Size(60, 26)
Style-DarkButton $btnRemove
$form.Controls.Add($btnRemove)

$btnPair = New-Object System.Windows.Forms.Button
$btnPair.Text = 'Pair...'
$btnPair.Location = New-Object System.Drawing.Point(12, 268)
$btnPair.Size = New-Object System.Drawing.Size(150, 26)
Style-DarkButton $btnPair
$form.Controls.Add($btnPair)

$sep1 = New-Object System.Windows.Forms.Panel
$sep1.Location = New-Object System.Drawing.Point(12, 302)
$sep1.Size = New-Object System.Drawing.Size(150, 1)
$sep1.BackColor = [System.Drawing.Color]::FromArgb(46, 52, 64)
$form.Controls.Add($sep1)

$chkFastKeys = New-Object DarkCheckBox
$chkFastKeys.Text = 'Fast Remote'
$chkFastKeys.AutoSize = $false
$chkFastKeys.Size = New-Object System.Drawing.Size(146, 18)
$chkFastKeys.Location = New-Object System.Drawing.Point(12, 310)
$chkFastKeys.Checked = [bool]$script:FastKeys
Style-DarkCheck $chkFastKeys
$form.Controls.Add($chkFastKeys)

$chkStayConnected = New-Object DarkCheckBox
$chkStayConnected.Text = 'Stay connected'
$chkStayConnected.AutoSize = $false
$chkStayConnected.Size = New-Object System.Drawing.Size(146, 18)
$chkStayConnected.Location = New-Object System.Drawing.Point(12, 332)
$chkStayConnected.Checked = [bool]$script:StayConnected
Style-DarkCheck $chkStayConnected
$form.Controls.Add($chkStayConnected)

$sep2 = New-Object System.Windows.Forms.Panel
$sep2.Location = New-Object System.Drawing.Point(12, 358)
$sep2.Size = New-Object System.Drawing.Size(150, 1)
$sep2.BackColor = [System.Drawing.Color]::FromArgb(46, 52, 64)
$form.Controls.Add($sep2)

$btnDefaultSize = New-Object System.Windows.Forms.Button
$btnDefaultSize.Text = 'Default size'
$btnDefaultSize.Location = New-Object System.Drawing.Point(568, 11)
$btnDefaultSize.Size = New-Object System.Drawing.Size(76, 26)
Style-DarkButton $btnDefaultSize
$btnDefaultSize.Font = $fontSmall
$btnDefaultSize.Add_Click({ Reset-RemoteSize })
$form.Controls.Add($btnDefaultSize)

$btnTools = New-Object System.Windows.Forms.Button
$btnTools.Text = 'ADB + scrcpy...'
$btnTools.Location = New-Object System.Drawing.Point(12, 366)
$btnTools.Size = New-Object System.Drawing.Size(150, 26)
Style-DarkButton $btnTools
$form.Controls.Add($btnTools)

$btnLogToggle = New-Object System.Windows.Forms.Button
$btnLogToggle.Text = 'Show log'
$btnLogToggle.Location = New-Object System.Drawing.Point(12, 400)
$btnLogToggle.Size = New-Object System.Drawing.Size(72, 26)
Style-DarkButton $btnLogToggle
$btnLogToggle.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(138, 90, 51)
$btnLogToggle.ForeColor = [System.Drawing.Color]::FromArgb(240, 165, 99)
$form.Controls.Add($btnLogToggle)

# --- Right: device settings card --------------------------------------------

$grpDevice = New-Object System.Windows.Forms.Panel
$grpDevice.Location = New-Object System.Drawing.Point(172, 46)
$grpDevice.Size = New-Object System.Drawing.Size(472, 380)
$grpDevice.BackColor = [System.Drawing.Color]::FromArgb(36, 40, 48)
$form.Controls.Add($grpDevice)

function New-FieldLabel {
    param([string]$Text, [int]$X, [int]$Y, [int]$W)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.AutoSize = $false
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.Size = New-Object System.Drawing.Size($W, 20)
    $l.TextAlign = 'MiddleLeft'
    return $l
}

$lblDeviceSettings = New-DarkLabel 'DEVICE SETTINGS' 12 8 220 13 $fontSmallBold ([System.Drawing.Color]::FromArgb(127, 138, 155))
$grpDevice.Controls.Add($lblDeviceSettings)

$col1X = 12; $col2X = 241; $colW = 219

$lblName = New-DarkLabel 'Name' $col1X 26 $colW
$grpDevice.Controls.Add($lblName)
$txtName = New-DarkTextBox $grpDevice $col1X 40 $colW 24

$lblAddr = New-DarkLabel 'Address (IP:port)' $col2X 26 140
$grpDevice.Controls.Add($lblAddr)
$txtAddress = New-DarkTextBox $grpDevice $col2X 40 146 24

$btnFindPort = New-Object System.Windows.Forms.Button
$btnFindPort.Text = 'Find port'
$btnFindPort.Location = New-Object System.Drawing.Point(392, 40)
$btnFindPort.Size = New-Object System.Drawing.Size(68, 24)
Style-DarkButton $btnFindPort 24
$grpDevice.Controls.Add($btnFindPort)

$lblAudio = New-DarkLabel 'Audio' $col1X 72 $colW
$grpDevice.Controls.Add($lblAudio)
$cboAudio = New-Object DarkComboBox
$cboAudio.DropDownStyle = 'DropDownList'
$cboAudio.Location = New-Object System.Drawing.Point($col1X, 86)
$cboAudio.Size = New-Object System.Drawing.Size($colW, 24)
[void]$cboAudio.Items.AddRange(@('Off', 'AAC', 'AAC (duplicate)'))
$cboAudio.SelectedIndex = 0
$grpDevice.Controls.Add($cboAudio)

$lblBuffer = New-DarkLabel 'Audio buffer (ms)' $col2X 72 $colW
$grpDevice.Controls.Add($lblBuffer)
$nudBuffer = New-DarkNumeric $grpDevice $col2X 86 90 24
$nudBuffer.Minimum = 0
$nudBuffer.Maximum = 5000
$nudBuffer.Value = 200

$lblCodec = New-DarkLabel 'Video codec' $col1X 118 $colW
$grpDevice.Controls.Add($lblCodec)
$cboCodec = New-Object DarkComboBox
$cboCodec.DropDownStyle = 'DropDownList'
$cboCodec.Location = New-Object System.Drawing.Point($col1X, 132)
$cboCodec.Size = New-Object System.Drawing.Size($colW, 24)
[void]$cboCodec.Items.AddRange(@('Auto', 'H.264', 'H.265'))
$cboCodec.SelectedIndex = 0
$grpDevice.Controls.Add($cboCodec)

$lblSize = New-DarkLabel 'Max size (0 = native)' $col2X 118 $colW
$grpDevice.Controls.Add($lblSize)
$nudSize = New-DarkNumeric $grpDevice $col2X 132 90 24
$nudSize.Minimum = 0
$nudSize.Maximum = 4096
$nudSize.Value = 0

$lblFps = New-DarkLabel 'FPS (0 = native)' $col1X 164 $colW
$grpDevice.Controls.Add($lblFps)
$nudFps = New-DarkNumeric $grpDevice $col1X 178 90 24
$nudFps.Minimum = 0
$nudFps.Maximum = 240
$nudFps.Value = 0

$lblBitrate = New-DarkLabel 'Video bitrate' $col2X 164 $colW
$grpDevice.Controls.Add($lblBitrate)
$txtBitrate = New-Object DarkComboBox
$txtBitrate.DropDownStyle = 'DropDown'
$txtBitrate.Location = New-Object System.Drawing.Point($col2X, 178)
$txtBitrate.Size = New-Object System.Drawing.Size(108, 24)
[void]$txtBitrate.Items.AddRange(@('400K', '600K', '1M', '2M', '4M', '6M', '8M', '12M', '16M', '25M', '50M'))
$txtBitrate.Text = '8M'
$grpDevice.Controls.Add($txtBitrate)
$lblBitrateHint = New-DarkLabel 'Default: 8M' 355 178 100 24 $fontSmall ([System.Drawing.Color]::FromArgb(142, 152, 168))
$grpDevice.Controls.Add($lblBitrateHint)

$chkWeak = New-Object DarkCheckBox
$chkWeak.Text = 'Weak link'
$chkWeak.AutoSize = $false
$chkWeak.Size = New-Object System.Drawing.Size(82, 18)
$chkWeak.Location = New-Object System.Drawing.Point($col1X, 210)
$chkWeak.Font = $fontUI
Style-DarkCheck $chkWeak
$grpDevice.Controls.Add($chkWeak)
$weakHintX = $col1X + 82
$lblWeakHint = New-DarkLabel '(halve bitrate, force H.264)' $weakHintX 210 140 18 $fontSmall ([System.Drawing.Color]::FromArgb(142, 152, 168))
$grpDevice.Controls.Add($lblWeakHint)

$chkBlankKb = New-Object DarkCheckBox
$chkBlankKb.Text = 'Use blank keyboard method'
$chkBlankKb.AutoSize = $false
$chkBlankKb.Size = New-Object System.Drawing.Size(226, 18)
$chkBlankKb.Location = New-Object System.Drawing.Point($col2X, 210)
$chkBlankKb.Font = $fontUI
Style-DarkCheck $chkBlankKb
$grpDevice.Controls.Add($chkBlankKb)

$lblExtra = New-DarkLabel 'Extra scrcpy args' $col1X 234 $colW
$grpDevice.Controls.Add($lblExtra)
$txtExtra = New-DarkTextBox $grpDevice $col1X 248 448 24

$lblPresets = New-DarkLabel 'Presets' $col1X 280 44 26 $fontSmall ([System.Drawing.Color]::FromArgb(152, 162, 179))
$grpDevice.Controls.Add($lblPresets)

# Presets are loaded from presets.json (no built-in presets). The dropdown
# applies the chosen preset; Save/Edit/Delete manage them.
$cboPresets = New-Object DarkComboBox
$cboPresets.DropDownStyle = 'DropDownList'
$cboPresets.Location = New-Object System.Drawing.Point(58, 280)
$cboPresets.Size = New-Object System.Drawing.Size(306, 26)
$grpDevice.Controls.Add($cboPresets)
$iconFont = New-Object System.Drawing.Font('Segoe MDL2 Assets', 11)
$btnSavePreset = New-Object System.Windows.Forms.Button
$btnSavePreset.Text = [string][char]0xE74E
$btnSavePreset.AccessibleName = 'Save preset'
$btnSavePreset.Location = New-Object System.Drawing.Point(370, 280)
$btnSavePreset.Size = New-Object System.Drawing.Size(26, 26)
Style-DarkButton $btnSavePreset 26 $true
$btnSavePreset.Font = $iconFont
$grpDevice.Controls.Add($btnSavePreset)
$btnEditPresets = New-Object System.Windows.Forms.Button
$btnEditPresets.Text = [string][char]0xE70F
$btnEditPresets.AccessibleName = 'Edit preset'
$btnEditPresets.Location = New-Object System.Drawing.Point(402, 280)
$btnEditPresets.Size = New-Object System.Drawing.Size(26, 26)
Style-DarkButton $btnEditPresets 26 $true
$btnEditPresets.Font = $iconFont
$grpDevice.Controls.Add($btnEditPresets)
$btnDeletePreset = New-Object System.Windows.Forms.Button
$btnDeletePreset.Text = [string][char]0xE711
$btnDeletePreset.AccessibleName = 'Delete preset'
$btnDeletePreset.Location = New-Object System.Drawing.Point(434, 280)
$btnDeletePreset.Size = New-Object System.Drawing.Size(26, 26)
Style-DarkButton $btnDeletePreset 26 $true
$btnDeletePreset.Font = $iconFont
$btnDeletePreset.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 90)
$grpDevice.Controls.Add($btnDeletePreset)

# --- Action bar -------------------------------------------------------------

$btnConnect = New-Object System.Windows.Forms.Button
$btnConnect.Text = 'Connect'
$btnConnect.Location = New-Object System.Drawing.Point(172, 10)
$btnConnect.Size = New-Object System.Drawing.Size(104, 28)
Style-DarkButton $btnConnect 28
$btnConnect.Font = $fontBold
$btnConnect.BackColor = [System.Drawing.Color]::FromArgb(96, 150, 102)
$btnConnect.ForeColor = [System.Drawing.Color]::White
try { $btnConnect.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(122, 178, 130) } catch { }
$form.Controls.Add($btnConnect)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = 'Stop'
$btnStop.Location = New-Object System.Drawing.Point(282, 10)
$btnStop.Size = New-Object System.Drawing.Size(52, 28)
Style-DarkButton $btnStop 28
$btnStop.Enabled = $false
$form.Controls.Add($btnStop)

$btnScreen = New-Object System.Windows.Forms.Button
$btnScreen.Text = 'Screen'
$btnScreen.Location = New-Object System.Drawing.Point(340, 10)
$btnScreen.Size = New-Object System.Drawing.Size(68, 28)
Style-DarkButton $btnScreen 28
$btnScreen.ForeColor = [System.Drawing.Color]::FromArgb(240, 165, 99)
try { $btnScreen.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(138, 90, 51) } catch { }
$form.Controls.Add($btnScreen)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = 'Idle'
$lblStatus.AutoSize = $false
$lblStatus.Location = New-Object System.Drawing.Point(416, 10)
$lblStatus.Size = New-Object System.Drawing.Size(116, 28)
$lblStatus.TextAlign = 'MiddleLeft'
$lblStatus.Font = $fontSmall
$lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(174, 183, 198)
$lblStatus.BackColor = [System.Drawing.Color]::Transparent
$form.Controls.Add($lblStatus)

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = 'Clear log'
$btnClear.Location = New-Object System.Drawing.Point(90, 400)
$btnClear.Size = New-Object System.Drawing.Size(72, 26)
Style-DarkButton $btnClear 26
$btnClear.Font = $fontSmall
$form.Controls.Add($btnClear)

# --- Options / settings load ------------------------------------------------

Load-Settings
[void](Initialize-Tooling)
$chkFastKeys.Checked = [bool]$script:FastKeys
$chkStayConnected.Checked = [bool]$script:StayConnected
$chkFastKeys.Add_CheckedChanged({
    $script:FastKeys = [bool]$chkFastKeys.Checked
    Save-Settings
    if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
        try { $script:RemoteView.FastKeys = [bool]$script:FastKeys } catch { }
    }
})
$chkStayConnected.Add_CheckedChanged({
    $script:StayConnected = [bool]$chkStayConnected.Checked
    Save-Settings
})

# The details live in tooltips on hover so the main window stays compact.
$script:FastTip = New-Object System.Windows.Forms.ToolTip
$script:FastTip.InitialDelay = 250
$script:FastTip.AutoPopDelay = 15000
$script:FastTip.ReshowDelay = 100
$script:FastTip.ShowAlways = $true
$script:FastTip.SetToolTip($chkFastKeys, 'Uses a tiny key helper pushed to /data/local/tmp while the Remote is open; stopped and deleted when it closes. Uncheck for standard ADB keys.')
$script:FastTip.SetToolTip($chkStayConnected, 'Keep the ADB connection open when you close ADB Remote so the next launch is instant. Uncheck to disconnect ADB when the app closes.')
$script:FastTip.SetToolTip($chkBlankKb, 'Hides the keyboard without a flash. Installs a small app on the device.')
$script:FastTip.SetToolTip($btnTools, 'View, install, or reinstall the ADB and scrcpy tools used by ADB Remote.')
$script:FastTip.SetToolTip($btnDefaultSize, 'Return the Remote window to its default size (244x392).')
$script:FastTip.SetToolTip($btnConnect, 'When a viewing window is open and the device settings have changed, this becomes Apply settings: click it to close and reopen the viewing window with the current settings.')
$btnTools.Add_Click({ Show-ToolsDialog $false })

# --- Log --------------------------------------------------------------------

$grpLog = New-Object System.Windows.Forms.Panel
$grpLog.Location = New-Object System.Drawing.Point(12, 438)
$grpLog.Size = New-Object System.Drawing.Size(632, 176)
$grpLog.BackColor = [System.Drawing.Color]::FromArgb(36, 40, 48)
$grpLog.Visible = $false
$form.Controls.Add($grpLog)

$lblLogTitle = New-DarkLabel 'LOG' 10 6 100 13 $fontSmallBold ([System.Drawing.Color]::FromArgb(127, 138, 155))
$grpLog.Controls.Add($lblLogTitle)

$script:LogBox = New-Object DarkLogView
$script:LogBox.Multiline = $true
$script:LogBox.ReadOnly = $true
$script:LogBox.ScrollBars = 'Vertical'
$script:LogBox.WordWrap = $true
$script:LogBox.Location = New-Object System.Drawing.Point(10, 24)
$script:LogBox.Size = New-Object System.Drawing.Size(612, 142)
$script:LogBox.BackColor = [System.Drawing.Color]::FromArgb(20, 23, 28)
$script:LogBox.ForeColor = [System.Drawing.Color]::FromArgb(207, 227, 255)
$script:LogBox.BorderStyle = 'None'
$script:LogBox.Font = $fontMono
$grpLog.Controls.Add($script:LogBox)

if ($script:LogExpanded) {
    $grpLog.Visible = $true
    $form.ClientSize = New-Object System.Drawing.Size($script:UiWidth, $script:UiExpandedH)
    $btnLogToggle.Text = 'Hide log'
} else {
    $grpLog.Visible = $false
    $form.ClientSize = New-Object System.Drawing.Size($script:UiWidth, $script:UiCollapsedH)
    $btnLogToggle.Text = 'Show log'
}

$btnLogToggle.Add_Click({
    $script:LogExpanded = -not $script:LogExpanded
    if ($script:LogExpanded) {
        $grpLog.Visible = $true
        $form.ClientSize = New-Object System.Drawing.Size($script:UiWidth, $script:UiExpandedH)
        $btnLogToggle.Text = 'Hide log'
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.ScrollToCaret()
    } else {
        $grpLog.Visible = $false
        $form.ClientSize = New-Object System.Drawing.Size($script:UiWidth, $script:UiCollapsedH)
        $btnLogToggle.Text = 'Show log'
    }
    Save-Settings
})

# ---------------------------------------------------------------------------
# Field <-> device data
# ---------------------------------------------------------------------------

$script:AudioMap = @('off', 'aac', 'dup')
$script:CodecMap = @('auto', 'h264', 'h265')

function Load-DeviceToFields {
    param($d)
    $script:Loading = $true
    $txtName.Text = [string]$d.name
    $txtAddress.Text = [string]$d.address
    $ai = [Array]::IndexOf($script:AudioMap, [string]$d.audio)
    if ($ai -lt 0) { $ai = 0 }
    $cboAudio.SelectedIndex = $ai
    $ci = [Array]::IndexOf($script:CodecMap, [string]$d.codec)
    if ($ci -lt 0) { $ci = 0 }
    $cboCodec.SelectedIndex = $ci
    $v = [int]$d.maxsize
    if ($v -lt $nudSize.Minimum) { $v = [int]$nudSize.Minimum }
    if ($v -gt $nudSize.Maximum) { $v = [int]$nudSize.Maximum }
    $nudSize.Value = $v
    $v = [int]$d.fps
    if ($v -lt $nudFps.Minimum) { $v = [int]$nudFps.Minimum }
    if ($v -gt $nudFps.Maximum) { $v = [int]$nudFps.Maximum }
    $nudFps.Value = $v
    $v = [int]$d.buffer
    if ($v -lt $nudBuffer.Minimum) { $v = [int]$nudBuffer.Minimum }
    if ($v -gt $nudBuffer.Maximum) { $v = [int]$nudBuffer.Maximum }
    $nudBuffer.Value = $v
    $db = ([string]$d.bitrate).Trim(); if (-not $db) { $db = '8M' }
    $txtBitrate.Text = $db
    $chkWeak.Checked = [bool]$d.weak
    $chkBlankKb.Checked = [bool]$d.blankkb
    $txtExtra.Text = [string]$d.extra
    $script:Loading = $false
    Update-DeviceInfoLabel
}

function Save-FieldsToDevice {
    param([int]$Index)
    if ($Index -lt 0 -or $Index -ge $script:Devices.Count) { return }
    $d = $script:Devices[$Index]
    $n = $txtName.Text.Trim()
    if (-not $n) { $n = 'Device' }
    $d.name = $n
    $d.address = $txtAddress.Text.Trim()
    $d.audio = $script:AudioMap[[Math]::Max(0, $cboAudio.SelectedIndex)]
    $d.codec = $script:CodecMap[[Math]::Max(0, $cboCodec.SelectedIndex)]
    $d.maxsize = [int]$nudSize.Value
    $d.fps = [int]$nudFps.Value
    $dbr = $txtBitrate.Text.Trim()
    if (-not $dbr) { $dbr = '8M'; $txtBitrate.Text = '8M' }
    $d.bitrate = $dbr
    $d.buffer = [int]$nudBuffer.Value
    $d.weak = [bool]$chkWeak.Checked
    $d.blankkb = [bool]$chkBlankKb.Checked
    $d.extra = $txtExtra.Text.Trim()
}

function Update-ListItem {
    param([int]$Index)
    if ($Index -lt 0 -or $Index -ge $script:Devices.Count) { return }
    if ($Index -lt $lstDevices.Items.Count) {
        $n = [string]$script:Devices[$Index].name
        if ($n) { $lstDevices.Items[$Index] = $n } else { $lstDevices.Items[$Index] = '(unnamed)' }
    }
}

function Get-CurrentPresetValues {
    return [ordered]@{
        audio = $script:AudioMap[[Math]::Max(0, $cboAudio.SelectedIndex)]
        codec = $script:CodecMap[[Math]::Max(0, $cboCodec.SelectedIndex)]
        maxsize = [int]$nudSize.Value
        fps = [int]$nudFps.Value
        bitrate = $(if (([string]$txtBitrate.Text).Trim()) { ([string]$txtBitrate.Text).Trim() } else { '8M' })
        buffer = [int]$nudBuffer.Value
        weak = [bool]$chkWeak.Checked
        blankkb = [bool]$chkBlankKb.Checked
        extra = ([string]$txtExtra.Text).Trim()
    }
}

function Get-PresetSummary {
    param($Preset)
    if (-not $Preset) { return '' }
    $a = [string]$Preset.audio; if (-not $a) { $a = 'off' }
    $c = [string]$Preset.codec; if (-not $c) { $c = 'auto' }
    $br = [string]$Preset.bitrate; if (-not $br) { $br = 'default' }
    return "Codec $c, size $($Preset.maxsize), FPS $($Preset.fps), bitrate $br, audio $a, buffer $($Preset.buffer)"
}

function Apply-PresetObject {
    param($Preset)
    if (-not $Preset) { return }
    $script:Loading = $true
    try {
        $ai = [Array]::IndexOf($script:AudioMap, [string]$Preset.audio)
        if ($ai -lt 0) { $ai = 0 }
        $cboAudio.SelectedIndex = $ai
        $ci = [Array]::IndexOf($script:CodecMap, [string]$Preset.codec)
        if ($ci -lt 0) { $ci = 0 }
        $cboCodec.SelectedIndex = $ci
        $v = [int]$Preset.maxsize; if ($v -lt 0) { $v = 0 }; if ($v -gt 4096) { $v = 4096 }
        $nudSize.Value = $v
        $v = [int]$Preset.fps; if ($v -lt 0) { $v = 0 }; if ($v -gt 240) { $v = 240 }
        $nudFps.Value = $v
        $v = [int]$Preset.buffer; if ($v -lt 0) { $v = 0 }; if ($v -gt 5000) { $v = 5000 }
        $nudBuffer.Value = $v
        $pbr = ([string]$Preset.bitrate).Trim(); if (-not $pbr) { $pbr = '8M' }
        $txtBitrate.Text = $pbr
        $chkWeak.Checked = [bool]$Preset.weak
        $chkBlankKb.Checked = [bool]$Preset.blankkb
        $txtExtra.Text = [string]$Preset.extra
    } finally {
        $script:Loading = $false
    }
    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        Save-FieldsToDevice $script:CurrentIndex
        Save-Devices
    }
    Write-Log ("Preset applied: $($Preset.name) - " + (Get-PresetSummary $Preset))
    Refresh-ConnectButton
}

function Apply-PresetByName {
    param([string]$Name)
    $dev = Get-CurrentDeviceName
    $p = Find-PresetByName $Name $dev
    if ($p) { Apply-PresetObject $p } else { Write-Log "Preset not found for ${dev}: $Name" }
}

function Apply-ActivePresetForCurrentDevice {
    $devName = Get-CurrentDeviceName
    if (-not $devName -or $script:CurrentIndex -lt 0 -or $script:CurrentIndex -ge $script:Devices.Count) {
        Refresh-PresetUi
        return
    }
    $d = $script:Devices[$script:CurrentIndex]
    $ap = ([string]$d.activePreset).Trim()
    $p = $null
    if ($ap) { $p = Find-PresetByName $ap $devName }
    if (-not $p) {
        $p = Get-DefaultPresetForDevice $devName
        if (-not $p) {
            Ensure-DeviceDefaults
            $p = Get-DefaultPresetForDevice $devName
        }
        if ($p) { $d.activePreset = [string]$p.name; Save-Devices }
    }
    if ($p) {
        $script:SelectedPresetName = [string]$p.name
        Apply-PresetObject $p
    } else {
        $script:SelectedPresetName = ''
    }
    Refresh-PresetUi
}

function Commit-NumericField {
    param($Nud, [int]$Min, [int]$Max)
    if (-not $Nud -or $Nud.IsDisposed) { return }
    $t = ([string]$Nud.Text).Trim()
    $v = 0
    if ([int]::TryParse($t, [ref]$v)) {
        if ($v -lt $Min) { $v = $Min }
        if ($v -gt $Max) { $v = $Max }
        if ([int]$Nud.Value -ne $v) { $Nud.Value = $v }
    } else {
        $Nud.Text = [string]$Nud.Value
    }
}

function Sync-ActiveDeviceState {
    # Manual field edits update the device's current settings only. They are NOT
    # written into the active preset until the user saves through Save...
    if ($script:Loading) { return }
    $i = $script:CurrentIndex
    if ($i -lt 0 -or $i -ge $script:Devices.Count) { return }
    Save-FieldsToDevice $i
    Save-Devices
    Refresh-PresetUi
    Refresh-ConnectButton
}

function Get-DeviceSettingsSnapshot {
    param($Device)
    if (-not $Device) { return $null }
    $br = ([string]$Device.bitrate).Trim(); if (-not $br) { $br = '8M' }
    return @{
        audio = ([string]$Device.audio).Trim().ToLowerInvariant()
        codec = ([string]$Device.codec).Trim().ToLowerInvariant()
        maxsize = [int]$Device.maxsize
        fps = [int]$Device.fps
        bitrate = $br.ToUpperInvariant()
        buffer = [int]$Device.buffer
        weak = [bool]$Device.weak
        blankkb = [bool]$Device.blankkb
        extra = ([string]$Device.extra).Trim()
    }
}

function Get-PresetSettingsSnapshot {
    param($Preset)
    if (-not $Preset) { return $null }
    $br = ([string]$Preset.bitrate).Trim(); if (-not $br) { $br = '8M' }
    return @{
        audio = ([string]$Preset.audio).Trim().ToLowerInvariant()
        codec = ([string]$Preset.codec).Trim().ToLowerInvariant()
        maxsize = [int]$Preset.maxsize
        fps = [int]$Preset.fps
        bitrate = $br.ToUpperInvariant()
        buffer = [int]$Preset.buffer
        weak = [bool]$Preset.weak
        blankkb = [bool]$Preset.blankkb
        extra = ([string]$Preset.extra).Trim()
    }
}

function Test-DeviceSettingsDirty {
    param($Device, [string]$DeviceName = '')
    if (-not $Device) { return $false }
    $devName = ([string]$DeviceName).Trim()
    if (-not $devName) { $devName = ([string]$Device.name).Trim() }
    $ap = ([string]$Device.activePreset).Trim()
    if (-not $devName -or -not $ap) { return $true }
    $p = Find-PresetByName $ap $devName
    if (-not $p) { return $true }
    $dv = Get-DeviceSettingsSnapshot $Device
    $pv = Get-PresetSettingsSnapshot $p
    foreach ($k in @('audio', 'codec', 'maxsize', 'fps', 'bitrate', 'buffer', 'weak', 'blankkb', 'extra')) {
        if ("$($dv[$k])" -ne "$($pv[$k])") { return $true }
    }
    return $false
}

function Get-DeviceSettingsKey {
    param($Device)
    $s = Get-DeviceSettingsSnapshot $Device
    if (-not $s) { return '' }
    return "a=$($s.audio);c=$($s.codec);m=$($s.maxsize);f=$($s.fps);b=$($s.bitrate);bf=$($s.buffer);w=$($s.weak);k=$($s.blankkb);x=$($s.extra)"
}

function Get-ActiveViewingSessionForCurrentDevice {
    $i = $script:CurrentIndex
    if ($i -lt 0 -or $i -ge $script:Devices.Count) { return $null }
    $addr = ([string]$script:Devices[$i].address).Trim()
    if (-not $addr) { return $null }
    foreach ($s in @($script:ScrcpySessions)) {
        try {
            if ($s.Proc -and -not $s.Proc.HasExited -and (([string]$s.Address).Trim() -ieq $addr)) { return $s }
        } catch { }
    }
    return $null
}

function Test-CurrentViewingPending {
    $i = $script:CurrentIndex
    if ($i -lt 0 -or $i -ge $script:Devices.Count) { return $false }
    $dev = $script:Devices[$i]
    $curKey = Get-DeviceSettingsKey $dev
    $s = Get-ActiveViewingSessionForCurrentDevice
    if ($s) {
        $startKey = ''
        if ($s.PSObject.Properties.Name -contains 'SettingsKey') { $startKey = [string]$s.SettingsKey }
        if (-not $startKey) { return $true }
        return ($curKey -ne $startKey)
    }
    # No viewing window open: show Apply settings for unsaved changes that have
    # not yet been applied/acknowledged through Connect.
    if (Test-DeviceSettingsDirty $dev) {
        $addr = ([string]$dev.address).Trim()
        if ($addr -and $script:AppliedSettingsKeys.ContainsKey($addr)) {
            return ($curKey -ne [string]$script:AppliedSettingsKeys[$addr])
        }
        return $true
    }
    return $false
}

function Update-ConnectButtonAppearance {
    param([bool]$Connected)
    if (-not $btnConnect -or $btnConnect.IsDisposed) { return }
    if (-not $Connected) {
        $btnConnect.Text = 'Connect'
        $btnConnect.BackColor = [System.Drawing.Color]::FromArgb(96, 150, 102)
        $btnConnect.ForeColor = [System.Drawing.Color]::White
        try { $btnConnect.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(122, 178, 130) } catch { }
        return
    }
    $pending = $false
    try { $pending = Test-CurrentViewingPending } catch { }
    if ($pending) {
        $btnConnect.Text = 'Apply settings'
        $btnConnect.BackColor = [System.Drawing.Color]::FromArgb(217, 119, 47)
        $btnConnect.ForeColor = [System.Drawing.Color]::White
        try { $btnConnect.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(240, 165, 99) } catch { }
    } else {
        $btnConnect.Text = 'Connected'
        $btnConnect.BackColor = [System.Drawing.Color]::FromArgb(47, 158, 110)
        $btnConnect.ForeColor = [System.Drawing.Color]::White
        try { $btnConnect.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(63, 176, 124) } catch { }
    }
}

function Update-LedViewerState {
    if (-not $script:RemoteView -or $script:RemoteView.IsDisposed) { return }
    $open = $false
    try { $open = ($null -ne (Get-ActiveViewingSessionForCurrentDevice)) } catch { }
    try { $script:RemoteView.ViewerOpen = [bool]$open } catch { }
}

function Refresh-ConnectButton {
    $conn = $false
    if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
        try { $conn = [bool]$script:RemoteView.IsConnected } catch { }
    }
    $script:UiConnected = $conn
    Update-ConnectButtonAppearance $conn
    Update-DeviceInfoLabel
    Update-LedViewerState
}

function Remove-PresetByName {
    param([string]$Name)
    $dev = Get-CurrentDeviceName
    $i = Find-PresetIndex $Name $dev
    if ($i -lt 0) { return }
    $pname = [string]$script:Presets[$i].name
    if ([bool]$script:Presets[$i].isDefault) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "The default preset is tied to $dev and cannot be deleted. Remove the device instead.", 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $msg = "Delete preset '$pname'?"
    if ($dev) { $msg = "Delete preset '$pname' for $dev?" }
    $ans = [System.Windows.Forms.MessageBox]::Show($form, $msg, 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $script:Presets.RemoveAt($i)
    if ($script:SelectedPresetName -ieq $pname) { $script:SelectedPresetName = '' }
    Save-Presets
    Apply-ActivePresetForCurrentDevice
    Write-Log "Preset deleted: $pname ($dev)"
}

function Edit-PresetByName {
    param([string]$Name)
    $dev = Get-CurrentDeviceName
    $p = Find-PresetByName $Name $dev
    if (-not $p) { return }
    Show-PresetDialog $p $false $dev
}

function Refresh-PresetUi {
    if (-not $cboPresets -or $cboPresets.IsDisposed) { return }
    $dev = Get-CurrentDeviceName
    $dirty = $false
    if ($dev -and $script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        $dirty = Test-DeviceSettingsDirty $script:Devices[$script:CurrentIndex] $dev
    }
    $script:LoadingPresets = $true
    try {
        $cboPresets.BeginUpdate()
        $cboPresets.Items.Clear()
        $sel = -1
        $count = 0
        if ($dev) {
            if ($dirty) { [void]$cboPresets.Items.Add('(Unsaved settings)') }
            $targetName = ''
            if (-not $dirty) {
                $targetName = ([string]$script:SelectedPresetName).Trim()
                if (-not $targetName) { $targetName = ([string]$script:Devices[$script:CurrentIndex].activePreset).Trim() }
            }
            # List the device's (default) preset first, then additional presets.
            for ($pass = 0; $pass -lt 2; $pass++) {
                for ($i = 0; $i -lt $script:Presets.Count; $i++) {
                    if (([string]$script:Presets[$i].device).Trim() -ine $dev) { continue }
                    $isDef = [bool]$script:Presets[$i].isDefault
                    if ($pass -eq 0 -and -not $isDef) { continue }
                    if ($pass -eq 1 -and $isDef) { continue }
                    $n = [string]$script:Presets[$i].name
                    [void]$cboPresets.Items.Add($n)
                    if (-not $dirty -and $targetName -and ($n -ieq $targetName)) { $sel = $cboPresets.Items.Count - 1 }
                    $count++
                }
            }
            if ($dirty) {
                $sel = 0
                $script:SelectedPresetName = ''
            }
        }
        if (-not $dirty -and $sel -lt 0) { $script:SelectedPresetName = '' }
        $cboPresets.SelectedIndex = $sel
        $cboPresets.EndUpdate()
    } finally {
        $script:LoadingPresets = $false
    }
    $has = ($dev -ne '' -and $count -gt 0)
    $cboPresets.Enabled = $has
    $btnSavePreset.Enabled = ($dev -ne '')
    $selIsDefault = $false
    if (-not $dirty -and $has -and $cboPresets.SelectedIndex -ge 0) {
        $selName = [string]$cboPresets.Items[$cboPresets.SelectedIndex]
        $pi = Find-PresetIndex $selName $dev
        if ($pi -ge 0) { $selIsDefault = [bool]$script:Presets[$pi].isDefault }
    }
    $btnEditPresets.Enabled = ($has -and -not $dirty -and $cboPresets.SelectedIndex -ge 0)
    $btnDeletePreset.Enabled = ($has -and -not $dirty -and $cboPresets.SelectedIndex -ge 0 -and -not $selIsDefault)
}

function Show-PresetDialog {
    param($Preset, [bool]$IsNew, [string]$DeviceName = '')
    if (-not $Preset) { return }
    if (-not $DeviceName) {
        if ($Preset.device) { $DeviceName = [string]$Preset.device } else { $DeviceName = Get-CurrentDeviceName }
    }
    $origIdx = -1
    $origName = [string]$Preset.name
    $isDefPreset = $false
    if (-not $IsNew) {
        $origIdx = Find-PresetIndex $origName $DeviceName
        $isDefPreset = [bool]$Preset.isDefault
    }
    $dlg = New-Object System.Windows.Forms.Form
    $titleBase = 'Save preset'
    if (-not $IsNew) { $titleBase = 'Edit preset' }
    if ($DeviceName) { $dlg.Text = $titleBase + ' - ' + $DeviceName } else { $dlg.Text = $titleBase }
    $dlg.ClientSize = New-Object System.Drawing.Size(484, 392)
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.StartPosition = 'CenterParent'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.Font = $fontUI
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)

    if ($IsNew) {
        $lblPName = New-FieldLabel 'Save to' 14 14 128
        $dlg.Controls.Add($lblPName)
        $txtPName = New-Object System.Windows.Forms.ComboBox
        $txtPName.DropDownStyle = 'DropDown'
        $txtPName.Location = New-Object System.Drawing.Point(148, 11)
        $txtPName.Size = New-Object System.Drawing.Size(314, 22)
        if ($DeviceName) {
            for ($pass = 0; $pass -lt 2; $pass++) {
                for ($i = 0; $i -lt $script:Presets.Count; $i++) {
                    if (([string]$script:Presets[$i].device).Trim() -ine $DeviceName) { continue }
                    $isDef = [bool]$script:Presets[$i].isDefault
                    if ($pass -eq 0 -and -not $isDef) { continue }
                    if ($pass -eq 1 -and $isDef) { continue }
                    [void]$txtPName.Items.Add([string]$script:Presets[$i].name)
                }
            }
        }
        $txtPName.Text = 'New preset...'
        $dlg.Controls.Add($txtPName)
    } else {
        $lblPName = New-FieldLabel 'Preset name' 14 14 128
        $dlg.Controls.Add($lblPName)
        $txtPName = New-Object System.Windows.Forms.TextBox
        $txtPName.Location = New-Object System.Drawing.Point(148, 11)
        $txtPName.Size = New-Object System.Drawing.Size(314, 22)
        $txtPName.Text = [string]$Preset.name
        if ($isDefPreset) { $txtPName.ReadOnly = $true }
        $dlg.Controls.Add($txtPName)
    }

    $lblPAudio = New-FieldLabel 'Audio' 14 48 128
    $dlg.Controls.Add($lblPAudio)
    $cboPAudio = New-Object System.Windows.Forms.ComboBox
    $cboPAudio.DropDownStyle = 'DropDownList'
    $cboPAudio.Location = New-Object System.Drawing.Point(148, 45)
    $cboPAudio.Size = New-Object System.Drawing.Size(180, 22)
    [void]$cboPAudio.Items.AddRange(@('Off', 'AAC', 'AAC (duplicate)'))
    $pai = [Array]::IndexOf($script:AudioMap, [string]$Preset.audio)
    if ($pai -lt 0) { $pai = 0 }
    $cboPAudio.SelectedIndex = $pai
    $dlg.Controls.Add($cboPAudio)

    $lblPCodec = New-FieldLabel 'Video codec' 14 82 128
    $dlg.Controls.Add($lblPCodec)
    $cboPCodec = New-Object System.Windows.Forms.ComboBox
    $cboPCodec.DropDownStyle = 'DropDownList'
    $cboPCodec.Location = New-Object System.Drawing.Point(148, 79)
    $cboPCodec.Size = New-Object System.Drawing.Size(180, 22)
    [void]$cboPCodec.Items.AddRange(@('Auto', 'H.264', 'H.265'))
    $pci = [Array]::IndexOf($script:CodecMap, [string]$Preset.codec)
    if ($pci -lt 0) { $pci = 0 }
    $cboPCodec.SelectedIndex = $pci
    $dlg.Controls.Add($cboPCodec)

    $lblPSize = New-FieldLabel 'Max size (0 = native)' 14 116 128
    $dlg.Controls.Add($lblPSize)
    $nudPSize = New-Object System.Windows.Forms.NumericUpDown
    $nudPSize.Location = New-Object System.Drawing.Point(148, 113)
    $nudPSize.Size = New-Object System.Drawing.Size(80, 22)
    $nudPSize.Minimum = 0
    $nudPSize.Maximum = 4096
    $psz = [int]$Preset.maxsize; if ($psz -lt 0) { $psz = 0 }; if ($psz -gt 4096) { $psz = 4096 }
    $nudPSize.Value = $psz
    $dlg.Controls.Add($nudPSize)

    $lblPFps = New-FieldLabel 'FPS (0 = native)' 14 150 128
    $dlg.Controls.Add($lblPFps)
    $nudPFps = New-Object System.Windows.Forms.NumericUpDown
    $nudPFps.Location = New-Object System.Drawing.Point(148, 147)
    $nudPFps.Size = New-Object System.Drawing.Size(80, 22)
    $nudPFps.Minimum = 0
    $nudPFps.Maximum = 240
    $pfps = [int]$Preset.fps; if ($pfps -lt 0) { $pfps = 0 }; if ($pfps -gt 240) { $pfps = 240 }
    $nudPFps.Value = $pfps
    $dlg.Controls.Add($nudPFps)

    $lblPBitrate = New-FieldLabel 'Video bitrate' 14 184 128
    $dlg.Controls.Add($lblPBitrate)
    $txtPBitrate = New-Object System.Windows.Forms.ComboBox
    $txtPBitrate.DropDownStyle = 'DropDown'
    $txtPBitrate.Location = New-Object System.Drawing.Point(148, 181)
    $txtPBitrate.Size = New-Object System.Drawing.Size(100, 22)
    [void]$txtPBitrate.Items.AddRange(@('400K', '600K', '1M', '2M', '4M', '6M', '8M', '12M', '16M', '25M', '50M'))
    $pbr0 = ([string]$Preset.bitrate).Trim(); if (-not $pbr0) { $pbr0 = '8M' }
    $txtPBitrate.Text = $pbr0
    $dlg.Controls.Add($txtPBitrate)
    $lblPBitrateHint = New-FieldLabel 'Default: 8M' 258 184 130
    $lblPBitrateHint.ForeColor = [System.Drawing.Color]::Gray
    $dlg.Controls.Add($lblPBitrateHint)

    $lblPBuffer = New-FieldLabel 'Audio buffer (ms)' 14 218 128
    $dlg.Controls.Add($lblPBuffer)
    $nudPBuffer = New-Object System.Windows.Forms.NumericUpDown
    $nudPBuffer.Location = New-Object System.Drawing.Point(148, 215)
    $nudPBuffer.Size = New-Object System.Drawing.Size(80, 22)
    $nudPBuffer.Minimum = 0
    $nudPBuffer.Maximum = 5000
    $pbuf = [int]$Preset.buffer; if ($pbuf -lt 0) { $pbuf = 0 }; if ($pbuf -gt 5000) { $pbuf = 5000 }
    $nudPBuffer.Value = $pbuf
    $dlg.Controls.Add($nudPBuffer)

    $chkPWeak = New-Object System.Windows.Forms.CheckBox
    $chkPWeak.Text = 'Weak link'
    $chkPWeak.AutoSize = $true
    $chkPWeak.Location = New-Object System.Drawing.Point(14, 250)
    $chkPWeak.Checked = [bool]$Preset.weak
    $dlg.Controls.Add($chkPWeak)
    $pWeakHintX = 14 + [Math]::Max(70, $chkPWeak.PreferredSize.Width) + 4
    $lblPWeakHint = New-FieldLabel '(halve bitrate, force H.264)' $pWeakHintX 250 (250 - $pWeakHintX)
    $dlg.Controls.Add($lblPWeakHint)
    $chkPBlankKb = New-Object System.Windows.Forms.CheckBox
    $chkPBlankKb.Text = 'Use blank keyboard method'
    $chkPBlankKb.AutoSize = $true
    $chkPBlankKb.Location = New-Object System.Drawing.Point(254, 250)
    $chkPBlankKb.Checked = [bool]$Preset.blankkb
    $dlg.Controls.Add($chkPBlankKb)

    $lblPExtra = New-FieldLabel 'Extra scrcpy args' 14 284 128
    $dlg.Controls.Add($lblPExtra)
    $txtPExtra = New-Object System.Windows.Forms.TextBox
    $txtPExtra.Location = New-Object System.Drawing.Point(148, 281)
    $txtPExtra.Size = New-Object System.Drawing.Size(314, 22)
    $txtPExtra.Text = [string]$Preset.extra
    $dlg.Controls.Add($txtPExtra)

    $lblPStatus = New-Object System.Windows.Forms.Label
    $lblPStatus.Text = ''
    $lblPStatus.Location = New-Object System.Drawing.Point(14, 316)
    $lblPStatus.Size = New-Object System.Drawing.Size(456, 20)
    $lblPStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
    $dlg.Controls.Add($lblPStatus)

    $btnPSave = New-Object System.Windows.Forms.Button
    $btnPSave.Text = 'Save'
    $btnPSave.Location = New-Object System.Drawing.Point(280, 348)
    $btnPSave.Size = New-Object System.Drawing.Size(90, 28)
    $dlg.Controls.Add($btnPSave)
    $btnPCancel = New-Object System.Windows.Forms.Button
    $btnPCancel.Text = 'Cancel'
    $btnPCancel.Location = New-Object System.Drawing.Point(378, 348)
    $btnPCancel.Size = New-Object System.Drawing.Size(90, 28)
    $btnPCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($btnPCancel)
    $dlg.AcceptButton = $btnPSave
    $dlg.CancelButton = $btnPCancel

    if (-not $IsNew -and -not $isDefPreset) {
        $btnPDelete = New-Object System.Windows.Forms.Button
        $btnPDelete.Text = 'Delete preset'
        $btnPDelete.Location = New-Object System.Drawing.Point(172, 348)
        $btnPDelete.Size = New-Object System.Drawing.Size(100, 28)
        $dlg.Controls.Add($btnPDelete)
        $btnPDelete.Add_Click({
            if ($origIdx -lt 0 -or $origIdx -ge $script:Presets.Count) { $dlg.Close(); return }
            $pn = [string]$script:Presets[$origIdx].name
            $ans = [System.Windows.Forms.MessageBox]::Show($dlg, "Delete preset '$pn' for $DeviceName?", 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            $script:Presets.RemoveAt($origIdx)
            if ($script:SelectedPresetName -ieq $pn) { $script:SelectedPresetName = '' }
            Save-Presets
            Apply-ActivePresetForCurrentDevice
            Write-Log "Preset deleted: $pn ($DeviceName)"
            $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dlg.Close()
        })
    }

    $btnPSave.Add_Click({
        $pname = $txtPName.Text.Trim()
        if (-not $pname -or $pname -ieq 'New preset...' -or $pname -ieq '(Unsaved settings)' -or $pname -ieq 'Unsaved settings') {
            if ($IsNew) { $lblPStatus.Text = 'Choose an existing preset or type a new name.' }
            else { $lblPStatus.Text = 'Enter a preset name.' }
            return
        }
        $vals = [ordered]@{
            name = $pname
            device = $DeviceName
            isDefault = $isDefPreset
            audio = $script:AudioMap[[Math]::Max(0, $cboPAudio.SelectedIndex)]
            codec = $script:CodecMap[[Math]::Max(0, $cboPCodec.SelectedIndex)]
            maxsize = [int]$nudPSize.Value
            fps = [int]$nudPFps.Value
            bitrate = $(if (([string]$txtPBitrate.Text).Trim()) { ([string]$txtPBitrate.Text).Trim() } else { '8M' })
            buffer = [int]$nudPBuffer.Value
            weak = [bool]$chkPWeak.Checked
            blankkb = [bool]$chkPBlankKb.Checked
            extra = $txtPExtra.Text.Trim()
        }
        $existing = Find-PresetIndex $pname $DeviceName
        if ($IsNew) {
            if ($existing -ge 0) {
                $keepDefault = [bool]$script:Presets[$existing].isDefault
                $vals.isDefault = $keepDefault
                $ans = [System.Windows.Forms.MessageBox]::Show($dlg, "A preset named '$pname' already exists for $DeviceName. Replace it with these settings?", 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
                if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                $script:Presets[$existing] = [pscustomobject]$vals
                $msg = "Preset updated: $pname"
            } else {
                [void]$script:Presets.Add([pscustomobject]$vals)
                $msg = "Preset saved: $pname"
            }
        } else {
            if ($existing -ge 0 -and $existing -ne $origIdx) {
                $lblPStatus.Text = "Another preset for $DeviceName already uses the name '$pname'."
                return
            }
            if ($origIdx -lt 0 -or $origIdx -ge $script:Presets.Count) { $dlg.Close(); return }
            $script:Presets[$origIdx] = [pscustomobject]$vals
            $msg = "Preset updated: $pname"
        }
        Save-Presets
        $script:SelectedPresetName = $pname
        if ($DeviceName -and ((Get-CurrentDeviceName) -ieq $DeviceName)) {
            $cd = $script:Devices[$script:CurrentIndex]
            $apNow = ([string]$cd.activePreset).Trim()
            if ($IsNew -or -not $apNow -or ($apNow -ieq $origName)) {
                $cd.activePreset = $pname
                Save-Devices
            }
            if (([string]$cd.activePreset).Trim() -ieq $pname) {
                $updated = Find-PresetByName $pname $DeviceName
                if ($updated) { Apply-PresetObject $updated }
            }
        }
        Refresh-PresetUi
        Write-Log $msg
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dlg.Close()
    })
    # Commit typed spinner values when leaving the field or switching apps.
    $nudPSize.Add_Leave({ try { Commit-NumericField $nudPSize 0 4096 } catch { } })
    $nudPSize.Add_Validated({ try { Commit-NumericField $nudPSize 0 4096 } catch { } })
    $nudPFps.Add_Leave({ try { Commit-NumericField $nudPFps 0 240 } catch { } })
    $nudPFps.Add_Validated({ try { Commit-NumericField $nudPFps 0 240 } catch { } })
    $nudPBuffer.Add_Leave({ try { Commit-NumericField $nudPBuffer 0 5000 } catch { } })
    $nudPBuffer.Add_Validated({ try { Commit-NumericField $nudPBuffer 0 5000 } catch { } })
    $dlg.Add_Deactivate({
        try {
            Commit-NumericField $nudPSize 0 4096
            Commit-NumericField $nudPFps 0 240
            Commit-NumericField $nudPBuffer 0 5000
        } catch { }
    })
    $dlg.Add_Shown({
        try { $txtPName.Focus() } catch { }
        try { $txtPName.SelectAll() } catch {
            try { $txtPName.SelectionStart = 0; $txtPName.SelectionLength = $txtPName.Text.Length } catch { }
        }
    })
    [void]$dlg.ShowDialog($form)
}

# ---------------------------------------------------------------------------
# Device list events
# ---------------------------------------------------------------------------

$txtName.Add_TextChanged({
    if ($script:Loading) { return }
    $i = $script:CurrentIndex
    if ($i -lt 0 -or $i -ge $script:Devices.Count) { return }
    $oldName = ([string]$script:Devices[$i].name).Trim()
    $n = $txtName.Text.Trim()
    # Changing the selected ListBox item can raise selection events; suppress
    # them while the rename is still in progress so nothing refreshes mid-edit.
    $script:Loading = $true
    try {
        $script:Devices[$i].name = $n
        if ($i -lt $lstDevices.Items.Count) {
            if ($n) { $lstDevices.Items[$i] = $n } else { $lstDevices.Items[$i] = '(unnamed)' }
        }
    } finally {
        $script:Loading = $false
    }
    if ($oldName -and $n -and ($oldName -ine $n)) {
        $changed = $false
        $oldDefault = "$oldName (default)"
        $newDefault = "$n (default)"
        foreach ($p in $script:Presets) {
            if (([string]$p.device).Trim() -ieq $oldName) {
                $p.device = $n
                if ([bool]$p.isDefault) { $p.name = $newDefault }
                $changed = $true
            }
        }
        if (([string]$script:Devices[$i].activePreset).Trim() -ieq $oldDefault) {
            $script:Devices[$i].activePreset = $newDefault
            Save-Devices
        }
        if (([string]$script:SelectedPresetName).Trim() -ieq $oldDefault) {
            $script:SelectedPresetName = $newDefault
        }
        if ($changed) { Save-Presets }
        Refresh-PresetUi
    }
    Update-RemoteDevices
    Refresh-ConnectButton
})

$txtAddress.Add_TextChanged({ Update-RemoteAddress })
# Commit/save text fields when focus leaves them (including switching apps).
$txtName.Add_Leave({ Sync-ActiveDeviceState })
$txtAddress.Add_Leave({
    try { Update-RemoteAddress } catch { }
    Sync-ActiveDeviceState
})

$lstDevices.Add_SelectedIndexChanged({
    if ($script:Loading) { return }
    $newIdx = $lstDevices.SelectedIndex
    if ($newIdx -eq $script:CurrentIndex) { return }
    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        Save-FieldsToDevice $script:CurrentIndex
        Update-ListItem $script:CurrentIndex
    }
    $script:CurrentIndex = $newIdx
    if ($newIdx -ge 0 -and $newIdx -lt $script:Devices.Count) {
        Load-DeviceToFields $script:Devices[$newIdx]
    }
    if ($script:RemoteForm -and -not $script:RemoteForm.IsDisposed) {
        if ($newIdx -ge 0 -and $newIdx -lt $script:Devices.Count) { Set-RemoteTitleText ('ADB Remote - ' + $script:Devices[$newIdx].name) }
        else { Set-RemoteTitleText 'ADB Remote' }
    }
    Update-RemoteDevices
    if ($newIdx -ge 0 -and $newIdx -lt $script:Devices.Count -and -not (Test-DeviceSettingsDirty $script:Devices[$newIdx])) {
        Apply-ActivePresetForCurrentDevice
    } else {
        $script:SelectedPresetName = ''
        Refresh-PresetUi
    }
    Save-Devices
    Refresh-ConnectButton
})

$cboAudio.Add_SelectedIndexChanged({ Sync-ActiveDeviceState })
$cboCodec.Add_SelectedIndexChanged({ Sync-ActiveDeviceState })
$nudSize.Add_ValueChanged({ Sync-ActiveDeviceState })
$nudFps.Add_ValueChanged({ Sync-ActiveDeviceState })
$nudBuffer.Add_ValueChanged({ Sync-ActiveDeviceState })
$chkWeak.Add_CheckedChanged({ Sync-ActiveDeviceState })
$chkBlankKb.Add_CheckedChanged({ Sync-ActiveDeviceState })
$txtBitrate.Add_SelectedIndexChanged({ Sync-ActiveDeviceState })
$txtBitrate.Add_TextChanged({ Sync-ActiveDeviceState })
$txtExtra.Add_TextChanged({ Sync-ActiveDeviceState })
# Typed spinner values are only parsed when the control validates; commit them
# when leaving the field (including when focus moves to another app).
$nudSize.Add_Leave({ try { Commit-NumericField $nudSize 0 4096 } catch { }; Sync-ActiveDeviceState })
$nudSize.Add_Validated({ try { Commit-NumericField $nudSize 0 4096 } catch { }; Sync-ActiveDeviceState })
$nudFps.Add_Leave({ try { Commit-NumericField $nudFps 0 240 } catch { }; Sync-ActiveDeviceState })
$nudFps.Add_Validated({ try { Commit-NumericField $nudFps 0 240 } catch { }; Sync-ActiveDeviceState })
$nudBuffer.Add_Leave({ try { Commit-NumericField $nudBuffer 0 5000 } catch { }; Sync-ActiveDeviceState })
$nudBuffer.Add_Validated({ try { Commit-NumericField $nudBuffer 0 5000 } catch { }; Sync-ActiveDeviceState })
$txtBitrate.Add_Leave({ Sync-ActiveDeviceState })
$txtExtra.Add_Leave({ Sync-ActiveDeviceState })

# Connected device information box at the bottom of the device settings card.
$grpConnectedInfo = New-Object System.Windows.Forms.Panel
$grpConnectedInfo.BorderStyle = 'FixedSingle'
$grpConnectedInfo.Location = New-Object System.Drawing.Point(12, 314)
$grpConnectedInfo.Size = New-Object System.Drawing.Size(448, 56)
$grpConnectedInfo.BackColor = [System.Drawing.Color]::FromArgb(27, 30, 36)
$grpConnectedInfo.Visible = $false
$grpDevice.Controls.Add($grpConnectedInfo)
$lblInfoHeader = New-DarkLabel 'Connected Device Info:' 5 4 436 16 $fontSmallBold ([System.Drawing.Color]::FromArgb(238, 241, 246))
$grpConnectedInfo.Controls.Add($lblInfoHeader)
$lblInfo1 = New-DarkLabel '' 5 20 436 16 $fontSmall ([System.Drawing.Color]::FromArgb(174, 183, 198))
$lblInfo1.AutoEllipsis = $true
$grpConnectedInfo.Controls.Add($lblInfo1)
$lblInfo2 = New-DarkLabel '' 5 36 436 16 $fontSmall ([System.Drawing.Color]::FromArgb(174, 183, 198))
$lblInfo2.AutoEllipsis = $true
$grpConnectedInfo.Controls.Add($lblInfo2)

$form.Add_Deactivate({
    try {
        Commit-NumericField $nudSize 0 4096
        Commit-NumericField $nudFps 0 240
        Commit-NumericField $nudBuffer 0 5000
        Sync-ActiveDeviceState
    } catch { }
})

$btnAdd.Add_Click({
    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        Save-FieldsToDevice $script:CurrentIndex
        Update-ListItem $script:CurrentIndex
    }
    $newDev = [pscustomobject]@{
        name = 'New device'; address = '192.168.1.100:5555'; codec = 'auto'; maxsize = 0; fps = 0;
        bitrate = '8M'; audio = 'off'; buffer = 200; weak = $false; hidekb = $false; blankkb = $false; extra = ''; activePreset = ''; nativeWidth = 0; nativeHeight = 0; deviceModel = ''; deviceManufacturer = ''; androidVersion = ''
    }
    [void]$script:Devices.Add($newDev)
    $script:Loading = $true
    [void]$lstDevices.Items.Add($newDev.name)
    $script:Loading = $false
    Ensure-DeviceDefaults
    $lstDevices.SelectedIndex = $lstDevices.Items.Count - 1
    Update-RemoteDevices
    Save-Devices
    $txtName.Focus()
    $txtName.SelectAll()
})

$btnRemove.Add_Click({
    $idx = $lstDevices.SelectedIndex
    if ($idx -lt 0 -or $idx -ge $script:Devices.Count) { return }
    $name = [string]$script:Devices[$idx].name
    $devName = $name.Trim()
    $pcnt = 0
    if ($devName) {
        foreach ($p in $script:Presets) { if (([string]$p.device).Trim() -ieq $devName) { $pcnt++ } }
    }
    $q = "Remove '$name' from the list?"
    if ($pcnt -gt 0) { $q = "Remove '$name' and its $pcnt preset(s) from the list?" }
    $ans = [System.Windows.Forms.MessageBox]::Show($q, 'ADB Remote', 'YesNo', 'Question')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    if ($devName -and $pcnt -gt 0) {
        for ($j = $script:Presets.Count - 1; $j -ge 0; $j--) {
            if (([string]$script:Presets[$j].device).Trim() -ieq $devName) { $script:Presets.RemoveAt($j) }
        }
        Save-Presets
    }
    $script:Loading = $true
    $script:Devices.RemoveAt($idx)
    $lstDevices.Items.RemoveAt($idx)
    $script:Loading = $false
    $script:CurrentIndex = -1
    if ($lstDevices.Items.Count -gt 0) {
        $next = [Math]::Min($idx, $lstDevices.Items.Count - 1)
        $lstDevices.SelectedIndex = $next
    } else {
        Load-DeviceToFields ([pscustomobject]@{ name = ''; address = ''; codec = 'auto'; maxsize = 0; fps = 0; bitrate = '8M'; audio = 'off'; buffer = 200; weak = $false; blankkb = $false; extra = '' })
    }
    Update-RemoteDevices
    Save-Devices
    if ($lstDevices.Items.Count -eq 0) { $script:SelectedPresetName = ''; Refresh-PresetUi }
})

# ---------------------------------------------------------------------------
# Presets
# ---------------------------------------------------------------------------

Load-Presets
$script:SelectedPresetName = ''
Refresh-PresetUi
$script:FastTip.SetToolTip($cboPresets, 'Choose a preset for the selected device to apply it.')
$script:FastTip.SetToolTip($btnSavePreset, 'Save the current device settings as a preset for the selected device.')
$script:FastTip.SetToolTip($btnEditPresets, 'Edit the selected preset.')
$script:FastTip.SetToolTip($btnDeletePreset, 'Delete the selected preset.')
$cboPresets.Add_SelectedIndexChanged({
    if ($script:LoadingPresets) { return }
    if ($cboPresets.SelectedIndex -lt 0) {
        $script:SelectedPresetName = ''
        $btnDeletePreset.Enabled = $false
        return
    }
    $name = [string]$cboPresets.Items[$cboPresets.SelectedIndex]
    if ($name -eq '(Unsaved settings)') {
        $script:SelectedPresetName = ''
        return
    }
    $script:SelectedPresetName = $name
    $devName = Get-CurrentDeviceName
    if ($devName -and $script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        $script:Devices[$script:CurrentIndex].activePreset = $name
        Save-Devices
    }
    Apply-PresetByName $name
    Refresh-PresetUi
})
$btnEditPresets.Add_Click({
    if ($cboPresets.SelectedIndex -lt 0) { return }
    Edit-PresetByName ([string]$cboPresets.SelectedItem)
})
$btnDeletePreset.Add_Click({
    if ($cboPresets.SelectedIndex -lt 0) { return }
    Remove-PresetByName ([string]$cboPresets.SelectedItem)
})
$btnSavePreset.Add_Click({
    $devName = Get-CurrentDeviceName
    if (-not $devName) {
        [void][System.Windows.Forms.MessageBox]::Show($form, 'Select or add a device first. Presets belong to a device.', 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $vals = Get-CurrentPresetValues
    $suggest = ([string]$script:SelectedPresetName).Trim()
    if (-not $suggest) { $suggest = $devName + ' (default)' }
    $np = [pscustomobject]@{
        name = $suggest; device = $devName; audio = $vals.audio; codec = $vals.codec; maxsize = $vals.maxsize;
        fps = $vals.fps; bitrate = $vals.bitrate; buffer = $vals.buffer; weak = $vals.weak; blankkb = $vals.blankkb; extra = $vals.extra
    }
    Show-PresetDialog $np $true $devName
})

# ---------------------------------------------------------------------------
# Wireless debugging address resolution (Android 11+ mDNS / TLS phones)
# ---------------------------------------------------------------------------

function Resolve-DeviceAddress {
    # Returns ip:port for an IP or IP:port address. For phones with Wireless
    # debugging, the TLS connect port changes, so prefer the port advertised by
    # adb mdns services (the same one adb uses for _adb-tls-connect._tcp).
    param([string]$Addr)
    $a = ([string]$Addr).Trim()
    if (-not $a) { return $a }
    $ip = $a
    if ($ip.Contains(':')) { $ip = $ip.Substring(0, $ip.IndexOf(':')) }
    if ($ip -notmatch '^\d{1,3}(?:\.\d{1,3}){3}$') { return $a }
    $found = ''
    try {
        $m = Invoke-Adb -Arguments @('mdns', 'services') -TimeoutMs 4000
        if ($m.text) {
            foreach ($line in ($m.text -split "`n")) {
                if ($line -match '_adb-tls-connect\._tcp\s+([0-9.]+):(\d+)') {
                    if ($Matches[1] -eq $ip) { $found = "$($Matches[1]):$($Matches[2])"; break }
                }
            }
        }
    } catch { }
    if (-not $found) {
        try {
            $r = Invoke-Adb -Arguments @('devices') -TimeoutMs 4000
            if ($r.text) {
                foreach ($line in ($r.text -split "`n")) {
                    if ($line -match ('^' + [regex]::Escape($ip) + ':(\d+)\s+device\b')) { $found = "${ip}:$($Matches[1])"; break }
                }
            }
        } catch { }
    }
    if ($found) { return $found }
    return $a
}

function Find-DeviceIndexByIp {
    param([string]$Ip)
    for ($i = 0; $i -lt $script:Devices.Count; $i++) {
        $a = ([string]$script:Devices[$i].address).Trim()
        $ai = $a
        if ($ai.Contains(':')) { $ai = $ai.Substring(0, $ai.IndexOf(':')) }
        if ($ai -eq $Ip) { return $i }
    }
    return -1
}

function Apply-DeviceAddress {
    param([int]$Index, [string]$NewAddr)
    if ($Index -lt 0 -or $Index -ge $script:Devices.Count) { return }
    $new = ([string]$NewAddr).Trim()
    $old = ([string]$script:Devices[$Index].address).Trim()
    if (-not $new -or $new -eq $old) { return }
    $script:Devices[$Index].address = $new
    if ($script:CurrentIndex -eq $Index) {
        $wasLoading = $script:Loading
        $script:Loading = $true
        try { $txtAddress.Text = $new } finally { $script:Loading = $wasLoading }
        Update-RemoteAddress
        Save-FieldsToDevice $Index
    }
    Save-Devices
    Write-Log "Using address $new (was $old)."
}

function Resolve-AndApply-DeviceAddress {
    param([int]$Index)
    if ($Index -lt 0 -or $Index -ge $script:Devices.Count) { return '' }
    $old = ([string]$script:Devices[$Index].address).Trim()
    if (-not $old) { return '' }
    $new = Resolve-DeviceAddress $old
    if ($new -and $new -ne $old) { Apply-DeviceAddress $Index $new }
    return ([string]$script:Devices[$Index].address).Trim()
}

# ---------------------------------------------------------------------------
# Find port
# ---------------------------------------------------------------------------

$btnFindPort.Add_Click({
    if (-not (Test-AdbPath $script:AdbExe)) {
        if (-not (Request-InstallTooling 'ADB')) { Write-Log 'ADB is not installed. Use ADB + scrcpy... in the settings window to install it.'; return }
    }
    if ($script:CurrentIndex -ge 0) { Save-FieldsToDevice $script:CurrentIndex }
    $addr = $txtAddress.Text.Trim()
    if (-not $addr) { Write-Log 'Enter an IP address first.'; return }
    $ip = $addr
    if ($ip.Contains(':')) { $ip = $ip.Substring(0, $ip.IndexOf(':')) }
    Write-Log "Looking for wireless debugging port for $ip..."
    $found = Resolve-DeviceAddress $ip
    if ($found -and $found.Contains(':')) {
        if ($script:CurrentIndex -ge 0) {
            Apply-DeviceAddress $script:CurrentIndex $found
            Save-FieldsToDevice $script:CurrentIndex
            Save-Devices
        }
        Write-Log "Found device at $found"
    } else {
        Write-Log "No wireless debugging connection found for $ip. On the phone, enable Wireless debugging, pair if needed, then try Find port again."
    }
})

# ---------------------------------------------------------------------------
# Pair dialog
# ---------------------------------------------------------------------------

function New-QrRandomToken {
    param([int]$Length = 10)
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) { [void]$sb.Append($chars[$b % $chars.Length]) }
    return $sb.ToString()
}

function New-QrPairBitmap {
    param([string]$Content)
    $gen = New-Object QRCoder.QRCodeGenerator
    try {
        $data = $gen.CreateQrCode($Content, [QRCoder.QRCodeGenerator+ECCLevel]::M)
        $qr = New-Object QRCoder.QRCode($data)
        return $qr.GetGraphic(6, [System.Drawing.Color]::Black, [System.Drawing.Color]::White, $true)
    } finally {
        try { $gen.Dispose() } catch { }
    }
}

function Wait-PairedAddress {
    # After pairing, waits for the phone to advertise its connection port.
    # mDNS goes first because "adb devices" can still list the previous port.
    param([string]$Ip, [scriptblock]$KeepWaiting, [int]$Seconds = 15)
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $m = Invoke-Adb -Arguments @('mdns', 'services') -TimeoutMs 2500
        if ($m -and $m.text) {
            foreach ($line in ($m.text -split "`n")) {
                if ($line -match '_adb-tls-connect\._tcp\s+([0-9.]+):(\d+)' -and $Matches[1] -eq $Ip) {
                    return "$($Matches[1]):$($Matches[2])"
                }
            }
        }
        [System.Windows.Forms.Application]::DoEvents()
        if (-not (& $KeepWaiting)) { return '' }
        Start-Sleep -Milliseconds 500
    }
    # Nothing advertised: fall back to a live connection, as Find port does.
    $live = Resolve-DeviceAddress $Ip
    if ($live -and $live.Contains(':')) { return $live }
    return ''
}

function Save-PairedAddress {
    # Stores a freshly paired ip:port on the matching device, or on a blank /
    # placeholder entry. Returns $false when there is no entry to fill in.
    param([string]$Ip, [string]$Address)
    $idx = Find-DeviceIndexByIp $Ip
    if ($idx -lt 0) {
        $placeholder = '192.168.1.100:5555'
        $candidates = @()
        for ($i = 0; $i -lt $script:Devices.Count; $i++) {
            $a = ([string]$script:Devices[$i].address).Trim()
            if (-not $a -or $a -eq $placeholder) { $candidates += $i }
        }
        if ($candidates -contains $script:CurrentIndex) { $idx = $script:CurrentIndex }
        elseif ($candidates.Count -eq 1) { $idx = $candidates[0] }
    }
    if ($idx -lt 0) { return $false }
    if ($lstDevices.SelectedIndex -ne $idx) { $lstDevices.SelectedIndex = $idx }
    $null = Apply-DeviceAddress $idx $Address
    $null = Write-Log "Saved $Address for $($script:Devices[$idx].name)."
    return $true
}
function Show-PairDialog {
    $ip = ''
    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        Save-FieldsToDevice $script:CurrentIndex
        $ip = [string]$script:Devices[$script:CurrentIndex].address
        if ($ip.Contains(':')) { $ip = $ip.Substring(0, $ip.IndexOf(':')) }
    }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Pair wireless debugging'
    $dlg.ClientSize = New-Object System.Drawing.Size(404, 224)
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.StartPosition = 'CenterParent'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.Font = $fontUI
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Text = 'On the phone: Settings > Developer options > Wireless debugging > "Pair device with pairing code". Enter the IP, pairing port and 6-digit code shown there.'
    $lblNote.Location = New-Object System.Drawing.Point(12, 10)
    $lblNote.Size = New-Object System.Drawing.Size(380, 46)
    $dlg.Controls.Add($lblNote)

    $lblIp = New-FieldLabel 'Device IP' 12 66 90
    $dlg.Controls.Add($lblIp)
    $txtPairIp = New-Object System.Windows.Forms.TextBox
    $txtPairIp.Location = New-Object System.Drawing.Point(108, 63)
    $txtPairIp.Size = New-Object System.Drawing.Size(180, 22)
    $txtPairIp.Text = $ip
    $dlg.Controls.Add($txtPairIp)

    $lblPort = New-FieldLabel 'Pairing port' 12 98 90
    $dlg.Controls.Add($lblPort)
    $txtPairPort = New-Object System.Windows.Forms.TextBox
    $txtPairPort.Location = New-Object System.Drawing.Point(108, 95)
    $txtPairPort.Size = New-Object System.Drawing.Size(80, 22)
    $dlg.Controls.Add($txtPairPort)

    $lblCode = New-FieldLabel 'Pairing code' 12 130 90
    $dlg.Controls.Add($lblCode)
    $txtPairCode = New-Object System.Windows.Forms.TextBox
    $txtPairCode.Location = New-Object System.Drawing.Point(108, 127)
    $txtPairCode.Size = New-Object System.Drawing.Size(80, 22)
    $dlg.Controls.Add($txtPairCode)

    $lblPairStatus = New-Object System.Windows.Forms.Label
    $lblPairStatus.Text = ''
    $lblPairStatus.Location = New-Object System.Drawing.Point(12, 156)
    $lblPairStatus.Size = New-Object System.Drawing.Size(380, 20)
    $lblPairStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
    $dlg.Controls.Add($lblPairStatus)

    $btnDoPair = New-Object System.Windows.Forms.Button
    $btnDoPair.Text = 'Pair'
    $btnDoPair.Location = New-Object System.Drawing.Point(204, 184)
    $btnDoPair.Size = New-Object System.Drawing.Size(90, 28)
    $dlg.Controls.Add($btnDoPair)

    $btnCancelPair = New-Object System.Windows.Forms.Button
    $btnCancelPair.Text = 'Cancel'
    $btnCancelPair.Location = New-Object System.Drawing.Point(302, 184)
    $btnCancelPair.Size = New-Object System.Drawing.Size(90, 28)
    $btnCancelPair.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($btnCancelPair)

    $btnPairQr = New-Object System.Windows.Forms.Button
    $btnPairQr.Text = 'Pair with QR code'
    $btnPairQr.Location = New-Object System.Drawing.Point(12, 184)
    $btnPairQr.Size = New-Object System.Drawing.Size(140, 28)
    $dlg.Controls.Add($btnPairQr)

    $dlg.AcceptButton = $btnDoPair
    $dlg.CancelButton = $btnCancelPair

    $btnDoPair.Add_Click({
        $dip = $txtPairIp.Text.Trim()
        $dport = $txtPairPort.Text.Trim()
        $dcode = $txtPairCode.Text.Trim()
        if (-not $dip -or -not $dport -or -not $dcode) {
            $lblPairStatus.Text = 'Enter IP, pairing port and code.'
            return
        }
        $target = "${dip}:${dport}"
        $lblPairStatus.ForeColor = [System.Drawing.Color]::DimGray
        $lblPairStatus.Text = 'Pairing...'
        $dlg.Refresh()
        Write-Log "adb pair $target"
        $r = Invoke-Adb -Arguments @('pair', $target, $dcode) -TimeoutMs 25000
        if ($r.text) { Write-Log $r.text }
        if ($r.text -match 'Successfully paired') {
            Write-Log 'Pairing succeeded.'
            $lblPairStatus.ForeColor = [System.Drawing.Color]::DimGray
            $lblPairStatus.Text = 'Paired. Looking for the connection port...'
            $btnDoPair.Enabled = $false
            $btnPairQr.Enabled = $false
            $dlg.Refresh()
            $resolved = Wait-PairedAddress $dip { $dlg.Visible }
            if (-not $dlg.Visible) { return }
            if ($resolved) {
                Write-Log "Found wireless debugging address $resolved"
                if (Save-PairedAddress $dip $resolved) {
                    $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
                    $dlg.Close()
                    return
                }
                $lblPairStatus.Text = "Paired, but no device here uses $dip. Add one with $resolved."
            } else {
                Write-Log 'Paired, but the connection port did not appear in mDNS.'
                $lblPairStatus.Text = 'Paired, but no connection port appeared. Close this and use Find port.'
            }
            $lblPairStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
            $btnDoPair.Enabled = $true
            $btnPairQr.Enabled = $true
        } else {
            $lblPairStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
            $lblPairStatus.Text = 'Pairing failed - check the port and code.'
        }
    })

    # ---- QR pairing mode ----------------------------------------------------
    $lblQrNote = New-Object System.Windows.Forms.Label
    $lblQrNote.Text = 'On the phone: Settings > Developer options > Wireless debugging > "Pair device with QR code". Scan this code and keep the phone''s pairing screen open.'
    $lblQrNote.Location = New-Object System.Drawing.Point(12, 10)
    $lblQrNote.Size = New-Object System.Drawing.Size(380, 46)
    $lblQrNote.Visible = $false
    $dlg.Controls.Add($lblQrNote)

    $picQr = New-Object System.Windows.Forms.PictureBox
    $picQr.Location = New-Object System.Drawing.Point(77, 60)
    $picQr.Size = New-Object System.Drawing.Size(250, 250)
    $picQr.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::CenterImage
    $picQr.BackColor = [System.Drawing.Color]::White
    $picQr.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $picQr.Visible = $false
    $dlg.Controls.Add($picQr)

    $lblQrStatus = New-Object System.Windows.Forms.Label
    $lblQrStatus.Text = ''
    $lblQrStatus.Location = New-Object System.Drawing.Point(12, 316)
    $lblQrStatus.Size = New-Object System.Drawing.Size(380, 40)
    $lblQrStatus.ForeColor = [System.Drawing.Color]::DimGray
    $lblQrStatus.Visible = $false
    $dlg.Controls.Add($lblQrStatus)

    $btnNewQr = New-Object System.Windows.Forms.Button
    $btnNewQr.Text = 'New code'
    $btnNewQr.Location = New-Object System.Drawing.Point(12, 372)
    $btnNewQr.Size = New-Object System.Drawing.Size(90, 28)
    $btnNewQr.Visible = $false
    $dlg.Controls.Add($btnNewQr)

    $btnUseCode = New-Object System.Windows.Forms.Button
    $btnUseCode.Text = 'Use code instead'
    $btnUseCode.Location = New-Object System.Drawing.Point(108, 372)
    $btnUseCode.Size = New-Object System.Drawing.Size(130, 28)
    $btnUseCode.Visible = $false
    $dlg.Controls.Add($btnUseCode)

    $codeCtrls = @($lblNote, $lblIp, $txtPairIp, $lblPort, $txtPairPort, $lblCode, $txtPairCode, $lblPairStatus, $btnDoPair, $btnPairQr)
    $qrCtrls = @($lblQrNote, $picQr, $lblQrStatus, $btnNewQr, $btnUseCode)
    $qrState = @{ Service = ''; Password = ''; Busy = $false; Active = $false; Done = $false }
    $qrTimer = New-Object System.Windows.Forms.Timer
    $qrTimer.Interval = 650

    $makeQr = {
        try {
            $qrState.Service = 'studio-' + (New-QrRandomToken 10)
            $qrState.Password = (New-QrRandomToken 10)
            $content = 'WIFI:T:ADB;S:' + $qrState.Service + ';P:' + $qrState.Password + ';;'
            $bmp = New-QrPairBitmap $content
            if ($picQr.Image) {
                $oldImg = $picQr.Image
                $picQr.Image = $null
                try { $oldImg.Dispose() } catch { }
            }
            $picQr.Image = $bmp
            $picQr.Refresh()
            $qrState.Done = $false
            $qrState.Busy = $false
            $lblQrStatus.ForeColor = [System.Drawing.Color]::DimGray
            $lblQrStatus.Text = 'Waiting for the phone to scan the code...'
            $qrTimer.Stop()
            $qrTimer.Start()
            $dlg.Refresh()
        } catch {
            $lblQrStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
            $lblQrStatus.Text = 'Could not create the QR code: ' + $_.Exception.Message
        }
    }

    $qrTimer.Add_Tick({
        if ($qrState.Busy -or -not $qrState.Active -or $qrState.Done) { return }
        $qrState.Busy = $true
        try {
            $m = Invoke-Adb -Arguments @('mdns', 'services') -TimeoutMs 2500
            $target = ''
            if ($m -and $m.text) {
                foreach ($line in ($m.text -split "`n")) {
                    if ($line -match '^\s*(\S+)\s+_adb-tls-pairing\._tcp\s+(\d{1,3}(?:\.\d{1,3}){3}):(\d+)') {
                        if ($Matches[1] -eq $qrState.Service) {
                            $target = "$($Matches[2]):$($Matches[3])"
                            break
                        }
                    }
                }
            }
            if (-not $target) { return }
            $qrTimer.Stop()
            $lblQrStatus.ForeColor = [System.Drawing.Color]::DimGray
            $lblQrStatus.Text = "Found the phone at $target. Pairing..."
            $dlg.Refresh()
            Write-Log "adb pair $target (QR code)"
            $r = Invoke-Adb -Arguments @('pair', $target, $qrState.Password) -TimeoutMs 25000
            if ($r.text) { Write-Log $r.text }
            if ($r.text -match 'Successfully paired') {
                Write-Log 'Pairing succeeded.'
                $btnNewQr.Enabled = $false
                $btnUseCode.Enabled = $false
                $dip = $target.Substring(0, $target.IndexOf(':'))
                $resolved = ''
                $lblQrStatus.ForeColor = [System.Drawing.Color]::DimGray
                $lblQrStatus.Text = "Paired. Looking for $dip's connection port..."
                $dlg.Refresh()
                $resolved = Wait-PairedAddress $dip { $qrState.Active -and -not $dlg.IsDisposed }
                if (-not $qrState.Active -or $dlg.IsDisposed) { return }
                if ($resolved) {
                    Write-Log "Found wireless debugging address $resolved"
                    if (Save-PairedAddress $dip $resolved) {
                        $qrState.Done = $true
                        $qrState.Active = $false
                        $qrTimer.Stop()
                        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
                        $dlg.Close()
                        return
                    }
                    $lblQrStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
                    $lblQrStatus.Text = "Paired, but there is no blank or matching device entry to fill in. Add one and use $resolved."
                    $btnNewQr.Enabled = $true
                    $btnUseCode.Enabled = $true
                } else {
                    Write-Log 'Paired, but the connection port did not appear in mDNS.'
                    $lblQrStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
                    $lblQrStatus.Text = 'Paired, but the connection port did not appear. Keep Wireless debugging on, then close and use Find port.'
                    $btnNewQr.Enabled = $true
                    $btnUseCode.Enabled = $true
                }
            } else {
                $lblQrStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
                $lblQrStatus.Text = 'Pairing failed - click New code and scan it again.'
                $btnNewQr.Enabled = $true
                $btnUseCode.Enabled = $true
            }
        } catch {
            $lblQrStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 40, 40)
            $lblQrStatus.Text = 'Pairing error - click New code and try again.'
            $btnNewQr.Enabled = $true
            $btnUseCode.Enabled = $true
        } finally {
            $qrState.Busy = $false
        }
    })

    $enterQr = {
        $qrState.Active = $true
        foreach ($c in $codeCtrls) { $c.Visible = $false }
        foreach ($c in $qrCtrls) { $c.Visible = $true }
        $btnCancelPair.Location = New-Object System.Drawing.Point(302, 372)
        $dlg.AcceptButton = $null
        $dlg.ClientSize = New-Object System.Drawing.Size(404, 412)
        $dlg.Text = 'Pair wireless debugging - QR code'
        & $makeQr
    }

    $leaveQr = {
        $qrState.Active = $false
        $qrTimer.Stop()
        if ($picQr.Image) {
            $oldImg = $picQr.Image
            $picQr.Image = $null
            try { $oldImg.Dispose() } catch { }
        }
        foreach ($c in $qrCtrls) { $c.Visible = $false }
        foreach ($c in $codeCtrls) { $c.Visible = $true }
        $btnCancelPair.Location = New-Object System.Drawing.Point(302, 184)
        $dlg.AcceptButton = $btnDoPair
        $dlg.ClientSize = New-Object System.Drawing.Size(404, 224)
        $dlg.Text = 'Pair wireless debugging'
    }

    $btnPairQr.Add_Click({ & $enterQr })
    $btnNewQr.Add_Click({ & $makeQr })
    $btnUseCode.Add_Click({ & $leaveQr; $txtPairPort.Focus() })
    $dlg.Add_FormClosing({
        $qrState.Active = $false
        $qrTimer.Stop()
        try { $qrTimer.Dispose() } catch { }
        if ($picQr.Image) {
            $oldImg = $picQr.Image
            $picQr.Image = $null
            try { $oldImg.Dispose() } catch { }
        }
    })

    $dlg.Add_Shown({ $txtPairPort.Focus() })
    [void]$dlg.ShowDialog($form)
}

$btnPair.Add_Click({
    if (-not (Test-AdbPath $script:AdbExe)) {
        if (-not (Request-InstallTooling 'ADB')) { Write-Log 'ADB is not installed. Use ADB + scrcpy... in the settings window to install it.'; return }
    }
    Show-PairDialog
})

# ---------------------------------------------------------------------------
# Connect / Stop
# ---------------------------------------------------------------------------

$script:SessionTimer = New-Object System.Windows.Forms.Timer
$script:SessionTimer.Interval = 500
$script:SessionTimer.Add_Tick({
    if ($script:ScrcpySessions.Count -eq 0) { $script:SessionTimer.Stop(); return }
    $sessionRemoved = $false
    foreach ($s in @($script:ScrcpySessions)) {
        Read-ScrcpyLogChunk $s
        try { Update-SessionHold $s } catch { }
        try { Update-ViewerButton $s } catch { }
        $exited = $false
        $code = $null
        try {
            $exited = $s.Proc.HasExited
            if ($exited) { $code = $s.Proc.ExitCode }
        } catch {
            $exited = $true
        }
        if ($exited) {
            Stop-SessionHold $s
            Read-ScrcpyLogChunk $s
            if ($s.LogPartial) {
                $tail = ([string]$s.LogPartial).Trim()
                $s.LogPartial = ''
                if ($tail) { Write-Log ('scrcpy: ' + $tail) }
            }
            try {
                if ($s.Address -and ($s.PSObject.Properties.Name -contains 'SettingsKey') -and $s.SettingsKey) {
                    $script:AppliedSettingsKeys[[string]$s.Address] = [string]$s.SettingsKey
                }
                [void]$script:ScrcpySessions.Remove($s); $sessionRemoved = $true
            } catch { }
            if ($null -ne $code) { Write-Log "scrcpy session ended (exit code $code)." }
            else { Write-Log 'scrcpy session ended.' }
        }
    }
    if ($script:ScrcpySessions.Count -eq 0) { $script:SessionTimer.Stop() }
    if ($sessionRemoved) { Refresh-ConnectButton }
})

function Get-ScrcpySessionProcesses {
    param([string]$Addr = '')
    $list = @()
    try {
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='scrcpy.exe'" -ErrorAction SilentlyContinue)) {
            $cl = [string]$p.CommandLine
            if (-not $cl) { continue }
            if ($Addr) {
                $pattern = '--serial\s+"?' + [regex]::Escape($Addr) + '"?(\s|$)'
                if ($cl -notmatch $pattern) { continue }
            }
            $list += $p
        }
    } catch { }
    return $list
}

function Import-RunningScrcpySessions {
    # Adopt scrcpy windows that were left running from an earlier app session so
    # the remote LED reflects them and closing the window updates the UI.
    try {
        foreach ($p in @(Get-ScrcpySessionProcesses '')) {
            $cl = [string]$p.CommandLine
            if (-not $cl) { continue }
            $m = [regex]::Match($cl, '--serial(?:=|\s+)"?([^"\s]+)"?')
            if (-not $m.Success) { continue }
            $addr = ([string]$m.Groups[1].Value).Trim()
            if (-not $addr) { continue }
            $tracked = $false
            foreach ($s in @($script:ScrcpySessions)) {
                try {
                    if (([string]$s.Address).Trim() -ieq $addr -and $s.Proc -and -not $s.Proc.HasExited) { $tracked = $true; break }
                } catch { }
            }
            if ($tracked) { continue }
            $proc = $null
            try { $proc = [System.Diagnostics.Process]::GetProcessById([int]$p.ProcessId) } catch { }
            if (-not $proc) { continue }
            $devName = ''
            $key = ''
            $screen = ''
            foreach ($d in $script:Devices) {
                if (([string]$d.address).Trim() -ieq $addr) {
                    $devName = [string]$d.name; $key = Get-DeviceSettingsKey $d
                    if (Test-TwoScreenModel ([string]$d.deviceModel)) { $screen = 'big'; if ($cl -match '--display-id=1(\s|$)') { $screen = 'small' } }
                    break
                }
            }
            $sess = [pscustomobject]@{
                Address = $addr; Name = $devName; Proc = $proc; LogPath = ''; LogPos = [long]0; LogPartial = ''
                SettingsKey = $key; Hold = $null; Screen = $screen; Folded = $null; NeedsApp = $false; Keyboard = $null; HideKbSmall = $false
                Both = $false; KbHidden = $false; KbMethod = ''; Button = $null; ScrcpyPid = [int]$p.ProcessId
            }
            [void]$script:ScrcpySessions.Add($sess)
        }
        if ($script:ScrcpySessions.Count -gt 0) { $script:SessionTimer.Start() }
    } catch { }
}

function Test-ScrcpyRunning {
    param([string]$Addr = '')
    foreach ($s in @($script:ScrcpySessions)) {
        try {
            if ($Addr -and ([string]$s.Address) -ne $Addr) { continue }
            if (-not $s.Proc.HasExited) { return $true }
        } catch { }
    }
    if ($Addr) {
        if (@(Get-ScrcpySessionProcesses $Addr).Count -gt 0) { return $true }
    } elseif (@(Get-ScrcpySessionProcesses '').Count -gt 0) {
        return $true
    }
    return $false
}

# --- Folded / locked phones -------------------------------------------------
# While the viewer is open on a closed or locked phone, helper\screen-hold.dex
# runs on the phone: it keeps the screen awake, makes a closed phone act as open
# when the big screen is wanted, and draws the unlock pattern. It undoes the fold
# change itself when the viewer closes or the connection is lost.

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Text;
using System.Windows.Forms;

// Pipe to the on-device ScreenHold helper. Lines are queued for the UI timer.
public class HoldLink {
    private Process proc;
    private System.Threading.Timer beat;
    private readonly Queue<string> lines = new Queue<string>();
    private readonly object sendLock = new object();

    public void Start(string adb, string args) {
        ProcessStartInfo psi = new ProcessStartInfo(adb, args);
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardInput = true;
        psi.RedirectStandardOutput = true;
        proc = new Process();
        proc.StartInfo = psi;
        proc.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) {
            if (e.Data == null) return;
            string t = e.Data.Trim();
            if (t.Length > 0) lock (lines) lines.Enqueue(t);
        };
        proc.Start();
        proc.BeginOutputReadLine();
        // The helper quits after 20 s of silence, so this must not depend on the UI thread.
        beat = new System.Threading.Timer(delegate { Send("ping"); }, null, 4000, 4000);
    }

    public string Next() { lock (lines) return lines.Count > 0 ? lines.Dequeue() : null; }

    public bool Send(string text) {
        lock (sendLock) {
            try {
                if (proc == null || proc.HasExited) return false;
                byte[] b = Encoding.ASCII.GetBytes(text + "\n");
                proc.StandardInput.BaseStream.Write(b, 0, b.Length);
                proc.StandardInput.BaseStream.Flush();
                return true;
            } catch { return false; }
        }
    }

    // Waits for the phone to be put back before returning.
    public void Close(int waitMs) { Close(waitMs, "quit"); }
    public void Close(int waitMs, string word) {
        if (beat != null) { beat.Dispose(); beat = null; }
        if (proc == null) return;
        Send(word);
        try { proc.StandardInput.Close(); } catch { }
        try { if (!proc.WaitForExit(waitMs)) proc.Kill(); } catch { }
        try { proc.Dispose(); } catch { }
        proc = null;
    }
}

// 3x3 dot grid. Drag to draw a pattern (sent on release), or click the dots one by
// one and call SendTaps. Clicked dots only flash, so they don't stay on screen.
// The pattern is handed over once and then forgotten.
public class PatternPadView : Control {
    private readonly List<int> dots = new List<int>();
    private readonly List<int> taps = new List<int>();
    private readonly Timer flash = new Timer();
    private int flashDot = -1;
    private bool drawing = false;
    private Point cursor;
    public Action<int> OnTaps;   // clicking has started (1) or ended (0)
    public Action<string> OnPattern;
    public Action OnTooShort;

    public PatternPadView() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = Color.FromArgb(31, 34, 40);
        flash.Interval = 180;
        flash.Tick += delegate { flash.Stop(); flashDot = -1; Invalidate(); };
    }
    protected override void Dispose(bool disposing) {
        if (disposing) { taps.Clear(); flash.Dispose(); }
        base.Dispose(disposing);
    }

    public void ClearTaps() {
        bool had = taps.Count > 0;
        taps.Clear(); flash.Stop(); flashDot = -1; Invalidate();
        if (had && OnTaps != null) OnTaps(0);
    }
    public void SendTaps() {
        if (taps.Count < 4) { if (OnTooShort != null) OnTooShort(); return; }
        string s = string.Join(" ", taps);
        ClearTaps();
        if (OnPattern != null) OnPattern(s);
    }

    private float Cell { get { return Math.Min(Width, Height) / 3f; } }
    private PointF Dot(int i) {
        float c = Cell;
        return new PointF((Width - 3 * c) / 2 + c * (i % 3 + 0.5f), (Height - 3 * c) / 2 + c * (i / 3 + 0.5f));
    }

    private void Hit(Point p) {
        float r = Cell * 0.3f;
        for (int i = 0; i < 9; i++) {
            PointF d = Dot(i);
            float dx = p.X - d.X, dy = p.Y - d.Y;
            if (dx * dx + dy * dy <= r * r) Add(dots, i);
        }
    }
    private static void Add(List<int> list, int i) {
        if (list.Contains(i)) return;
        if (list.Count > 0) {
            // Android also picks up a dot lying exactly between two others.
            int q = list[list.Count - 1];
            int rows = i / 3 + q / 3, cols = i % 3 + q % 3;
            if (rows % 2 == 0 && cols % 2 == 0) {
                int mid = rows / 2 * 3 + cols / 2;
                if (!list.Contains(mid)) list.Add(mid);
            }
        }
        list.Add(i);
    }

    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (e.Button != MouseButtons.Left) return;
        dots.Clear(); drawing = true; cursor = e.Location;
        Hit(e.Location); Invalidate();
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        base.OnMouseMove(e);
        if (!drawing) return;
        // Fill in fast strokes so no dot is skipped.
        Point from = cursor;
        int steps = Math.Max(1, (Math.Abs(e.X - from.X) + Math.Abs(e.Y - from.Y)) / 6);
        for (int k = 1; k <= steps; k++)
            Hit(new Point(from.X + (e.X - from.X) * k / steps, from.Y + (e.Y - from.Y) * k / steps));
        cursor = e.Location; Invalidate();
    }
    protected override void OnMouseUp(MouseEventArgs e) {
        base.OnMouseUp(e);
        if (!drawing) return;
        drawing = false;
        string s = string.Join(" ", dots);
        int n = dots.Count, first = n > 0 ? dots[0] : -1;
        dots.Clear(); Invalidate();
        if (n == 1) {   // a click, not a drawing
            bool started = taps.Count == 0;
            Add(taps, first);
            flashDot = first; flash.Stop(); flash.Start();
            if (started && OnTaps != null) OnTaps(1);
            return;
        }
        if (n > 1) ClearTaps();   // drawing instead: start over with that
        if (n >= 4) { if (OnPattern != null) OnPattern(s); }
        else if (n > 0 && OnTooShort != null) OnTooShort();
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color accent = Color.FromArgb(232, 138, 63);
        List<PointF> pts = new List<PointF>();
        foreach (int d in dots) pts.Add(Dot(d));
        if (drawing && pts.Count > 1) pts.Add(cursor);
        if (pts.Count > 1) using (Pen p = new Pen(accent, 5f)) {
            p.StartCap = p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            g.DrawLines(p, pts.ToArray());
        }
        for (int i = 0; i < 9; i++) {
            bool on = dots.Contains(i) || i == flashDot;
            float r = on ? 11f : 7f;
            PointF d = Dot(i);
            using (SolidBrush b = new SolidBrush(on ? accent : (Enabled ? Color.FromArgb(217, 222, 230) : Color.FromArgb(90, 98, 112))))
                g.FillEllipse(b, d.X - r, d.Y - r, 2 * r, 2 * r);
        }
    }
}
'@

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

// Keyboard on/off button that sits in the title bar of a scrcpy window. That window
// belongs to another program, so this is a tiny window of our own placed over it: it
// follows moves and resizes, stays right above it in the stack and never takes focus.
public class ViewerButton : Form {
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int L, T, R, B; }
    private delegate void WinEvent(IntPtr hook, uint ev, IntPtr h, int obj, int child, uint thread, uint time);
    private delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] private static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEvent cb, uint pid, uint thread, uint flags);
    [DllImport("user32.dll")] private static extern bool UnhookWinEvent(IntPtr h);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] private static extern int GetWindowLong(IntPtr h, int i);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int t, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(IntPtr h, int a, out RECT r, int size);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr h, int a, ref int v, int size);

    private readonly IntPtr target;
    private readonly WinEvent callback;   // kept so it isn't collected while hooked
    private readonly IntPtr[] hooks;
    private readonly ToolTip tip = new ToolTip();
    private bool keyboardOn, hover;

    public static IntPtr FindWindowOf(int pid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p != (uint)pid || !IsWindowVisible(h)) return true;
            StringBuilder s = new StringBuilder(64); GetClassName(h, s, 64);
            if (s.ToString() != "SDL_app") return true;
            found = h; return false;
        }, IntPtr.Zero);
        return found;
    }

    public ViewerButton(IntPtr window, int pid) {
        target = window;
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        AutoScaleMode = AutoScaleMode.None;
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint, true);
        tip.ShowAlways = true; tip.InitialDelay = 300;
        IntPtr old = Aware();
        CreateHandle();
        Restore(old);
        try { int round = 3; DwmSetWindowAttribute(Handle, 33, ref round, 4); int none = -2; DwmSetWindowAttribute(Handle, 34, ref none, 4); } catch { }
        callback = delegate(IntPtr k, uint ev, IntPtr h, int obj, int child, uint th, uint tm) {
            if (IsDisposed) return;
            if (ev == 3 || (h == target && obj == 0)) Sync();
        };
        hooks = new IntPtr[] {
            SetWinEventHook(3, 3, IntPtr.Zero, callback, 0, 0, 0),                      // any window comes to the front
            SetWinEventHook(0x16, 0x17, IntPtr.Zero, callback, (uint)pid, 0, 0),        // minimize, restore
            SetWinEventHook(0x8001, 0x800B, IntPtr.Zero, callback, (uint)pid, 0, 0)     // move, resize, show, hide, close
        };
    }

    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { CreateParams c = base.CreateParams; c.ExStyle |= 0x08000000 | 0x80; return c; }   // no activate, tool window
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x21) { m.Result = (IntPtr)3; return; }   // clicking keeps the focus on the viewer
        base.WndProc(ref m);
    }

    // Real pixels, whatever the scaling of the screen the viewer is on.
    private static IntPtr Aware() { try { return SetThreadDpiAwarenessContext((IntPtr)(-4)); } catch { return IntPtr.Zero; } }
    private static void Restore(IntPtr c) { if (c != IntPtr.Zero) try { SetThreadDpiAwarenessContext(c); } catch { } }

    public void SetKeyboard(bool on) {
        keyboardOn = on;
        tip.SetToolTip(this, on ? "On-screen keyboard is on. Click to hide it." : "On-screen keyboard is hidden. Click to let it show.");
        Invalidate();
    }

    public void Sync() {
        IntPtr old = Aware();
        try {
            const uint keep = 0x10 | 0x200;   // no activate, leave the owner alone
            int style = IsWindow(target) ? GetWindowLong(target, -16) : 0;
            RECT w = new RECT(), b;
            // No title bar (full screen) or not on screen: no button.
            bool show = (style & 0xC00000) == 0xC00000 && IsWindowVisible(target) && !IsIconic(target)
                && GetWindowRect(target, out w) && DwmGetWindowAttribute(target, 5, out b, 16) == 0 && Place(w, b);
            if (!show) { SetWindowPos(Handle, IntPtr.Zero, 0, 0, 0, 0, keep | 0x80 | 1 | 2 | 4); return; }
            bool top = (GetWindowLong(target, -20) & 8) != 0, mine = (GetWindowLong(Handle, -20) & 8) != 0;
            if (top != mine) SetWindowPos(Handle, (IntPtr)(top ? -1 : -2), 0, 0, 0, 0, keep | 1 | 2);
            IntPtr above = GetWindow(target, 3);
            if (above == Handle) SetWindowPos(Handle, IntPtr.Zero, spot.X, spot.Y, spot.Width, spot.Height, keep | 4 | 0x40);
            else SetWindowPos(Handle, above != IntPtr.Zero ? above : (IntPtr)(top ? -1 : 0), spot.X, spot.Y, spot.Width, spot.Height, keep | 0x40);
        } finally { Restore(old); }
    }

    private Rectangle spot;
    private bool Place(RECT w, RECT b) {
        int h = b.B - b.T, wide = (b.R - b.L) / 3;
        if (h <= 0 || wide <= 0 || w.R - w.L < (b.R - b.L) + wide + 60) return false;
        int pad = Math.Max(2, h / 8);
        spot = new Rectangle(w.L + b.L - wide - pad, w.T + b.T + pad, wide, h - 2 * pad);
        return true;
    }

    protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); hover = true; Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hover = false; Invalidate(); }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(hover ? Color.FromArgb(62, 69, 82) : Color.FromArgb(43, 47, 55));
        // Same colours as the menu's check mark: orange is on.
        Color c = keyboardOn ? Color.FromArgb(232, 138, 63) : Color.FromArgb(150, 158, 172);
        float u = ClientSize.Height / 22f, x = ClientSize.Width / 2f - 10 * u, y = ClientSize.Height / 2f - 6.5f * u;
        using (Pen p = new Pen(c, 1.4f * u)) using (SolidBrush k = new SolidBrush(c)) {
            float d = 4 * u, r = x + 20 * u, t = y + 13 * u;
            using (GraphicsPath path = new GraphicsPath()) {
                path.AddArc(x, y, d, d, 180, 90); path.AddArc(r - d, y, d, d, 270, 90);
                path.AddArc(r - d, t - d, d, d, 0, 90); path.AddArc(x, t - d, d, d, 90, 90);
                path.CloseFigure(); g.DrawPath(p, path);
            }
            for (int row = 0; row < 2; row++) for (int i = 0; i < 5; i++)
                g.FillRectangle(k, x + (2.9f + i * 3.1f) * u, y + (3 + row * 3) * u, 1.7f * u, 1.7f * u);
            g.FillRectangle(k, x + 6 * u, y + 9 * u, 8 * u, 1.6f * u);
            if (!keyboardOn) {
                using (Pen gap = new Pen(BackgroundNow(), 4 * u)) g.DrawLine(gap, x + 2 * u, y + 15 * u, x + 18 * u, y - 2 * u);
                using (Pen s = new Pen(c, 1.6f * u)) g.DrawLine(s, x + 2 * u, y + 15 * u, x + 18 * u, y - 2 * u);
            }
        }
    }
    private Color BackgroundNow() { return hover ? Color.FromArgb(62, 69, 82) : Color.FromArgb(43, 47, 55); }

    protected override void Dispose(bool disposing) {
        if (hooks != null) for (int i = 0; i < hooks.Length; i++) if (hooks[i] != IntPtr.Zero) { UnhookWinEvent(hooks[i]); hooks[i] = IntPtr.Zero; }
        if (disposing) tip.Dispose();
        base.Dispose(disposing);
    }
}
'@

$script:PatternPad = $null

function Get-PhoneScreenState {
    # One quick query. Devices that don't fold and aren't locked (TVs, tablets in
    # use) come back all-false and the viewer starts exactly as it always has.
    param([string]$Addr)
    $state = [pscustomobject]@{ TwoScreens = $false; Folded = $false; Locked = $false; Width = 1080; Height = 2400 }
    try {
        $q = 'getprop ro.product.model; wm size; dumpsys device_state 2>/dev/null | grep mBaseState=; ' +
             'dumpsys window | grep isKeyguardShowing; dumpsys lock_settings 2>/dev/null | grep CredentialType:'
        $r = Invoke-Adb -Arguments @('-s', $Addr, 'shell', $q) -TimeoutMs 5000
        $t = [string]$r.text
        foreach ($m in [regex]::Matches($t, 'size: (\d+)x(\d+)')) { $state.Width = [int]$m.Groups[1].Value; $state.Height = [int]$m.Groups[2].Value }
        $state.TwoScreens = Test-TwoScreenModel $t.Trim()
        $state.Folded = $state.TwoScreens -and ($t -match "mBaseState=.*name='CLOSED'")
        $state.Locked = ($t -match 'isKeyguardShowing=true') -and ($t -match 'CredentialType: (PATTERN|PIN|PASSWORD)')
    } catch { }
    return $state
}

function Get-BesideRemoteLocation {
    param([int]$W, [int]$H)
    $rf = $script:RemoteForm
    if (-not $rf -or $rf.IsDisposed) {
        $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        return New-Object System.Drawing.Point(($wa.Left + [int](($wa.Width - $W) / 2)), ($wa.Top + [int](($wa.Height - $H) / 2)))
    }
    $wa = [System.Windows.Forms.Screen]::FromControl($rf).WorkingArea
    $x = $rf.Left - $W - 8
    if ($x -lt $wa.Left) { $x = $rf.Right + 8 }
    $x = [Math]::Max($wa.Left, [Math]::Min($x, $wa.Right - $W))
    $y = [Math]::Max($wa.Top, [Math]::Min($rf.Top, $wa.Bottom - $H))
    return New-Object System.Drawing.Point([int]$x, [int]$y)
}

function New-SmallDarkDialog {
    param([string]$Title, [int]$W, [int]$H)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false; $dlg.TopMost = $true
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(31, 34, 40)
    $dlg.ClientSize = New-Object System.Drawing.Size($W, $H)
    $dlg.StartPosition = 'Manual'
    $dlg.Location = Get-BesideRemoteLocation $dlg.Width $dlg.Height
    try { [DarkTitleBar]::Apply($dlg.Handle) } catch { }
    return $dlg
}

function New-ScreenChoiceDialog {
    $dlg = New-SmallDarkDialog 'Choose a screen' 260 92
    $lbl = New-DarkLabel 'Which screen do you want to use?' 14 12 232 18 $script:UiFont ([System.Drawing.Color]::FromArgb(217, 222, 230))
    $dlg.Controls.Add($lbl)
    $x = 14
    foreach ($c in @(@('Big screen', 'Yes'), @('Small screen', 'No'))) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $c[0]; $b.Width = 112
        Style-DarkButton $b 34
        $b.Location = New-Object System.Drawing.Point($x, 42)
        $b.DialogResult = $c[1]
        $dlg.Controls.Add($b)
        if ($c[1] -eq 'Yes') { $dlg.AcceptButton = $b }
        $x += 120
    }
    return $dlg
}

function Show-ScreenChoice {
    # Returns 'big', 'small' or '' (closed without choosing).
    $dlg = New-ScreenChoiceDialog
    try {
        switch ([string]$dlg.ShowDialog()) { 'Yes' { return 'big' } 'No' { return 'small' } }
        return ''
    } finally { $dlg.Dispose() }
}

function Set-PatternPadText {
    param([string]$Text, [bool]$Ready = $true)
    if (-not $script:PatternPad) { return }
    $script:PatternPad.Label.Text = $Text
    $script:PatternPad.View.Enabled = $Ready
    $script:PatternPad.View.Invalidate()
}

function Close-PatternPad {
    $pad = $script:PatternPad
    $script:PatternPad = $null
    if ($pad) { try { $pad.Form.Close(); $pad.Form.Dispose() } catch { } }
}

function Show-PatternPad {
    param($Session)
    Close-PatternPad
    $dlg = New-SmallDarkDialog 'Unlock phone' 232 276
    $view = New-Object PatternPadView
    $view.Location = New-Object System.Drawing.Point(6, 4)
    $view.Size = New-Object System.Drawing.Size(220, 220)
    $lbl = New-DarkLabel 'Draw your pattern, or click the dots' 6 226 220 44 $script:UiFont ([System.Drawing.Color]::FromArgb(217, 222, 230))
    $lbl.TextAlign = 'MiddleCenter'
    # Only shown while dots are being clicked, since that has no natural end.
    $btnClear = New-Object System.Windows.Forms.Button
    $btnClear.Text = 'Clear'; $btnClear.Width = 56
    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'OK'; $btnOk.Width = 56
    foreach ($b in $btnClear, $btnOk) { Style-DarkButton $b 30; $b.Visible = $false }
    $btnClear.Location = New-Object System.Drawing.Point(8, 234)
    $btnOk.Location = New-Object System.Drawing.Point(168, 234)
    $btnClear.Add_Click({ if ($script:PatternPad) { $script:PatternPad.View.ClearTaps(); Set-PatternPadText 'Draw your pattern, or click the dots' } })
    $btnOk.Add_Click({ if ($script:PatternPad) { $script:PatternPad.View.SendTaps() } })
    $dlg.AcceptButton = $btnOk; $dlg.CancelButton = $btnClear   # Enter and Esc
    $dlg.Controls.AddRange(@($view, $btnClear, $btnOk, $lbl))
    $script:PatternPad = @{ Form = $dlg; View = $view; Label = $lbl; Ok = $btnOk; Clear = $btnClear; Session = $Session }
    $view.OnTaps = {
        param($n)
        $pad = $script:PatternPad
        if (-not $pad) { return }
        $on = $n -gt 0
        $pad.Ok.Visible = $on; $pad.Clear.Visible = $on
        if ($on) { $pad.Label.SetBounds(66, 226, 100, 44); $pad.Label.Text = 'Click each dot, then OK' }
        else { $pad.Label.SetBounds(6, 226, 220, 44) }
    }
    $view.OnPattern = {
        param($dots)
        if (-not $script:PatternPad) { return }
        if ($script:PatternPad.Session.Hold.Send('pattern ' + $dots)) { Set-PatternPadText 'Unlocking...' $false }
        else { Set-PatternPadText 'Lost the phone. Close the viewer and open it again.' $false }
    }
    $view.OnTooShort = { Set-PatternPadText 'Connect at least 4 dots' }
    $dlg.Add_FormClosed({ param($s, $e) if ($script:PatternPad -and $script:PatternPad.Form -eq $s) { $script:PatternPad = $null } })
    $dlg.Show()
}

function Start-SessionHold {
    # Returns a running HoldLink, or $null if the helper could not be started.
    param([string]$Addr, $State, [string]$Screen, [bool]$Both, [bool]$CloseKb, [bool]$KbOnly)
    if (-not (Test-Path -LiteralPath $script:HoldDex)) { Write-Log 'Phone screen helper is missing (helper\screen-hold.dex). Reinstall ADB Remote.'; return $null }
    $remoteDex = '/data/local/tmp/adb-remote-hold.dex'
    $r = Invoke-Adb -Arguments @('-s', $Addr, 'push', $script:HoldDex, $remoteDex)
    if ($r.exit -ne 0) { Write-Log ('Could not start the phone screen helper: ' + $r.text); return $null }
    $mode = 'hold'; $display = 0; $w = 1080; $h = 2400
    if ($State) { $w = $State.Width; $h = $State.Height }
    if ($KbOnly) { $mode = 'kb' }
    elseif ($Screen -eq 'big' -and $State.Folded) { $mode = 'big' }
    elseif ($Screen -eq 'small') {
        $mode = 'small'; if ($Both) { $mode = 'both' }
        # An open phone shows its lock screen on the big screen.
        if ($State.Folded) { $display = 1; $w = 748; $h = 720 }
    }
    $extra = ''; if ($CloseKb) { $extra = ' closekb' }
    $link = New-Object HoldLink
    $link.Start($script:AdbExe, "-s $Addr shell CLASSPATH=$remoteDex app_process /system/bin com.adbremote.ScreenHold $mode $display $w $h$extra")
    return $link
}

function Update-SessionHold {
    # Called from the session timer: acts on what the phone helper reported.
    param($Session)
    if ($Session.Keyboard) {
        while ($null -ne ($line = $Session.Keyboard.Next())) {
            if ($line -eq 'KB-HIDDEN') { Write-Log 'On-screen keyboard hidden while the viewer is open.' }
            elseif ($line -eq 'KB-REFUSED') { Write-Log 'The device kept its own keyboard, so it could not be hidden.' }
        }
    }
    if (-not $Session.Hold) { return }
    while ($null -ne ($line = $Session.Hold.Next())) {
        switch -Regex ($line) {
            '^LOCKED PATTERN' { Show-PatternPad $Session; break }
            '^LOCKED (PIN|PASSWORD)' { Write-Log 'The phone is locked. Unlock it in the viewer window.'; break }
            '^(UNLOCKED|RESULT OK)' { if ($script:PatternPad -and $script:PatternPad.Session -eq $Session) { Close-PatternPad; Write-Log 'Phone unlocked.' }; break }
            '^RESULT LOCKED' { Set-PatternPadText 'Still locked. Check your pattern and try again.'; break }
            '^RESULT NOGRID' { Set-PatternPadText "The phone didn't show its pattern screen. Nothing was sent. Try again."; break }
            '^BOTH' {
                # Now the small screen accepts the blank keyboard.
                if ($Session.HideKbSmall) {
                    if ($Session.Keyboard) { $Session.Keyboard.Close(3000) }
                    $Session.Keyboard = Start-KeyboardHide $Session.Address 'both'
                }
                break
            }
            '^KB-CLOSED' { Write-Log 'Closing the on-screen keyboard whenever it opens while the viewer is open.'; break }
            '^ERR' { Write-Log ('Phone screen helper: ' + $line); break }
        }
    }
}

function Get-KbMethod {
    # A shut Flip forces Samsung's keyboard on its small screen, so the blank one
    # can't be used there.
    param($Device, [string]$Screen, $Folded)
    if ($Screen -eq 'small' -and $Folded -ne $false) { return 'close' }
    if ([bool]$Device.blankkb) { return 'blank' }
    return 'close'
}

function Set-SessionKeyboard {
    # The viewer's keyboard button and the Remote's menu: hides the on-screen keyboard
    # or lets it show. The device remembers it for next time; presets don't change it.
    param($Session, [bool]$Hide)
    $dev = $null
    foreach ($d in $script:Devices) { if (([string]$d.address).Trim() -ieq [string]$Session.Address) { $dev = $d; break } }
    if (-not $dev) { return }
    $ok = $true
    # The method this viewer opened with, even if the setting was changed since.
    if (-not $Session.KbMethod) { $Session.KbMethod = Get-KbMethod $dev $Session.Screen $Session.Folded }
    if ($Session.KbMethod -eq 'close') {
        if (-not $Session.Hold -and $Hide) {
            $Session.Hold = Start-SessionHold $Session.Address $null '' $false $false $true
        }
        if ($Session.Hold) { $ok = $Session.Hold.Send($(if ($Hide) { 'kb hide' } else { 'kb show' })) } else { $ok = -not $Hide }
    } else {
        if ($Session.Both) { $Session.HideKbSmall = $Hide }
        if ($Session.Keyboard) { $ok = $Session.Keyboard.Send($(if ($Hide) { 'hide' } else { 'show' })) }
        elseif ($Hide) { $Session.Keyboard = Start-KeyboardHide $Session.Address $Session.Screen; $ok = [bool]$Session.Keyboard }
    }
    if (-not $ok) { Write-Log 'Could not reach the device to change its keyboard. Close the viewer and open it again.'; return }
    $Session.KbHidden = $Hide
    if ([bool]$dev.hidekb -ne $Hide) { $dev.hidekb = $Hide; Save-Devices }
    if ($Session.Button) { $Session.Button.SetKeyboard(-not $Hide) }
    Write-Log $(if ($Hide) { 'On-screen keyboard: hidden.' } else { 'On-screen keyboard: allowed. Tap a text box to bring it up.' })
}

function Update-ViewerButton {
    # Adds the keyboard button once scrcpy's window is there; it then follows by itself.
    param($Session)
    if ($Session.Button) { $Session.Button.Sync(); return }
    if (-not $Session.ScrcpyPid) {
        $c = Get-CimInstance Win32_Process -Filter "Name='scrcpy.exe' AND ParentProcessId=$($Session.Proc.Id)" -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $c) { return }
        $Session.ScrcpyPid = [int]$c.ProcessId
    }
    $h = [ViewerButton]::FindWindowOf($Session.ScrcpyPid)
    if ($h -eq [IntPtr]::Zero) { return }
    $b = New-Object ViewerButton($h, $Session.ScrcpyPid)
    $b.Tag = $Session
    $b.SetKeyboard(-not $Session.KbHidden)
    $b.Add_Click({ param($s, $e) try { Set-SessionKeyboard $s.Tag (-not $s.Tag.KbHidden) } catch { Write-Log ('Could not change the keyboard: ' + $_.Exception.Message) } })
    $Session.Button = $b
    $b.Sync()
}

function Stop-SessionHold {
    param($Session, [bool]$Switching)
    if ($Session.Button) { try { $Session.Button.Dispose() } catch { }; $Session.Button = $null }
    if ($script:PatternPad -and $script:PatternPad.Session -eq $Session) { Close-PatternPad }
    # Keyboard first: a closed phone swaps keyboards when its big screen goes off.
    if ($Session.Keyboard) {
        try { $Session.Keyboard.Close(3000) } catch { }
        $Session.Keyboard = $null
    }
    if ($Session.Hold) {
        # Reopening right away: keep a shut phone awake, or it would lock in between.
        try { $Session.Hold.Close(4000, $(if ($Switching) { 'quit stay' } else { 'quit' })) } catch { }
        $Session.Hold = $null
    }
}

# Hiding the on-screen keyboard: while the viewer is open the device uses a blank
# keyboard (helper\blank-keyboard.apk) that draws nothing. This script notes the
# current keyboard, switches, passes on the PC's check-ins, and switches back. If
# the PC disappears, the app itself switches back after 15 s without a check-in.
$script:BlankKeyboardApk = Join-Path $script:ScriptDir 'helper\blank-keyboard.apk'
$script:BlankKeyboardVersion = 2
$script:BlankKeyboardScript = @"
P=com.adbremote.blankkeyboard
ID=`$P/.BlankKeyboard
cur() { settings get secure default_input_method; }
msg() { cmd activity broadcast -f 32 -n `$P/.Control "`$@" >/dev/null 2>&1; }
# A closed foldable swaps keyboards itself when its big screen comes on.
if [ "`$1" = big ] || [ "`$1" = both ]; then
  i=0
  while [ "`$(cmd device_state print-state)" = 0 ] && [ `$i -lt 40 ]; do sleep 0.2; i=`$((i+1)); done
  i=0
  while cur | grep -q honeyboard && [ `$i -lt 16 ]; do sleep 0.25; i=`$((i+1)); done
  sleep 0.5
fi
# A new install takes a few seconds to be listed as a keyboard.
i=0
until ime list -a -s | grep -q `$P; do
  i=`$((i+1)); [ `$i -gt 60 ] && break
  sleep 0.25
done
OLD=`$(cur)
if [ "`$OLD" = `$ID ]; then OLD=; msg; else msg --es previous "`$OLD"; fi
ime enable `$ID >/dev/null 2>&1
ime set `$ID >/dev/null 2>&1
sleep 0.7
if [ "`$(cur)" = `$ID ]; then echo KB-HIDDEN; else echo KB-REFUSED; fi
while read -r L; do
  case "`$L" in
    ping) msg ;;
    show) if [ -n "`$OLD" ]; then ime set `$OLD >/dev/null 2>&1; else msg --ez release true; fi ;;
    hide) N=`$(cur); if [ "`$N" != `$ID ]; then OLD=`$N; msg --es previous "`$OLD"; ime set `$ID >/dev/null 2>&1; fi ;;
    quit*) break ;;
  esac
done
if [ "`$(cur)" = `$ID ]; then
  [ -n "`$OLD" ] && ime set `$OLD >/dev/null 2>&1
fi
msg --ez release true
rm -f /data/local/tmp/adb-remote-kb.sh
"@

function Start-KeyboardHide {
    # Returns the link that keeps the keyboard hidden, or $null if it can't be.
    param([string]$Addr, [string]$Screen)
    $pkg = 'com.adbremote.blankkeyboard'
    $r = Invoke-Adb -Arguments @('-s', $Addr, 'shell', "pm list packages --show-versioncode $pkg") -TimeoutMs 8000
    $have = 0; if ($r.text -match 'versionCode:(\d+)') { $have = [int]$Matches[1] }
    if ($have -lt $script:BlankKeyboardVersion) {
        if (-not (Test-Path -LiteralPath $script:BlankKeyboardApk)) { Write-Log 'The blank keyboard app is missing (helper\blank-keyboard.apk). Reinstall ADB Remote.'; return $null }
        Write-Log 'Installing ADB Remote Blank Keyboard on the device (needed once)...'
        $r = Invoke-Adb -Arguments @('-s', $Addr, 'install', '-r', $script:BlankKeyboardApk) -TimeoutMs 60000
        if ($r.text -notmatch 'Success') { Write-Log ('Could not install the blank keyboard: ' + $r.text); return $null }
    }
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($script:BlankKeyboardScript.Replace("`r", '') + "`n"))
    $f = '/data/local/tmp/adb-remote-kb.sh'
    $r = Invoke-Adb -Arguments @('-s', $Addr, 'shell', "echo $b64 | base64 -d > $f && echo KB-READY") -TimeoutMs 8000
    if ($r.text -notmatch 'KB-READY') { Write-Log ('Could not hide the on-screen keyboard: ' + $r.text); return $null }
    $link = New-Object HoldLink
    $link.Start($script:AdbExe, "-s $Addr shell sh $f $Screen")
    return $link
}
function Start-ScrcpySession {
    param([string]$Screen = '')
    $hold = $null
    $kb = $null
    try {
        if (-not (Test-AdbPath $script:AdbExe)) {
            if (-not (Request-InstallTooling 'ADB')) { Write-Log 'ADB is not installed. Use ADB + scrcpy... in the settings window to install it.'; return }
        }
        if (-not (Test-ScrcpyDir $script:ScrcpyDir)) {
            if (-not (Request-InstallTooling 'scrcpy')) { Write-Log 'scrcpy is not installed. Use ADB + scrcpy... in the settings window to install it.'; return }
        }
        if ($script:CurrentIndex -lt 0 -or $script:CurrentIndex -ge $script:Devices.Count) {
            Write-Log 'Select a device (or add one) first.'
            return
        }
        Save-FieldsToDevice $script:CurrentIndex
        Save-Devices
        $d = $script:Devices[$script:CurrentIndex]
        $addr = Resolve-AndApply-DeviceAddress $script:CurrentIndex
        if (-not $addr) { Write-Log 'Enter an address first.'; return }
        if (-not $addr.Contains(':')) {
            Write-Log "Address '$addr' has no port. For a phone, click Find port (after Pair wireless) or enter IP:port."
            return
        }
        if (Test-ScrcpyRunning $addr) {
            Write-Log 'A scrcpy session is already running. Close its window or click Stop first.'
            return
        }

        Write-Log "adb connect $addr"
        $r = Invoke-Adb -Arguments @('connect', $addr)
        if ($r.text) { Write-Log $r.text }
        if ($r.text -notmatch 'connected to|already connected') {
            Write-Log 'ADB connect failed. Check the device is powered on and wireless debugging is enabled.'
            if ($r.text -match 'unauthorized|authoriz') { Write-Log 'Look at the device screen and allow debugging, then try again.' }
            Update-ConnectionUi $false
            return
        }
        Update-ConnectionUi $true
        if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
            $script:RemoteView.RefreshConnection()
            $script:RemoteView.EnsureHelper()
        }
        Update-NativeDisplayForCurrentDevice

        if (-not (Test-Path -LiteralPath $script:ScrcpyExe)) {
            Write-Log 'scrcpy.exe not found. Open ADB + scrcpy... in the settings window to install it.'
            return
        }

        # A phone with two screens can show either one, so ask. Everything else goes straight on.
        $phone = Get-PhoneScreenState $addr
        if (-not $phone.TwoScreens) { $Screen = '' }
        elseif (-not $Screen) {
            $Screen = Show-ScreenChoice
            if (-not $Screen) { Write-Log 'Viewer not opened: no screen chosen.'; return }
        }
        $changed = $phone.Folded -or $Screen -eq 'small'   # the viewer needs the helper
        # Light both screens when an open phone's small screen is wanted (it is off otherwise).
        $both = $Screen -eq 'small' -and -not $phone.Folded
        # Auto-close: the helper closes the keyboard as it opens.
        $hideKb = [bool]$d.hidekb   # where the keyboard button was left last time
        $kbMethod = Get-KbMethod $d $Screen $phone.Folded
        $closeKb = $hideKb -and $kbMethod -eq 'close'
        if ($changed -or $phone.Locked -or $closeKb) {
            $hold = Start-SessionHold $addr $phone $Screen $both $closeKb (-not $changed -and -not $phone.Locked)
            if (-not $hold -and $changed) { return }
        }

        # In both-screens mode this waits for the helper to say BOTH (Update-SessionHold).
        if ($hideKb -and -not $both -and -not $closeKb) { $kb = Start-KeyboardHide $addr $Screen }


        $scrcpyArgs = New-Object System.Collections.Generic.List[string]
        $scrcpyArgs.Add('--serial')
        $scrcpyArgs.Add($addr)
        foreach ($o in (Get-ScrcpyOptions $d)) { $scrcpyArgs.Add([string]$o) }
        if ($Screen -eq 'small') { $scrcpyArgs.Add('--display-id=1') }

        $argLine = (($scrcpyArgs | ForEach-Object { Quote-Arg $_ }) -join ' ')
        Write-Log "scrcpy $argLine"

        # scrcpy.exe is a console app, so a normal start pops open a terminal window
        # (Windows Terminal / PowerShell). Run it through cmd with CreateNoWindow so
        # no console window appears, and send its output to a log file we tail into
        # the Log box instead.
        $safeAddr = ($addr -replace '[^A-Za-z0-9._-]', '_')
        $logPath = Join-Path $env:TEMP ("adb-remote-scrcpy-$safeAddr.log")
        try { if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue } } catch { }

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $env:ComSpec
        $psi.Arguments = '/d /s /c ""' + $script:ScrcpyExe + '" ' + $argLine + ' > "' + $logPath + '" 2>&1"'
        $psi.WorkingDirectory = $script:ScrcpyDir
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WindowStyle = 'Hidden'

        $proc = [System.Diagnostics.Process]::Start($psi)
        if (-not $proc) { throw 'scrcpy did not start.' }
        $sess = [pscustomobject]@{
            Address = $addr; Name = [string]$d.name; Proc = $proc; LogPath = $logPath; LogPos = [long]0; LogPartial = ''
            SettingsKey = (Get-DeviceSettingsKey $d); Hold = $hold; Screen = $Screen; Folded = [bool]$phone.Folded; NeedsApp = [bool]$changed; Keyboard = $kb; HideKbSmall = ($both -and $hideKb -and -not $closeKb)
            Both = $both; KbHidden = ($hideKb -and [bool]$(if ($closeKb -or $both) { $hold } else { $kb })); KbMethod = $kbMethod; Button = $null; ScrcpyPid = 0
        }
        $hold = $null; $kb = $null   # the session owns them now
        [void]$script:ScrcpySessions.Add($sess)
        $script:AppliedSettingsKeys[$addr] = [string]$sess.SettingsKey
        $script:SessionTimer.Start()
        Write-Log "scrcpy started for $($d.name). Close the scrcpy window to end the session."
        Refresh-ConnectButton
    } catch {
        Write-Log ('Error: ' + $_.Exception.Message)
    } finally {
        foreach ($x in @($kb, $hold)) { if ($x) { try { $x.Close(3000) } catch { } } }
    }
}

function Stop-ScrcpySession {
    param([string]$Addr = '', [bool]$Switching = $false)
    $stopped = $false
    # Stop tracked sessions for this address (all when Addr is empty).
    foreach ($s in @($script:ScrcpySessions)) {
        try {
            if ($Addr -and ([string]$s.Address) -ne $Addr) { continue }
            if ($s.Proc -and -not $s.Proc.HasExited) {
                # Scrcpy runs under cmd.exe, so kill the whole process tree.
                $tk = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                $null = & $tk /PID $s.Proc.Id /T /F 2>&1
                $stopped = $true
            }
        } catch { }
        Stop-SessionHold $s $Switching
        try {
            if ($s.Address -and ($s.PSObject.Properties.Name -contains 'SettingsKey') -and $s.SettingsKey) {
                $script:AppliedSettingsKeys[[string]$s.Address] = [string]$s.SettingsKey
            }
            [void]$script:ScrcpySessions.Remove($s)
        } catch { }
    }
    # Also stop any matching scrcpy.exe (e.g., a session left from a previous run).
    try {
        foreach ($p in @(Get-ScrcpySessionProcesses $Addr)) {
            try {
                Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue
                $stopped = $true
            } catch { }
        }
    } catch { }
    if ($script:ScrcpySessions.Count -eq 0) { try { $script:SessionTimer.Stop() } catch { } }
    if ($stopped) { Write-Log 'Stopped scrcpy.' }
    Refresh-ConnectButton
}

function Toggle-RemoteViewing {
    try {
        if ($script:CurrentIndex -lt 0 -or $script:CurrentIndex -ge $script:Devices.Count) {
            Write-Log 'Select a device (or add one) first.'
            return
        }
        Save-FieldsToDevice $script:CurrentIndex
        if (-not (Test-DeviceSettingsDirty $script:Devices[$script:CurrentIndex])) {
            Apply-ActivePresetForCurrentDevice
        } else {
            Refresh-PresetUi
        }
        $addr = Resolve-AndApply-DeviceAddress $script:CurrentIndex
        if (-not $addr -or -not $addr.Contains(':')) {
            Write-Log "Address '$addr' has no port. Connect the device first (or use Find port), then try again."
            return
        }
        $isConnected = $false
        if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) { $isConnected = [bool]$script:RemoteView.IsConnected }
        if (-not $isConnected) {
            # Same as Connect in the toolbox; also connects ADB if needed, then opens viewing.
            if (-not (Connect-DeviceConnection)) { return }
            if (-not (Test-ScrcpyRunning $addr)) { Start-ScrcpySession }
            return
        }
        if (Test-ScrcpyRunning $addr) { Stop-ScrcpySession $addr } else { Start-ScrcpySession }
    } catch {
        Write-Log ('Remote viewing toggle error: ' + $_.Exception.Message)
    }
}

function Open-PhoneScreen {
    # From the Remote's right-click menu: opens the viewer on this screen or
    # switches to it; picking the one already showing closes it.
    # $Screen is 'big', 'small', or '' for a device with one screen.
    param([string]$Screen)
    try {
        $s = Get-ActiveViewingSessionForCurrentDevice
        if ($s -and [string]$s.Screen -eq $Screen) { Stop-ScrcpySession $s.Address; return }
        if (-not ($script:RemoteView -and $script:RemoteView.IsConnected)) {
            if (-not (Connect-DeviceConnection)) { return }
        }
        $addr = Resolve-AndApply-DeviceAddress $script:CurrentIndex
        if (Test-ScrcpyRunning $addr) { Stop-ScrcpySession $addr $true; Start-Sleep -Milliseconds 250 }
        Start-ScrcpySession -Screen $Screen
    } catch {
        Write-Log ('Could not open the viewer: ' + $_.Exception.Message)
    }
}

function Connect-DeviceConnection {
    try {
        if (-not (Test-AdbPath $script:AdbExe)) {
            if (-not (Request-InstallTooling 'ADB')) { Write-Log 'ADB is not installed. Use ADB + scrcpy... in the settings window to install it.'; return $false }
        }
        if ($script:CurrentIndex -lt 0 -or $script:CurrentIndex -ge $script:Devices.Count) {
            Write-Log 'Select a device (or add one) first.'
            return $false
        }
        Save-FieldsToDevice $script:CurrentIndex
        if (-not (Test-DeviceSettingsDirty $script:Devices[$script:CurrentIndex])) {
            Apply-ActivePresetForCurrentDevice
        } else {
            Refresh-PresetUi
        }
        Save-Devices
        $addr = Resolve-AndApply-DeviceAddress $script:CurrentIndex
        if (-not $addr) { Write-Log 'Enter an address first.'; return $false }
        if (-not $addr.Contains(':')) {
            Write-Log "Address '$addr' has no port. For a phone, click Find port (after Pair wireless) or enter IP:port."
            return $false
        }
        $wasViewing = Test-ScrcpyRunning $addr
        $wasScreen = ''
        if ($wasViewing) {
            $vs = Get-ActiveViewingSessionForCurrentDevice
            if ($vs) { $wasScreen = [string]$vs.Screen }
            Stop-ScrcpySession $addr $true
            Start-Sleep -Milliseconds 250
        }
        $btnConnect.Enabled = $false
        $lblStatus.Text = 'Connecting...'
        if ($form.Visible) { $form.Refresh() }
        Write-Log "adb connect $addr"
        $r = Invoke-Adb -Arguments @('connect', $addr)
        if ($r.text) { Write-Log $r.text }
        if ($r.text -notmatch 'connected to|already connected') {
            Write-Log 'ADB connect failed. Check the device is powered on and wireless debugging is enabled.'
            if ($r.text -match 'unauthorized|authoriz') { Write-Log 'Look at the device screen and allow debugging, then try again.' }
            $lblStatus.Text = 'Connect failed'
            $btnConnect.Enabled = $true
            Refresh-ConnectButton
            return $false
        }
        # Phone wireless debugging (TLS/mDNS) can report "connected" while the
        # device is briefly offline; wait for get-state before pushing the helper.
        $online = $false
        $onlineDeadline = (Get-Date).AddSeconds(6)
        while ((Get-Date) -lt $onlineDeadline) {
            $st = Invoke-Adb -Arguments @('-s', $addr, 'get-state') -TimeoutMs 3000
            if ($st.exit -eq 0 -and ([string]$st.text).Trim() -eq 'device') { $online = $true; break }
            Start-Sleep -Milliseconds 300
        }
        if (-not $online) {
            Write-Log 'Device connected but is not responding yet. If the phone shows an Allow debugging prompt, accept it and click Connect again.'
        }
        Update-NativeDisplayForCurrentDevice
        try { $script:AppliedSettingsKeys[$addr] = Get-DeviceSettingsKey $script:Devices[$script:CurrentIndex] } catch { }
        Update-ConnectionUi $true
        if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
            $script:RemoteView.RefreshConnection()
            $script:RemoteView.EnsureHelper()
        }
        if ($wasViewing) { Start-ScrcpySession -Screen $wasScreen }
        return $true
    } catch {
        Write-Log ('Error: ' + $_.Exception.Message)
        $lblStatus.Text = 'Error'
        $btnConnect.Enabled = $true
        Refresh-ConnectButton
        return $false
    }
}

function Disconnect-DeviceConnection {
    try {
        if ($script:CurrentIndex -lt 0 -or $script:CurrentIndex -ge $script:Devices.Count) {
            Write-Log 'Select a device (or add one) first.'
            return
        }
        Save-FieldsToDevice $script:CurrentIndex
        $addr = Resolve-AndApply-DeviceAddress $script:CurrentIndex
        if (-not $addr -or -not $addr.Contains(':')) {
            Write-Log "Address '$addr' has no port."
            return
        }
        $btnStop.Enabled = $false
        $lblStatus.Text = 'Disconnecting...'
        if ($form.Visible) { $form.Refresh() }
        Stop-ScrcpySession $addr
        if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
            try { $script:RemoteView.StopHelper($true, $true) } catch { }
        }
        $r = Invoke-Adb -Arguments @('disconnect', $addr)
        if ($r.text) { Write-Log $r.text }
        if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) { $script:RemoteView.RefreshConnection() }
        Update-ConnectionUi $false
        $lblStatus.Text = 'Disconnected'
    } catch {
        Write-Log ('Error: ' + $_.Exception.Message)
        $btnStop.Enabled = $true
    }
}

$btnConnect.Add_Click({ Connect-DeviceConnection })
$btnStop.Add_Click({ Disconnect-DeviceConnection })

$btnClear.Add_Click({ $script:LogBox.Clear() })

# ---------------------------------------------------------------------------
# Pop-out remote (D-pad, volume, media keys)
# ---------------------------------------------------------------------------

# Borderless resizable form. A normal resizable window always shows a disabled
# Maximize button if MaximizeBox is false, which wastes title bar space. This
# custom form keeps edge/corner resizing and drag-move but has no Maximize button,
# so the title bar only holds [icon] [title] [minimize] [close].
if (-not ('ResizableNoneForm' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class ResizableNoneForm : Form {
    public int ResizeBorder = 5;
    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);
    [DllImport("user32.dll")]
    static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    protected override CreateParams CreateParams {
        get {
            CreateParams cp = base.CreateParams;
            cp.ClassStyle |= 0x20000; // CS_DROPSHADOW
            // Advertise minimize capability so clicking the taskbar button
            // minimizes the borderless Remote window like a normal app.
            cp.Style |= 0x00020000; // WS_MINIMIZEBOX
            return cp;
        }
    }
    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        try {
            // The Remote sets its own rounded Form.Region; DWM's default rounded
            // frame would draw a mismatched outline around the square bounds.
            int noRound = 1; // DWMWCP_DONOTROUND
            DwmSetWindowAttribute(this.Handle, 33, ref noRound, sizeof(int));
        } catch { }
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0021) { // WM_MOUSEACTIVATE
            try {
                IntPtr fg = GetForegroundWindow();
                uint pid = 0;
                if (fg != IntPtr.Zero) GetWindowThreadProcessId(fg, out pid);
                bool other = (fg != IntPtr.Zero && pid != (uint)System.Diagnostics.Process.GetCurrentProcess().Id);
                // Tag carries when (if ever) another app had focus before this click.
                this.Tag = other ? (object)Environment.TickCount : (object)0;
            } catch { }
        }
        if (m.Msg == 0x00A3) { return; } // WM_NCLBUTTONDBLCLK: never maximize
        if (m.Msg == 0x0084) { // WM_NCHITTEST
            long lp = m.LParam.ToInt64();
            int sx = (short)(lp & 0xFFFF);
            int sy = (short)((lp >> 16) & 0xFFFF);
            Point p = PointToClient(new Point(sx, sy));
            int w = ClientSize.Width;
            int h = ClientSize.Height;
            int b = ResizeBorder;
            bool left = p.X < b;
            bool right = p.X >= w - b;
            bool top = p.Y < b;
            bool bottom = p.Y >= h - b;
            int ht = 1; // HTCLIENT
            if (top && left) ht = 13;
            else if (top && right) ht = 14;
            else if (bottom && left) ht = 16;
            else if (bottom && right) ht = 17;
            else if (left) ht = 10;
            else if (right) ht = 11;
            else if (top) ht = 12;
            else if (bottom) ht = 15;
            m.Result = (IntPtr)ht;
            return;
        }
        base.WndProc(ref m);
    }
}
public class EdgeHitHook : NativeWindow {
    // Return HTTRANSPARENT for the outer resize border so hit-testing bubbles up to
    // the form, which answers with the proper HTLEFT/HTTOP/... resize code.
    public Form Body;
    public int Border = 6;
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0084 && Body != null) {
            long lp = m.LParam.ToInt64();
            int sx = (short)(lp & 0xFFFF);
            int sy = (short)((lp >> 16) & 0xFFFF);
            Point p = Body.PointToClient(new Point(sx, sy));
            if (p.X < Border || p.Y < Border || p.X >= Body.ClientSize.Width - Border || p.Y >= Body.ClientSize.Height - Border) {
                m.Result = (IntPtr)(-1);
                return;
            }
        }
        base.WndProc(ref m);
    }
}
'@
}

if (-not ('RemoteView' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

// A custom-painted remote control that looks like a handheld TV remote.
// Everything is drawn as vector shapes scaled from a 244x392 reference layout,
// so it stays crisp at any window size. Clicks are mapped by HitTest().
public class RemoteView : Control {
    public string DeviceName = "Remote";
    public string StatusText = "Ready";
    public bool OnTop = true;
    public volatile bool SuppressHelperAutoConnect = false;
    public volatile IntPtr ToolboxHandle = IntPtr.Zero;
    public volatile string AdbExePath = "";
    public volatile string HelperDexPath = "";
    public Action<string> OnLog;
    public string[] DeviceNames = new string[0];
    public int SelectedDeviceIndex = -1;
    public Action<int> OnSelectDevice;
    public Action OnToggleToolbox;
    public Action OnLedClick;
    public Action<bool> OnConnectionChanged;
    // True while a screen viewer (scrcpy) session is open for this device.
    private volatile bool viewerOpen = false;
    public bool ViewerOpen {
        get { return viewerOpen; }
        set {
            if (viewerOpen == value) return;
            viewerOpen = value;
            try {
                if (IsHandleCreated && !IsDisposed) {
                    if (InvokeRequired) BeginInvoke(new MethodInvoker(Invalidate));
                    else Invalidate();
                }
            } catch { }
        }
    }
    private bool dropdownOpen = false;
    private int dropdownHover = -1;
    private volatile int shieldMenuOption = 0;
    private volatile string shieldMenuPkg = "";
    private int menuCfgTick = 0;

    private const string DeviceDexPath = "/data/local/tmp/adb-remote-helper.dex";
    private const string HelperClassName = "com.adbremote.AtRemote";

    private volatile string deviceAddress = "";
    public string DeviceAddress {
        get { return deviceAddress; }
        set {
            string v = (value ?? "").Trim();
            if (v == deviceAddress) return;
            deviceAddress = v;
            shieldMenuOption = 0;
            shieldMenuPkg = "";
            SetConnected(false);
            if (monitorRunning) RefreshConnection();
            if (helperArmed) {
                // Target changed: drop the old helper (and its file), then warm a new one.
                StopHelper(true, false);
                if (fastKeys) StartHelperAsync();
            }
        }
    }

    private volatile bool fastKeys = true;
    public bool FastKeys {
        get { return fastKeys; }
        set {
            bool v = value;
            if (fastKeys == v) return;
            fastKeys = v;
            if (!v) {
                StopHelper(true, false);
            } else if (helperArmed) {
                StartHelperAsync();
            }
        }
    }

    private class KeyItem {
        public string Key;
        public string Code;
        public string Label;
        public KeyItem(string key, int code, string label) { Key = key; Code = code.ToString(); Label = label; }
    }

    // Key presses are queued and sent from a background worker so the remote stays
    // responsive. Rapid presses are batched into one `input keyevent K1 K2 ...`
    // call, which avoids paying Android's ~0.8s input-command startup per key.
    private readonly object keyLock = new object();
    private List<KeyItem> pending = new List<KeyItem>();
    private bool sending = false;
    private bool disposed = false;
    private string lastStatus = "Ready";

    // Optional fast path: a tiny Java key injector (helper\at-remote.dex) pushed to
    // /data/local/tmp and run with app_process while the Remote window is open. It
    // reads keycodes from the adb shell's stdin, giving ~10-50 ms key latency.
    // Whenever the Remote closes (or FastKeys is turned off) the helper is killed
    // and its dex file is removed from the device. Standard batched `input keyevent`
    // remains the fallback if the helper is unavailable.
    private readonly object helperLock = new object();
    private readonly object helperErrLock = new object();
    private volatile bool helperArmed = false;
    private int helperSerial = 0;
    private Process helperProc = null;
    private StreamWriter helperIn = null;
    private Thread helperStartThread = null;
    private volatile string helperAddress = "";
    private volatile bool helperReady = false;
    private volatile bool helperStarting = false;
    private string lastHelperError = "";

    private string hover = null;
    private string pressed = null;
    private int lastHomeClick = 0;
    private System.Windows.Forms.Timer holdTimer = null;
    private string holdId = null;
    private int holdRepeatCount = 0;
    private const int HoldDelayMs = 450;
    private const int HoldIntervalMs = 70;
    private const int HoldMaxRepeats = 100;
    private System.Windows.Forms.Timer hoverTipTimer = null;
    private string hoverTipTarget = null;
    private bool ledTipShown = false;
    private bool topTipShown = false;
    private const int TooltipDelayMs = 600;

    private Color Graphite = Color.FromArgb(31, 34, 40);
    private Color BodyBorder = Color.FromArgb(58, 64, 75);
    private Color Face = Color.FromArgb(43, 47, 55);
    private Color Edge = Color.FromArgb(61, 67, 78);
    private Color FaceHover = Color.FromArgb(52, 57, 69);
    private Color FacePress = Color.FromArgb(70, 53, 38);
    private Color IconColor = Color.FromArgb(217, 222, 230);
    private Color IconBright = Color.FromArgb(255, 255, 255);
    private Color Accent = Color.FromArgb(217, 119, 47);
    private Color AccentBright = Color.FromArgb(232, 138, 63);
    private Color Muted = Color.FromArgb(154, 162, 173);
    private Color TitleColor = Color.FromArgb(207, 213, 221);

    [DllImport("user32.dll")] static extern bool ReleaseCapture();
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

    private bool sawMouseActivate = false;
    private bool activateFromOtherApp = false;
    public bool ClickedFromOtherApp { get { return activateFromOtherApp; } }

    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0021) {
            // WM_MOUSEACTIVATE: remember whether another app had focus before
            // this click activated the Remote (used for the settings handle).
            try {
                IntPtr fg = GetForegroundWindow();
                uint pid = 0;
                if (fg != IntPtr.Zero) GetWindowThreadProcessId(fg, out pid);
                activateFromOtherApp = (fg != IntPtr.Zero && pid != (uint)System.Diagnostics.Process.GetCurrentProcess().Id);
                sawMouseActivate = true;
            } catch { }
        }
        base.WndProc(ref m);
    }

    private float w, h, sx, sy, s, innerL, innerR, innerW;
    private float padCx, padCy, padR, okR, footerCy;
    private RectangleF menuRect, rockerRect, backRect, homeRect, mediaRect, toggleRect, titleRect, handleRect;
    private PointF ledPt, minPt, closePt;

    public RemoteView() {
        BackColor = Graphite;
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
    }

    private void Measure() {
        w = Math.Max(1f, ClientSize.Width);
        h = Math.Max(1f, ClientSize.Height);
        sx = w / 244f;
        sy = h / 392f;
        s = Math.Min(sx, sy);
        innerL = 10f * sx;
        innerR = w - 10f * sx;
        innerW = innerR - innerL;
        padCx = w / 2f;
        padCy = 138f * sy;
        padR = 66f * s;
        okR = 26f * s;
        menuRect = new RectangleF(innerL, padCy - 16f * s, 32f * s, 32f * s);
        rockerRect = new RectangleF(innerR - 32f * s, padCy - 53f * s, 32f * s, 106f * s);
        footerCy = 362f * sy;
        float backCy = 248f * sy;
        float bw = (innerW - 10f * s) / 2f;
        backRect = new RectangleF(innerL, backCy - 22f * s, bw, 44f * s);
        homeRect = new RectangleF(innerL + bw + 10f * s, backCy - 22f * s, bw, 44f * s);
        float mediaCy = 309f * sy;
        mediaRect = new RectangleF(innerL, mediaCy - 23f * s, innerW, 46f * s);
        toggleRect = new RectangleF(innerL + 8f * s, footerCy - 7.5f * s, 26f * s, 15f * s);
        titleRect = new RectangleF(w / 2f - 64f * s, 40f * sy - 12f * s, 128f * s, 24f * s);
        // Kept clear of the bottom 6px resize border.
        handleRect = new RectangleF(w / 2f - 60f * s, h - 21f * s, 120f * s, 15f * s);
        // LED aligns with the menu button column (center x = innerL + 16).
        ledPt = new PointF(26f * s, 40f * sy);
        minPt = new PointF(w - 45f * s, 40f * sy);
        closePt = new PointF(w - 20f * s, 40f * sy);
    }

    private static GraphicsPath RoundRect(RectangleF r, float rad) {
        GraphicsPath p = new GraphicsPath();
        float d = Math.Min(rad * 2f, Math.Min(r.Width, r.Height));
        if (d <= 0.01f) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    private static float Dist(PointF a, PointF b) {
        float dx = a.X - b.X, dy = a.Y - b.Y;
        return (float)Math.Sqrt(dx * dx + dy * dy);
    }

    private static Pen MakePen(Color c, float width) {
        Pen p = new Pen(c, width);
        p.StartCap = LineCap.Round;
        p.EndCap = LineCap.Round;
        p.LineJoin = LineJoin.Round;
        return p;
    }

    private string StateOf(string id) {
        if (pressed == id) return "press";
        if (hover == id) return "hover";
        return "";
    }

    private Color FaceFor(string id) {
        string st = StateOf(id);
        if (st == "press") return FacePress;
        if (st == "hover") return FaceHover;
        return Face;
    }

    private Color IconFor(string id) {
        string st = StateOf(id);
        if (st == "press") return AccentBright;
        if (st == "hover") return IconBright;
        return IconColor;
    }

    // Outer margin hit zones for resizing the window. The remote body is painted
    // with rounded corners, so the corner tips are clipped away; starting the
    // resize from just inside the edge makes all edges and corners easy to grab.
    private int EdgeAt(PointF p) {
        float cw = ClientSize.Width, ch = ClientSize.Height;
        float b = 16f * s;
        bool left = p.X < b;
        bool right = p.X >= cw - b;
        bool top = p.Y < b;
        bool bottom = p.Y >= ch - b;
        if (top && left) return 13;
        if (top && right) return 14;
        if (bottom && left) return 16;
        if (bottom && right) return 17;
        if (left) return 10;
        if (right) return 11;
        if (top) return 12;
        if (bottom) return 15;
        return 0;
    }

    private Cursor CursorForEdge(int edge) {
        if (edge == 10 || edge == 11) return Cursors.SizeWE;
        if (edge == 12 || edge == 15) return Cursors.SizeNS;
        if (edge == 13 || edge == 17) return Cursors.SizeNWSE;
        if (edge == 14 || edge == 16) return Cursors.SizeNESW;
        return Cursors.Default;
    }

    private string HitTest(PointF p) {
        Measure();
        // Click zone is as large as the menu button (radius 16*s); the drawn
        // highlight around the LED stays small.
        if (Dist(p, ledPt) <= 16f * s) return "led";
        if (titleRect.Contains(p)) return "title";
        if (Math.Abs(p.X - minPt.X) <= 12f * s && Math.Abs(p.Y - minPt.Y) <= 14f * s) return "min";
        if (Math.Abs(p.X - closePt.X) <= 12f * s && Math.Abs(p.Y - closePt.Y) <= 14f * s) return "close";
        PointF mc = new PointF(menuRect.X + menuRect.Width / 2f, menuRect.Y + menuRect.Height / 2f);
        if (Dist(p, mc) <= 16f * s) return "menu";
        if (rockerRect.Contains(p)) return p.Y < padCy ? "volup" : "voldown";
        float dx = p.X - padCx, dy = p.Y - padCy;
        float d = (float)Math.Sqrt(dx * dx + dy * dy);
        if (d <= okR) return "ok";
        if (d <= padR) {
            if (Math.Abs(dx) >= Math.Abs(dy)) return dx < 0 ? "left" : "right";
            return dy < 0 ? "up" : "down";
        }
        if (backRect.Contains(p)) return "back";
        if (homeRect.Contains(p)) return "home";
        if (mediaRect.Contains(p)) {
            float seg = mediaRect.Width / 3f;
            if (p.X < mediaRect.X + seg) return "prev";
            if (p.X < mediaRect.X + 2f * seg) return "play";
            return "next";
        }
        if (handleRect.Contains(p)) return "handle";
        if (p.Y >= footerCy - 14f * s && p.Y <= footerCy + 14f * s && p.X >= innerL - 2f * s && p.X <= toggleRect.Right + 6f * s) return "top";
        if (p.Y >= footerCy - 14f * s && p.Y <= footerCy + 14f * s && p.X > toggleRect.Right + 6f * s && p.X <= innerR + 12f * s) return "status";
        return null;
    }

    private void Perform(string id) {
        Form f = FindForm();
        if (id == "led") { if (OnLedClick != null) OnLedClick(); return; }
        if (id == "title") { dropdownOpen = !dropdownOpen; dropdownHover = -1; Invalidate(); return; }
        if (id == "handle") { if (OnToggleToolbox != null) OnToggleToolbox(); return; }
        if (id == "status") { ClearPending(); return; }
        if (id == "min") { if (f != null) f.WindowState = FormWindowState.Minimized; return; }
        if (id == "close") { if (f != null) f.Close(); return; }
        if (id == "top") {
            OnTop = !OnTop;
            if (f != null) f.TopMost = OnTop;
            Invalidate();
            return;
        }
        string key = null, label = null;
        int code = 0;
        switch (id) {
            case "voldown": key = "KEYCODE_VOLUME_DOWN"; code = 25; label = "Vol -"; break;
            case "volup": key = "KEYCODE_VOLUME_UP"; code = 24; label = "Vol +"; break;
            case "menu": {
                string mpkg = shieldMenuPkg;
                if (shieldMenuOption == 10 && mpkg != null && mpkg.Length > 0) {
                    LaunchCustomMenuApp(mpkg);
                    return;
                }
                key = "KEYCODE_MENU"; code = 82; label = "Menu"; break;
            }
            case "up": key = "KEYCODE_DPAD_UP"; code = 19; label = "Up"; break;
            case "down": key = "KEYCODE_DPAD_DOWN"; code = 20; label = "Down"; break;
            case "left": key = "KEYCODE_DPAD_LEFT"; code = 21; label = "Left"; break;
            case "right": key = "KEYCODE_DPAD_RIGHT"; code = 22; label = "Right"; break;
            case "ok": key = "KEYCODE_DPAD_CENTER"; code = 23; label = "OK"; break;
            case "back": key = "KEYCODE_BACK"; code = 4; label = "Back"; break;
            case "home": {
                // A quick second Home press opens the task manager / recents,
                // matching the physical remote's double-press Home behavior.
                int nowTick = Environment.TickCount;
                int delta = unchecked(nowTick - lastHomeClick);
                if (lastHomeClick != 0 && delta >= 0 && delta <= 450) {
                    key = "KEYCODE_APP_SWITCH"; code = 187; label = "Recents";
                    lastHomeClick = 0;
                } else {
                    key = "KEYCODE_HOME"; code = 3; label = "Home";
                    lastHomeClick = nowTick;
                }
                break;
            }
            case "prev": key = "KEYCODE_MEDIA_PREVIOUS"; code = 88; label = "Prev"; break;
            case "play": key = "KEYCODE_MEDIA_PLAY_PAUSE"; code = 85; label = "Play/Pause"; break;
            case "next": key = "KEYCODE_MEDIA_NEXT"; code = 87; label = "Next"; break;
        }
        if (key != null) EnqueueKey(key, code, label);
    }

    private bool HasPending() {
        lock (keyLock) { return pending.Count > 0; }
    }

    private bool IsBusy() {
        lock (keyLock) { return sending || pending.Count > 0; }
    }

    public void ClearPending() {
        bool had = false;
        lock (keyLock) {
            if (pending.Count > 0 || sending) had = true;
            pending.Clear();
            if (had) lastStatus = "Cleared";
        }
        RefreshBusyStatus();
    }

    private void EnqueueKey(string key, int code, string label) {
        bool start = false;
        lock (keyLock) {
            pending.Add(new KeyItem(key, code, label));
            if (pending.Count > 40) pending.RemoveAt(0);
            if (!sending) { sending = true; start = true; }
        }
        RefreshBusyStatus();
        if (start) {
            Thread t = new Thread(new ThreadStart(KeyWorker));
            t.IsBackground = true;
            t.Start();
        }
    }

    private void PostUi(MethodInvoker mi) {
        try {
            if (IsHandleCreated && !IsDisposed) BeginInvoke(mi);
        } catch { }
    }

    private bool HelperFast() {
        lock (helperLock) { return helperReady && fastKeys && helperAddress == deviceAddress && helperProc != null; }
    }

    private void RefreshBusyStatus() {
        int n; bool inflight; string last;
        lock (keyLock) { n = pending.Count; inflight = sending; last = lastStatus; }
        bool fast = HelperFast();
        string text;
        if (!fast && inflight) {
            if (n > 0) text = "Sending +" + n + " - cancel";
            else text = "Sending...";
        } else if (!fast && n > 0) {
            text = "Queued " + n + " - cancel";
        } else {
            text = last;
        }
        if (StatusText != text) { StatusText = text; Invalidate(); }
    }

    private void KeyWorker() {
        while (true) {
            bool fastNow = HelperFast();
            lock (keyLock) {
                if (disposed || pending.Count == 0) { sending = false; break; }
            }
            // Without the helper, wait briefly so rapid clicks ride in one adb call.
            // With the helper ready, send right away for minimum latency.
            if (!fastNow) Thread.Sleep(110);
            List<KeyItem> batch;
            lock (keyLock) {
                if (disposed) { sending = false; break; }
                if (pending.Count == 0) { sending = false; break; }
                batch = new List<KeyItem>(pending);
                pending.Clear();
            }
            PostUi(new MethodInvoker(delegate { RefreshBusyStatus(); }));
            string addr = deviceAddress;
            string resultStatus = null;
            string logMsg = null;
            bool sentFast = false;
            // If the helper is still warming up, give it a short moment and collect
            // any clicks that arrive meanwhile so they go out together.
            if (fastKeys) {
                bool starting;
                lock (helperLock) { starting = helperStarting; }
                if (starting && !HelperFast()) {
                    DateTime until = DateTime.UtcNow.AddMilliseconds(2500);
                    while (DateTime.UtcNow < until) {
                        bool readyNow; bool stillStarting;
                        lock (helperLock) {
                            readyNow = helperReady && helperAddress == addr && helperProc != null;
                            stillStarting = helperStarting;
                        }
                        if (readyNow || !stillStarting) break;
                        Thread.Sleep(25);
                        lock (keyLock) {
                            if (pending.Count > 0 && batch.Count < 40) {
                                batch.AddRange(pending);
                                pending.Clear();
                            }
                        }
                    }
                }
            }
            if (fastKeys) sentFast = TrySendHelperBatch(batch, addr);
            if (sentFast) {
                resultStatus = "Last: " + SummaryLabel(batch);
                SetConnected(true);
            } else {
                RunKeyBatch(addr, batch, out resultStatus, out logMsg);
                if (resultStatus != null) {
                    if (resultStatus.StartsWith("Last: ")) SetConnected(true);
                    else if (resultStatus == "Not reachable" || resultStatus == "No address") SetConnected(false);
                }
            }
            if (resultStatus != null) {
                lock (keyLock) { lastStatus = resultStatus; }
            }
            if (!string.IsNullOrEmpty(logMsg)) {
                string msg = logMsg;
                PostUi(new MethodInvoker(delegate { if (OnLog != null) OnLog(msg); }));
            }
            PostUi(new MethodInvoker(delegate { RefreshBusyStatus(); }));
        }
        PostUi(new MethodInvoker(delegate { RefreshBusyStatus(); }));
    }

    private void RunKeyBatch(string addr, List<KeyItem> batch, out string status, out string logMsg) {
        status = null;
        logMsg = null;
        string exe = AdbExePath;
        if (exe == null || exe.Length == 0) {
            status = "ADB missing";
            logMsg = "Remote: adb.exe path is not set.";
            return;
        }
        if (addr == null) addr = "";
        addr = addr.Trim();
        if (addr.Length == 0 || addr.IndexOf(':') < 0) {
            status = "No address";
            logMsg = "Remote: address '" + addr + "' has no port. Connect the device first (or use Find port), then try again.";
            return;
        }
        StringBuilder keys = new StringBuilder();
        for (int i = 0; i < batch.Count; i++) {
            if (i > 0) keys.Append(' ');
            keys.Append(batch[i].Key);
        }
        string args = "-s " + addr + " shell input keyevent " + keys.ToString();
        int exit; string output;
        RunAdb(exe, args, 6000, out exit, out output);
        bool bad = (exit != 0) || IsBadOutput(output);
        if (bad) {
            // Not connected (or the device is still waiting for "Allow debugging"):
            // connect, then retry this same batch until the link is ready so the key
            // press that triggered the connection still gets delivered. Retrying only
            // happens after a failed attempt, so an already-connected key is never
            // sent twice.
            int crExit; string crOut;
            RunAdb(exe, "connect " + addr, 8000, out crExit, out crOut);
            string crLower = (crOut ?? "").ToLowerInvariant();
            bool connectOk = crLower.IndexOf("connected to") >= 0 || crLower.IndexOf("already connected") >= 0;
            bool authPending = crLower.IndexOf("authenticat") >= 0 || crLower.IndexOf("authoriz") >= 0;
            if (!connectOk && !authPending) {
                status = "Not reachable";
                logMsg = "Remote: could not reach " + addr + ". " + CleanText(crOut);
                return;
            }
            DateTime deadline = DateTime.UtcNow.AddSeconds(18);
            DateTime lastConnect = DateTime.UtcNow;
            while (true) {
                RunAdb(exe, args, 6000, out exit, out output);
                bad = (exit != 0) || IsBadOutput(output);
                if (!bad) break;
                if (DateTime.UtcNow >= deadline) break;
                if ((DateTime.UtcNow - lastConnect).TotalMilliseconds >= 1500) {
                    string retryOut;
                    RunAdb(exe, "connect " + addr, 4000, out crExit, out retryOut);
                    lastConnect = DateTime.UtcNow;
                }
                Thread.Sleep(400);
            }
            if (bad) {
                status = "Key failed";
                string clean = CleanText(output);
                if (clean.Length > 0) logMsg = "Remote key failed: " + clean;
                return;
            }
        }
        status = "Last: " + SummaryLabel(batch);
    }

    private static void RunAdb(string exe, string args, int timeoutMs, out int exit, out string output) {
        exit = -1;
        output = "";
        try {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = exe;
            psi.Arguments = args;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            using (Process p = new Process()) {
                p.StartInfo = psi;
                p.Start();
                Task<string> outTask = p.StandardOutput.ReadToEndAsync();
                Task<string> errTask = p.StandardError.ReadToEndAsync();
                if (!p.WaitForExit(timeoutMs)) {
                    try { p.Kill(); } catch { }
                    exit = -2;
                    output = "adb timed out";
                    return;
                }
                exit = p.ExitCode;
                string so = outTask.Result ?? "";
                string se = errTask.Result ?? "";
                output = (so + " " + se).Trim();
            }
        } catch (Exception ex) {
            exit = -3;
            output = ex.Message;
        }
    }

    private static bool IsBadOutput(string output) {
        if (string.IsNullOrEmpty(output)) return false;
        string s = output.ToLowerInvariant();
        return s.IndexOf("not found") >= 0 || s.IndexOf("no devices") >= 0 || s.IndexOf("device offline") >= 0
            || s.IndexOf("unauthorized") >= 0 || s.IndexOf("closed") >= 0 || s.IndexOf("error") >= 0;
    }

    private static string CleanText(string s) {
        if (s == null) return "";
        s = s.Replace("\r", " ").Replace("\n", " ").Trim();
        while (s.IndexOf("  ") >= 0) s = s.Replace("  ", " ");
        if (s.Length > 200) s = s.Substring(0, 200);
        return s;
    }

    private static string SummaryLabel(List<KeyItem> batch) {
        string last = batch[batch.Count - 1].Label;
        bool allSame = true;
        for (int i = 0; i < batch.Count - 1; i++) {
            if (batch[i].Label != last) { allSame = false; break; }
        }
        if (batch.Count > 1 && allSame) return last + " x" + batch.Count;
        return last;
    }

    // ---------------------------------------------------------------------
    // Optional on-device helper (fast key path)
    // ---------------------------------------------------------------------

    public void StartHelper() {
        helperArmed = true;
        StartConnectionWatch();
        if (fastKeys) StartHelperAsync();
    }

    public void ShutdownHelper() {
        StopConnectionWatch();
        StopHelper(true, true);
    }

    private void StartHelperAsync() {
        string addr = (deviceAddress ?? "").Trim();
        string exe = AdbExePath;
        string dex = HelperDexPath;
        int serial;
        lock (helperLock) {
            if (helperReady && helperProc != null && !helperProc.HasExited && helperAddress == addr) return;
            if (helperStarting && helperAddress == addr) return;
            helperSerial++;
            serial = helperSerial;
            helperAddress = addr;
            helperStarting = true;
            helperReady = false;
        }
        bool havePaths = exe != null && exe.Length > 0 && dex != null && dex.Length > 0 && File.Exists(dex) && addr.Length > 0 && addr.IndexOf(':') >= 0;
        if (!havePaths) {
            lock (helperLock) { if (serial == helperSerial) { helperStarting = false; helperAddress = ""; } }
            return;
        }
        Thread t = new Thread(delegate() { HelperStartWorker(serial, addr, exe, dex); });
        t.IsBackground = true;
        t.Name = "RemoteHelperStart";
        lock (helperLock) { if (serial == helperSerial) helperStartThread = t; }
        t.Start();
    }

    private bool HelperCurrent(int serial, string addr) {
        lock (helperLock) {
            return serial == helperSerial && helperArmed && fastKeys && deviceAddress == addr && !disposed;
        }
    }

    private void CleanupDex(string exe, string addr, bool wait) {
        if (exe == null || exe.Length == 0 || addr == null) return;
        addr = addr.Trim();
        if (addr.Length == 0 || addr.IndexOf(':') < 0) return;
        string args = "-s " + addr + " shell rm -f " + DeviceDexPath;
        if (wait) {
            int ex; string outp;
            RunAdb(exe, args, 2500, out ex, out outp);
        } else {
            Thread t = new Thread(delegate() { int ex; string outp; RunAdb(exe, args, 2500, out ex, out outp); });
            t.IsBackground = true;
            t.Start();
        }
    }

    public void StopHelper(bool removeDex, bool wait) {
        Process p = null;
        StreamWriter sw = null;
        string addr = null;
        bool had = false;
        Thread st = null;
        lock (helperLock) {
            helperSerial++;
            p = helperProc;
            sw = helperIn;
            addr = helperAddress;
            had = (p != null) || (sw != null) || helperStarting || helperReady || (addr != null && addr.Length > 0);
            helperProc = null;
            helperIn = null;
            helperStarting = false;
            helperReady = false;
            helperAddress = "";
            st = helperStartThread;
            helperStartThread = null;
        }
        if (p != null) {
            try { if (sw != null) { sw.WriteLine("quit"); sw.Flush(); } } catch { }
            try { if (sw != null) sw.Close(); } catch { }
            try { if (!p.WaitForExit(300)) { try { p.Kill(); } catch { } } } catch { }
            try { p.Dispose(); } catch { }
        }
        if (wait && st != null && st != Thread.CurrentThread) {
            try { st.Join(2000); } catch { }
        }
        if (removeDex && had) {
            string a = addr;
            if (a == null || a.Length == 0) a = (deviceAddress ?? "").Trim();
            CleanupDex(AdbExePath, a, wait);
        }
        PostUi(new MethodInvoker(delegate { RefreshBusyStatus(); }));
    }

    private bool TrySendHelperBatch(List<KeyItem> batch, string addr) {
        lock (helperLock) {
            if (!helperReady || helperIn == null || helperProc == null || helperAddress != addr) return false;
            try {
                if (helperProc.HasExited) {
                    helperReady = false;
                    return false;
                }
                for (int i = 0; i < batch.Count; i++) {
                    helperIn.WriteLine(batch[i].Code);
                }
                helperIn.Flush();
                return true;
            } catch {
                helperReady = false;
                return false;
            }
        }
    }

    private void HelperReadLoop(Process proc, StreamReader stdout, string addr) {
        try {
            string line;
            while ((line = stdout.ReadLine()) != null) {
                if (line.StartsWith("ERR")) {
                    string m = "Remote helper: " + line;
                    PostUi(new MethodInvoker(delegate { if (OnLog != null) OnLog(m); }));
                }
            }
        } catch { }
        bool wasCurrent = false;
        lock (helperLock) {
            if (helperProc == proc) {
                helperProc = null;
                helperIn = null;
                helperReady = false;
                // Keep the address so StopHelper still knows where a pushed dex may be.
                helperAddress = addr;
                wasCurrent = true;
            }
        }
        if (wasCurrent) {
            try { if (!proc.HasExited) proc.Kill(); } catch { }
            try { proc.Dispose(); } catch { }
            CleanupDex(AdbExePath, addr, false);
        }
        PostUi(new MethodInvoker(delegate { RefreshBusyStatus(); }));
    }

    private void HelperStartWorker(int serial, string addr, string exe, string dex) {
        string logMsg = null;
        Process proc = null;
        StreamWriter writer = null;
        bool published = false;
        lock (helperErrLock) { lastHelperError = ""; }
        try {
            int ex = 1; string outp = "";
            string pushArgs = "-s " + addr + " push \"" + dex + "\" " + DeviceDexPath;
            for (int pushTry = 0; pushTry < 6; pushTry++) {
                if (pushTry > 0 && !HelperCurrent(serial, addr)) break;
                RunAdb(exe, pushArgs, 8000, out ex, out outp);
                if (ex == 0) break;
                string lo = (outp ?? "").ToLowerInvariant();
                if (lo.IndexOf("offline") < 0) break;
                Thread.Sleep(700);
            }
            if (ex != 0 && !SuppressHelperAutoConnect && HelperCurrent(serial, addr)) {
                int cex; string cout;
                RunAdb(exe, "connect " + addr, 8000, out cex, out cout);
                string cl = (cout ?? "").ToLowerInvariant();
                if (cl.IndexOf("connected to") >= 0 || cl.IndexOf("already connected") >= 0) {
                    RunAdb(exe, pushArgs, 8000, out ex, out outp);
                }
            }
            if (ex != 0) {
                logMsg = "Remote helper: could not copy helper to device. " + CleanText(outp);
            } else if (!HelperCurrent(serial, addr)) {
                // cancelled while copying
            } else {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = exe;
                psi.Arguments = "-s " + addr + " shell CLASSPATH=" + DeviceDexPath + " app_process /system/bin " + HelperClassName;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardInput = true;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.WindowStyle = ProcessWindowStyle.Hidden;
                proc = new Process();
                proc.StartInfo = psi;
                proc.Start();
                writer = proc.StandardInput;
                StreamReader stdout = proc.StandardOutput;
                StreamReader stderr = proc.StandardError;
                Thread errThread = new Thread(delegate() {
                    try {
                        string l;
                        while ((l = stderr.ReadLine()) != null) {
                            if (l.Trim().Length > 0) { lock (helperErrLock) { lastHelperError = l.Trim(); } }
                        }
                    } catch { }
                });
                errThread.IsBackground = true;
                errThread.Start();
                string first = null;
                Task<string> readyTask = stdout.ReadLineAsync();
                DateTime deadline = DateTime.UtcNow.AddSeconds(6);
                while (true) {
                    if (!HelperCurrent(serial, addr)) break;
                    if (proc.HasExited) break;
                    if (readyTask.Wait(100)) {
                        if (readyTask.IsCompleted && !readyTask.IsFaulted && !readyTask.IsCanceled) first = readyTask.Result;
                        break;
                    }
                    if (DateTime.UtcNow >= deadline) break;
                }
                if (first == "READY" && HelperCurrent(serial, addr) && !proc.HasExited) {
                    lock (helperLock) {
                        if (serial == helperSerial) {
                            helperProc = proc;
                            helperIn = writer;
                            helperReady = true;
                            helperStarting = false;
                            helperAddress = addr;
                            helperStartThread = null;
                            published = true;
                        }
                    }
                    if (published) {
                        SetConnected(true);
                        Thread rd = new Thread(delegate() { HelperReadLoop(proc, stdout, addr); });
                        rd.IsBackground = true;
                        rd.Start();
                    }
                } else if (first != null && first.StartsWith("ERR")) {
                    logMsg = "Remote helper: " + first;
                } else {
                    string le;
                    lock (helperErrLock) { le = lastHelperError; }
                    if (!string.IsNullOrEmpty(le)) logMsg = "Remote helper: " + le;
                    else if (HelperCurrent(serial, addr)) logMsg = "Remote helper did not start; using standard keys.";
                }
            }
        } catch (Exception exs) {
            logMsg = "Remote helper failed: " + exs.Message;
        }
        if (!published) {
            try { if (writer != null) writer.Close(); } catch { }
            try { if (proc != null && !proc.HasExited) proc.Kill(); } catch { }
            try { if (proc != null) proc.Dispose(); } catch { }
            lock (helperLock) {
                if (serial == helperSerial) {
                    helperStarting = false;
                    helperReady = false;
                    helperProc = null;
                    helperIn = null;
                    helperAddress = "";
                    helperStartThread = null;
                }
            }
            CleanupDex(exe, addr, false);
            if (logMsg != null) {
                string m = logMsg;
                PostUi(new MethodInvoker(delegate { if (OnLog != null) OnLog(m); }));
            }
        }
        PostUi(new MethodInvoker(delegate { RefreshBusyStatus(); }));
    }

    // ---------------------------------------------------------------------
    // LED: connection indicator (lit when ADB can reach the device) and a
    // click target that minimizes or restores the main toolbox window.
    // ---------------------------------------------------------------------

    private volatile bool connected = false;
    public bool IsConnected { get { return connected; } }
    private volatile bool monitorRunning = false;
    private volatile bool monitorStop = false;
    private Thread monitorThread = null;

    public void RefreshConnection() {
        if (!monitorRunning) return;
        Thread t = new Thread(new ThreadStart(CheckConnectionNow));
        t.IsBackground = true;
        t.Start();
    }

    private void StartConnectionWatch() {
        if (monitorRunning) return;
        monitorRunning = true;
        monitorStop = false;
        monitorThread = new Thread(new ThreadStart(ConnectionWatchLoop));
        monitorThread.IsBackground = true;
        monitorThread.Name = "RemoteConnWatch";
        monitorThread.Start();
    }

    private void StopConnectionWatch() {
        monitorStop = true;
        monitorRunning = false;
    }

    private void ConnectionWatchLoop() {
        while (!monitorStop) {
            CheckConnectionNow();
            if (connected) {
                menuCfgTick++;
                if (menuCfgTick >= 5) { menuCfgTick = 0; RefreshMenuConfig(); }
            }
            for (int i = 0; i < 20 && !monitorStop; i++) Thread.Sleep(100);
        }
    }

    private void CheckConnectionNow() {
        string exe = AdbExePath;
        string addr = (deviceAddress ?? "").Trim();
        if (exe == null || exe.Length == 0 || addr.Length == 0 || addr.IndexOf(':') < 0) {
            SetConnected(false);
            return;
        }
        int exit; string output;
        RunAdb(exe, "-s " + addr + " get-state", 2500, out exit, out output);
        string state = (output ?? "").Trim().ToLowerInvariant();
        SetConnected((exit == 0) && (state == "device"));
    }

    private void SetConnected(bool value) {
        if (connected == value) return;
        connected = value;
        string addr = (deviceAddress ?? "").Trim();
        string name = DeviceName;
        string msg = value
            ? ("Remote: " + name + " connected" + (addr.Length > 0 ? " (" + addr + ")" : ""))
            : ("Remote: " + name + " disconnected");
        if (value && fastKeys && helperArmed && !helperReady && !helperStarting && !disposed) {
            try { StartHelperAsync(); } catch { }
        }
        if (value) {
            try { RefreshMenuConfig(); } catch { }
        } else {
            shieldMenuOption = 0;
            shieldMenuPkg = "";
        }
        PostUi(new MethodInvoker(delegate {
            if (OnLog != null) OnLog(msg);
            if (OnConnectionChanged != null) OnConnectionChanged(value);
            Invalidate();
        }));
    }

    private void RefreshMenuConfig() {
        string addr = (deviceAddress ?? "").Trim();
        if (addr.Length == 0) { shieldMenuOption = 0; shieldMenuPkg = ""; return; }
        Thread t = new Thread(delegate() {
            try {
                string exe = AdbExePath;
                if (exe == null || exe.Length == 0) return;
                int ex; string outp;
                RunAdb(exe, "-s " + addr + " shell settings get global customize_menu_option", 3000, out ex, out outp);
                int opt = 0;
                int.TryParse((outp ?? "").Trim(), out opt);
                int ex2; string outp2;
                RunAdb(exe, "-s " + addr + " shell settings get global customize_menu_start_any_apps_item", 3000, out ex2, out outp2);
                string pkg = (outp2 ?? "").Trim();
                if (pkg == "null") pkg = "";
                if ((deviceAddress ?? "").Trim() == addr && connected) {
                    shieldMenuOption = opt;
                    shieldMenuPkg = pkg;
                }
            } catch { }
        });
        t.IsBackground = true;
        t.Start();
    }

    private void LaunchCustomMenuApp(string pkg) {
        string addr = (deviceAddress ?? "").Trim();
        string exe = AdbExePath;
        if (addr.Length == 0 || exe == null || exe.Length == 0) return;
        Thread t = new Thread(delegate() {
            try {
                int exit; string output;
                string cmd;
                if (pkg == "com.ontop.vpnkey")
                    cmd = "am broadcast -a com.ontop.vpnkey.TRIGGER -p com.ontop.vpnkey";
                else
                    cmd = "monkey -p " + pkg + " -c android.intent.category.LEANBACK_LAUNCHER 1";
                RunAdb(exe, "-s " + addr + " shell " + cmd, 5000, out exit, out output);
                if (exit == 0) {
                    lock (keyLock) { lastStatus = "Last: Menu"; }
                } else {
                    lock (keyLock) { lastStatus = "Key failed"; }
                    PostUi(new MethodInvoker(delegate() {
                        if (OnLog != null) OnLog("Remote menu: " + CleanText(output));
                    }));
                }
            } catch { }
            PostUi(new MethodInvoker(delegate() { RefreshBusyStatus(); Invalidate(); }));
        });
        t.IsBackground = true;
        t.Start();
    }

    private void ToggleToolboxWindow() {
        IntPtr h = ToolboxHandle;
        if (h == IntPtr.Zero) return;
        try {
            if (IsIconic(h)) {
                ShowWindow(h, 9); // SW_RESTORE
                SetForegroundWindow(h);
            } else {
                ShowWindow(h, 6); // SW_MINIMIZE
            }
        } catch { }
    }

    private void DrawLed(Graphics g) {
        string st = StateOf("led");
        if (st != "") {
            // Hover face is the same 32*s circle as the mute button, so the whole
            // clickable LED zone is visible and matches its hit area.
            float hr = 16f * s;
            Color hc = st == "press" ? Color.FromArgb(42, 46, 54) : FaceHover;
            using (SolidBrush hb = new SolidBrush(hc)) {
                g.FillEllipse(hb, ledPt.X - hr, ledPt.Y - hr, hr * 2f, hr * 2f);
            }
            using (Pen hp = new Pen(st == "press" ? AccentBright : Color.FromArgb(74, 81, 96), 1f * s)) {
                g.DrawEllipse(hp, ledPt.X - hr, ledPt.Y - hr, hr * 2f, hr * 2f);
            }
        }
        Color dot;
        if (connected) {
            if (viewerOpen) dot = st == "" ? Color.FromArgb(64, 190, 116) : Color.FromArgb(96, 220, 146);
            else dot = st == "" ? Accent : AccentBright;
        } else dot = st == "" ? Color.FromArgb(74, 81, 96) : Color.FromArgb(110, 118, 132);
        using (SolidBrush b = new SolidBrush(dot)) {
            g.FillEllipse(b, ledPt.X - 3.5f * s, ledPt.Y - 3.5f * s, 7f * s, 7f * s);
        }
    }

    // Small bottom-center button: opens/closes the toolbox settings window.
    private void DrawHandle(Graphics g) {
        string st = StateOf("handle");
        float bw = 44f * s;
        float bh = 14f * s;
        RectangleF r = new RectangleF(w / 2f - bw / 2f, h - 20f * s, bw, bh);
        Color fill = st == "press" ? Color.FromArgb(70, 53, 38) : (st == "hover" ? FaceHover : Color.FromArgb(43, 47, 55));
        Color border = st == "press" ? AccentBright : (st == "hover" ? Color.FromArgb(74, 81, 96) : Edge);
        using (GraphicsPath p = RoundRect(r, bh / 2f)) {
            using (SolidBrush b = new SolidBrush(fill)) g.FillPath(b, p);
            using (Pen pen = new Pen(border, 1f * s)) g.DrawPath(pen, p);
        }
        float cy = r.Y + r.Height / 2f;
        Color dotCol = st == "press" ? AccentBright : (st == "hover" ? IconBright : Color.FromArgb(154, 162, 173));
        using (SolidBrush b = new SolidBrush(dotCol)) {
            for (int i = -1; i <= 1; i++) {
                float dr = 1.4f * s;
                g.FillEllipse(b, w / 2f + i * 7f * s - dr, cy - dr, dr * 2f, dr * 2f);
            }
        }
    }

    // Device dropdown opened by clicking the centered device name.
    private RectangleF DropdownRect() {
        int n = (DeviceNames != null) ? DeviceNames.Length : 0;
        float panelW = 156f * s;
        float ih = 26f * s;
        float pad = 6f * s;
        float ph = pad * 2f + ih * n;
        float px = w / 2f - panelW / 2f;
        float py = 56f * sy;
        float maxBottom = h - 44f * s;
        if (py + ph > maxBottom) ph = Math.Max(ih + pad * 2f, maxBottom - py);
        return new RectangleF(px, py, panelW, ph);
    }

    private int DropdownMaxVisible() {
        RectangleF pr = DropdownRect();
        float pad = 6f * s;
        float ih = 26f * s;
        int v = (int)((pr.Height - pad * 2f) / ih);
        return v < 1 ? 1 : v;
    }

    private int DropdownItemAt(PointF p) {
        if (!dropdownOpen || DeviceNames == null || DeviceNames.Length == 0) return -1;
        RectangleF pr = DropdownRect();
        if (!pr.Contains(p)) return -1;
        float pad = 6f * s;
        float ih = 26f * s;
        int idx = (int)((p.Y - pr.Y - pad) / ih);
        if (idx < 0 || idx >= DeviceNames.Length || idx >= DropdownMaxVisible()) return -1;
        return idx;
    }

    private void DrawDropdown(Graphics g, Font font) {
        int n = (DeviceNames != null) ? DeviceNames.Length : 0;
        if (n == 0) return;
        RectangleF pr = DropdownRect();
        float pad = 6f * s;
        float ih = 26f * s;
        using (GraphicsPath path = RoundRect(pr, 10f * s)) {
            using (SolidBrush b = new SolidBrush(Color.FromArgb(43, 47, 55))) g.FillPath(b, path);
            using (Pen p = new Pen(Color.FromArgb(80, 88, 102), 1f * s)) g.DrawPath(p, path);
        }
        int count = Math.Min(n, DropdownMaxVisible());
        for (int i = 0; i < count; i++) {
            RectangleF row = new RectangleF(pr.X + 4f * s, pr.Y + pad + i * ih, pr.Width - 8f * s, ih);
            bool selected = (i == SelectedDeviceIndex);
            bool hot = (i == dropdownHover);
            if (selected || hot) {
                Color fill = selected ? Color.FromArgb(60, 66, 78) : Color.FromArgb(52, 57, 69);
                using (GraphicsPath rp = RoundRect(row, 6f * s))
                using (SolidBrush b = new SolidBrush(fill)) g.FillPath(b, rp);
            }
            if (selected) {
                float dotR = 2.5f * s;
                using (SolidBrush b = new SolidBrush(AccentBright)) {
                    g.FillEllipse(b, row.X + 9f * s - dotR, row.Y + row.Height / 2f - dotR, dotR * 2f, dotR * 2f);
                }
            }
            string label = DeviceNames[i];
            if (label == null || label.Length == 0) label = "(unnamed)";
            using (SolidBrush b = new SolidBrush(selected || hot ? Color.FromArgb(244, 246, 249) : Color.FromArgb(213, 218, 226))) {
                RectangleF tr = new RectangleF(row.X + 18f * s, row.Y, row.Width - 26f * s, row.Height);
                using (StringFormat sf = new StringFormat()) {
                    sf.Alignment = StringAlignment.Near;
                    sf.LineAlignment = StringAlignment.Center;
                    sf.Trimming = StringTrimming.EllipsisCharacter;
                    sf.FormatFlags = StringFormatFlags.NoWrap;
                    g.DrawString(label, font, b, tr, sf);
                }
            }
        }
    }

    // Re-arms the fast helper after an explicit reconnect (e.g., Connect button or LED).
    public void EnsureHelper() {
        if (fastKeys && helperArmed && !helperReady && !helperStarting) StartHelperAsync();
    }

    private void UpdateWindowRegion() {
        try {
            Form f = FindForm();
            if (f == null) return;
            float width = ClientSize.Width, height = ClientSize.Height;
            if (width < 1f || height < 1f) return;
            float sc = Math.Min(width / 244f, height / 392f);
            using (GraphicsPath gp = RoundRect(new RectangleF(0f, 0f, width, height), 36f * sc)) {
                Region old = f.Region;
                f.Region = new Region(gp);
                if (old != null) old.Dispose();
            }
        } catch { }
    }

    protected override void OnParentChanged(EventArgs e) { base.OnParentChanged(e); UpdateWindowRegion(); }
    protected override void OnHandleCreated(EventArgs e) { base.OnHandleCreated(e); UpdateWindowRegion(); }
    protected override void OnResize(EventArgs e) { base.OnResize(e); UpdateWindowRegion(); Invalidate(); }

    // Volume and D-pad directions share the same hold-to-repeat behavior.
    private static bool IsHoldKey(string id) {
        return id == "volup" || id == "voldown" || id == "up" || id == "down" || id == "left" || id == "right";
    }

    private void StartKeyHold(string id) {
        StopKeyHold();
        holdId = id;
        holdRepeatCount = 0;
        if (holdTimer == null) {
            holdTimer = new System.Windows.Forms.Timer();
            holdTimer.Tick += delegate { OnHoldTick(); };
        }
        holdTimer.Interval = HoldDelayMs;
        holdTimer.Start();
        Perform(id);
    }

    private void OnHoldTick() {
        if (holdId == null) { StopKeyHold(); return; }
        if (!connected || pressed != holdId) { StopKeyHold(); return; }
        if (holdRepeatCount >= HoldMaxRepeats) { StopKeyHold(); return; }
        holdRepeatCount++;
        holdTimer.Interval = HoldIntervalMs;
        Perform(holdId);
    }

    private void StopKeyHold() {
        if (holdTimer != null) holdTimer.Stop();
        holdId = null;
        holdRepeatCount = 0;
    }

    // ---------------------------------------------------------------------
    // LED tooltip: shown after a 250 ms hover delay and updates with the
    // LED's current meaning (viewer open/closed, or not connected).
    // ---------------------------------------------------------------------

    private string LedTipText() {
        if (!connected) return "Not connected \u2014 click to connect & view";
        if (viewerOpen) return "Screen viewer is open \u2014 click to close";
        return "Screen viewer is closed \u2014 click to open";
    }

    private void SyncTooltips() {
        bool wantLed = (hover == "led") && pressed == null && !dropdownOpen;
        if (!wantLed && ledTipShown) { ledTipShown = false; Invalidate(); }
        bool wantTop = (hover == "top") && !dropdownOpen;
        if (!wantTop && topTipShown) { topTipShown = false; Invalidate(); }
        string target = wantLed ? "led" : (wantTop ? "top" : null);
        if (target == null || (target == "led" && ledTipShown) || (target == "top" && topTipShown)) {
            if (hoverTipTimer != null) hoverTipTimer.Stop();
            hoverTipTarget = null;
            return;
        }
        if (hoverTipTimer == null) {
            hoverTipTimer = new System.Windows.Forms.Timer();
            hoverTipTimer.Interval = TooltipDelayMs;
            hoverTipTimer.Tick += delegate {
                hoverTipTimer.Stop();
                string t = hoverTipTarget;
                if (t == "led" && hover == "led" && pressed == null && !dropdownOpen) {
                    ledTipShown = true;
                    Invalidate();
                } else if (t == "top" && hover == "top" && !dropdownOpen) {
                    topTipShown = true;
                    Invalidate();
                }
            };
        }
        if (hoverTipTarget != target) {
            hoverTipTarget = target;
            hoverTipTimer.Stop();
            hoverTipTimer.Start();
        } else if (!hoverTipTimer.Enabled) {
            hoverTipTimer.Start();
        }
    }

    private void DrawLedTip(Graphics g, Font smallFont) {
        if (!ledTipShown) return;
        string text = LedTipText();
        if (text == null || text.Length == 0) return;
        float maxBubbleW = Math.Max(80f * s, w - 12f * s);
        float padX = 8f * s;
        float padY = 5f * s;
        float textMaxW = Math.Max(20f, maxBubbleW - padX * 2f);
        List<string> lines = new List<string>();
        string line = "";
        foreach (string word in text.Split(' ')) {
            string cand = line.Length == 0 ? word : line + " " + word;
            SizeF sz = g.MeasureString(cand, smallFont);
            if (line.Length == 0 || sz.Width <= textMaxW) { line = cand; }
            else { lines.Add(line); line = word; }
        }
        if (line.Length > 0) lines.Add(line);
        if (lines.Count == 0) return;
        float lineH = smallFont.GetHeight(g);
        float maxLineW = 0f;
        foreach (string l in lines) {
            SizeF ls = g.MeasureString(l, smallFont);
            if (ls.Width > maxLineW) maxLineW = ls.Width;
        }
        float bw = Math.Min(maxBubbleW, maxLineW + padX * 2f);
        float bh = lines.Count * lineH + padY * 2f;
        float bx = innerL;
        if (bx + bw > w - 6f * s) bx = Math.Max(6f * s, w - bw - 6f * s);
        // Prefer above the LED so the pointer doesn't sit on top of it.
        float by = ledPt.Y - 10f * s - bh;
        if (by < 4f * s) {
            by = ledPt.Y + 14f * s;
            if (by + bh > h - 4f * s) by = Math.Max(4f * s, h - bh - 4f * s);
        }
        RectangleF pr = new RectangleF(bx, by, bw, bh);
        using (GraphicsPath pp = RoundRect(pr, 6f * s)) {
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(43, 47, 55))) g.FillPath(pb, pp);
            using (Pen ppn = new Pen(Color.FromArgb(74, 81, 96), 1f * s)) g.DrawPath(ppn, pp);
        }
        using (SolidBrush b = new SolidBrush(TitleColor)) {
            using (StringFormat sf = new StringFormat()) {
                sf.Alignment = StringAlignment.Near;
                sf.LineAlignment = StringAlignment.Center;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                for (int i = 0; i < lines.Count; i++) {
                    RectangleF tr = new RectangleF(pr.X + padX, pr.Y + padY + i * lineH, pr.Width - padX * 2f, lineH);
                    g.DrawString(lines[i], smallFont, b, tr, sf);
                }
            }
        }
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            try { StopKeyHold(); } catch { }
            if (holdTimer != null) { try { holdTimer.Dispose(); } catch { } holdTimer = null; }
            if (hoverTipTimer != null) { try { hoverTipTimer.Dispose(); } catch { } hoverTipTimer = null; }
            lock (keyLock) { disposed = true; pending.Clear(); }
            try { StopConnectionWatch(); } catch { }
            try { StopHelper(true, false); } catch { }
        }
        base.Dispose(disposing);
    }

    protected override void OnMouseMove(MouseEventArgs e) {
        base.OnMouseMove(e);
        if (pressed != null) return;
        PointF p = new PointF(e.X, e.Y);
        if (dropdownOpen) {
            int di = DropdownItemAt(p);
            if (di != dropdownHover) { dropdownHover = di; Invalidate(); }
            Cursor = di >= 0 ? Cursors.Hand : Cursors.Default;
            return;
        }
        string id = HitTest(p);
        if (id == "status" && !HasPending()) id = null;
        if (id == null) {
            int edge = EdgeAt(p);
            if (edge != 0) {
                if (hover != null) { hover = null; Invalidate(); SyncTooltips(); }
                Cursor = CursorForEdge(edge);
                return;
            }
        }
        Cursor = id != null ? Cursors.Hand : Cursors.Default;
        if (id != hover) {
            hover = id;
            Invalidate();
            SyncTooltips();
        }
    }

    protected override void OnMouseLeave(EventArgs e) {
        base.OnMouseLeave(e);
        if (pressed == null) {
            Cursor = Cursors.Default;
            bool changed = false;
            if (hover != null) { hover = null; changed = true; }
            if (dropdownOpen) { dropdownOpen = false; dropdownHover = -1; changed = true; }
            if (changed) Invalidate();
            SyncTooltips();
        }
    }

    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (e.Button != MouseButtons.Left) return;
        bool fromOther = sawMouseActivate && activateFromOtherApp;
        if (!fromOther) {
            try {
                Form f = FindForm();
                if (f != null && f.Tag is int) {
                    int t = (int)f.Tag;
                    f.Tag = 0;
                    if (t != 0) {
                        int age = unchecked(Environment.TickCount - t);
                        if (age >= 0 && age < 800) fromOther = true;
                    }
                }
            } catch { }
        }
        sawMouseActivate = false;
        activateFromOtherApp = fromOther;
        PointF p = new PointF(e.X, e.Y);
        if (dropdownOpen) {
            int di = DropdownItemAt(p);
            dropdownOpen = false;
            dropdownHover = -1;
            hover = null;
            Cursor = Cursors.Default;
            Invalidate();
            SyncTooltips();
            if (di >= 0) {
                SelectedDeviceIndex = di;
                if (OnSelectDevice != null) OnSelectDevice(di);
            }
            return;
        }
        string id = HitTest(p);
        if (id == "status" && !HasPending()) id = null;
        if (id == "handle") {
            // Act on press (not release) so the first click works even when the
            // Remote is not the active window.
            hover = "handle";
            Perform("handle");
            Invalidate();
            SyncTooltips();
            return;
        }
        if (id == null) {
            Form f = FindForm();
            if (f != null) {
                int edge = EdgeAt(p);
                ReleaseCapture();
                SendMessage(f.Handle, 0x00A1, (IntPtr)(edge != 0 ? edge : 2), IntPtr.Zero);
            }
            return;
        }
        pressed = id;
        hover = id;
        Capture = true;
        Invalidate();
        SyncTooltips();
        if (IsHoldKey(id)) StartKeyHold(id);
    }

    protected override void OnMouseUp(MouseEventArgs e) {
        base.OnMouseUp(e);
        if (e.Button != MouseButtons.Left || pressed == null) return;
        string was = pressed;
        bool wasHold = IsHoldKey(was);
        if (wasHold) StopKeyHold();
        pressed = null;
        Capture = false;
        string id = HitTest(new PointF(e.X, e.Y));
        hover = id;
        Cursor = id != null ? Cursors.Hand : Cursors.Default;
        Invalidate();
        SyncTooltips();
        if (!wasHold && id == was) Perform(was);
    }

    protected override void OnMouseCaptureChanged(EventArgs e) {
        base.OnMouseCaptureChanged(e);
        if (!Capture) {
            StopKeyHold();
            if (pressed != null) { pressed = null; Invalidate(); }
            SyncTooltips();
        }
    }

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        Measure();
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
        g.Clear(Graphite);

        using (Font nameFont = new Font("Segoe UI", 13f * s, FontStyle.Regular, GraphicsUnit.Pixel))
        using (Font boldFont = new Font("Segoe UI", 13f * s, FontStyle.Bold, GraphicsUnit.Pixel))
        using (Font smallFont = new Font("Segoe UI", 11f * s, FontStyle.Regular, GraphicsUnit.Pixel)) {
            using (GraphicsPath bp = RoundRect(new RectangleF(0.75f * s, 0.75f * s, w - 1.5f * s, h - 1.5f * s), 35f * s))
            using (Pen pen = new Pen(BodyBorder, 1.5f * s)) {
                g.DrawPath(pen, bp);
            }
            using (GraphicsPath sp = RoundRect(new RectangleF(w / 2f - 18f * s, 17.5f * sy - 1.5f * s, 36f * s, 3f * s), 1.5f * s))
            using (SolidBrush b = new SolidBrush(Edge)) { g.FillPath(b, sp); }
            DrawLed(g);
            string titleState = StateOf("title");
            bool titleActive = (titleState != "") || dropdownOpen;
            if (titleActive) {
                using (GraphicsPath tp = RoundRect(titleRect, 8f * s))
                using (SolidBrush hb = new SolidBrush(titleState == "press" ? Color.FromArgb(42, 46, 54) : FaceHover)) g.FillPath(hb, tp);
            }
            using (SolidBrush b = new SolidBrush(titleActive ? Color.FromArgb(240, 243, 247) : TitleColor)) {
                // Centered on the remote; wide enough for long names, trimmed if needed.
                using (StringFormat sf = new StringFormat()) {
                    sf.Alignment = StringAlignment.Center;
                    sf.LineAlignment = StringAlignment.Center;
                    sf.Trimming = StringTrimming.EllipsisCharacter;
                    sf.FormatFlags = StringFormatFlags.NoWrap;
                    g.DrawString(DeviceName, nameFont, b, titleRect, sf);
                }
            }
            if (titleActive) {
                float cx = titleRect.Right - 12f * s, cy = 40f * sy;
                using (Pen pen = MakePen(Color.FromArgb(207, 213, 221), 1.5f * s)) {
                    if (dropdownOpen) g.DrawLines(pen, new PointF[] { new PointF(cx - 3f * s, cy + 1.5f * s), new PointF(cx, cy - 1.5f * s), new PointF(cx + 3f * s, cy + 1.5f * s) });
                    else g.DrawLines(pen, new PointF[] { new PointF(cx - 3f * s, cy - 1.5f * s), new PointF(cx, cy + 1.5f * s), new PointF(cx + 3f * s, cy - 1.5f * s) });
                }
            }
            DrawWindowButtons(g);
            DrawMenu(g);
            DrawDpad(g, boldFont);
            DrawRocker(g);
            DrawPillButton(g, backRect, "back", "Back", true, nameFont);
            DrawPillButton(g, homeRect, "home", "Home", false, nameFont);
            DrawMedia(g);
            DrawFooter(g, smallFont);
            DrawHandle(g);
            if (dropdownOpen) DrawDropdown(g, nameFont);
            DrawLedTip(g, smallFont);
        }
    }

    private void DrawWindowButtons(Graphics g) {
        float box = 22f * s;
        string minState = StateOf("min");
        if (minState != "") {
            using (GraphicsPath p = RoundRect(new RectangleF(minPt.X - box / 2f, minPt.Y - box / 2f, box, box), 5f * s))
            using (SolidBrush b = new SolidBrush(minState == "press" ? Color.FromArgb(42, 46, 54) : FaceHover)) { g.FillPath(b, p); }
        }
        using (Pen pen = MakePen(minState == "" ? Muted : IconColor, 1.6f * s)) {
            g.DrawLine(pen, minPt.X - 5f * s, minPt.Y, minPt.X + 5f * s, minPt.Y);
        }
        string closeState = StateOf("close");
        if (closeState != "") {
            Color bg = closeState == "press" ? Color.FromArgb(161, 38, 26) : Color.FromArgb(196, 43, 28);
            using (GraphicsPath p = RoundRect(new RectangleF(closePt.X - box / 2f, closePt.Y - box / 2f, box, box), 5f * s))
            using (SolidBrush b = new SolidBrush(bg)) { g.FillPath(b, p); }
        }
        using (Pen pen = MakePen(closeState == "" ? Muted : Color.White, 1.6f * s)) {
            float a = 4.5f * s;
            g.DrawLine(pen, closePt.X - a, closePt.Y - a, closePt.X + a, closePt.Y + a);
            g.DrawLine(pen, closePt.X - a, closePt.Y + a, closePt.X + a, closePt.Y - a);
        }
    }

    private void DrawMenu(Graphics g) {
        float cx = menuRect.X + menuRect.Width / 2f;
        float cy = menuRect.Y + menuRect.Height / 2f;
        string st = StateOf("menu");
        using (SolidBrush b = new SolidBrush(FaceFor("menu")))
        using (Pen pen = new Pen(st == "" ? Edge : (st == "press" ? AccentBright : Color.FromArgb(74, 81, 96)), 1f * s)) {
            g.FillEllipse(b, menuRect);
            g.DrawEllipse(pen, menuRect);
        }
        using (Pen pen = MakePen(IconFor("menu"), 1.8f * s)) {
            g.DrawLine(pen, cx - 6f * s, cy - 5f * s, cx + 6f * s, cy - 5f * s);
            g.DrawLine(pen, cx - 6f * s, cy, cx + 6f * s, cy);
            g.DrawLine(pen, cx - 6f * s, cy + 5f * s, cx + 6f * s, cy + 5f * s);
        }
    }

    private void DrawWedge(Graphics g, string id, float startAngle) {
        string st = StateOf(id);
        if (st == "") return;
        Color c = st == "press" ? Color.FromArgb(70, 53, 38) : Color.FromArgb(51, 57, 69);
        using (SolidBrush b = new SolidBrush(c)) {
            g.FillPie(b, padCx - padR, padCy - padR, padR * 2f, padR * 2f, startAngle, 90f);
        }
    }

    private void DrawChevron(Graphics g, string id, float cx, float cy, int dir) {
        PointF[] pts;
        float a = 5f * s, b = 3f * s;
        if (dir == 0) pts = new PointF[] { new PointF(cx - a, cy + b), new PointF(cx, cy - b), new PointF(cx + a, cy + b) };
        else if (dir == 2) pts = new PointF[] { new PointF(cx - a, cy - b), new PointF(cx, cy + b), new PointF(cx + a, cy - b) };
        else if (dir == 3) pts = new PointF[] { new PointF(cx + b, cy - a), new PointF(cx - b, cy), new PointF(cx + b, cy + a) };
        else pts = new PointF[] { new PointF(cx - b, cy - a), new PointF(cx + b, cy), new PointF(cx - b, cy + a) };
        using (Pen pen = MakePen(IconFor(id), 2.2f * s)) { g.DrawLines(pen, pts); }
    }

    private void DrawDpad(Graphics g, Font boldFont) {
        using (SolidBrush b = new SolidBrush(Color.FromArgb(38, 42, 49)))
        using (Pen pen = new Pen(Color.FromArgb(55, 61, 71), 1f * s)) {
            g.FillEllipse(b, padCx - padR, padCy - padR, padR * 2f, padR * 2f);
            g.DrawEllipse(pen, padCx - padR, padCy - padR, padR * 2f, padR * 2f);
        }
        DrawWedge(g, "up", 225f);
        DrawWedge(g, "right", 315f);
        DrawWedge(g, "down", 45f);
        DrawWedge(g, "left", 135f);
        DrawChevron(g, "up", padCx, padCy - 44f * s, 0);
        DrawChevron(g, "down", padCx, padCy + 44f * s, 2);
        DrawChevron(g, "left", padCx - 44f * s, padCy, 3);
        DrawChevron(g, "right", padCx + 44f * s, padCy, 1);

        string st = StateOf("ok");
        Color face = st == "press" ? Color.FromArgb(74, 54, 36) : (st == "hover" ? Color.FromArgb(68, 75, 88) : Color.FromArgb(59, 65, 76));
        Color rim = st == "" ? Accent : AccentBright;
        using (SolidBrush b = new SolidBrush(face))
        using (Pen pen = new Pen(rim, 2.2f * s)) {
            g.FillEllipse(b, padCx - okR, padCy - okR, okR * 2f, okR * 2f);
            g.DrawEllipse(pen, padCx - okR, padCy - okR, okR * 2f, okR * 2f);
        }
        using (SolidBrush b = new SolidBrush(st == "" ? Color.FromArgb(244, 246, 249) : Color.White)) {
            RectangleF r = new RectangleF(padCx - okR, padCy - 11f * s, okR * 2f, 22f * s);
            using (StringFormat sf = new StringFormat()) {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                g.DrawString("OK", boldFont, b, r, sf);
            }
        }
    }

    private void DrawRocker(Graphics g) {
        string upSt = StateOf("volup");
        string dnSt = StateOf("voldown");
        using (GraphicsPath pill = RoundRect(rockerRect, 16f * s)) {
            using (SolidBrush b = new SolidBrush(Face)) { g.FillPath(b, pill); }
            GraphicsState state = g.Save();
            g.SetClip(pill);
            float half = rockerRect.Height / 2f;
            if (upSt != "") {
                Color c = upSt == "press" ? FacePress : FaceHover;
                using (SolidBrush b = new SolidBrush(c)) g.FillRectangle(b, rockerRect.X, rockerRect.Y, rockerRect.Width, half);
            }
            if (dnSt != "") {
                Color c = dnSt == "press" ? FacePress : FaceHover;
                using (SolidBrush b = new SolidBrush(c)) g.FillRectangle(b, rockerRect.X, rockerRect.Y + half, rockerRect.Width, half);
            }
            g.Restore(state);
            using (Pen pen = new Pen(Edge, 1f * s)) {
                g.DrawPath(pen, pill);
                g.DrawLine(pen, rockerRect.X + 1f * s, padCy, rockerRect.Right - 1f * s, padCy);
            }
            float cx = rockerRect.X + rockerRect.Width / 2f;
            using (Pen pen = MakePen(IconFor("volup"), 1.8f * s)) {
                float cy = padCy - 26.5f * s;
                g.DrawLine(pen, cx - 5.5f * s, cy, cx + 5.5f * s, cy);
                g.DrawLine(pen, cx, cy - 5.5f * s, cx, cy + 5.5f * s);
            }
            using (Pen pen = MakePen(IconFor("voldown"), 1.8f * s)) {
                float cy = padCy + 26.5f * s;
                g.DrawLine(pen, cx - 5.5f * s, cy, cx + 5.5f * s, cy);
            }
        }
    }

    private void DrawPillButton(Graphics g, RectangleF r, string id, string label, bool drawBackIcon, Font font) {
        string st = StateOf(id);
        using (GraphicsPath pill = RoundRect(r, r.Height / 2f)) {
            using (SolidBrush b = new SolidBrush(FaceFor(id))) g.FillPath(b, pill);
            using (Pen pen = new Pen(st == "" ? Edge : (st == "press" ? AccentBright : Color.FromArgb(74, 81, 96)), 1f * s)) g.DrawPath(pen, pill);
        }
        Color col = IconFor(id);
        float cy = r.Y + r.Height / 2f;
        SizeF ts = g.MeasureString(label, font);
        float iconW = 14f * s;
        float gap = 7f * s;
        float total = iconW + gap + ts.Width;
        float startX = r.X + (r.Width - total) / 2f;
        float icx = startX + iconW / 2f;
        using (Pen pen = MakePen(col, 1.7f * s)) {
            if (drawBackIcon) {
                g.DrawLine(pen, icx + 5f * s, cy, icx - 4.5f * s, cy);
                g.DrawLines(pen, new PointF[] { new PointF(icx - 0.5f * s, cy - 4.5f * s), new PointF(icx - 5f * s, cy), new PointF(icx - 0.5f * s, cy + 4.5f * s) });
            } else {
                PointF[] hp = new PointF[] {
                    new PointF(icx, cy - 5.5f * s),
                    new PointF(icx + 5.5f * s, cy),
                    new PointF(icx + 3.5f * s, cy),
                    new PointF(icx + 3.5f * s, cy + 4.5f * s),
                    new PointF(icx + 1f * s, cy + 4.5f * s),
                    new PointF(icx + 1f * s, cy + 1.5f * s),
                    new PointF(icx - 1f * s, cy + 1.5f * s),
                    new PointF(icx - 1f * s, cy + 4.5f * s),
                    new PointF(icx - 3.5f * s, cy + 4.5f * s),
                    new PointF(icx - 3.5f * s, cy),
                    new PointF(icx - 5.5f * s, cy)
                };
                g.DrawPolygon(pen, hp);
            }
        }
        using (SolidBrush b = new SolidBrush(col)) {
            RectangleF tr = new RectangleF(startX + iconW + gap - 3f * s, r.Y, ts.Width + 6f * s, r.Height);
            using (StringFormat sf = new StringFormat()) {
                sf.Alignment = StringAlignment.Near;
                sf.LineAlignment = StringAlignment.Center;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                g.DrawString(label, font, b, tr, sf);
            }
        }
    }

    private void DrawMedia(Graphics g) {
        float r = mediaRect.Height / 2f;
        using (GraphicsPath pill = RoundRect(mediaRect, r)) {
            using (SolidBrush b = new SolidBrush(Face)) g.FillPath(b, pill);
            float seg = mediaRect.Width / 3f;
            string[] ids = new string[] { "prev", "play", "next" };
            GraphicsState state = g.Save();
            g.SetClip(pill);
            for (int i = 0; i < 3; i++) {
                string st = StateOf(ids[i]);
                if (st != "") {
                    Color c = st == "press" ? FacePress : FaceHover;
                    using (SolidBrush b = new SolidBrush(c)) g.FillRectangle(b, mediaRect.X + seg * i, mediaRect.Y, seg, mediaRect.Height);
                }
            }
            g.Restore(state);
            using (Pen pen = new Pen(Edge, 1f * s)) {
                g.DrawPath(pen, pill);
                g.DrawLine(pen, mediaRect.X + seg, mediaRect.Y + 11f * s, mediaRect.X + seg, mediaRect.Bottom - 11f * s);
                g.DrawLine(pen, mediaRect.X + seg * 2f, mediaRect.Y + 11f * s, mediaRect.X + seg * 2f, mediaRect.Bottom - 11f * s);
            }
            float cy = mediaRect.Y + mediaRect.Height / 2f;
            float cx1 = mediaRect.X + seg / 2f;
            float cx2 = mediaRect.X + seg * 1.5f;
            float cx3 = mediaRect.X + seg * 2.5f;
            using (SolidBrush b = new SolidBrush(IconFor("prev"))) {
                g.FillRectangle(b, cx1 - 6.5f * s, cy - 5f * s, 2.2f * s, 10f * s);
                g.FillPolygon(b, new PointF[] { new PointF(cx1 + 5.5f * s, cy - 5f * s), new PointF(cx1 + 5.5f * s, cy + 5f * s), new PointF(cx1 - 3.5f * s, cy) });
            }
            using (SolidBrush b = new SolidBrush(IconFor("next"))) {
                g.FillRectangle(b, cx3 + 4.3f * s, cy - 5f * s, 2.2f * s, 10f * s);
                g.FillPolygon(b, new PointF[] { new PointF(cx3 - 5.5f * s, cy - 5f * s), new PointF(cx3 - 5.5f * s, cy + 5f * s), new PointF(cx3 + 3.5f * s, cy) });
            }
            string pst = StateOf("play");
            Color cPlay = pst == "press" ? Color.FromArgb(255, 192, 143) : (pst == "hover" ? Color.FromArgb(240, 154, 82) : AccentBright);
            using (SolidBrush b = new SolidBrush(cPlay)) {
                // Fixed combined play/pause icon (triangle + pause bars).
                g.FillPolygon(b, new PointF[] { new PointF(cx2 - 10f * s, cy - 6f * s), new PointF(cx2 - 10f * s, cy + 6f * s), new PointF(cx2, cy) });
                g.FillRectangle(b, cx2 + 3f * s, cy - 6f * s, 2.4f * s, 12f * s);
                g.FillRectangle(b, cx2 + 7.2f * s, cy - 6f * s, 2.4f * s, 12f * s);
            }
        }
    }

    private void DrawFooter(Graphics g, Font smallFont) {
        string tst = StateOf("top");
        Color track = OnTop ? (tst == "press" ? Color.FromArgb(191, 100, 38) : Accent) : (tst == "press" ? Color.FromArgb(60, 66, 78) : Color.FromArgb(74, 81, 96));
        using (GraphicsPath tp = RoundRect(toggleRect, toggleRect.Height / 2f)) {
            using (SolidBrush b = new SolidBrush(track)) g.FillPath(b, tp);
            if (tst != "") {
                using (Pen pen = new Pen(AccentBright, 1f * s)) g.DrawPath(pen, tp);
            }
        }
        float kx = OnTop ? toggleRect.Right - 7.5f * s : toggleRect.X + 7.5f * s;
        using (SolidBrush b = new SolidBrush(Color.White)) {
            g.FillEllipse(b, kx - 5.5f * s, footerCy - 5.5f * s, 11f * s, 11f * s);
        }
        // The label appears above the toggle after the hover delay.
        if (topTipShown) {
            float popW = 72f * s;
            float popH = 18f * s;
            RectangleF pr = new RectangleF(toggleRect.X, footerCy - 29f * s, popW, popH);
            using (GraphicsPath pp = RoundRect(pr, 6f * s)) {
                using (SolidBrush pb = new SolidBrush(Color.FromArgb(43, 47, 55))) g.FillPath(pb, pp);
                using (Pen ppn = new Pen(Color.FromArgb(74, 81, 96), 1f * s)) g.DrawPath(ppn, pp);
            }
            float ix = pr.X + 12f * s;
            float iy = pr.Y + pr.Height / 2f;
            using (Pen pen = MakePen(TitleColor, 1.4f * s)) {
                g.DrawLine(pen, ix - 4.5f * s, iy - 4.5f * s, ix + 4.5f * s, iy - 4.5f * s);
                g.DrawLine(pen, ix, iy - 4.5f * s, ix, iy + 4.5f * s);
                g.DrawLines(pen, new PointF[] { new PointF(ix - 3f * s, iy - 1.5f * s), new PointF(ix, iy - 4.5f * s), new PointF(ix + 3f * s, iy - 1.5f * s) });
            }
            using (SolidBrush b = new SolidBrush(TitleColor)) {
                RectangleF tr = new RectangleF(pr.X + 21f * s, pr.Y, pr.Width - 25f * s, pr.Height);
                using (StringFormat sf = new StringFormat()) {
                    sf.Alignment = StringAlignment.Near;
                    sf.LineAlignment = StringAlignment.Center;
                    sf.FormatFlags = StringFormatFlags.NoWrap;
                    g.DrawString("On top", smallFont, b, tr, sf);
                }
            }
        }
        float avail = innerR - (innerL + 48f * s) - 10f * s;
        SizeF ts = g.MeasureString(StatusText, smallFont);
        float tw = Math.Min(ts.Width, Math.Max(0f, avail));
        float dotX = innerR - tw - 8f * s;
        Color dotColor = (IsBusy() && !HelperFast()) ? AccentBright : Color.FromArgb(82, 183, 136);
        using (SolidBrush b = new SolidBrush(dotColor)) {
            g.FillEllipse(b, dotX - 3f * s, footerCy - 3f * s, 6f * s, 6f * s);
        }
        Color statusColor = (hover == "status" && HasPending()) ? IconColor : Muted;
        using (SolidBrush b = new SolidBrush(statusColor)) {
            RectangleF tr = new RectangleF(dotX + 8f * s, footerCy - 9f * s, tw + 4f * s, 18f * s);
            using (StringFormat sf = new StringFormat()) {
                sf.Alignment = StringAlignment.Near;
                sf.LineAlignment = StringAlignment.Center;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                sf.Trimming = StringTrimming.EllipsisCharacter;
                g.DrawString(StatusText, smallFont, b, tr, sf);
            }
        }
    }
}
'@
}

function Set-RemoteTitleText {
    param([string]$Text)
    if ($script:RemoteForm -and -not $script:RemoteForm.IsDisposed) { $script:RemoteForm.Text = $Text }
    if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
        $name = $Text
        if ($name -match '^(?:ADB Remote|Remote)\s+-\s+(.+)$') { $name = $Matches[1] }
        $script:RemoteView.DeviceName = $name
    }
}

function Get-AspectRatioText {
    param([int]$W, [int]$H)
    if ($W -le 0 -or $H -le 0) { return '' }
    $a = $W; $b = $H
    while ($b -ne 0) { $t = $a % $b; $a = $b; $b = $t }
    if ($a -le 0) { return '' }
    return "$([int]($W / $a)):$([int]($H / $a))"
}

function Update-DeviceInfoLabel {
    if (-not $grpConnectedInfo -or $grpConnectedInfo.IsDisposed) { return }
    if (-not $script:UiConnected -or $script:CurrentIndex -lt 0 -or $script:CurrentIndex -ge $script:Devices.Count) {
        $grpConnectedInfo.Visible = $false
        return
    }
    $d = $script:Devices[$script:CurrentIndex]
    $name = ([string]$d.name).Trim()
    $model = ''; if ($d.PSObject.Properties.Name -contains 'deviceModel') { $model = ([string]$d.deviceModel).Trim() }
    $rel = ''; if ($d.PSObject.Properties.Name -contains 'androidVersion') { $rel = ([string]$d.androidVersion).Trim() }
    $w = 0; $h = 0
    if ($d.PSObject.Properties.Name -contains 'nativeWidth') { try { $w = [int]$d.nativeWidth } catch { } }
    if ($d.PSObject.Properties.Name -contains 'nativeHeight') { try { $h = [int]$d.nativeHeight } catch { } }

    $parts1 = New-Object System.Collections.ArrayList
    if ($name) { [void]$parts1.Add($name) }
    if ($model -and ($model -ine $name)) { [void]$parts1.Add($model) }
    if ($rel) { [void]$parts1.Add('Android ' + $rel) }
    if ($w -gt 0 -and $h -gt 0) {
        $ar = Get-AspectRatioText $w $h
        $disp = "${w}x${h}"
        if ($ar) { $disp += " ($ar)" }
        [void]$parts1.Add($disp)
    }
    $line1 = ($parts1 -join ' | ')

    $parts2 = New-Object System.Collections.ArrayList
    if ($w -gt 0 -and $h -gt 0) {
        $ms = 0; try { $ms = [int]$d.maxsize } catch { }
        $long = [Math]::Max($w, $h)
        if ($ms -gt 0 -and $ms -lt $long) {
            $sc = [double]$ms / [double]$long
            $ow = [int][Math]::Round($w * $sc)
            $oh = [int][Math]::Round($h * $sc)
            [void]$parts2.Add("Stream ${ow}x${oh}")
        } else {
            [void]$parts2.Add("Stream ${w}x${h}")
        }
    }
    $weak = [bool]$d.weak
    $codec = ([string]$d.codec).Trim().ToLowerInvariant()
    if ($weak) { $codec = 'h264' }
    $codecTxt = 'Auto'
    if ($codec -eq 'h264') { $codecTxt = 'H.264' } elseif ($codec -eq 'h265') { $codecTxt = 'H.265' }
    $br = ([string]$d.bitrate).Trim(); if (-not $br) { $br = '8M' }
    if ($weak) { try { $br = Get-HalfBitrate $br } catch { } }
    [void]$parts2.Add("$codecTxt $br")
    $audio = ([string]$d.audio).Trim().ToLowerInvariant()
    $buf = 0; try { $buf = [int]$d.buffer } catch { }
    if ($audio -eq 'off') { [void]$parts2.Add('Audio Off') }
    elseif ($audio -eq 'dup') { [void]$parts2.Add("Audio AAC dup ${buf} ms") }
    else { [void]$parts2.Add("Audio AAC ${buf} ms") }
    if ($weak) { [void]$parts2.Add('Weak link') }
    $line2 = ($parts2 -join ' | ')

    $lblInfo1.Text = $line1
    $lblInfo2.Text = $line2
    $grpConnectedInfo.Visible = $true
    try {
        $script:FastTip.SetToolTip($lblInfo1, $line1)
        $script:FastTip.SetToolTip($lblInfo2, $line2)
    } catch { }
}

function Update-NativeDisplayForCurrentDevice {
    $i = $script:CurrentIndex
    if ($i -lt 0 -or $i -ge $script:Devices.Count) { return }
    $d = $script:Devices[$i]
    $addr = ([string]$d.address).Trim()
    if (-not $addr -or -not $addr.Contains(':')) { return }
    try {
        $cmd = 'echo MODEL=$(getprop ro.product.model); echo MANUF=$(getprop ro.product.manufacturer); echo REL=$(getprop ro.build.version.release); wm size; dumpsys window displays | grep -m1 cur='
        $r = Invoke-Adb -Arguments @('-s', $addr, 'shell', $cmd) -TimeoutMs 4000
        $txt = [string]$r.text
        $w = 0; $h = 0
        $m = [regex]::Match($txt, 'cur=(\d+)x(\d+)')
        if ($m.Success) {
            $w = [int]$m.Groups[1].Value; $h = [int]$m.Groups[2].Value
        } else {
            $m = [regex]::Match($txt, 'Override size:\s*(\d+)x(\d+)')
            if (-not $m.Success) { $m = [regex]::Match($txt, 'Physical size:\s*(\d+)x(\d+)') }
            if ($m.Success) { $w = [int]$m.Groups[1].Value; $h = [int]$m.Groups[2].Value }
        }
        $model = ''; $mm = [regex]::Match($txt, '(?m)^MODEL=(.*)$'); if ($mm.Success) { $model = $mm.Groups[1].Value.Trim() }
        $manuf = ''; $mm2 = [regex]::Match($txt, '(?m)^MANUF=(.*)$'); if ($mm2.Success) { $manuf = $mm2.Groups[1].Value.Trim() }
        $rel = ''; $mr = [regex]::Match($txt, '(?m)^REL=(.*)$'); if ($mr.Success) { $rel = $mr.Groups[1].Value.Trim() }
        $changed = $false
        if ($w -gt 0 -and $h -gt 0) {
            $oldW = 0; $oldH = 0
            if ($d.PSObject.Properties.Name -contains 'nativeWidth') { try { $oldW = [int]$d.nativeWidth } catch { } }
            if ($d.PSObject.Properties.Name -contains 'nativeHeight') { try { $oldH = [int]$d.nativeHeight } catch { } }
            $d | Add-Member -NotePropertyName nativeWidth -NotePropertyValue $w -Force
            $d | Add-Member -NotePropertyName nativeHeight -NotePropertyValue $h -Force
            if ($oldW -ne $w -or $oldH -ne $h) { $changed = $true; Write-Log "Native display for $($d.name): ${w}x${h}" }
        }
        if ($model) {
            $oldM = ''; if ($d.PSObject.Properties.Name -contains 'deviceModel') { $oldM = [string]$d.deviceModel }
            $d | Add-Member -NotePropertyName deviceModel -NotePropertyValue $model -Force
            if ($oldM -ne $model) { $changed = $true }
        }
        if ($manuf) {
            $oldMf = ''; if ($d.PSObject.Properties.Name -contains 'deviceManufacturer') { $oldMf = [string]$d.deviceManufacturer }
            $d | Add-Member -NotePropertyName deviceManufacturer -NotePropertyValue $manuf -Force
            if ($oldMf -ne $manuf) { $changed = $true }
        }
        if ($rel) {
            $oldR = ''; if ($d.PSObject.Properties.Name -contains 'androidVersion') { $oldR = [string]$d.androidVersion }
            $d | Add-Member -NotePropertyName androidVersion -NotePropertyValue $rel -Force
            if ($oldR -ne $rel) { $changed = $true }
        }
        if ($changed) { Save-Devices }
        if ($script:CurrentIndex -eq $i) { Update-DeviceInfoLabel }
    } catch { }
}

function Update-RemoteAddress {
    if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
        $script:RemoteView.DeviceAddress = ([string]$txtAddress.Text).Trim()
    }
}

function Update-RemoteDevices {
    if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($it in $lstDevices.Items) { $names.Add([string]$it) }
        $script:RemoteView.DeviceNames = $names.ToArray()
        $script:RemoteView.SelectedDeviceIndex = [int]$script:CurrentIndex
    }
}

function Select-RemoteDevice {
    param([int]$Index)
    if ($Index -lt 0 -or $Index -ge $lstDevices.Items.Count) { return }
    if ($lstDevices.SelectedIndex -ne $Index) { $lstDevices.SelectedIndex = $Index }
    Update-RemoteDevices
}

function Save-ToolboxState {
    try {
        if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
            Save-FieldsToDevice $script:CurrentIndex
        }
        Save-Devices
    } catch { }
}

function Update-ConnectionUi {
    param([bool]$Connected)
    try {
        $btnConnect.Enabled = $true
        $btnStop.Enabled = $Connected
        $script:UiConnected = [bool]$Connected
        if ($Connected) {
            Update-ConnectButtonAppearance $true
            $lblStatus.Text = 'Connected'
            if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
                $cd = $script:Devices[$script:CurrentIndex]
                $nw = 0; if ($cd.PSObject.Properties.Name -contains 'nativeWidth') { try { $nw = [int]$cd.nativeWidth } catch { } }
                $dm = ''; if ($cd.PSObject.Properties.Name -contains 'deviceModel') { $dm = [string]$cd.deviceModel }
                if ($nw -le 0 -or -not $dm) { Update-NativeDisplayForCurrentDevice }
            }
        } else {
            Update-ConnectButtonAppearance $false
            if ($lblStatus.Text -eq 'Connected' -or $lblStatus.Text -eq 'Connecting...' -or $lblStatus.Text -eq 'Disconnecting...' -or $lblStatus.Text -like 'Running:*') {
                $lblStatus.Text = 'Disconnected'
            }
        }
        Update-DeviceInfoLabel
        try { if ($lstDevices -and -not $lstDevices.IsDisposed) { $lstDevices.Invalidate() } } catch { }
    } catch { }
}

function Toggle-ToolboxWindow {
    if ($script:Exiting) { return }
    $fromOtherApp = $false
    if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) {
        try { $fromOtherApp = [bool]$script:RemoteView.ClickedFromOtherApp } catch { }
    }
    if (-not $fromOtherApp) {
        try { $fromOtherApp = [bool]$script:LastForegroundOther } catch { }
    }
    if ($form.Visible -and $form.WindowState -ne [System.Windows.Forms.FormWindowState]::Minimized) {
        if ($fromOtherApp) {
            # Settings is open but another app had focus: the first click should
            # bring it to the front instead of hiding it.
            $form.Activate()
            try { [void][ToolboxNative]::SetForegroundWindow($form.Handle) } catch { }
            $form.BringToFront()
        } else {
            Save-ToolboxState
            $form.Hide()
        }
    } else {
        if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
            $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
        }
        $form.Show()
        $form.Activate()
        try { [void][ToolboxNative]::SetForegroundWindow($form.Handle) } catch { }
        $form.BringToFront()
    }
}

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

// Right-click menu in the same colours as the Remote's tooltips.
public class DarkMenuRenderer : ToolStripRenderer {
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);
    private static readonly Color Back = Color.FromArgb(43, 47, 55), Line = Color.FromArgb(74, 81, 96);

    public static void Style(ContextMenuStrip m) {
        m.Renderer = new DarkMenuRenderer();
        m.BackColor = Back;
        m.ForeColor = Color.FromArgb(232, 236, 242);
        m.HandleCreated += delegate {
            // Windows 11 rounds the corners and draws the outline; older versions keep square ones.
            try {
                int round = 2, c = ColorTranslator.ToWin32(Line);
                DwmSetWindowAttribute(m.Handle, 33, ref round, 4);
                DwmSetWindowAttribute(m.Handle, 34, ref c, 4);
            } catch { }
        };
    }

    protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e) {
        using (SolidBrush b = new SolidBrush(Back)) e.Graphics.FillRectangle(b, e.AffectedBounds);
    }
    protected override void OnRenderImageMargin(ToolStripRenderEventArgs e) { }
    protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e) {
        if (Environment.OSVersion.Version.Build >= 22000) return;
        using (Pen p = new Pen(Line)) e.Graphics.DrawRectangle(p, 0, 0, e.ToolStrip.Width - 1, e.ToolStrip.Height - 1);
    }
    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) {
        if (!e.Item.Selected || !e.Item.Enabled) return;
        Rectangle r = new Rectangle(4, 1, e.Item.Width - 8, e.Item.Height - 2);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath g = new GraphicsPath())
        using (SolidBrush b = new SolidBrush(Color.FromArgb(62, 69, 82))) {
            int d = 8;
            g.AddArc(r.X, r.Y, d, d, 180, 90); g.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            g.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); g.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            g.CloseFigure();
            e.Graphics.FillPath(b, g);
        }
    }
    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) {
        e.TextColor = e.Item.Enabled ? Color.FromArgb(232, 236, 242) : Color.FromArgb(118, 126, 140);
        TextRenderer.DrawText(e.Graphics, e.Text, e.TextFont, e.TextRectangle, e.TextColor, e.TextFormat);
    }
    protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) {
        Rectangle r = e.ImageRectangle;
        float u = r.Height / 16f, x = r.X + r.Width / 2f, y = r.Y + r.Height / 2f;
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        using (Pen p = new Pen(Color.FromArgb(232, 138, 63), 2f * u)) {
            p.StartCap = p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            e.Graphics.DrawLines(p, new PointF[] { new PointF(x - 4.5f * u, y), new PointF(x - 1.5f * u, y + 3.5f * u), new PointF(x + 4.5f * u, y - 3.5f * u) });
        }
    }
    protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e) {
        int y = e.Item.Height / 2;
        using (Pen p = new Pen(Line)) e.Graphics.DrawLine(p, 10, y, e.Item.Width - 10, y);
    }
}
"@

function Test-TwoScreenModel {
    # Only the Galaxy Z Flip 5 has been tested; other foldables number and
    # handle their fold states differently.
    param([string]$Model)
    return ($Model -match '^SM-F731')
}

function New-RemoteMenu {
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    [DarkMenuRenderer]::Style($menu)
    $menu.Font = $fontUI
    $menu.Padding = New-Object System.Windows.Forms.Padding(0, 4, 0, 4)
    $items = [ordered]@{
        big = 'Big screen'; small = 'Small screen'; viewer = 'Screen Viewer'; sep1 = '-'
        keyboard = 'On-screen keyboard'; sep3 = '-'
        disconnect = 'Disconnect ADB'; sep2 = '-'
        size = "Default size ($($script:RemoteDefaultW)x$($script:RemoteDefaultH))"
    }
    foreach ($k in $items.Keys) {
        if ($items[$k] -eq '-') { $it = New-Object System.Windows.Forms.ToolStripSeparator }
        else {
            $it = New-Object System.Windows.Forms.ToolStripMenuItem
            $it.Text = $items[$k]
            $it.Padding = New-Object System.Windows.Forms.Padding(0, 3, 0, 3)
        }
        $it.Name = $k
        [void]$menu.Items.Add($it)
    }
    # Run after the menu has closed; opening a viewer takes a few seconds.
    $menu.Items['big'].Add_Click({ [void]$script:RemoteForm.BeginInvoke([Action]{ Open-PhoneScreen 'big' }) })
    $menu.Items['small'].Add_Click({ [void]$script:RemoteForm.BeginInvoke([Action]{ Open-PhoneScreen 'small' }) })
    $menu.Items['viewer'].Add_Click({ [void]$script:RemoteForm.BeginInvoke([Action]{ Open-PhoneScreen '' }) })
    $menu.Items['keyboard'].Add_Click({ [void]$script:RemoteForm.BeginInvoke([Action]{
        $s = Get-ActiveViewingSessionForCurrentDevice
        if ($s) { Set-SessionKeyboard $s (-not $s.KbHidden) }
    }) })
    $menu.Items['disconnect'].Add_Click({ [void]$script:RemoteForm.BeginInvoke([Action]{ Disconnect-DeviceConnection }) })
    $menu.Items['size'].Add_Click({ Reset-RemoteSize })
    $menu.Add_Opening({ param($s, $e) Update-RemoteMenu $s })
    return $menu
}

function Update-RemoteMenu {
    param($Menu)
    $two = $false
    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        $d = $script:Devices[$script:CurrentIndex]
        if ($d.PSObject.Properties.Name -contains 'deviceModel') { $two = Test-TwoScreenModel ([string]$d.deviceModel) }
    }
    $sess = Get-ActiveViewingSessionForCurrentDevice
    foreach ($k in 'big', 'small') {
        $Menu.Items[$k].Visible = $two
        $Menu.Items[$k].Checked = ($sess -and [string]$sess.Screen -eq $k)
    }
    $Menu.Items['viewer'].Visible = -not $two
    $Menu.Items['viewer'].Checked = [bool]$sess
    # Ticked while the device's own keyboard may show. Only makes sense with a viewer open.
    foreach ($k in 'keyboard', 'sep3') { $Menu.Items[$k].Visible = [bool]$sess }
    $Menu.Items['keyboard'].Checked = ($sess -and -not $sess.KbHidden)
    $Menu.ShowImageMargin = $false
    $Menu.ShowCheckMargin = $true
    $Menu.Items['disconnect'].Enabled = [bool]($script:RemoteView -and $script:RemoteView.IsConnected)
}
function Remember-RemoteGeometry {
    try {
        $f = $script:RemoteForm
        if ($f -and -not $f.IsDisposed -and $f.WindowState -eq [System.Windows.Forms.FormWindowState]::Normal) {
            $script:RemoteW = [int]$f.Width
            $script:RemoteH = [int]$f.Height
            $script:RemoteX = [int]$f.Left
            $script:RemoteY = [int]$f.Top
            Save-Settings
        }
    } catch { }
}

function Reset-RemoteSize {
    try {
        $rf = $script:RemoteForm
        if (-not $rf -or $rf.IsDisposed) { return }
        if ($rf.WindowState -eq 'Minimized') { $rf.WindowState = 'Normal' }
        $w = [int]$script:RemoteDefaultW; $h = [int]$script:RemoteDefaultH
        $wa = [System.Windows.Forms.Screen]::FromControl($rf).WorkingArea
        $nx = $rf.Left; $ny = $rf.Top
        if ($nx + $w -gt $wa.Right) { $nx = [Math]::Max($wa.Left, $wa.Right - $w) }
        if ($ny + $h -gt $wa.Bottom) { $ny = [Math]::Max($wa.Top, $wa.Bottom - $h) }
        if ($nx -lt $wa.Left) { $nx = $wa.Left }
        if ($ny -lt $wa.Top) { $ny = $wa.Top }
        $rf.Location = New-Object System.Drawing.Point($nx, $ny)
        $rf.ClientSize = New-Object System.Drawing.Size($w, $h)
        Remember-RemoteGeometry
        Save-Settings
    } catch { }
}

function Show-RemoteWindow {
    if ($script:RemoteForm -and -not $script:RemoteForm.IsDisposed) {
        if ($script:RemoteForm.WindowState -eq 'Minimized') { $script:RemoteForm.WindowState = 'Normal' }
        $script:RemoteForm.Show()
        $script:RemoteForm.Activate()
        $script:RemoteForm.BringToFront()
        return
    }

    $rf = New-Object ResizableNoneForm
    $title = 'ADB Remote'
    $devName = 'Remote'
    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
        $devName = [string]$script:Devices[$script:CurrentIndex].name
        $title = 'ADB Remote - ' + $devName
    }
    $rf.Text = $title
    # Restore the last size if saved; otherwise open at the default size.
    $minW = [int]$script:RemoteMinW; $minH = [int]$script:RemoteMinH
    $startW = [int]$script:RemoteDefaultW; $startH = [int]$script:RemoteDefaultH
    $maxW = 0; $maxH = 0
    foreach ($scr in [System.Windows.Forms.Screen]::AllScreens) {
        if ($scr.WorkingArea.Width -gt $maxW) { $maxW = $scr.WorkingArea.Width }
        if ($scr.WorkingArea.Height -gt $maxH) { $maxH = $scr.WorkingArea.Height }
    }
    if ($script:RemoteW -ge $minW -and $script:RemoteH -ge $minH) {
        $startW = [Math]::Min([int]$script:RemoteW, $maxW)
        $startH = [Math]::Min([int]$script:RemoteH, $maxH)
        if ($startW -lt $minW) { $startW = $minW }
        if ($startH -lt $minH) { $startH = $minH }
    }
    $rf.ClientSize = New-Object System.Drawing.Size($startW, $startH)
    $rf.MinimumSize = New-Object System.Drawing.Size($minW, $minH)
    $rf.FormBorderStyle = 'None'
    $rf.MaximizeBox = $false
    $rf.MinimizeBox = $true
    $rf.StartPosition = 'Manual'
    $rf.ShowInTaskbar = $true
    $rf.TopMost = $true
    $rf.Font = $fontUI
    $rf.BackColor = [System.Drawing.Color]::FromArgb(31, 34, 40)
    $remoteIconFile = Join-Path $script:IconDir 'remote.ico'
    if (Test-Path -LiteralPath $remoteIconFile) {
        try { $rf.Icon = New-Object System.Drawing.Icon($remoteIconFile) } catch { }
    }

    if ($form.Visible) { $wa = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea }
    else { $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea }
    $rx = $null; $ry = $null
    if ($null -ne $script:RemoteX -and $null -ne $script:RemoteY) {
        $sx = [int]$script:RemoteX; $sy = [int]$script:RemoteY
        foreach ($scr in [System.Windows.Forms.Screen]::AllScreens) {
            $w = $scr.WorkingArea
            $vx = [Math]::Max(0, [Math]::Min($sx + $rf.Width, $w.Right) - [Math]::Max($sx, $w.Left))
            $vy = [Math]::Max(0, [Math]::Min($sy + $rf.Height, $w.Bottom) - [Math]::Max($sy, $w.Top))
            if ($vx -ge 80 -and $vy -ge 80) {
                $rx = [Math]::Max($w.Left, [Math]::Min($sx, $w.Right - $rf.Width))
                $ry = [Math]::Max($w.Top, [Math]::Min($sy, $w.Bottom - $rf.Height))
                break
            }
        }
    }
    if ($null -eq $rx -or $null -eq $ry) {
        if (-not $form.Visible) {
            # Remote is the main window; dock it on the right side so the settings
            # window has room to open beside it.
            $rx = $wa.Right - $rf.Width - 16
            if ($rx -lt $wa.Left + 8) { $rx = $wa.Left + 8 }
            $ry = $wa.Top + [int](($wa.Height - $rf.Height) / 2)
        } else {
            $rx = $form.Right + 8
            $ry = $form.Top + 40
            if ($rx + $rf.Width -gt $wa.Right) { $rx = $form.Left - $rf.Width - 8 }
            if ($rx -lt $wa.Left) { $rx = $wa.Left + 8 }
            if ($ry + $rf.Height -gt $wa.Bottom) { $ry = $wa.Bottom - $rf.Height - 8 }
            if ($ry -lt $wa.Top) { $ry = $wa.Top + 8 }
        }
    }
    $rf.Location = New-Object System.Drawing.Point([int]$rx, [int]$ry)

    $view = New-Object RemoteView
    $view.Dock = 'Fill'
    $view.DeviceName = $devName
    $view.StatusText = 'Ready'
    $view.AdbExePath = $script:AdbExe
    $view.HelperDexPath = $script:HelperDex
    $view.ToolboxHandle = $form.Handle
    $view.FastKeys = [bool]$script:FastKeys
    $view.SuppressHelperAutoConnect = -not [bool]$script:StayConnected
    $view.DeviceAddress = ([string]$txtAddress.Text).Trim()
    $view.OnLog = { param($msg) Write-Log $msg }
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($it in $lstDevices.Items) { $names.Add([string]$it) }
    $view.DeviceNames = $names.ToArray()
    $view.SelectedDeviceIndex = [int]$script:CurrentIndex
    $view.OnSelectDevice = { param($idx) Select-RemoteDevice $idx }
    $view.OnToggleToolbox = { Toggle-ToolboxWindow }
    $view.OnLedClick = { Toggle-RemoteViewing }
    $view.OnConnectionChanged = { param($c) Update-ConnectionUi ([bool]$c) }
    $rf.Controls.Add($view)

    $remoteMenu = New-RemoteMenu
    $rf.ContextMenuStrip = $remoteMenu
    $view.ContextMenuStrip = $remoteMenu

    $script:RemoteForm = $rf
    $script:RemoteView = $view
    $rf.Add_Shown({
        # Let the form's own edge hit-testing handle the resize border even though a
        # child control fills the window, so all four edges and corners resize.
        try {
            $hooks = New-Object System.Collections.ArrayList
            $stack = New-Object System.Collections.Stack
            $stack.Push($script:RemoteForm)
            while ($stack.Count -gt 0) {
                $c = $stack.Pop()
                if ($c -ne $script:RemoteForm -and $c.IsHandleCreated) {
                    $hk = New-Object EdgeHitHook
                    $hk.Body = $script:RemoteForm
                    $hk.Border = 6
                    $hk.AssignHandle($c.Handle)
                    [void]$hooks.Add($hk)
                }
                foreach ($ch in $c.Controls) { $stack.Push($ch) }
            }
            $script:RemoteHitHooks = $hooks
        } catch { }
        # Warm the fast key helper now (if enabled) so the first press is quick.
        try {
            if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) { $script:RemoteView.StartHelper() }
        } catch { }
    })
    $rf.Add_ResizeEnd({
        try { Remember-RemoteGeometry; Save-Settings } catch { }
    })
    $rf.Add_FormClosing({
        try { Remember-RemoteGeometry } catch { }
    })
    $rf.Add_FormClosed({
        try {
            if ($script:RemoteView -and -not $script:RemoteView.IsDisposed) { $script:RemoteView.ShutdownHelper() }
        } catch { }
        if ($script:RemoteHitHooks) {
            foreach ($hk in $script:RemoteHitHooks) { try { $hk.ReleaseHandle() } catch { } }
            $script:RemoteHitHooks = $null
        }
        $script:RemoteForm = $null
        $script:RemoteView = $null
        # The Remote is the main window now: closing it exits the app.
        if (-not $script:Exiting) {
            $script:Exiting = $true
            # A phone with a changed screen goes back to normal without the app, so its viewer
            # would go dark: close it too. Other viewers may stay open.
            foreach ($s in @($script:ScrcpySessions)) {
                try { if ($s.NeedsApp) { Stop-ScrcpySession ([string]$s.Address) } else { Stop-SessionHold $s } } catch { }
            }
            if (-not $script:StayConnected) {
                try {
                    if ($script:CurrentIndex -ge 0 -and $script:CurrentIndex -lt $script:Devices.Count) {
                        Save-FieldsToDevice $script:CurrentIndex
                        $addr = ([string]$script:Devices[$script:CurrentIndex].address).Trim()
                        if ($addr -and $addr.Contains(':')) {
                            Stop-ScrcpySession $addr
                            # Helper was already stopped/deleted by ShutdownHelper above; drop ADB last.
                            $r = Invoke-Adb -Arguments @('disconnect', $addr)
                            if ($r.text) { Write-Log $r.text }
                        }
                    }
                } catch { }
            }
            try { Save-ToolboxState } catch { }
            try { if ($form -and -not $form.IsDisposed) { $form.Close() } } catch { }
            try { [System.Windows.Forms.Application]::ExitThread() } catch { }
        }
    })
    # Show WITHOUT an owner: an owned window makes Windows activate/raise the
    # owner (the main toolbox window) every time the remote is clicked.
    $rf.Show()
    $rf.Activate()
    try { Import-RunningScrcpySessions } catch { }
    try { Update-LedViewerState } catch { }
}

$btnScreen.Add_Click({ Toggle-RemoteViewing })

# ---------------------------------------------------------------------------
# Startup
# ---------------------------------------------------------------------------

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ToolboxNative {
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ReleaseCapture();
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
}
'@

# Tracks whether another application currently owns the foreground so the
# settings handle's first click can tell "open/raise settings" from "hide it".
$script:LastForegroundOther = $false
function Update-ForegroundOther {
    try {
        $fg = [ToolboxNative]::GetForegroundWindow()
        $fgPid = 0
        [void][ToolboxNative]::GetWindowThreadProcessId($fg, [ref]$fgPid)
        $script:LastForegroundOther = ($fgPid -ne 0 -and $fgPid -ne $PID)
    } catch { }
}
Update-ForegroundOther
$script:ForegroundTracker = New-Object System.Windows.Forms.Timer
$script:ForegroundTracker.Interval = 75
$script:ForegroundTracker.Add_Tick({ Update-ForegroundOther })
$script:ForegroundTracker.Start()

# Normal start: the Remote is the only window shown. The toolbox form is created
# hidden (never shown) and appears only via the Remote's bottom-center button.
# TOOLBOX_SNAPSHOT (automated layout checks) still shows the toolbox directly.
$form.Add_Shown({
    try { [DarkTitleBar]::Apply($form.Handle) } catch { }
    if ($env:TOOLBOX_SNAPSHOT) {
        try {
            [void][ToolboxNative]::ShowWindow($form.Handle, 5)
            [void][ToolboxNative]::SetForegroundWindow($form.Handle)
        } catch { }
    }
})

$form.Add_FormClosing({
    param($sender, $e)
    try { Save-ToolboxState } catch { }
    if (-not $script:Exiting) {
        # The toolbox is a settings window now: hiding it keeps the Remote running.
        $e.Cancel = $true
        try { $form.Hide() } catch { }
        return
    }
    try {
        if ($script:RemoteForm -and -not $script:RemoteForm.IsDisposed) { $script:RemoteForm.Close() }
    } catch { }
})

foreach ($d in @(Load-Devices)) { [void]$script:Devices.Add($d) }
$script:Loading = $true
foreach ($d in $script:Devices) { [void]$lstDevices.Items.Add([string]$d.name) }
$script:Loading = $false
Ensure-DeviceDefaults
if ($lstDevices.Items.Count -gt 0) { $lstDevices.SelectedIndex = 0 } else { Refresh-PresetUi }

if ($script:AdbExe -and $script:ScrcpyDir) {
    Write-Log "ADB Remote ready. ADB: $($script:AdbExe); scrcpy: $($script:ScrcpyDir)"
} else {
    Write-Log 'ADB Remote ready. ADB/scrcpy not found - use ADB + scrcpy... in the settings window to install them.'
}

# Optional layout snapshot for automated checking (set TOOLBOX_SNAPSHOT to a png path)
if ($env:TOOLBOX_SNAPSHOT) {
    $snapTimer = New-Object System.Windows.Forms.Timer
    $snapTimer.Interval = 900
    $snapTimer.Add_Tick({
        $snapTimer.Stop()
        try {
            $b = $form.Bounds
            $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
            $g.Dispose()
            $bmp.Save($env:TOOLBOX_SNAPSHOT, [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        } catch { }
        $script:Exiting = $true
        $form.Close()
    })
    $snapTimer.Start()
}

if ($env:TOOLBOX_SNAPSHOT) {
    [System.Windows.Forms.Application]::Run($form)
} else {
    # Custom message loop with no main form: the toolbox form is never displayed
    # at startup, so there is no flash of it before the Remote appears.
    $appContext = New-Object System.Windows.Forms.ApplicationContext
    try { $null = $form.Handle } catch { }
    Show-RemoteWindow
    [System.Windows.Forms.Application]::Run($appContext)
}
