# patch12.ps1 - log tailnet peers and their subnet routes after tsnet.Up
$ErrorActionPreference = "Stop"
$goMain = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp\src-tauri\go-core\main.go"
$c = [IO.File]::ReadAllText($goMain) -replace "`r`n", "`n"

if ($c.Contains("PrimaryRoutes")) { Write-Host "SKIP (already applied)"; exit 0 }

$anchor = "`t`tsetStatus(`"running`", ip, `"`")"
if (-not $c.Contains($anchor)) { throw "anchor not found" }

$insert = @'
		if lc, err := ts.LocalClient(); err == nil {
			if st2, err := lc.Status(ctx); err == nil {
				for _, p := range st2.Peer {
					routes := "none"
					if p.PrimaryRoutes != nil {
						routes = fmt.Sprint(p.PrimaryRoutes.Ranges())
					}
					log.Printf("peer %q online=%v routes=%s", p.HostName, p.Online, routes)
				}
			}
		}
		setStatus("running", ip, "")
'@
$insert = $insert -replace "`r`n", "`n"
$c = $c.Replace($anchor, $insert)
if (-not (Test-Path "$goMain.bak12")) { Copy-Item $goMain "$goMain.bak12" }
[IO.File]::WriteAllText($goMain, $c)
Write-Host "PATCHED $goMain" -ForegroundColor Green