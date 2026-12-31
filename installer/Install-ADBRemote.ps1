param(
    [string]$InstallDir = '',
    [switch]$AllUsers,
    [switch]$NoLaunch,
    [switch]$SkipTools,
    [string]$ImportDataFrom = '',
    [string]$SourceDir = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.IO.Compression.FileSystem

$AppVersion = '1.3.0'
$AppId = 'ClaudeGeneral.ADBRemote'
$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }

function Write-Step([string]$Text) { Write-Host ("  " + $Text) }

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ShortcutAppId {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHGetPropertyStoreFromParsingName(string pszPath, IntPtr pbc, int flags, ref Guid riid, out IPropertyStore ppv);
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct PROPERTYKEY { public Guid fmtid; public uint pid; }
    [StructLayout(LayoutKind.Sequential)]
    struct PROPVARIANT { public ushort vt; public ushort r1; public ushort r2; public ushort r3; public IntPtr p; public IntPtr p2; }
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
    interface IPropertyStore {
        void GetCount(out uint c);
        void GetAt(uint i, out PROPERTYKEY k);
        void GetValue(ref PROPERTYKEY k, out PROPVARIANT v);
        void SetValue(ref PROPERTYKEY k, ref PROPVARIANT v);
        void Commit();
    }
    [DllImport("ole32.dll")]
    static extern int PropVariantClear(ref PROPVARIANT pv);
    public static void SetAppId(string path, string appId) {
        Guid iid = typeof(IPropertyStore).GUID;
        IPropertyStore store;
        int hr = SHGetPropertyStoreFromParsingName(path, IntPtr.Zero, 2, ref iid, out store);
        if (hr != 0) Marshal.ThrowExceptionForHR(hr);
        PROPERTYKEY k = new PROPERTYKEY();
        k.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
        k.pid = 5;
        PROPVARIANT pv = new PROPVARIANT();
        pv.vt = 31;
        pv.p = Marshal.StringToCoTaskMemUni(appId);
        store.SetValue(ref k, ref pv);
        store.Commit();
        PropVariantClear(ref pv);
    }
}
'@

function Get-ManagedToolsRoot { return (Join-Path $env:LOCALAPPDATA 'ADB Remote\tools') }

function Test-AdbPath([string]$Path) {
    if (-not $Path) { return $false }
    return (Test-Path -LiteralPath $Path -PathType Leaf)
}
function Test-ScrcpyDir([string]$Dir) {
    if (-not $Dir) { return $false }
    return (Test-Path -LiteralPath (Join-Path $Dir 'scrcpy.exe') -PathType Leaf)
}

function Save-UrlWithProgress([string]$Url, [string]$Path, [string]$Label) {
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.UserAgent = 'ADB Remote Installer'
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
                    if (($now - $last).TotalMilliseconds -ge 250) {
                        $last = $now
                        $pct = ''
                        if ($total -gt 0) { $pct = ' (' + [int](($got * 100) / $total) + '%)' }
                        Write-Host ("`r  " + $Label + ' ' + [math]::Round($got / 1MB, 1) + ' MB' + $pct + '   ') -NoNewline
                    }
                }
            } finally { $outS.Close() }
        } finally { $inS.Close() }
    } finally { $resp.Close() }
    Write-Host ''
}

function Expand-ZipToDir([string]$Zip, [string]$Dest) {
    if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Recurse -Force -ErrorAction SilentlyContinue }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Dest)
}

function Install-OfficialTools {
    $root = Get-ManagedToolsRoot
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    $stage = Join-Path $env:TEMP ('adb-remote-setup-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    $newTargets = @()
    try {
        Write-Host 'Downloading ADB (Google Android platform-tools)...'
        $adbUrl = 'https://dl.google.com/android/repository/platform-tools-latest-windows.zip'
        $adbZip = Join-Path $stage 'platform-tools.zip'
        Save-UrlWithProgress $adbUrl $adbZip 'Downloading ADB...'
        Write-Step 'Extracting ADB...'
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
        $adbExe = Join-Path $adbTarget 'adb.exe'
        if (-not (Test-AdbPath $adbExe)) { throw 'Installed ADB files are missing.' }
        $newTargets += $adbTarget

        Write-Host 'Checking latest scrcpy release...'
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/Genymobile/scrcpy/releases/latest' -Headers @{ 'User-Agent' = 'ADB Remote Installer'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 25
        $arch = 'win64'
        if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { $arch = 'winarm64' }
        $asset = $rel.assets | Where-Object { $_.name -match ('^scrcpy-' + $arch + '-v.*\.zip$') } | Select-Object -First 1
        if (-not $asset) { $asset = $rel.assets | Where-Object { $_.name -match '^scrcpy-win64-v.*\.zip$' } | Select-Object -First 1 }
        if (-not $asset) { throw 'Could not find a Windows scrcpy package in the latest GitHub release.' }
        $ver = [string]$rel.tag_name
        if (-not $ver) { $ver = 'unknown' }
        $scrcpyZip = Join-Path $stage 'scrcpy.zip'
        Write-Host ('Downloading scrcpy ' + $ver + '...')
        Save-UrlWithProgress ([string]$asset.browser_download_url) $scrcpyZip ('Downloading scrcpy ' + $ver + '...')
        try {
            $sumsAsset = $rel.assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
            if ($sumsAsset) {
                $sumsText = [string](Invoke-RestMethod -Uri ([string]$sumsAsset.browser_download_url) -Headers @{ 'User-Agent' = 'ADB Remote Installer' } -TimeoutSec 20)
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
        Write-Step 'Extracting scrcpy...'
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
        # Keep one ADB version everywhere: use Google's platform-tools ADB inside scrcpy too.
        foreach ($f in @('adb.exe', 'AdbWinApi.dll', 'AdbWinUsbApi.dll')) {
            $srcF = Join-Path $adbTarget $f
            if (Test-Path -LiteralPath $srcF) {
                try { Copy-Item -LiteralPath $srcF -Destination (Join-Path $scTarget $f) -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
        $newTargets += $scTarget
        try {
            Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object {
                ($_.Name -like 'platform-tools-*' -or $_.Name -like 'scrcpy-*') -and ($newTargets -notcontains $_.FullName)
            } | ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
        } catch { }
        return @{ Success = $true; AdbExe = $adbExe; ScrcpyDir = $scTarget; ScrcpyVersion = $ver; AdbRevision = $rev }
    } catch {
        foreach ($t in @($newTargets)) { try { Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
        return @{ Success = $false; Error = $_.Exception.Message }
    } finally {
        try { if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
    }
}

function New-ShortcutFile([string]$LnkPath, [string]$Target, [string]$Arguments, [string]$WorkingDir, [string]$IconPath, [string]$Description) {
    $parent = Split-Path -Parent $LnkPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($LnkPath)
    $sc.TargetPath = $Target
    $sc.Arguments = $Arguments
    $sc.WorkingDirectory = $WorkingDir
    $sc.IconLocation = $IconPath
    $sc.Description = $Description
    $sc.Save()
    try { [ShortcutAppId]::SetAppId($LnkPath, $AppId) } catch { }
}

Write-Host ''
Write-Host 'ADB Remote installer'
Write-Host '===================='
Write-Host ''

# --- Locate source payload ------------------------------------------------
$bundleDir = $here
$appSrc = ''
if ($SourceDir -and $SourceDir.Trim()) {
    $appSrc = $SourceDir.Trim()
} elseif (Test-Path -LiteralPath (Join-Path $bundleDir 'ADB Remote.ps1')) {
    $appSrc = $bundleDir
} elseif (Test-Path -LiteralPath (Join-Path $bundleDir 'payload.zip')) {
    $tmpPayload = Join-Path $env:TEMP ('adb-remote-payload-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpPayload -Force | Out-Null
    [System.IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $bundleDir 'payload.zip'), $tmpPayload)
    $appSrc = $tmpPayload
} elseif (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $bundleDir) 'ADB Remote.ps1')) {
    $appSrc = Split-Path -Parent $bundleDir
} else {
    throw 'Could not find the ADB Remote application files next to this installer.'
}
$uninstallSrc = Join-Path $bundleDir 'Uninstall-ADBRemote.ps1'
if (-not (Test-Path -LiteralPath $uninstallSrc)) {
    $alt = Join-Path (Split-Path -Parent $bundleDir) 'installer\Uninstall-ADBRemote.ps1'
    if (Test-Path -LiteralPath $alt) { $uninstallSrc = $alt }
}
foreach ($need in @('ADB Remote.ps1', 'launch.vbs', 'helper\at-remote.dex', 'helper\screen-hold.dex', 'helper\blank-keyboard.apk', 'icons\toolbox.ico', 'icons\remote.ico', 'lib\QRCoder.dll')) {
    if (-not (Test-Path -LiteralPath (Join-Path $appSrc $need))) { throw "Missing application file: $need" }
}

# --- Choose install directory --------------------------------------------
$isAdmin = $false
try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { }
if (-not $InstallDir -or -not $InstallDir.Trim()) {
    if ($AllUsers) { $InstallDir = Join-Path $env:ProgramFiles 'ADB Remote' }
    else { $InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\ADB Remote' }
}
$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
if ($AllUsers -and -not $isAdmin) {
    Write-Host 'ERROR: -AllUsers installs to Program Files and must be run as Administrator.' -ForegroundColor Red
    exit 1
}
Write-Host "Install folder: $InstallDir"

# --- Copy app files -------------------------------------------------------
if (Test-Path -LiteralPath $InstallDir) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
else { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
foreach ($sub in @('icons', 'helper', 'lib')) {
    $sd = Join-Path $InstallDir $sub
    if (-not (Test-Path -LiteralPath $sd)) { New-Item -ItemType Directory -Path $sd -Force | Out-Null }
}
Copy-Item -LiteralPath (Join-Path $appSrc 'ADB Remote.ps1') -Destination (Join-Path $InstallDir 'ADB Remote.ps1') -Force
Copy-Item -LiteralPath (Join-Path $appSrc 'launch.vbs') -Destination (Join-Path $InstallDir 'launch.vbs') -Force
Copy-Item -LiteralPath (Join-Path $appSrc 'helper\at-remote.dex') -Destination (Join-Path $InstallDir 'helper\at-remote.dex') -Force
Copy-Item -LiteralPath (Join-Path $appSrc 'helper\screen-hold.dex') -Destination (Join-Path $InstallDir 'helper\screen-hold.dex') -Force
Copy-Item -LiteralPath (Join-Path $appSrc 'helper\blank-keyboard.apk') -Destination (Join-Path $InstallDir 'helper\blank-keyboard.apk') -Force
Copy-Item -LiteralPath (Join-Path $appSrc 'icons\toolbox.ico') -Destination (Join-Path $InstallDir 'icons\toolbox.ico') -Force
Copy-Item -LiteralPath (Join-Path $appSrc 'icons\remote.ico') -Destination (Join-Path $InstallDir 'icons\remote.ico') -Force
Copy-Item -LiteralPath (Join-Path $appSrc 'lib\QRCoder.dll') -Destination (Join-Path $InstallDir 'lib\QRCoder.dll') -Force
$qrLicense = Join-Path $appSrc 'lib\QRCoder.LICENSE.txt'
if (Test-Path -LiteralPath $qrLicense) { Copy-Item -LiteralPath $qrLicense -Destination (Join-Path $InstallDir 'lib\QRCoder.LICENSE.txt') -Force }
Set-Content -LiteralPath (Join-Path $InstallDir '.installed') -Value $AppVersion -Encoding UTF8
if (Test-Path -LiteralPath $uninstallSrc) {
    Copy-Item -LiteralPath $uninstallSrc -Destination (Join-Path $InstallDir 'Uninstall-ADBRemote.ps1') -Force
}
$uninstallVbs = @'
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & fso.GetParentFolderName(WScript.ScriptFullName) & "\Uninstall-ADBRemote.ps1""", 0, False
'@
Set-Content -LiteralPath (Join-Path $InstallDir 'Uninstall ADB Remote.vbs') -Value $uninstallVbs -Encoding ASCII
Write-Step 'Application files copied.'

# --- Install ADB + scrcpy tools -------------------------------------------
$adbExe = ''
$scrcpyDir = ''
if (-not $SkipTools) {
    $tr = Install-OfficialTools
    if ($tr.Success) {
        $adbExe = [string]$tr.AdbExe
        $scrcpyDir = [string]$tr.ScrcpyDir
        Write-Host ("Installed ADB platform-tools $($tr.AdbRevision) and scrcpy $($tr.ScrcpyVersion).")
    } else {
        Write-Host ("WARNING: Could not install ADB/scrcpy: " + [string]$tr.Error) -ForegroundColor Yellow
        Write-Host 'The app is still installed; use the ADB + scrcpy... button in settings to retry.' -ForegroundColor Yellow
    }
} else {
    Write-Step 'Skipping ADB/scrcpy download (-SkipTools).'
}

# --- User data / settings --------------------------------------------------
$dataDir = Join-Path $env:APPDATA 'ADB Remote'
if (-not (Test-Path -LiteralPath $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
if ($ImportDataFrom -and (Test-Path -LiteralPath $ImportDataFrom)) {
    foreach ($f in @('devices.json', 'presets.json', 'settings.json')) {
        $srcF = Join-Path $ImportDataFrom $f
        if (Test-Path -LiteralPath $srcF) { Copy-Item -LiteralPath $srcF -Destination (Join-Path $dataDir $f) -Force }
    }
    Write-Step "Imported existing data from $ImportDataFrom"
}
$settingsPath = Join-Path $dataDir 'settings.json'
$sObj = $null
if (Test-Path -LiteralPath $settingsPath) {
    try { $sObj = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json } catch { $sObj = $null }
}
if ($null -eq $sObj) {
    $sObj = [pscustomobject]@{ fastKeys = $true; logExpanded = $false; stayConnected = $true }
}
if ($adbExe) { $sObj | Add-Member -NotePropertyName adbPath -NotePropertyValue $adbExe -Force }
if ($scrcpyDir) { $sObj | Add-Member -NotePropertyName scrcpyDir -NotePropertyValue $scrcpyDir -Force }
Set-Content -LiteralPath $settingsPath -Value ($sObj | ConvertTo-Json -Depth 5) -Encoding UTF8

# --- Shortcuts -------------------------------------------------------------
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
$launchVbs = Join-Path $InstallDir 'launch.vbs'
$uninstallLnkVbs = Join-Path $InstallDir 'Uninstall ADB Remote.vbs'
$icon = Join-Path $InstallDir 'icons\toolbox.ico'
if ($AllUsers) {
    $desktopDir = [Environment]::GetFolderPath('CommonDesktopDirectory')
    $programsDir = [Environment]::GetFolderPath('CommonPrograms')
} else {
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    $programsDir = [Environment]::GetFolderPath('Programs')
}
New-ShortcutFile (Join-Path $desktopDir 'ADB Remote.lnk') $wscript ('"' + $launchVbs + '"') $InstallDir ($icon + ',0') 'ADB Remote'
New-ShortcutFile (Join-Path $programsDir 'ADB Remote.lnk') $wscript ('"' + $launchVbs + '"') $InstallDir ($icon + ',0') 'ADB Remote'
New-ShortcutFile (Join-Path $programsDir 'Uninstall ADB Remote.lnk') $wscript ('"' + $uninstallLnkVbs + '"') $InstallDir ($icon + ',0') 'Uninstall ADB Remote'
if (-not $AllUsers) {
    $pinned = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar\ADB Remote.lnk'
    if (Test-Path -LiteralPath $pinned) {
        try { New-ShortcutFile $pinned $wscript ('"' + $launchVbs + '"') $InstallDir ($icon + ',0') 'ADB Remote' } catch { }
    }
}
Write-Step 'Desktop and Start Menu shortcuts created.'

# --- Uninstall registration ------------------------------------------------
$uninstRoot = if ($AllUsers) { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ADBRemote' } else { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ADBRemote' }
if (-not (Test-Path -LiteralPath $uninstRoot)) { New-Item -Path $uninstRoot -Force | Out-Null }
$uninstallCmd = '"' + $wscript + '" "' + $uninstallLnkVbs + '"'
$props = [ordered]@{
    DisplayName = 'ADB Remote'
    DisplayVersion = $AppVersion
    Publisher = 'ADB Remote'
    InstallLocation = $InstallDir
    DisplayIcon = $icon
    UninstallString = $uninstallCmd
    QuietUninstallString = $uninstallCmd
    NoModify = 1
    NoRepair = 1
}
foreach ($k in $props.Keys) { Set-ItemProperty -LiteralPath $uninstRoot -Name $k -Value $props[$k] }
Write-Step 'Uninstall entry registered.'

Write-Host ''
Write-Host 'Done.'
Write-Host "  App:     $InstallDir"
if ($adbExe) { Write-Host "  ADB:     $adbExe" }
if ($scrcpyDir) { Write-Host "  scrcpy:  $scrcpyDir" }
Write-Host "  Data:    $dataDir"
Write-Host ''

if (-not $NoLaunch) {
    try { Start-Process -FilePath $wscript -ArgumentList ('"' + $launchVbs + '"') } catch { }
}
