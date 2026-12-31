# Rebuilds the on-device helpers from their Java source:
#   AtRemote.java   -> at-remote.dex    (fast keys)
#   ScreenHold.java -> screen-hold.dex  (folded/locked phone: stay awake, unlock pattern)
# Only needed if the Java changes; the app uses the .dex files directly.
# Uses the JDK and SDK from Android Studio, or the copies bundled with Unity.
param([ValidateSet('AtRemote', 'ScreenHold')][string[]]$Name = @('AtRemote', 'ScreenHold'))

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$outNames = @{ AtRemote = 'at-remote.dex'; ScreenHold = 'screen-hold.dex' }
$sdks = @((Join-Path $env:LOCALAPPDATA 'Android\Sdk'), 'C:\Program Files\Unity\Hub\Editor\*\Editor\Data\PlaybackEngines\AndroidPlayer\SDK')
function Find-Tool([string]$What, [string[]]$Patterns) {
    $hit = Get-Item -Path $Patterns -ErrorAction SilentlyContinue | Sort-Object FullName | Select-Object -Last 1
    if (-not $hit) { throw "Missing required tool: $What" }
    return $hit.FullName
}
$javac = Find-Tool 'javac' @('C:\Program Files\Android\Android Studio\jbr\bin\javac.exe')
$java = Join-Path (Split-Path -Parent $javac) 'java.exe'
$androidJar = Find-Tool 'android.jar' ($sdks | ForEach-Object { Join-Path $_ 'platforms\android-3*\android.jar' })
$d8 = Find-Tool 'd8.jar' ($sdks | ForEach-Object { Join-Path $_ 'build-tools\*\lib\d8.jar' })

foreach ($n in $Name) {
    $build = Join-Path $env:TEMP "adb-remote-helper-build-$n"
    if (Test-Path -LiteralPath $build) { Remove-Item -LiteralPath $build -Recurse -Force }
    foreach ($sub in 'classes', 'dex') { New-Item -ItemType Directory -Path (Join-Path $build $sub) -Force | Out-Null }
    & $javac -Xlint:-options --release 8 -classpath $androidJar -d (Join-Path $build 'classes') (Join-Path $here "$n.java")
    if ($LASTEXITCODE -ne 0) { throw "javac failed ($LASTEXITCODE)" }
    $classes = Get-ChildItem -LiteralPath (Join-Path $build 'classes') -Recurse -Filter '*.class' | ForEach-Object { $_.FullName }
    & $java -cp $d8 com.android.tools.r8.D8 --release --lib $androidJar --min-api 26 --output (Join-Path $build 'dex') $classes
    if ($LASTEXITCODE -ne 0) { throw "d8 failed ($LASTEXITCODE)" }
    $outDex = Join-Path $here $outNames[$n]
    Copy-Item -LiteralPath (Join-Path $build 'dex\classes.dex') -Destination $outDex -Force
    Write-Output "Built $outDex ($((Get-Item -LiteralPath $outDex).Length) bytes)"
}
