# Rebuilds helper\at-remote.dex from helper\AtRemote.java using the installed
# Android Studio JDK and Android SDK command-line tools.
# Only needed if AtRemote.java changes; the toolbox uses at-remote.dex directly.

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$javac = 'C:\Program Files\Android\Android Studio\jbr\bin\javac.exe'
$sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
$androidJar = Join-Path $sdk 'platforms\android-33\android.jar'
$d8 = Join-Path $sdk 'build-tools\34.0.0\d8.bat'
foreach ($p in @($javac, $androidJar, $d8)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "Missing required tool: $p" }
}
$build = Join-Path $env:TEMP 'adb-remote-helper-build'
if (Test-Path -LiteralPath $build) { Remove-Item -LiteralPath $build -Recurse -Force }
New-Item -ItemType Directory -Path (Join-Path $build 'classes') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $build 'dex') -Force | Out-Null

& $javac --release 8 -classpath $androidJar -d (Join-Path $build 'classes') (Join-Path $here 'AtRemote.java')
if ($LASTEXITCODE -ne 0) { throw "javac failed ($LASTEXITCODE)" }

$classes = Get-ChildItem -LiteralPath (Join-Path $build 'classes') -Recurse -Filter '*.class' | ForEach-Object { $_.FullName }
& $d8 --release --lib $androidJar --min-api 26 --output (Join-Path $build 'dex') $classes
if ($LASTEXITCODE -ne 0) { throw "d8 failed ($LASTEXITCODE)" }

$outDex = Join-Path $here 'at-remote.dex'
Copy-Item -LiteralPath (Join-Path $build 'dex\classes.dex') -Destination $outDex -Force
$len = (Get-Item -LiteralPath $outDex).Length
Write-Output "Built $outDex ($len bytes)"
