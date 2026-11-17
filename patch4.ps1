# patch4.ps1 - unify Rust<->Kotlin bridge, string ops, ASCII only
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$libPath = "$root\src-tauri\src\lib.rs"
$mainRsPath = "$root\src-tauri\src\main.rs"
$cargoPath = "$root\src-tauri\Cargo.toml"

if (-not (Test-Path "$libPath.bak4")) { Copy-Item $libPath "$libPath.bak4" }
$c = [IO.File]::ReadAllText($libPath) -replace "`r`n", "`n"

function Replace-Command($content, $fnName, $newCode) {
    $idx = $content.IndexOf("fn $fnName(")
    if ($idx -lt 0) { return $null }
    $attrIdx = $content.LastIndexOf("#[tauri::command]", $idx)
    if ($attrIdx -lt 0 -or ($idx - $attrIdx) -gt 400) {
        $attrIdx = $content.LastIndexOf("`n", $idx) + 1
    }
    $endRel = $content.IndexOf("`n}", $idx)
    if ($endRel -lt 0) { return $null }
    $end = $endRel + 2
    if ($end -lt $content.Length -and $content[$end] -eq "`n") { $end++ }
    return $content.Substring(0, $attrIdx) + $newCode + "`n" + $content.Substring($end)
}

# ---------- 1. start_vpn -> JNI bridge to MainActivity ----------
$newStart = @'
#[tauri::command]
fn start_vpn(
    #[allow(unused_variables)] config_json: String,
    #[allow(unused_variables)] ts_auth_key: Option<String>,
) -> Result<(), String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }
            .map_err(|e| format!("Failed to get JavaVM: {e}"))?;
        let mut env = vm
            .attach_current_thread()
            .map_err(|e| format!("Failed to attach thread: {e}"))?;
        let activity = std::mem::ManuallyDrop::new(unsafe {
            jni::objects::JObject::from_raw(ctx.context().cast())
        });
        let class = env
            .find_class("com/gogik/tailhapp/MainActivity")
            .map_err(|e| format!("MainActivity not found: {e}"))?;
        let j_config = env.new_string(&config_json).map_err(|e| e.to_string())?;
        let j_ts_key = env
            .new_string(ts_auth_key.unwrap_or_default())
            .map_err(|e| e.to_string())?;
        env.call_static_method(
            &class,
            "startVpnFromRust",
            "(Landroid/content/Context;Ljava/lang/String;Ljava/lang/String;)V",
            &[
                jni::objects::JValue::Object(&*activity),
                jni::objects::JValue::Object(&j_config),
                jni::objects::JValue::Object(&j_ts_key),
            ],
        )
        .map_err(|e| {
            let _ = env.exception_clear();
            format!("startVpnFromRust failed: {e}")
        })?;
    }
    Ok(())
}
'@
$newStart = $newStart -replace "`r`n", "`n"
if ($c.Contains('"startVpnFromRust"')) {
    Write-Host "SKIP    start_vpn (already JNI bridge)" -ForegroundColor DarkGray
} else {
    $r = Replace-Command $c "start_vpn" $newStart
    if ($null -eq $r) { $c = $c.TrimEnd() + "`n`n" + $newStart + "`n"; Write-Host "APPEND  start_vpn" -ForegroundColor Yellow }
    else { $c = $r; Write-Host "PATCHED start_vpn" -ForegroundColor Yellow }
}

# ---------- 2. stop_vpn -> JNI bridge ----------
$newStop = @'
#[tauri::command]
fn stop_vpn() -> Result<(), String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }
            .map_err(|e| format!("Failed to get JavaVM: {e}"))?;
        let mut env = vm
            .attach_current_thread()
            .map_err(|e| format!("Failed to attach thread: {e}"))?;
        let context_obj = std::mem::ManuallyDrop::new(unsafe {
            jni::objects::JObject::from_raw(ctx.context().cast())
        });
        let class = env
            .find_class("com/gogik/tailhapp/MainActivity")
            .map_err(|e| format!("MainActivity not found: {e}"))?;
        env.call_static_method(
            &class,
            "stopVpnFromRust",
            "(Landroid/content/Context;)V",
            &[jni::objects::JValue::Object(&*context_obj)],
        )
        .map_err(|e| {
            let _ = env.exception_clear();
            format!("stopVpnFromRust failed: {e}")
        })?;
    }
    Ok(())
}
'@
$newStop = $newStop -replace "`r`n", "`n"
if ($c.Contains('"stopVpnFromRust"')) {
    Write-Host "SKIP    stop_vpn (already JNI bridge)" -ForegroundColor DarkGray
} else {
    $r = Replace-Command $c "stop_vpn" $newStop
    if ($null -eq $r) { $c = $c.TrimEnd() + "`n`n" + $newStop + "`n"; Write-Host "APPEND  stop_vpn" -ForegroundColor Yellow }
    else { $c = $r; Write-Host "PATCHED stop_vpn" -ForegroundColor Yellow }
}

# ---------- 3. get_vpn_status (append if missing) ----------
if ($c.Contains("fn get_vpn_status")) {
    Write-Host "SKIP    get_vpn_status (present)" -ForegroundColor DarkGray
} else {
    $newStatus = @'

#[tauri::command]
fn get_vpn_status() -> Result<bool, String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| e.to_string())?;
        let mut env = vm.attach_current_thread().map_err(|e| e.to_string())?;
        let class = env
            .find_class("com/gogik/tailhapp/MainActivity")
            .map_err(|e| e.to_string())?;
        let res = env
            .call_static_method(&class, "isVpnRunningFromRust", "()Z", &[])
            .map_err(|e| {
                let _ = env.exception_clear();
                e.to_string()
            })?;
        return Ok(res.z().unwrap_or(false));
    }
    #[cfg(not(target_os = "android"))]
    Ok(false)
}
'@
    $c = $c.TrimEnd() + "`n" + ($newStatus -replace "`r`n", "`n") + "`n"
    Write-Host "APPEND  get_vpn_status" -ForegroundColor Yellow
}

# ---------- 4. run() entry point (append if missing everywhere) ----------
$mainRs = [IO.File]::ReadAllText($mainRsPath)
if ($c.Contains("fn run()") -or $mainRs.Contains("tauri::Builder")) {
    Write-Host "SKIP    run() (exists in lib.rs or main.rs)" -ForegroundColor DarkGray
} else {
    $newRun = @'

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .invoke_handler(tauri::generate_handler![
            fetch_subscription,
            ping_server,
            build_combined_config,
            start_vpn,
            stop_vpn,
            get_vpn_status,
            get_ts_status
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
'@
    $c = $c.TrimEnd() + "`n" + ($newRun -replace "`r`n", "`n") + "`n"
    Write-Host "APPEND  run() with full generate_handler" -ForegroundColor Yellow
}

[IO.File]::WriteAllText($libPath, $c)
Write-Host "SAVED   $libPath" -ForegroundColor Green

# ---------- 5. Cargo.toml: ensure jni + ndk-context ----------
if (-not (Test-Path "$cargoPath.bak4")) { Copy-Item $cargoPath "$cargoPath.bak4" }
$cargo = [IO.File]::ReadAllText($cargoPath)
$cargoChanged = $false
if ($cargo -notmatch '(?m)^\s*jni\s*=') {
    $cargo = $cargo -replace '(?m)^\[dependencies\]\s*$', "[dependencies]`njni = `"0.21`""
    $cargoChanged = $true
    Write-Host "CARGO   added jni = 0.21" -ForegroundColor Yellow
}
if ($cargo -notmatch '(?m)^\s*ndk-context\s*=') {
    $cargo = $cargo -replace '(?m)^\[dependencies\]\s*$', "[dependencies]`nndk-context = `"0.1`""
    $cargoChanged = $true
    Write-Host "CARGO   added ndk-context = 0.1" -ForegroundColor Yellow
}
if ($cargoChanged) { [IO.File]::WriteAllText($cargoPath, $cargo) }

# ---------- 6. Diagnostics dump ----------
Write-Host "`n===== main.rs =====" -ForegroundColor Cyan
Get-Content $mainRsPath | ForEach-Object { Write-Host $_ }
Write-Host "`n===== Cargo.toml =====" -ForegroundColor Cyan
Get-Content $cargoPath | ForEach-Object { Write-Host $_ }
Write-Host "`n===== command functions in lib.rs =====" -ForegroundColor Cyan
$lines = $c -split "`n"
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match 'fn (start_vpn|stop_vpn|get_vpn_status|get_ts_status|run)\b|generate_handler|android_intent') {
        Write-Host ("{0,5}: {1}" -f ($i + 1), $lines[$i])
    }
}
Write-Host "`nDONE." -ForegroundColor Cyan