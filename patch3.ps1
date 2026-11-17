# patch3.ps1 - tolerant patches + diagnostics, ASCII only
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$libRs = "$root\src-tauri\src\lib.rs"
$misses = @()

if (-not (Test-Path "$libRs.bak")) { Copy-Item $libRs "$libRs.bak" }
$c = [IO.File]::ReadAllText($libRs) -replace "`r`n", "`n"

# ---------- 1. stop_vpn with class fallback (async or sync) ----------
if ($c.Contains('let res = if let Some(global_cls)')) {
    Write-Host "SKIP    stop_vpn (already applied)" -ForegroundColor DarkGray
} else {
    $pattern = '#\[tauri::command\]\s*\n\s*(?:async\s+)?fn stop_vpn\b[\s\S]*?\n\}\n'
    $m = [regex]::Match($c, $pattern)
    if ($m.Success) {
        $newFn = @'
#[tauri::command]
async fn stop_vpn() -> Result<(), String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }
            .map_err(|e| format!("Failed to get JavaVM: {e}"))?;
        let mut env = vm
            .attach_current_thread()
            .map_err(|e| format!("Failed to attach thread: {e}"))?;
        let context_obj = std::mem::ManuallyDrop::new(unsafe { jni::objects::JObject::from_raw(ctx.context().cast()) });

        let res = if let Some(global_cls) = MAIN_ACTIVITY_CLASS.get() {
            let obj = global_cls.as_obj();
            let class: &jni::objects::JClass = obj.into();
            env.call_static_method(
                class,
                "stopVpnFromRust",
                "(Landroid/content/Context;)V",
                &[jni::objects::JValue::Object(&*context_obj)],
            )
        } else {
            let class = env
                .find_class("com/gogik/tailhapp/MainActivity")
                .map_err(|e| format!("MainActivity not found: {e}"))?;
            env.call_static_method(
                &class,
                "stopVpnFromRust",
                "(Landroid/content/Context;)V",
                &[jni::objects::JValue::Object(&*context_obj)],
            )
        };
        res.map_err(|e| {
            let _ = env.exception_clear();
            format!("stopVpnFromRust failed: {e}")
        })?;
    }
    Ok(())
}
'@
        $newFn = ($newFn -replace "`r`n", "`n") + "`n"
        $c = $c.Substring(0, $m.Index) + $newFn + $c.Substring($m.Index + $m.Length)
        Write-Host "PATCHED stop_vpn" -ForegroundColor Yellow
    } else {
        Write-Host "MISS    stop_vpn" -ForegroundColor Red
        $misses += "stop_vpn"
    }
}

# ---------- 2. get_ts_status appended at EOF ----------
if ($c.Contains('fn get_ts_status')) {
    Write-Host "SKIP    get_ts_status (already present)" -ForegroundColor DarkGray
} else {
    $tsFn = @'

#[tauri::command]
fn get_ts_status() -> Result<String, String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| e.to_string())?;
        let mut env = vm.attach_current_thread().map_err(|e| e.to_string())?;
        let class = env
            .find_class("com/gogik/tailhapp/MainActivity")
            .map_err(|e| e.to_string())?;
        let res = env
            .call_static_method(&class, "getTsStatusFromRust", "()Ljava/lang/String;", &[])
            .map_err(|e| {
                let _ = env.exception_clear();
                e.to_string()
            })?;
        let obj = res.l().map_err(|e| e.to_string())?;
        let jstr = jni::objects::JString::from(obj);
        let s: String = env.get_string(&jstr).map_err(|e| e.to_string())?.into();
        return Ok(s);
    }
    #[cfg(not(target_os = "android"))]
    Ok(r#"{"state":"off","ip":"","error":""}"#.to_string())
}
'@
    $c = $c.TrimEnd() + "`n" + ($tsFn -replace "`r`n", "`n") + "`n"
    Write-Host "PATCHED get_ts_status (appended)" -ForegroundColor Yellow
}

# ---------- 3. register get_ts_status in generate_handler ----------
$m = [regex]::Match($c, 'tauri::generate_handler!\[([\s\S]*?)\]')
if (-not $m.Success) {
    Write-Host "MISS    generate_handler block" -ForegroundColor Red
    $misses += "generate_handler"
} elseif ($m.Groups[1].Value.Contains('get_ts_status')) {
    Write-Host "SKIP    generate_handler (already registered)" -ForegroundColor DarkGray
} else {
    $inner = $m.Groups[1].Value.TrimEnd().TrimEnd(',')
    $newBlock = "tauri::generate_handler![" + $inner + ",`n            get_ts_status`n        ]"
    $c = $c.Substring(0, $m.Index) + $newBlock + $c.Substring($m.Index + $m.Length)
    Write-Host "PATCHED generate_handler" -ForegroundColor Yellow
}

[IO.File]::WriteAllText($libRs, $c)

# ---------- Diagnostics if anything missed ----------
if ($misses.Count -gt 0) {
    Write-Host "`n===== DIAGNOSTICS: relevant lines of lib.rs =====" -ForegroundColor Cyan
    $lines = $c -split "`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match 'stop_vpn|generate_handler|invoke_handler|pub fn run|cfg_attr|mobile_entry_point') {
            Write-Host ("{0,5}: {1}" -f ($i + 1), $lines[$i])
        }
    }
    Write-Host "`n===== LAST 60 LINES OF lib.rs =====" -ForegroundColor Cyan
    $start = [Math]::Max(0, $lines.Count - 60)
    for ($i = $start; $i -lt $lines.Count; $i++) {
        Write-Host ("{0,5}: {1}" -f ($i + 1), $lines[$i])
    }
    Write-Host "`nSend the diagnostics output back." -ForegroundColor Red
} else {
    Write-Host "`nLIB.RS FULLY PATCHED." -ForegroundColor Cyan
}