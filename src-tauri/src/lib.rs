use base64::{engine::general_purpose, Engine as _};
use percent_encoding::percent_decode_str;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::{Duration, Instant};
use tokio::net::TcpStream;
use tokio::time::timeout;
use url::Url;

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct ServerNode {
    pub id: String,
    pub name: String,
    pub address: String,
    pub port: u16,
    pub display_proto: String,
    pub raw_xray_json: Option<Value>,
    pub raw_uri: Option<String>,
    pub ping_ms: Option<u32>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct Subscription {
    pub id: String,
    pub title: String,
    pub url: String,
    pub used_bytes: u64,
    pub total_bytes: u64,
    pub traffic_label: String,
    pub usage_percent: f32,
    pub expires: String,
    pub announce: String,
    pub servers: Vec<ServerNode>,
}

fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = KB * 1024.0;
    const GB: f64 = MB * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.1}GB", b / GB)
    } else if b >= MB {
        format!("{:.1}MB", b / MB)
    } else if b >= KB {
        format!("{:.1}KB", b / KB)
    } else {
        format!("{}B", bytes)
    }
}

/// Перевод Unix-timestamp в дату ДД.ММ.ГГГГ без внешних крейтов
fn format_unix_date(ts: u64) -> String {
    let days = (ts / 86400) as i64;
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + if m <= 2 { 1 } else { 0 };
    format!("{:02}.{:02}.{}", d, m, year)
}

fn parse_userinfo_header(header_val: &str) -> (u64, u64, String, f32, String) {
    let mut upload = 0u64;
    let mut download = 0u64;
    let mut total = 0u64;
    let mut expire_ts = 0u64;

    for part in header_val.split(';') {
        let mut kv = part.trim().splitn(2, '=');
        if let (Some(k), Some(v)) = (kv.next(), kv.next()) {
            match k.trim() {
                "upload" => upload = v.trim().parse().unwrap_or(0),
                "download" => download = v.trim().parse().unwrap_or(0),
                "total" => total = v.trim().parse().unwrap_or(0),
                "expire" => expire_ts = v.trim().parse().unwrap_or(0),
                _ => {}
            }
        }
    }

    let used = upload + download;
    let (traffic_label, usage_percent) = if total > 0 {
        let pct = ((used as f64 / total as f64) * 100.0).clamp(0.0, 100.0) as f32;
        (format!("{}/{}", format_bytes(used), format_bytes(total)), pct)
    } else {
        (format!("{}/∞", format_bytes(used)), 100.0)
    };

    let expires = if expire_ts > 0 {
        format_unix_date(expire_ts)
    } else {
        "UNLIMITED".to_string()
    };

    (used, total, traffic_label, usage_percent, expires)
}

fn parse_xray_json_node(obj: &Value, idx: usize) -> Option<ServerNode> {
    let name = obj
        .get("remarks")
        .or_else(|| obj.get("ps"))
        .and_then(|v| v.as_str())
        .unwrap_or("JSON Node")
        .to_string();

    let outbounds = obj.get("outbounds")?.as_array()?;
    let primary_out = outbounds.first()?;
    let proto = primary_out
        .get("protocol")
        .and_then(|v| v.as_str())
        .unwrap_or("vless")
        .to_uppercase();

    let mut address = "127.0.0.1".to_string();
    let mut port = 443u16;
    if let Some(settings) = primary_out.get("settings") {
        if let Some(vnext) = settings.get("vnext").and_then(|v| v.as_array()).and_then(|a| a.first()) {
            address = vnext.get("address").and_then(|v| v.as_str()).unwrap_or("127.0.0.1").to_string();
            port = vnext.get("port").and_then(|v| v.as_u64()).unwrap_or(443) as u16;
        } else if let Some(srv) = settings.get("servers").and_then(|v| v.as_array()).and_then(|a| a.first()) {
            address = srv.get("address").and_then(|v| v.as_str()).unwrap_or("127.0.0.1").to_string();
            port = srv.get("port").and_then(|v| v.as_u64()).unwrap_or(443) as u16;
        }
    }

    let stream = primary_out.get("streamSettings");
    let net = stream
        .and_then(|s| s.get("network"))
        .and_then(|v| v.as_str())
        .unwrap_or("tcp")
        .to_uppercase();
    let sec = stream
        .and_then(|s| s.get("security"))
        .and_then(|v| v.as_str())
        .unwrap_or("none")
        .to_uppercase();

    let display_proto = format!("{} / {} / {} | JSON", proto, net, sec);

    Some(ServerNode {
        id: format!("json_{}_{}", idx, address),
        name,
        address,
        port,
        display_proto,
        raw_xray_json: Some(obj.clone()),
        raw_uri: None,
        ping_ms: None,
    })
}

fn parse_uri_node(uri: &str, idx: usize) -> Option<ServerNode> {
    let trimmed = uri.trim();
    let parsed = Url::parse(trimmed).ok()?;
    let scheme = parsed.scheme().to_lowercase();
    if !matches!(scheme.as_str(), "vless" | "hysteria2" | "hy2" | "trojan" | "ss") {
        return None;
    }

    let address = parsed.host_str()?.to_string();
    let port = parsed.port().unwrap_or(443);
    let raw_name = parsed.fragment().unwrap_or("Node");
    let name = percent_decode_str(raw_name).decode_utf8_lossy().to_string();

    let params: HashMap<String, String> = parsed
        .query_pairs()
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();

    let display_proto = if scheme == "vless" || scheme == "trojan" {
        let net = params.get("type").cloned().unwrap_or_else(|| "tcp".to_string()).to_uppercase();
        let sec = params.get("security").cloned().unwrap_or_else(|| "none".to_string()).to_uppercase();
        format!("{} / {} / {}", scheme.to_uppercase(), net, sec)
    } else if scheme == "hysteria2" || scheme == "hy2" {
        "HYSTERIA2 / UDP / TLS".to_string()
    } else {
        "SHADOWSOCKS / TCP".to_string()
    };

    Some(ServerNode {
        id: format!("uri_{}_{}", idx, address),
        name,
        address,
        port,
        display_proto,
        raw_xray_json: None,
        raw_uri: Some(trimmed.to_string()),
        ping_ms: None,
    })
}

/// Конвертация ссылки vless:// в полный outbound-объект для Xray
fn vless_uri_to_outbound(uri: &str) -> Value {
    let parsed = match Url::parse(uri) {
        Ok(u) => u,
        Err(_) => return json!({ "tag": "proxy", "protocol": "freedom" }),
    };

    let uuid = parsed.username().to_string();
    let address = parsed.host_str().unwrap_or("127.0.0.1").to_string();
    let port = parsed.port().unwrap_or(443);

    let params: HashMap<String, String> = parsed
        .query_pairs()
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();

    let network = params.get("type").cloned().unwrap_or_else(|| "tcp".to_string());
    let security = params.get("security").cloned().unwrap_or_else(|| "none".to_string());
    let sni = params.get("sni").cloned().unwrap_or_else(|| address.clone());
    let fp = params.get("fp").cloned().unwrap_or_else(|| "chrome".to_string());
    let flow = params.get("flow").cloned().unwrap_or_default();

    let mut stream = json!({
        "network": network,
        "security": security
    });

    if security == "tls" {
        stream["tlsSettings"] = json!({
            "serverName": sni,
            "fingerprint": fp
        });
    } else if security == "reality" {
        stream["realitySettings"] = json!({
            "serverName": sni,
            "fingerprint": fp,
            "publicKey": params.get("pbk").cloned().unwrap_or_default(),
            "shortId": params.get("sid").cloned().unwrap_or_default(),
            "spiderX": params.get("spx").cloned().unwrap_or_else(|| "/".to_string())
        });
    }

    match network.as_str() {
        "xhttp" | "splithttp" => {
            stream["xhttpSettings"] = json!({
                "path": params.get("path").cloned().unwrap_or_else(|| "/".to_string()),
                "host": params.get("host").cloned().unwrap_or_default(),
                "mode": params.get("mode").cloned().unwrap_or_else(|| "auto".to_string())
            });
        }
        "ws" => {
            stream["wsSettings"] = json!({
                "path": params.get("path").cloned().unwrap_or_else(|| "/".to_string()),
                "headers": {
                    "Host": params.get("host").cloned().unwrap_or_default()
                }
            });
        }
        "grpc" => {
            stream["grpcSettings"] = json!({
                "serviceName": params.get("serviceName").cloned().unwrap_or_default()
            });
        }
        _ => {}
    }

    let mut user_obj = json!({
        "id": uuid,
        "encryption": params.get("encryption").cloned().unwrap_or_else(|| "none".to_string())
    });
    if !flow.is_empty() {
        user_obj["flow"] = json!(flow);
    }

    json!({
        "tag": "proxy",
        "protocol": "vless",
        "settings": {
            "vnext": [{
                "address": address,
                "port": port,
                "users": [user_obj]
            }]
        },
        "streamSettings": stream
    })
}

#[tauri::command]
async fn fetch_subscription(url: String, hwid: String) -> Result<Subscription, String> {
    let clean_url = url.trim().to_string();

    // Поддержка прямого импорта одиночной ссылки vless:// / hy2://
    if !clean_url.starts_with("http://") && !clean_url.starts_with("https://") {
        if let Some(node) = parse_uri_node(&clean_url, 0) {
            return Ok(Subscription {
                id: format!("sub_{}", Instant::now().elapsed().as_nanos()),
                title: node.name.clone(),
                url: clean_url,
                used_bytes: 0,
                total_bytes: 0,
                traffic_label: "DIRECT URI".to_string(),
                usage_percent: 100.0,
                expires: "MANUAL".to_string(),
                announce: "SINGLE NODE IMPORTED".to_string(),
                servers: vec![node],
            });
        }
        return Err("Неподдерживаемый формат ссылки".to_string());
    }

    let os_name = if cfg!(target_os = "android") { "Android" } else { "Windows" };

    let client = reqwest::Client::builder()
        .user_agent("Happ/2.4.0")
        .timeout(Duration::from_secs(12))
        .build()
        .map_err(|e| e.to_string())?;

    let resp = client
        .get(&clean_url)
        .header("x-hwid", &hwid)
        .header("x-device-os", os_name)
        .header("x-ver-os", "15")
        .header("x-device-model", "GOG-NET-01")
        .send()
        .await
        .map_err(|e| format!("Ошибка сети: {}", e))?;

    if !resp.status().is_success() {
        return Err(format!("Сервер вернул статус {}", resp.status()));
    }

    let headers = resp.headers().clone();

    let decode_header = |key: &str, fallback: &str| -> String {
        headers
            .get(key)
            .and_then(|v| v.to_str().ok())
            .map(|s| {
                if let Some(b64) = s.strip_prefix("base64:") {
                    general_purpose::STANDARD
                        .decode(b64.trim())
                        .ok()
                        .and_then(|b| String::from_utf8(b).ok())
                        .unwrap_or_else(|| fallback.to_string())
                } else {
                    percent_decode_str(s).decode_utf8_lossy().to_string()
                }
            })
            .unwrap_or_else(|| fallback.to_string())
    };

    let fallback_title = Url::parse(&clean_url)
        .ok()
        .and_then(|u| u.host_str().map(|h| h.to_string()))
        .unwrap_or_else(|| "Subscription".to_string());

    let title = decode_header("profile-title", &fallback_title);
    let announce = decode_header("announce", "SUBSCRIPTION SYNCED // TAILSCALE BRIDGE READY");

    let (used_bytes, total_bytes, traffic_label, usage_percent, expires) = headers
        .get("subscription-userinfo")
        .and_then(|v| v.to_str().ok())
        .map(parse_userinfo_header)
        .unwrap_or((0, 0, "0B/∞".to_string(), 100.0, "ACTIVE".to_string()));

    let body = resp.text().await.map_err(|e| e.to_string())?;
    let trimmed = body.trim();

    let mut servers = Vec::new();
    if trimmed.starts_with('[') || trimmed.starts_with('{') {
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            if let Some(arr) = val.as_array() {
                for (i, item) in arr.iter().enumerate() {
                    if let Some(node) = parse_xray_json_node(item, i) {
                        servers.push(node);
                    }
                }
            } else if let Some(node) = parse_xray_json_node(&val, 0) {
                servers.push(node);
            }
        }
    } else {
        // Пробуем стандартный и URL-safe Base64
        let decoded_bytes = general_purpose::STANDARD
            .decode(trimmed)
            .or_else(|_| general_purpose::URL_SAFE.decode(trimmed))
            .unwrap_or_else(|_| trimmed.as_bytes().to_vec());
        let decoded_str = String::from_utf8_lossy(&decoded_bytes);
        let inner = decoded_str.trim();

        if inner.starts_with('[') || inner.starts_with('{') {
            if let Ok(val) = serde_json::from_str::<Value>(inner) {
                if let Some(arr) = val.as_array() {
                    for (i, item) in arr.iter().enumerate() {
                        if let Some(node) = parse_xray_json_node(item, i) {
                            servers.push(node);
                        }
                    }
                }
            }
        } else {
            for (i, line) in inner.lines().enumerate() {
                if let Some(node) = parse_uri_node(line, i) {
                    servers.push(node);
                }
            }
        }
    }

    if servers.is_empty() {
        return Err("Подписка загружена, но список серверов пуст или зашифрован".to_string());
    }

    Ok(Subscription {
        id: format!("sub_{}", Instant::now().elapsed().as_nanos()),
        title,
        url: clean_url,
        used_bytes,
        total_bytes,
        traffic_label,
        usage_percent,
        expires,
        announce,
        servers,
    })
}

#[tauri::command]
async fn ping_server(address: String, port: u16) -> Option<u32> {
    let target = format!("{}:{}", address, port);
    let start = Instant::now();
    match timeout(Duration::from_millis(2200), TcpStream::connect(&target)).await {
        Ok(Ok(_)) => Some(start.elapsed().as_millis() as u32),
        _ => None,
    }
}

#[tauri::command]
fn build_combined_config(
    node: ServerNode,
    tailscale_over_vpn: bool,
    ru_direct: bool,
    ts_subnets: Option<Vec<String>>,
) -> Value {
    let mut config = if let Some(raw_json) = node.raw_xray_json {
        raw_json
    } else if let Some(uri) = node.raw_uri {
        json!({
            "log": { "loglevel": "warning" },
            "inbounds": [],
            "outbounds": [vless_uri_to_outbound(&uri)],
            "routing": { "domainStrategy": "IPIfNonMatch", "rules": [] }
        })
    } else {
        json!({
            "log": { "loglevel": "warning" },
            "inbounds": [],
            "outbounds": [{ "tag": "proxy", "protocol": "freedom" }],
            "routing": { "domainStrategy": "IPIfNonMatch", "rules": [] }
        })
    };

    let primary_proxy_tag = config["outbounds"]
        .as_array()
        .and_then(|a| a.first())
        .and_then(|o| o.get("tag"))
        .and_then(|t| t.as_str())
        .unwrap_or("proxy")
        .to_string();

    // === DNS: главный фикс. UDP через SOCKS не ходит, поэтому:
    // - весь UDP:53 из tun перехватывается dns-out и обслуживается DNS-модулем Xray;
    // - MagicDNS для ts.net спрашиваем ПО TCP (tsnet поддерживает DNS over TCP);
    // - остальное — через 1.1.1.1 (UDP уйдёт в vless-прокси, он UDP умеет).
    config["dns"] = json!({
        "servers": [
            { "address": "tcp://100.100.100.100", "domains": ["domain:ts.net"], "skipFallback": true },
            "1.1.1.1"
        ],
        "queryStrategy": "UseIPv4"
    });

    if config.get("inbounds").and_then(|v| v.as_array()).is_none() {
        config["inbounds"] = json!([]);
    }
    config["inbounds"].as_array_mut().unwrap().push(json!({
        "tag": "ts-bootstrap-in",
        "listen": "127.0.0.1",
        "port": 10808,
        "protocol": "socks",
        "settings": { "udp": true }
    }));

    if let Some(outbounds) = config["outbounds"].as_array_mut() {
        outbounds.push(json!({ "tag": "dns-out", "protocol": "dns" }));
        outbounds.push(json!({
            "tag": "tailscale-net",
            "protocol": "socks",
            "settings": { "servers": [{ "address": "127.0.0.1", "port": 1055 }] }
        }));
        outbounds.push(json!({
            "tag": "direct-out",
            "protocol": "freedom",
            "settings": { "domainStrategy": "UseIP" } // резолв через DNS Xray, а не системный (на Android он ломается)
        }));
    }

    let mut ts_ips = vec!["100.64.0.0/10".to_string(), "fd7a:115c:a1e0::/48".to_string()];
    match ts_subnets {
        Some(list) if !list.is_empty() => ts_ips.extend(list),
        _ => ts_ips.push("192.168.1.0/24".to_string()),
    }

    let mut custom_rules = vec![
        // 1) перехват DNS из tun (самый первый!)
        json!({ "type": "field", "inboundTag": ["tun-driver"], "port": 53, "network": "udp", "outboundTag": "dns-out" }),
        // 2) бутстрап tsnet
        json!({ "type": "field", "inboundTag": ["ts-bootstrap-in"],
                "outboundTag": if tailscale_over_vpn { &primary_proxy_tag } else { "direct-out" } }),
        // 3) Tailscale + домашние подсети (до ru-direct, чтобы 192.168.0.0/16 не перехватил)
        json!({ "type": "field", "ip": ts_ips, "outboundTag": "tailscale-net" }),
        json!({ "type": "field", "domain": ["domain:ts.net"], "outboundTag": "tailscale-net" }),
    ];

    if ru_direct {
        custom_rules.push(json!({
            "type": "field",
            "domain": ["domain:ru", "domain:su", "domain:xn--p1ai", "domain:yandex.net", "domain:yandex.com",
                       "domain:vk.com", "domain:userapi.com", "domain:vk-cdn.net", "domain:mail.ru",
                       "domain:sberbank.ru", "domain:tbank.ru", "domain:gosuslugi.ru", "regexp:.*\\.ru$"],
            "outboundTag": "direct-out"
        }));
        custom_rules.push(json!({
            "type": "field",
            "ip": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8"],
            "outboundTag": "direct-out"
        }));
    }

    if config.get("routing").is_none() {
        config["routing"] = json!({ "domainStrategy": "IPIfNonMatch", "rules": [] });
    }
    if let Some(rules) = config["routing"]["rules"].as_array_mut() {
        let mut merged = custom_rules;
        merged.append(rules);
        *rules = merged;
    }
    config
}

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
            get_ts_status,
            open_lockdown_settings
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}

#[tauri::command]
fn open_lockdown_settings() -> Result<(), String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| e.to_string())?;
        let mut env = vm.attach_current_thread().map_err(|e| e.to_string())?;
        let context_obj = std::mem::ManuallyDrop::new(unsafe {
            jni::objects::JObject::from_raw(ctx.context().cast())
        });
        let class = env
            .find_class("com/gogik/tailhapp/MainActivity")
            .map_err(|e| e.to_string())?;
        env.call_static_method(
            &class,
            "openLockdownSettingsFromRust",
            "(Landroid/content/Context;)V",
            &[jni::objects::JValue::Object(&*context_obj)],
        )
        .map_err(|e| {
            let _ = env.exception_clear();
            e.to_string()
        })?;
    }
    Ok(())
}
