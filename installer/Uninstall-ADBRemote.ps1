$ErrorActionPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms

$installDir = $PSScriptRoot
if (-not $installDir) { $installDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$dataDir = Join-Path $env:APPDATA 'ADB Remote'
$toolsParent = Join-Path $env:LOCALAPPDATA 'ADB Remote'
$toolsRoot = Join-Path $toolsParent 'tools'

function Remove-IfExists([string]$Path) {
    try { if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
}

$ans = [System.Windows.Forms.MessageBox]::Show(
    "Uninstall ADB Remote?`n`nThis removes the program from:`n$installDir`nand removes its shortcuts.",
    'Uninstall ADB Remote',
    [System.Windows.Forms.MessageBoxButtons]::YesNo,
    [System.Windows.Forms.MessageBoxIcon]::Question)
if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { exit }

# Shortcuts (per-user and all-users locations)
$desktop = [Environment]::GetFolderPath('Desktop')
$commonDesktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
$programs = [Environment]::GetFolderPath('Programs')
$commonPrograms = [Environment]::GetFolderPath('CommonPrograms')
foreach ($p in @(
    (Join-Path $desktop 'ADB Remote.lnk'),
    (Join-Path $programs 'ADB Remote.lnk'),
    (Join-Path $programs 'Uninstall ADB Remote.lnk'),
    (Join-Path $programs 'ADB Remote\ADB Remote.lnk'),
    (Join-Path $programs 'ADB Remote\Uninstall ADB Remote.lnk'),
    (Join-Path $commonDesktop 'ADB Remote.lnk'),
    (Join-Path $commonPrograms 'ADB Remote.lnk'),
    (Join-Path $commonPrograms 'Uninstall ADB Remote.lnk'),
    (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar\ADB Remote.lnk')
)) { Remove-IfExists $p }
Remove-IfExists (Join-Path $programs 'ADB Remote')
Remove-IfExists (Join-Path $commonPrograms 'ADB Remote')

# Uninstall registry entries (HKCU and HKLM)
foreach ($key in @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ADBRemote',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ADBRemote',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\ADBRemote'
)) {
    try { if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
}

$ans2 = [System.Windows.Forms.MessageBox]::Show(
    "Also delete downloaded ADB/scrcpy tools and your saved devices, presets, and settings?`n`nChoose No to keep them for a future reinstall.`n`nTools: $toolsRoot`nData: $dataDir",
    'Uninstall ADB Remote',
    [System.Windows.Forms.MessageBoxButtons]::YesNo,
    [System.Windows.Forms.MessageBoxIcon]::Question)
if ($ans2 -eq [System.Windows.Forms.DialogResult]::Yes) {
    Remove-IfExists $toolsRoot
    Remove-IfExists $dataDir
    try {
        if (Test-Path -LiteralPath $toolsParent) {
            if (@(Get-ChildItem -LiteralPath $toolsParent -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $toolsParent -Force -ErrorAction SilentlyContinue }
        }
    } catch { }
}

# Remove the install folder shortly after this script exits.
try {
    $cmd = 'ping -n 2 127.0.0.1 >nul & rmdir /s /q "' + $installDir + '"'
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -ArgumentList ('/c ' + $cmd) -WindowStyle Hidden
} catch { }

[System.Windows.Forms.MessageBox]::Show('ADB Remote has been uninstalled.', 'ADB Remote', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
