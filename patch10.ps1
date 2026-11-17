# patch10.ps1 - give logtail a writable dir on Android, ASCII only
$ErrorActionPreference = "Stop"
$goMain = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp\src-tauri\go-core\main.go"
$c = [IO.File]::ReadAllText($goMain) -replace "`r`n", "`n"

if ($c.Contains("XDG_CACHE_HOME")) {
    Write-Host "SKIP (already applied)" -ForegroundColor DarkGray
    exit 0
}

$anchor = "`tts := &tsnet.Server{"
if (-not $c.Contains($anchor)) { throw "anchor not found in main.go" }

$insert = @'
	// Android has no HOME/TMPDIR env: logtail panics with
	// "no safe place found to store log state". Point Go at app-private dir.
	_ = os.MkdirAll(tsStateDir, 0700)
	_ = os.Setenv("HOME", tsStateDir)
	_ = os.Setenv("TMPDIR", tsStateDir)
	_ = os.Setenv("XDG_CACHE_HOME", tsStateDir)

	ts := &tsnet.Server{
'@
$insert = $insert -replace "`r`n", "`n"
$c = $c.Replace($anchor, $insert)
if (-not (Test-Path "$goMain.bak10")) { Copy-Item $goMain "$goMain.bak10" }
[IO.File]::WriteAllText($goMain, $c)
Write-Host "PATCHED $goMain" -ForegroundColor Green