import { invoke } from "@tauri-apps/api/core";

interface ServerNode {
  id: string;
  name: string;
  address: string;
  port: number;
  display_proto: string;
  raw_xray_json?: Record<string, unknown> | null;
  raw_uri?: string | null;
  ping_ms?: number | null;
}

interface Subscription {
  id: string;
  title: string;
  url: string;
  used_bytes: number;
  total_bytes: number;
  traffic_label: string;
  usage_percent: number;
  expires: string;
  announce: string;
  servers: ServerNode[];
}

const STORAGE_KEY = "gog_net01_subscriptions_v1";
const HWID_KEY = "gog_net01_hwid_v1";
const TS_KEY_STORAGE = "gog_net01_ts_auth_key_v1";

function getDeviceHwid(): string {
  let id = localStorage.getItem(HWID_KEY);
  if (!id) {
    id = "gog-" + Math.random().toString(36).substring(2, 10) + Date.now().toString(36);
    localStorage.setItem(HWID_KEY, id);
  }
  return id;
}

function getSavedTsKey(): string {
  return localStorage.getItem(TS_KEY_STORAGE) || "";
}

function saveTsKey(key: string) {
  localStorage.setItem(TS_KEY_STORAGE, key.trim());
}

function loadSavedSubscriptions(): Subscription[] {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    return raw ? JSON.parse(raw) : [];
  } catch {
    return [];
  }
}

function saveSubscriptions() {
  localStorage.setItem(STORAGE_KEY, JSON.stringify(subscriptions));
}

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

let isConnected = false;
let tsOverVpn = true;
let ruDirect = true;
let timerSec = 0;
let timerHandle: number | null = null;
let lastGeneratedConfig: unknown = null;

const subTabsEl = document.getElementById("sub-tabs")!;
const nodeListEl = document.getElementById("node-list")!;
const engageBtn = document.getElementById("btn-engage")!;
const engageLabel = document.getElementById("engage-label")!;
const engageTimer = document.getElementById("engage-timer")!;
const engageNodeName = document.getElementById("engage-node-name")!;
const coreStateLabel = document.getElementById("core-state-label")!;
const protoHeader = document.getElementById("active-proto-header")!;
const importDrawer = document.getElementById("import-drawer")!;
const importInput = document.getElementById("import-url-input") as HTMLInputElement;
const importSubmitBtn = document.getElementById("import-submit-btn")!;
const tsKeyDrawer = document.getElementById("tskey-drawer")!;
const tsKeyInput = document.getElementById("tskey-input") as HTMLInputElement;

document.getElementById("tskey-save-btn")!.onclick = () => {
  saveTsKey(tsKeyInput.value);
  tsKeyDrawer.classList.remove("open");
  renderAll();
};

function applyConnectionUiState(active: boolean) {
  isConnected = active;
  if (active) {
    engageBtn.classList.add("active");
    engageLabel.textContent = "[ ENGAGED // ONLINE ]";
    coreStateLabel.textContent = "ACTIVE";
    coreStateLabel.style.color = "#e53d3d";
    if (!timerHandle) {
      timerHandle = window.setInterval(() => {
        timerSec++;
        const h = String(Math.floor(timerSec / 3600)).padStart(2, "0");
        const m = String(Math.floor((timerSec % 3600) / 60)).padStart(2, "0");
        const s = String(timerSec % 60).padStart(2, "0");
        engageTimer.textContent = `${h}:${m}:${s}`;
      }, 1000);
    }
  } else {
    engageBtn.classList.remove("active");
    engageLabel.textContent = "[ DISCONNECTED ]";
    coreStateLabel.textContent = "STANDBY";
    coreStateLabel.style.color = "#ededf0";
    if (timerHandle) {
      clearInterval(timerHandle);
      timerHandle = null;
    }
    timerSec = 0;
    engageTimer.textContent = "00:00:00";
  }
}

async function syncNativeVpnStatus() {
  try {
    const running = await invoke<boolean>("get_vpn_status");
    if (running !== isConnected) {
      applyConnectionUiState(running);
    }
  } catch {
    // ignore on desktop
  }
  try {
    const raw = await invoke<string>("get_ts_status");
    const st = JSON.parse(raw) as { state: string; ip: string; error: string };
    const label = document.getElementById("ts-ip-label")!;
    let text: string;
    let color = "#ededf0";
    if (st.state === "running" && st.ip) {
      text = st.ip;
      color = "#7ddb8a";
    } else if (st.state === "warmup") {
      text = "WARMING...";
      color = "#e5b93d";
    } else if (st.state === "login") {
      text = "LOGIN...";
      color = "#e5b93d";
    } else if (st.state === "starting") {
      text = "STARTING...";
      color = "#e5b93d";
    } else if (st.state === "error") {
      text = "TS ERROR";
      color = "#e53d3d";
    } else {
      text = st.state.toUpperCase();
    }
    label.textContent = text;
    label.style.color = color;
    label.title = st.error || "";
  } catch {
    // ignore on desktop
  }
}

function currentSub(): Subscription | null {
  return subscriptions[activeSubIdx] ?? null;
}

function currentNode(): ServerNode | null {
  const sub = currentSub();
  if (!sub || sub.servers.length === 0) return null;
  return sub.servers.find((s) => s.id === selectedNodeId) || sub.servers[0];
}

function renderAll() {
  localStorage.setItem(LAST_SEL_KEY, JSON.stringify({ subIdx: activeSubIdx, nodeId: selectedNodeId }));
  const sub = currentSub();
  const node = currentNode();

  subTabsEl.innerHTML = "";
  subscriptions.forEach((s, idx) => {
    const btn = document.createElement("button");
    btn.className = `sub-tab ${idx === activeSubIdx ? "active" : ""}`;
    btn.textContent = `[ ${s.title} ]`;
    btn.onclick = () => {
      activeSubIdx = idx;
      selectedNodeId = subscriptions[idx]?.servers[0]?.id ?? null;
      renderAll();
    };
    subTabsEl.appendChild(btn);
  });

  // Кнопка настройки Tailscale Auth Key прямо в верхней панели вкладок
  const tsKeyBtn = document.createElement("button");
  const hasTsKey = getSavedTsKey().length > 0;
  tsKeyBtn.className = `sub-tab ${hasTsKey ? "active" : ""}`;
  tsKeyBtn.textContent = hasTsKey ? "[ TS-KEY: OK ]" : "[ + TS-KEY ]";
  tsKeyBtn.title = "Задать Tailscale Auth Key для подсети 192.168.1.0/24";
  tsKeyBtn.onclick = () => {
    tsKeyDrawer.classList.toggle("open");
    if (tsKeyDrawer.classList.contains("open")) {
      tsKeyInput.value = getSavedTsKey();
      tsKeyInput.focus();
    }
  };
  subTabsEl.appendChild(tsKeyBtn);

  const addBtn = document.createElement("button");
  addBtn.className = "sub-tab sub-tab-add";
  addBtn.textContent = importDrawer.classList.contains("open") ? "×" : "+";
  addBtn.title = "Импортировать ссылку подписки";
  addBtn.onclick = () => {
    importDrawer.classList.toggle("open");
    if (importDrawer.classList.contains("open")) {
      importInput.focus();
    }
    renderAll();
  };
  subTabsEl.appendChild(addBtn);

  const quotaSection = document.getElementById("quota-section")!;
  const syncBtn = document.getElementById("btn-refresh-sub")!;
  const delBtn = document.getElementById("btn-del-sub")!;

  if (sub) {
    quotaSection.style.display = "flex";
    syncBtn.style.display = "inline";
    delBtn.style.display = "inline";
    document.getElementById("quota-text")!.textContent = sub.traffic_label;
    document.getElementById("exp-text")!.textContent = sub.expires;
    document.getElementById("quota-fill")!.style.width = `${sub.usage_percent}%`;
    document.getElementById("sub-announce")!.textContent = sub.announce;
  } else {
    quotaSection.style.display = "none";
    syncBtn.style.display = "none";
    delBtn.style.display = "none";
    document.getElementById("sub-announce")!.textContent =
      "NO SUBSCRIPTION LOADED // CLICK [ + ] TO IMPORT";
  }

  if (node) {
    engageNodeName.textContent = node.name;
    protoHeader.textContent = node.display_proto;
  } else {
    engageNodeName.textContent = "IMPORT SUBSCRIPTION FIRST";
    protoHeader.textContent = "NO SIGNAL";
  }

  document.getElementById("node-count")!.textContent = String(sub?.servers.length ?? 0);
  nodeListEl.innerHTML = "";

  if (!sub || sub.servers.length === 0) {
    nodeListEl.innerHTML = `
      <div class="empty-state">
        <div>[ MATRIX EMPTY ]</div>
        <div>Нажми [ + ] выше и вставь ссылку подписки (Main / Ultra / WhiteList)</div>
      </div>
    `;
    return;
  }

  sub.servers.forEach((srv, i) => {
    const row = document.createElement("div");
    row.className = `node-row ${srv.id === selectedNodeId ? "selected" : ""}`;
    const idxStr = String(i + 1).padStart(2, "0");
    row.innerHTML = `
      <div class="node-left">
        <span class="node-idx">[ ${idxStr} ]</span>
        <div style="min-width:0">
          <div class="node-title">${srv.name}</div>
          <div class="node-proto">${srv.display_proto}</div>
        </div>
      </div>
      <div class="node-ping">${srv.ping_ms != null ? `[ ${srv.ping_ms} MS ]` : "[ -- ]"}</div>
    `;
    row.onclick = () => {
      selectedNodeId = srv.id;
      renderAll();
    };
    nodeListEl.appendChild(row);
  });
}

async function handleImportUrl(url: string) {
  const clean = url.trim();
  if (!clean) return;
  importSubmitBtn.textContent = "[ ... ]";
  importSubmitBtn.setAttribute("disabled", "true");

  try {
    const sub = await invoke<Subscription>("fetch_subscription", {
      url: clean,
      hwid: getDeviceHwid(),
    });
    subscriptions.push(sub);
    activeSubIdx = subscriptions.length - 1;
    selectedNodeId = sub.servers[0]?.id ?? null;
    saveSubscriptions();
    importInput.value = "";
    importDrawer.classList.remove("open");
    renderAll();
  } catch (err) {
    alert("Ошибка импорта: " + err);
  } finally {
    importSubmitBtn.textContent = "[ ADD ]";
    importSubmitBtn.removeAttribute("disabled");
  }
}

importSubmitBtn.onclick = () => handleImportUrl(importInput.value);
importInput.onkeydown = (e) => {
  if (e.key === "Enter") handleImportUrl(importInput.value);
};

document.getElementById("btn-refresh-sub")!.onclick = async () => {
  const sub = currentSub();
  if (!sub || !sub.url) return;
  const syncEl = document.getElementById("btn-refresh-sub")!;
  syncEl.textContent = "[ ... ]";
  try {
    const updated = await invoke<Subscription>("fetch_subscription", {
      url: sub.url,
      hwid: getDeviceHwid(),
    });
    updated.id = sub.id;
    subscriptions[activeSubIdx] = updated;
    if (!updated.servers.some((s) => s.id === selectedNodeId)) {
      selectedNodeId = updated.servers[0]?.id ?? null;
    }
    saveSubscriptions();
    renderAll();
  } catch (err) {
    alert("Ошибка обновления: " + err);
  } finally {
    syncEl.textContent = "[ SYNC ]";
  }
};

document.getElementById("btn-del-sub")!.onclick = () => {
  if (subscriptions.length === 0) return;
  subscriptions.splice(activeSubIdx, 1);
  activeSubIdx = Math.max(0, activeSubIdx - 1);
  selectedNodeId = subscriptions[activeSubIdx]?.servers[0]?.id ?? null;
  saveSubscriptions();
  renderAll();
};

document.getElementById("btn-ts-wl")!.onclick = (e) => {
  tsOverVpn = !tsOverVpn;
  (e.currentTarget as HTMLElement).classList.toggle("active", tsOverVpn);
  (e.currentTarget as HTMLElement).textContent = tsOverVpn
    ? "[ TS // WL ]"
    : "[ TS // P2P ]";
};

document.getElementById("btn-ru-direct")!.onclick = (e) => {
  ruDirect = !ruDirect;
  (e.currentTarget as HTMLElement).classList.toggle("active", ruDirect);
  (e.currentTarget as HTMLElement).textContent = ruDirect
    ? "[ GEO // RU ]"
    : "[ GEO // ALL ]";
};

engageBtn.onclick = async () => {
  const node = currentNode();
  if (!node) {
    importDrawer.classList.add("open");
    importInput.focus();
    renderAll();
    return;
  }

  if (!isConnected) {
    lastGeneratedConfig = await invoke("build_combined_config", {
      node,
      tailscaleOverVpn: tsOverVpn,
      ruDirect,
      tsSubnets: ["192.168.1.0/24"],
    });
    const savedKey = getSavedTsKey();
    await invoke("start_vpn", {
      configJson: JSON.stringify(lastGeneratedConfig),
      tsAuthKey: savedKey.length > 0 ? savedKey : null,
    });
    applyConnectionUiState(true);
  } else {
    await invoke("stop_vpn");
    applyConnectionUiState(false);
  }
};

document.getElementById("btn-lockdown")!.onclick = async () => {
  try {
    await invoke("open_lockdown_settings");
    alert(
      "В настройках VPN включи:\n" +
      "1) Always-on VPN (Постоянный VPN) для tailhapp\n" +
      "2) Block connections without VPN (Блокировать подключения без VPN)\n\n" +
      "Это системный kill-switch: при падении приложения трафик никуда не пойдёт."
    );
  } catch (err) {
    alert("Не удалось открыть настройки: " + err);
  }
};

document.getElementById("btn-ping-all")!.onclick = async () => {
  const sub = currentSub();
  if (!sub) return;
  await Promise.all(
    sub.servers.map(async (srv) => {
      srv.ping_ms = await invoke<number | null>("ping_server", {
        address: srv.address,
        port: srv.port,
      });
    })
  );
  saveSubscriptions();
  renderAll();
};

document.getElementById("btn-inspect-json")!.onclick = () => {
  if (!lastGeneratedConfig) {
    alert("Сначала выбери ноду и нажми на центральную кнопку [ DISCONNECTED ].");
    return;
  }
  alert(JSON.stringify(lastGeneratedConfig, null, 2));
};

const canvas = document.getElementById("scope-canvas") as HTMLCanvasElement;
const ctx = canvas.getContext("2d")!;
let phase = 0;

function drawOscilloscope() {
  const rect = canvas.getBoundingClientRect();
  if (canvas.width !== rect.width || canvas.height !== rect.height) {
    canvas.width = rect.width;
    canvas.height = rect.height;
  }
  ctx.clearRect(0, 0, canvas.width, canvas.height);
  ctx.beginPath();
  ctx.strokeStyle = isConnected ? "#e53d3d" : "#3a3a42";
  ctx.lineWidth = isConnected ? 1.8 : 1.0;

  const midY = canvas.height / 2;
  const amp = isConnected ? 32 : 3;
  const freq = isConnected ? 0.045 : 0.02;

  for (let x = 0; x < canvas.width; x++) {
    const y = midY + Math.sin(x * freq + phase) * amp * Math.sin(x * 0.008);
    if (x === 0) ctx.moveTo(x, y);
    else ctx.lineTo(x, y);
  }
  ctx.stroke();
  phase += isConnected ? 0.12 : 0.02;
  requestAnimationFrame(drawOscilloscope);
}

document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible") {
    syncNativeVpnStatus();
  }
});

renderAll();
drawOscilloscope();
syncNativeVpnStatus();
setInterval(syncNativeVpnStatus, 2500);
