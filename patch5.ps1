# patch5.ps1 - remove duplicate tauri command functions, ASCII only
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$libPath = "$root\src-tauri\src\lib.rs"

if (-not (Test-Path "$libPath.bak5")) { Copy-Item $libPath "$libPath.bak5" }
$c = [IO.File]::ReadAllText($libPath) -replace "`r`n", "`n"

# Extract full block of a function occurrence at $fnIdx:
# start = preceding #[tauri::command] attribute (or line start), end = first "\n}" at column 0
function Get-FnBlock($content, $fnIdx) {
    $attrIdx = $content.LastIndexOf("#[tauri::command]", $fnIdx)
    if ($attrIdx -lt 0 -or ($fnIdx - $attrIdx) -gt 400) {
        $attrIdx = $content.LastIndexOf("`n", $fnIdx) + 1
    }
    $endRel = $content.IndexOf("`n}", $fnIdx)
    if ($endRel -lt 0) { return $null }
    $end = $endRel + 2
    if ($end -lt $content.Length -and $content[$end] -eq "`n") { $end++ }
    return @{ Start = $attrIdx; End = $end; Text = $content.Substring($attrIdx, $end - $attrIdx) }
}

$names = @(
    "fetch_subscription", "ping_server", "build_combined_config",
    "start_vpn", "stop_vpn", "get_vpn_status", "get_ts_status", "run"
)

$removedTotal = 0
foreach ($name in $names) {
    while ($true) {
        # collect all occurrences of "fn <name>("
        $blocks = @()
        $searchFrom = 0
        while ($true) {
            $idx = $c.IndexOf("fn $name(", $searchFrom)
            if ($idx -lt 0) { break }
            $b = Get-FnBlock $c $idx
            if ($null -eq $b) { break }
            $blocks += $b
            $searchFrom = $b.End
        }
        if ($blocks.Count -le 1) { break }

        Write-Host ("DUPLICATE {0}: {1} copies found" -f $name, $blocks.Count) -ForegroundColor Yellow

        # choose which copy to keep
        $keep = $blocks[0]
        if ($name -eq "build_combined_config") {
            foreach ($b in $blocks) {
                if ($b.Text.Contains("ts_subnets")) { $keep = $b; break }
            }
        } else {
            # keep the last copy (latest appended version)
            $keep = $blocks[$blocks.Count - 1]
        }

        # remove all others, from the end backwards so offsets stay valid
        for ($i = $blocks.Count - 1; $i -ge 0; $i--) {
            $b = $blocks[$i]
            if ($b.Start -eq $keep.Start) { continue }
            $c = $c.Substring(0, $b.Start) + $c.Substring($b.End)
            $removedTotal++
            Write-Host ("  removed copy at offset {0}" -f $b.Start) -ForegroundColor Yellow
        }
    }
}

[IO.File]::WriteAllText($libPath, $c)
Write-Host "SAVED   $libPath (removed $removedTotal duplicate blocks)" -ForegroundColor Green

# verify: list remaining command functions with line numbers
Write-Host "`n===== remaining function definitions =====" -ForegroundColor Cyan
$lines = $c -split "`n"
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^\s*(pub\s+)?(async\s+)?fn (fetch_subscription|ping_server|build_combined_config|start_vpn|stop_vpn|get_vpn_status|get_ts_status|run)\b') {
        Write-Host ("{0,5}: {1}" -f ($i + 1), $lines[$i].Trim())
    }
}
Write-Host "`nDONE." -ForegroundColor Cyan