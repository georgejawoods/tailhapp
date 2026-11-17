# fixgradle.ps1 - restore build.gradle.kts and add signing correctly. ASCII only.
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$app = "$root\src-tauri\gen\android\app\build.gradle.kts"
$bak = "$app.bakP"

# 1. Restore pristine backup made by polish.ps1
if (Test-Path $bak) {
    Copy-Item $bak $app -Force
    Write-Host "RESTORED from .bakP" -ForegroundColor Green
} else {
    Write-Host "NO BACKUP .bakP - working with current file (may need manual fix)" -ForegroundColor Yellow
}

$g = [IO.File]::ReadAllText($app) -replace "`r`n", "`n"

# 2. Sanity: file must not contain mid-file imports or glued braces
if ($g -match "\}\s{2,}compileSdk") { throw "file still corrupted - send me its content" }

# 3. If template already wires keystore.properties - nothing to do
if ($g.Contains("keystoreProperties") -and $g.Contains("signingConfigs")) {
    Write-Host "TEMPLATE ALREADY HAS SIGNING SUPPORT - no edits needed" -ForegroundColor Green
} else {
    # 3a. imports at the VERY top (remove any existing duplicates first)
    $g = $g.Replace("import java.util.Properties`n", "")
    $g = $g.Replace("import java.io.FileInputStream`n", "")
    $g = "import java.util.Properties`nimport java.io.FileInputStream`n`n" + $g

    # 3b. properties loader right before "android {"
    $idx = $g.IndexOf("android {")
    if ($idx -lt 0) { throw "android { block not found" }
    $load = "val keystorePropertiesFile = rootProject.file(`"keystore.properties`")`n" +
            "val keystoreProperties = Properties()`n" +
            "if (keystorePropertiesFile.exists()) {`n" +
            "    keystoreProperties.load(FileInputStream(keystorePropertiesFile))`n" +
            "}`n`n"
    $g = $g.Substring(0, $idx) + $load + $g.Substring($idx)

    # 3c. signingConfigs right after "android {"
    $idx = $g.IndexOf("android {")
    $after = $idx + "android {".Length
    $sign = "`n    signingConfigs {`n" +
            "        create(`"release`") {`n" +
            "            if (keystorePropertiesFile.exists()) {`n" +
            "                keyAlias = keystoreProperties[`"keyAlias`"] as String`n" +
            "                keyPassword = keystoreProperties[`"keyPassword`"] as String`n" +
            "                storeFile = file(keystoreProperties[`"storeFile`"] as String)`n" +
            "                storePassword = keystoreProperties[`"storePassword`"] as String`n" +
            "            }`n" +
            "        }`n" +
            "    }`n"
    $g = $g.Substring(0, $after) + $sign + $g.Substring($after)

    # 3d. attach to release buildType
    $relIdx = $g.IndexOf("getByName(`"release`") {")
    if ($relIdx -ge 0) {
        $ins = $relIdx + "getByName(`"release`") {".Length
        $line = "`n            signingConfig = signingConfigs.getByName(`"release`")"
        $g = $g.Substring(0, $ins) + $line + $g.Substring($ins)
    } else {
        # no release buildType - create buildTypes right after signingConfigs
        $scEnd = $g.IndexOf("    }`n", $g.IndexOf("signingConfigs {")) 
        $btIdx = $g.IndexOf("`n", $scEnd) + 1
        $bt = "    buildTypes {`n" +
              "        getByName(`"release`") {`n" +
              "            signingConfig = signingConfigs.getByName(`"release`")`n" +
              "        }`n" +
              "    }`n"
        $g = $g.Substring(0, $btIdx) + $bt + $g.Substring($btIdx)
    }
    [IO.File]::WriteAllText($app, $g)
    Write-Host "PATCHED signing (clean insertion)" -ForegroundColor Yellow
}

# 4. Verify keystore files exist where signing expects them
$ksProps = "$root\src-tauri\gen\android\keystore.properties"
$ksFile  = "$root\src-tauri\gen\android\app\tailhapp.keystore"
Write-Host "`nkeystore.properties exists: $(Test-Path $ksProps)"
Write-Host "app/tailhapp.keystore exists: $(Test-Path $ksFile)"
if (-not (Test-Path $ksProps) -or -not (Test-Path $ksFile)) {
    Write-Host "KEYSTORE MISSING - create it first (see instructions)" -ForegroundColor Red
}

# 5. Print the final file for verification
Write-Host "`n===== build.gradle.kts (final) =====" -ForegroundColor Cyan
Get-Content $app | ForEach-Object { Write-Host $_ }