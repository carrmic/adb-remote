# Builds helper\blank-keyboard.apk. Needs the Android SDK and Android Studio's JDK.
# The signing key stays outside the project; updates only install over an app
# signed with the same key, so keep it.
$ErrorActionPreference = 'Stop'
$sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
$jbr = 'C:\Program Files\Android\Android Studio\jbr'
$tools = (Get-ChildItem "$sdk\build-tools" -Directory | Sort-Object { [version]$_.Name } | Select-Object -Last 1).FullName
$jar = (Get-ChildItem "$sdk\platforms" -Directory | Where-Object { Test-Path "$($_.FullName)\android.jar" } | Sort-Object { [double]($_.Name -replace '^android-', '') } | Select-Object -Last 1).FullName + '\android.jar'
$key = Join-Path $env:USERPROFILE '.android\adb-remote-blank-keyboard.jks'
$env:JAVA_HOME = $jbr
$tmp = Join-Path $env:TEMP ('adb-remote-kb-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $tmp, "$tmp\cls" | Out-Null
function Invoke-Step { param([string]$Exe, [string[]]$Rest) & $Exe @Rest; if ($LASTEXITCODE -ne 0) { throw "$Exe failed ($LASTEXITCODE)" } }
try {
    if (-not (Test-Path $key)) {
        Invoke-Step "$jbr\bin\keytool.exe" @('-genkeypair', '-keystore', $key, '-alias', 'key', '-storepass', 'android', '-keypass', 'android', '-keyalg', 'RSA', '-keysize', '2048', '-validity', '20000', '-dname', 'CN=ADB Remote')
    }
    Invoke-Step "$tools\aapt2.exe" @('compile', '--dir', "$PSScriptRoot\res", '-o', "$tmp\res.zip")
    Invoke-Step "$tools\aapt2.exe" @('link', '-I', $jar, '--manifest', "$PSScriptRoot\AndroidManifest.xml", '-o', "$tmp\a.apk", "$tmp\res.zip")
    Invoke-Step "$jbr\bin\javac.exe" @('-nowarn', '-Xlint:-options', '--release', '8', '-cp', $jar, '-d', "$tmp\cls", "$PSScriptRoot\src\BlankKeyboard.java", "$PSScriptRoot\src\Control.java")
    $classes = @(Get-ChildItem "$tmp\cls" -Recurse -Filter *.class | ForEach-Object { $_.FullName })
    Invoke-Step "$tools\d8.bat" (@('--release', '--min-api', '26', '--lib', $jar, '--output', $tmp) + $classes)
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::Open("$tmp\a.apk", 'Update')
    try { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, "$tmp\classes.dex", 'classes.dex') } finally { $zip.Dispose() }
    Invoke-Step "$tools\zipalign.exe" @('-f', '4', "$tmp\a.apk", "$tmp\b.apk")
    $out = Join-Path (Split-Path $PSScriptRoot) 'blank-keyboard.apk'
    Invoke-Step "$tools\apksigner.bat" @('sign', '--v4-signing-enabled', 'false', '--ks', $key, '--ks-pass', 'pass:android', '--out', $out, "$tmp\b.apk")
    Get-Item $out | Select-Object Name, Length
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force }