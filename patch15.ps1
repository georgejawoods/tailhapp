# patch15.ps1 - robust JNI class lookup + server selection memory. ASCII only.
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"

# ============ 1. RUST: classloader-based lookup ============
$libPath = "$root\src-tauri\src\lib.rs"
$c = [IO.File]::ReadAllText($libPath) -replace "`r`n", "`n"
if (-not (Test-Path "$libPath.bak15")) { Copy-Item $libPath "$libPath.bak15" }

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

if ($c.Contains("load_main_activity_class")) {
    Write-Host "SKIP    lib.rs (already applied)" -ForegroundColor DarkGray
} else {
    $newStatusFns = @'
#[cfg(target_os = "android")]
fn load_main_activity_class<'a>(
    env: &mut jni::JNIEnv<'a>,
    context: &jni::objects::JObject<'a>,
) -> Result<jni::objects::JClass<'a>, String> {
    // FindClass from attached native threads uses the system classloader and
    // cannot see app classes. The app's own ClassLoader always can.
    let loader = env
        .call_method(context, "getClassLoader", "()Ljava/lang/ClassLoader;", &[])
        .map_err(|e| { let _ = env.exception_clear(); e.to_string() })?
        .l()
        .map_err(|e| e.to_string())?;
    let name = env
        .new_string("com.gogik.tailhapp.MainActivity")
        .map_err(|e| e.to_string())?;
    let cls = env
        .call_method(
            &loader,
            "loadClass",
            "(Ljava/lang/String;)Ljava/lang/Class;",
            &[jni::objects::JValue::Object(&name)],
        )
        .map_err(|e| { let _ = env.exception_clear(); e.to_string() })?
        .l()
        .map_err(|e| e.to_string())?;
    Ok(jni::objects::JClass::from(cls))
}

#[tauri::command]
fn get_vpn_status() -> Result<bool, String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| e.to_string())?;
        let mut env = vm.attach_current_thread().map_err(|e| e.to_string())?;
        let context_obj = std::mem::ManuallyDrop::new(unsafe {
            jni::objects::JObject::from_raw(ctx.context().cast())
        });
        let class = load_main_activity_class(&mut env, &context_obj)?;
        let res = env
            .call_static_method(&class, "isVpnRunningFromRust", "()Z", &[])
            .map_err(|e| { let _ = env.exception_clear(); e.to_string() })?;
        return Ok(res.z().unwrap_or(false));
    }
    #[cfg(not(target_os = "android"))]
    Ok(false)
}

#[tauri::command]
fn get_ts_status() -> Result<String, String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| e.to_string())?;
        let mut env = vm.attach_current_thread().map_err(|e| e.to_string())?;
        let context_obj = std::mem::ManuallyDrop::new(unsafe {
            jni::objects::JObject::from_raw(ctx.context().cast())
        });
        let class = load_main_activity_class(&mut env, &context_obj)?;
        let res = env
            .call_static_method(&class, "getTsStatusFromRust", "()Ljava/lang/String;", &[])
            .map_err(|e| { let _ = env.exception_clear(); e.to_string() })?;
        let obj = res.l().map_err(|e| e.to_string())?;
        let jstr = jni::objects::JString::from(obj);
        let s: String = env.get_string(&jstr).map_err(|e| e.to_string())?.into();
        return Ok(s);
    }
    #[cfg(not(target_os = "android"))]
    Ok(r#"{"state":"off","ip":"","error":""}"#.to_string())
}
'@
    $newStatusFns = $newStatusFns -replace "`r`n", "`n"
    $r = Replace-Command $c "get_vpn_status" $newStatusFns
    if ($null -eq $r) { throw "get_vpn_status not found in lib.rs" }
    $c = $r
    # remove the OLD get_ts_status (now duplicated by the block above)
    $r2 = Replace-Command $c "get_ts_status" ""
    # careful: Replace-Command finds the FIRST occurrence which is the NEW one.
    # Instead: find the LAST occurrence and remove it if there are two.
    $first = $c.IndexOf("fn get_ts_status(")
    $last = $c.LastIndexOf("fn get_ts_status(")
    if ($last -ne $first) {
        $attrIdx = $c.LastIndexOf("#[tauri::command]", $last)
        $endRel = $c.IndexOf("`n}", $last)
        $end = $endRel + 2
        if ($end -lt $c.Length -and $c[$end] -eq "`n") { $end++ }
        $c = $c.Substring(0, $attrIdx) + $c.Substring($end)
        Write-Host "REMOVED old duplicate get_ts_status" -ForegroundColor Yellow
    }
    [IO.File]::WriteAllText($libPath, $c)
    Write-Host "PATCHED lib.rs (classloader lookup)" -ForegroundColor Yellow
}

# ============ 2. TS: selection memory ============
$mainTs = "$root\src\main.ts"
$tsc = [IO.File]::ReadAllText($mainTs) -replace "`r`n", "`n"
if ($tsc.Contains("LAST_SEL_KEY")) {
    Write-Host "SKIP    main.ts (already applied)" -ForegroundColor DarkGray
} else {
    if (-not (Test-Path "$mainTs.bak15")) { Copy-Item $mainTs "$mainTs.bak15" }

    $oldInit = @'
let subscriptions: Subscription[] = loadSavedSubscriptions();
let activeSubIdx = 0;
let selectedNodeId: string | null = subscriptions[0]?.servers[0]?.id ?? null;
'@
    $oldInit = $oldInit -replace "`r`n", "`n"
    $newInit = @'
const LAST_SEL_KEY = "gog_net01_last_selection_v1";
let subscriptions: Subscription[] = loadSavedSubscriptions();
let activeSubIdx = 0;
let selectedNodeId: string | null = null;
try {
  const saved = JSON.parse(localStorage.getItem(LAST_SEL_KEY) || "{}");
  if (typeof saved.subIdx === "number" && saved.subIdx < subscriptions.length) {
    activeSubIdx = saved.subIdx;
  }
  if (typeof saved.nodeId === "string") selectedNodeId = saved.nodeId;
} catch { /* ignore */ }
if (!selectedNodeId || !subscriptions[activeSubIdx]?.servers.some((s) => s.id === selectedNodeId)) {
  selectedNodeId = subscriptions[activeSubIdx]?.servers[0]?.id ?? null;
}
'@
    $newInit = $newInit -replace "`r`n", "`n"
    if (-not $tsc.Contains($oldInit)) { throw "main.ts init block not found" }
    $tsc = $tsc.Replace($oldInit, $newInit)

    $oldRender = "function renderAll() {`n  const sub = currentSub();"
    $newRender = "function renderAll() {`n  localStorage.setItem(LAST_SEL_KEY, JSON.stringify({ subIdx: activeSubIdx, nodeId: selectedNodeId }));`n  const sub = currentSub();"
    if (-not $tsc.Contains($oldRender)) { throw "main.ts renderAll block not found" }
    $tsc = $tsc.Replace($oldRender, $newRender)

    [IO.File]::WriteAllText($mainTs, $tsc)
    Write-Host "PATCHED main.ts (selection memory)" -ForegroundColor Yellow
}

Write-Host "`nDONE." -ForegroundColor Cyan