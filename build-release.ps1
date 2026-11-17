# build-release.ps1 - full release build + install
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$dev = "00283365M000141"

Set-Location "$root\src-tauri\go-core"
gomobile bind -target=android/arm64 -androidapi 24 -o netcore.aar .
if ($LASTEXITCODE -ne 0) { throw "gomobile failed" }
Move-Item -Force netcore.aar ..\gen\android\app\libs\

Set-Location $root
npm run tauri android build -- --apk --target aarch64
# expected to fail at assembleUniversalDebug AFTER rust+assets are built; ignore

Set-Location "$root\src-tauri\gen\android"
.\gradlew.bat :app:assembleRelease
if ($LASTEXITCODE -ne 0) { throw "gradle release failed" }

$apk = "app\build\outputs\apk\release\app-release.apk"
if (-not (Test-Path $apk)) { throw "release apk not found" }
Write-Host "APK: $root\src-tauri\gen\android\$apk" -ForegroundColor Green
adb -s $dev install -r $apk