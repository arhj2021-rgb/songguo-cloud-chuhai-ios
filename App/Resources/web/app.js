(function () {
  "use strict";

  const $ = (id) => document.getElementById(id);

  function bridgeApi(method) {
    const api = window.pywebview && window.pywebview.api;
    if (!api || typeof api[method] !== "function") {
      return Promise.reject(new Error("后端未就绪"));
    }
    const args = Array.prototype.slice.call(arguments, 1);
    return api[method].apply(api, args);
  }

  function waitForBridge() {
    return new Promise((resolve) => {
      let done = false;
      const finish = (ok) => { if (!done) { done = true; resolve(ok); } };
      const ready = () => !!(window.pywebview && window.pywebview.api &&
        typeof window.pywebview.api.bootstrap === "function");
      if (ready()) { finish(true); return; }
      window.addEventListener("pywebviewready", () => { if (ready()) finish(true); });
      const timer = setInterval(() => {
        if (ready()) { clearInterval(timer); finish(true); }
      }, 100);
      setTimeout(() => { clearInterval(timer); finish(ready()); }, 12000);
    });
  }

  const ui = {
    ready: false,
    parsing: false,
    connecting: false,
    switching: false,
    trafficBusy: false,
    paused: false,
    maximized: false,
    toastTimer: null,
    parseHintTimer: null,
    image: null, // { dataUrl, name }
    currentFileMode: "image",
    scanning: false,
    tested: false,
    latencyBusy: false,
    latencyTimer: null,
    latencyLast: 0,
    nodeSheetOpen: false,
    nodeSwitching: false,
    nodeFilter: "all",
    history: [],
    historyOpen: false,
    historyBusyId: "",
    historyClearArmed: false,
    historyClearTimer: null,
    countries: window.SG_COUNTRIES || {}
  };

  const state = {
    page: "home",
    mode: "smart",
    connected: false,
    selectedInfo: {},
    nodes: [],
    total: 0,
    reachable: 0,
    keepAlive: false,
    coreRunning: false,
    externalMode: false
  };

  const LATENCY_REFRESH_MS = 60000;

  function modeLabel(mode) {
    return mode === "global" ? "全局上网" : "智能上网";
  }

  function toast(text, ms) {
    const el = $("toast");
    if (!el) return;
    el.textContent = text;
    el.classList.add("show");
    if (ui.toastTimer) clearTimeout(ui.toastTimer);
    ui.toastTimer = setTimeout(() => el.classList.remove("show"), ms || 2200);
  }

  function showHomeError(text) {
    const el = $("home-error");
    if (!el) return;
    if (!text) { el.hidden = true; el.textContent = ""; return; }
    el.textContent = text;
    el.hidden = false;
  }

  function hideHomeError() { showHomeError(""); }

  function showPanelError(text) {
    const el = $("panel-error");
    if (!el) return;
    if (!text) { el.hidden = true; el.textContent = ""; return; }
    el.textContent = text;
    el.hidden = false;
  }

  function hidePanelError() { showPanelError(""); }

  function formatSpeed(bytesPerSec) {
    const value = Math.max(0, Number(bytesPerSec) || 0);
    if (value < 1024) return Math.round(value) + " B/s";
    if (value < 1024 * 1024) return (value / 1024).toFixed(1) + " KB/s";
    return (value / 1024 / 1024).toFixed(2) + " MB/s";
  }

  function resetSpeeds() {
    $("val-down").textContent = "0 B/s";
    $("val-up").textContent = "0 B/s";
  }

  function applyCoreState(res) {
    if (!res) return;
    state.mode = res.mode === "global" ? "global" : "smart";
    state.connected = !!res.connected;
    state.selectedInfo = res.selected_info || state.selectedInfo || {};
    if (Array.isArray(res.nodes)) state.nodes = res.nodes;
    if (typeof res.total === "number") state.total = res.total;
    if (typeof res.reachable === "number") { state.reachable = res.reachable; ui.tested = true; }
    if (typeof res.keep_alive === "boolean") state.keepAlive = res.keep_alive;
    if (typeof res.core_running === "boolean") state.coreRunning = res.core_running;
    if (typeof res.external_mode === "boolean") state.externalMode = res.external_mode;
  }

  // ------------------------------------------------------------------ 图片与文件
  function setImage(dataUrl, name) {
    ui.image = { dataUrl: dataUrl, name: name || "图片" };
    $("image-thumb").src = dataUrl;
    $("image-name").textContent = name || "图片";
    $("image-chip").hidden = false;
    $("input-shell").classList.add("has-image");
    hideHomeError();
  }

  function clearImage() {
    ui.image = null;
    $("image-chip").hidden = true;
    $("image-thumb").removeAttribute("src");
    $("input-shell").classList.remove("has-image");
  }

  function readAsDataURL(file) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result || ""));
      reader.onerror = () => reject(new Error("读取图片失败，请重新选择"));
      reader.readAsDataURL(file);
    });
  }

  function loadImageElement(file) {
    return new Promise((resolve, reject) => {
      const url = URL.createObjectURL(file);
      const img = new Image();
      img.onload = () => { URL.revokeObjectURL(url); resolve(img); };
      img.onerror = () => { URL.revokeObjectURL(url); reject(new Error("图片无法识别，请换一张图片")); };
      img.src = url;
    });
  }

  async function prepareImageFile(file) {
    if (file.size > 20 * 1024 * 1024) {
      throw new Error("图片过大（最大 20MB），请压缩后再导入");
    }
    const original = await readAsDataURL(file);
    // 小图保持原图（二维码/文字更清晰）；大图先本地压缩，弱网上传更快、成功率更高
    if (file.size <= 1.2 * 1024 * 1024) {
      return { dataUrl: original, name: file.name || "图片" };
    }
    try {
      const img = await loadImageElement(file);
      const maxSide = 2200;
      const w = img.naturalWidth || img.width;
      const h = img.naturalHeight || img.height;
      const scale = Math.min(1, maxSide / Math.max(w, h));
      const cw = Math.max(1, Math.round(w * scale));
      const ch = Math.max(1, Math.round(h * scale));
      const canvas = document.createElement("canvas");
      canvas.width = cw;
      canvas.height = ch;
      const ctx = canvas.getContext("2d");
      if (!ctx) return { dataUrl: original, name: file.name || "图片" };
      ctx.fillStyle = "#ffffff";
      ctx.fillRect(0, 0, cw, ch);
      ctx.drawImage(img, 0, 0, cw, ch);
      let quality = 0.9;
      let dataUrl = canvas.toDataURL("image/jpeg", quality);
      // 压到 10MB 以内，仍过大就继续降质量/尺寸
      while (dataUrl.length > 9.5 * 1024 * 1024 && quality > 0.55) {
        quality -= 0.1;
        dataUrl = canvas.toDataURL("image/jpeg", quality);
      }
      if (dataUrl.length < original.length) {
        const base = (file.name || "图片").replace(/\.[^.]+$/, "");
        return { dataUrl: dataUrl, name: base + ".jpg" };
      }
    } catch (err) { /* 压缩失败时保留原图 */ }
    return { dataUrl: original, name: file.name || "图片" };
  }

  async function handleImageFile(file, label) {
    if (!file) return;
    try {
      const prepared = await prepareImageFile(file);
      setImage(prepared.dataUrl, label || prepared.name || "图片");
      toast("已导入图片：" + (label || prepared.name || "图片"));
    } catch (err) {
      showHomeError((err && err.message) || "读取图片失败，请重新选择");
    }
  }

  function handleTextFile(file) {
    if (!file) return;
    if (file.size > 5 * 1024 * 1024) {
      showHomeError("文件过大（最大 5MB），请检查内容");
      return;
    }
    const reader = new FileReader();
    reader.onload = () => {
      const text = String(reader.result || "");
      $("input-text").value = text;
      hideHomeError();
      toast("已打开：" + (file.name || "文件"));
      $("input-text").focus();
    };
    reader.onerror = () => showHomeError("读取文件失败，请重新选择");
    reader.readAsText(file, "utf-8");
  }

  function handleAnyFile(file, forceImage) {
    if (!file) return;
    const isImage = forceImage || (file.type && file.type.indexOf("image/") === 0) ||
      /\.(png|jpe?g|webp|bmp|gif)$/i.test(file.name || "");
    if (isImage) handleImageFile(file, "");
    else handleTextFile(file);
  }

  function openFilePicker(mode) {
    ui.currentFileMode = mode || "image";
    const el = $(mode === "image" ? "file-image" : mode === "qr" ? "file-qr" : "file-open");
    if (el) { el.value = ""; el.click(); }
  }

  // ------------------------------------------------------------------ 扫码（安卓直接调用摄像头）
  function applyQrText(text) {
    const value = String(text || "").trim();
    if (!value) {
      showHomeError("二维码内容为空，请换一个二维码");
      return false;
    }
    $("input-text").value = value;
    clearImage();
    hideHomeError();
    toast("已识别二维码");
    $("input-text").focus();
    return true;
  }

  async function startAndroidScan() {
    if (ui.parsing || ui.scanning) return;
    ui.scanning = true;
    try {
      const res = await bridgeApi("scan_qr");
      if (res && res.ok) {
        applyQrText(res.text);
      } else if (res && res.error && res.error.indexOf("取消") < 0) {
        showHomeError(res.error);
      }
    } catch (err) {
      showHomeError("打开摄像头失败，请重试");
    } finally {
      ui.scanning = false;
    }
  }

  // ------------------------------------------------------------------ 页面切换
  function setPage(page, animate) {
    state.page = page;
    const home = $("page-home");
    const panel = $("page-panel");
    home.classList.toggle("active", page === "home");
    panel.classList.toggle("active", page === "panel");
    if (page === "panel" && animate) {
      panel.classList.remove("droplet-enter");
      void panel.offsetWidth;
      panel.classList.add("droplet-enter");
      setTimeout(() => panel.classList.remove("droplet-enter"), 1150);
    } else if (page === "home") {
      panel.classList.remove("droplet-enter");
    }
    bridgeApi("set_page", page).catch(() => {});
  }

  // ------------------------------------------------------------------ 第二页渲染

  // ------------------------------------------------------------------ 历史记录
  function formatHistoryTime(ms) {
    let t = Number(ms) || 0;
    if (t > 0 && t < 1000000000000) t *= 1000;
    if (!t) return "刚刚";
    const d = new Date(t);
    const now = new Date();
    const pad = (n) => String(n).padStart(2, "0");
    const hm = pad(d.getHours()) + ":" + pad(d.getMinutes());
    const sameDay = d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth() && d.getDate() === now.getDate();
    if (sameDay) return "今天 " + hm;
    const y = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1);
    if (d.getFullYear() === y.getFullYear() && d.getMonth() === y.getMonth() && d.getDate() === y.getDate()) return "昨天 " + hm;
    if (d.getFullYear() === now.getFullYear()) return pad(d.getMonth() + 1) + "-" + pad(d.getDate()) + " " + hm;
    return d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate());
  }

  function updateHistoryBadge() {
    const badge = $("history-badge");
    if (!badge) return;
    const n = Array.isArray(ui.history) ? ui.history.length : 0;
    badge.hidden = n <= 0;
    badge.textContent = n > 99 ? "99+" : String(n);
  }

  function setHistoryError(text) {
    const el = $("history-error");
    if (!el) return;
    if (!text) { el.hidden = true; el.textContent = ""; return; }
    el.textContent = text;
    el.hidden = false;
  }

  function renderHistory() {
    const list = $("history-list");
    if (!list) return;
    list.innerHTML = "";
    const items = Array.isArray(ui.history) ? ui.history : [];
    const countLabel = $("history-count-label");
    if (countLabel) countLabel.textContent = items.length + " 条";
    const empty = $("history-empty");
    if (empty) empty.hidden = items.length > 0;
    list.hidden = items.length === 0;
    const clearBtn = $("history-clear");
    if (clearBtn) {
      clearBtn.hidden = items.length === 0;
      if (!ui.historyClearArmed) {
        clearBtn.textContent = "清空";
        clearBtn.classList.remove("armed");
      }
    }
    items.forEach((h) => {
      const item = document.createElement("div");
      item.className = "history-item";
      item.dataset.id = String(h.id || "");
      item.setAttribute("role", "button");
      item.setAttribute("tabindex", "0");
      if (ui.historyBusyId && ui.historyBusyId === String(h.id || "")) item.classList.add("busy");

      const flag = document.createElement("span");
      flag.className = "history-flag";
      const cc = String(h.country_code || "").toLowerCase();
      if (/^[a-z]{2}$/.test(cc)) {
        const img = document.createElement("img");
        img.alt = "";
        img.src = "assets/flags/" + cc + ".svg";
        img.onerror = () => { img.remove(); flag.textContent = cc.toUpperCase(); };
        flag.appendChild(img);
      } else {
        flag.textContent = String(h.country_name || "节").slice(0, 1);
      }

      const main = document.createElement("div");
      main.className = "history-main";
      const nameEl = document.createElement("strong");
      nameEl.textContent = String(h.name || "未命名节点");
      const subEl = document.createElement("span");
      const server = h.server ? (String(h.server) + (h.port ? ":" + h.port : "")) : "";
      const type = String(h.type || "").toUpperCase();
      subEl.textContent = [server, type].filter(Boolean).join(" · ") || "节点配置";
      const metaEl = document.createElement("small");
      const modeText = h.mode_label || (h.mode === "global" ? "全局上网" : "智能上网");
      const countText = Number(h.node_count) > 1 ? (" · " + h.node_count + " 个节点") : "";
      metaEl.textContent = formatHistoryTime(h.updated_at) + " · " + modeText + countText;
      main.appendChild(nameEl);
      main.appendChild(subEl);
      main.appendChild(metaEl);

      const go = document.createElement("span");
      go.className = "history-connect";
      go.textContent = (ui.historyBusyId && ui.historyBusyId === String(h.id || "")) ? "连接中" : "连接";

      const del = document.createElement("button");
      del.type = "button";
      del.className = "history-delete";
      del.title = "删除记录";
      del.setAttribute("aria-label", "删除记录");
      del.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7h16M9 7V4.5h6V7M6.5 7l1 12h9l1-12M10 11v5M14 11v5"/></svg>';
      del.addEventListener("click", (e) => { e.stopPropagation(); deleteHistory(h.id); });

      item.appendChild(flag);
      item.appendChild(main);
      item.appendChild(go);
      item.appendChild(del);
      item.addEventListener("click", () => { if (!ui.historyBusyId) connectHistory(h); });
      item.addEventListener("keydown", (e) => {
        if (e.key === "Enter" || e.key === " ") { e.preventDefault(); if (!ui.historyBusyId) connectHistory(h); }
      });
      list.appendChild(item);
    });
  }

  async function loadHistory() {
    if (!ui.ready) return;
    try {
      const res = await bridgeApi("get_history");
      if (res && res.ok && Array.isArray(res.history)) {
        ui.history = res.history;
        updateHistoryBadge();
        if (ui.historyOpen) renderHistory();
      }
    } catch (err) { /* ignore */ }
  }

  function openHistorySheet() {
    if (ui.parsing) return;
    ui.historyOpen = true;
    ui.historyBusyId = "";
    ui.historyClearArmed = false;
    setHistoryError("");
    const sheet = $("history-sheet");
    if (sheet) sheet.hidden = false;
    renderHistory();
    loadHistory().then(() => { if (ui.historyOpen) renderHistory(); });
  }

  function closeHistorySheet() {
    const sheet = $("history-sheet");
    if (sheet) sheet.hidden = true;
    ui.historyOpen = false;
    ui.historyBusyId = "";
    ui.historyClearArmed = false;
    setHistoryError("");
  }

  async function connectHistory(h) {
    if (!h || ui.historyBusyId || ui.parsing || ui.connecting) return;
    const id = String(h.id || "");
    ui.historyBusyId = id;
    setHistoryError("");
    renderHistory();
    try {
      const res = await bridgeApi("connect_history", id);
      if (res && res.ok) {
        applyCoreState(res);
        if (Array.isArray(res.history)) ui.history = res.history;
        ui.historyBusyId = "";
        ui.paused = false;
        ui.tested = true;
        resetSpeeds();
        hidePanelError();
        closeHistorySheet();
        renderPanel();
        setPage("panel", true);
        scheduleLatencyRefresh();
        toast("已连接 · " + ((res.selected_info && res.selected_info.name) || h.name || "节点"));
        loadHistory();
      } else {
        ui.historyBusyId = "";
        let msg = (res && res.error) || "连接失败，请检查节点或网络后重试";
        if (msg.indexOf("连接失败") < 0) msg = "连接失败：" + msg;
        setHistoryError(msg);
        toast("连接失败");
        renderHistory();
      }
    } catch (err) {
      ui.historyBusyId = "";
      setHistoryError("连接失败，请检查网络后重试");
      toast("连接失败");
      renderHistory();
    }
  }

  async function deleteHistory(id) {
    if (ui.historyBusyId) return;
    try {
      const res = await bridgeApi("delete_history", String(id || ""));
      if (res && res.ok && Array.isArray(res.history)) {
        ui.history = res.history;
        updateHistoryBadge();
        renderHistory();
        toast("已删除历史记录");
      }
    } catch (err) {
      toast("删除失败，请稍后重试");
    }
  }

  async function clearHistory() {
    if (ui.historyBusyId) return;
    const btn = $("history-clear");
    if (!ui.historyClearArmed) {
      ui.historyClearArmed = true;
      if (btn) { btn.textContent = "确认清空"; btn.classList.add("armed"); }
      if (ui.historyClearTimer) clearTimeout(ui.historyClearTimer);
      ui.historyClearTimer = setTimeout(() => {
        ui.historyClearArmed = false;
        const b = $("history-clear");
        if (b) { b.textContent = "清空"; b.classList.remove("armed"); }
      }, 3000);
      return;
    }
    ui.historyClearArmed = false;
    if (ui.historyClearTimer) clearTimeout(ui.historyClearTimer);
    try {
      const res = await bridgeApi("clear_history");
      if (res && res.ok && Array.isArray(res.history)) {
        ui.history = res.history;
        updateHistoryBadge();
        renderHistory();
        toast("已清空历史记录");
      }
    } catch (err) {
      toast("清空失败，请稍后重试");
    }
  }

  function renderFlag(code, info) {
    const img = $("country-flag");
    const fallback = $("flag-fallback");
    const c = (code || "").toLowerCase();
    if (!c) {
      img.hidden = true;
      fallback.hidden = false;
      fallback.textContent = "NET";
      return;
    }
    fallback.hidden = true;
    img.hidden = false;
    img.style.visibility = "visible";
    img.onload = () => { fallback.hidden = true; img.hidden = false; };
    img.onerror = () => {
      img.hidden = true;
      fallback.hidden = false;
      fallback.textContent = c.toUpperCase();
    };
    img.src = "assets/flags/" + c + ".svg";
    img.alt = (info && info.country_name) || "国旗";
  }

  function renderMap(code, meta) {
    const pathEl = $("map-path");
    const shadowEl = $("map-shadow");
    const pin = $("node-pin");
    const empty = $("map-empty");
    if (meta && meta.path) {
      pathEl.setAttribute("d", meta.path);
      shadowEl.setAttribute("d", meta.path);
      pin.hidden = false;
      empty.hidden = true;
    } else {
      pathEl.setAttribute("d", "");
      shadowEl.setAttribute("d", "");
      pin.hidden = true;
      empty.hidden = false;
    }
  }

  function setConnectIcon(connected) {
    const icon = $("connect-icon");
    if (connected) {
      icon.innerHTML = '<rect x="7" y="5" width="3.6" height="14" rx="1.3"></rect><rect x="13.4" y="5" width="3.6" height="14" rx="1.3"></rect>';
    } else {
      icon.innerHTML = '<path d="M8 5.5L19 12 8 18.5Z"></path>';
    }
  }

  function setLatencyBusy(busy) {
    ui.latencyBusy = !!busy;
    const btn = $("btn-refresh-latency");
    if (!btn) return;
    btn.classList.toggle("busy", ui.latencyBusy);
    btn.disabled = ui.latencyBusy;
    btn.setAttribute("aria-busy", ui.latencyBusy ? "true" : "false");
    btn.title = ui.latencyBusy ? "正在刷新延迟…" : "刷新延迟（每 60 秒自动刷新）";
  }

  function scheduleLatencyRefresh() {
    if (ui.latencyTimer) clearTimeout(ui.latencyTimer);
    ui.latencyTimer = setTimeout(async () => {
      if (state.page === "panel" && ui.ready && state.nodes.length && !ui.paused &&
          (state.connected || state.coreRunning) &&
          !ui.connecting && !ui.switching && !ui.parsing && !ui.nodeSwitching &&
          !ui.latencyBusy && document.visibilityState !== "hidden") {
        await refreshLatency(false);
      }
      scheduleLatencyRefresh();
    }, LATENCY_REFRESH_MS);
  }

  async function refreshLatency(manual) {
    if (ui.latencyBusy || !ui.ready || !state.nodes.length) return false;
    if (state.page !== "panel") return false;
    setLatencyBusy(true);
    try {
      const res = await bridgeApi("refresh_latency");
      if (state.page !== "panel") { setLatencyBusy(false); return false; }
      if (res && res.ok) {
        applyCoreState(res);
        ui.latencyLast = Date.now();
        setLatencyBusy(false);
        renderPanel();
        if (ui.nodeSheetOpen) renderNodeList(false);
        if (manual) toast("延迟已刷新");
        scheduleLatencyRefresh();
        return true;
      }
      setLatencyBusy(false);
      if (manual) toast((res && res.error) || "刷新延迟失败，请稍后重试");
      return false;
    } catch (err) {
      setLatencyBusy(false);
      if (manual) toast("刷新延迟失败，请稍后重试");
      return false;
    }
  }

  function renderPanel() {
    const info = state.selectedInfo || {};
    const code = (info.country_code || "").toLowerCase();
    const meta = code ? (ui.countries[code] || null) : null;
    const country = (meta && meta.name) || info.country_name || "海外地区";
    const netType = info.network_type || "加密节点";
    const latency = Number(info.latency || 0);
    const nodeName = info.name || "—";

    $("country-name").textContent = country;
    $("val-country").textContent = country;
    $("val-nettype").textContent = netType;
    $("net-type").textContent = netType;
    const latencyText = latency > 0 ? latency + " ms" : (ui.tested ? "不可达" : "待测速");
    $("lat-sub").textContent = latencyText;
    $("val-latency").textContent = latency > 0 ? latency + " ms" : (ui.tested ? "不可达" : "—");
    $("val-node").textContent = displayNodeName(nodeName);
    $("val-node").title = nodeName;
    $("node-pin-name").textContent = displayNodeName(nodeName);
    $("node-pin-name").title = nodeName;

    const picker = $("node-picker");
    if (picker) {
      const canPick = state.nodes.length > 1 && !ui.connecting && !ui.switching && !ui.parsing;
      picker.disabled = !canPick;
      picker.classList.toggle("single", state.nodes.length <= 1);
      picker.title = state.nodes.length > 1 ? "切换节点（共 " + state.nodes.length + " 个）" : "当前节点";
    }

    renderFlag(code, { country_name: country });
    renderMap(code, meta);

    const pill = $("status-pill");
    const statusText = $("status-text");
    const orb = $("btn-connect");
    const label = $("connect-label");
    pill.classList.remove("connected", "connecting", "paused");
    orb.classList.remove("loading");

    if (ui.connecting) {
      pill.classList.add("connecting");
      statusText.textContent = "正在连接…";
      orb.classList.add("loading");
      orb.disabled = true;
    } else if (state.connected) {
      pill.classList.add("connected");
      statusText.textContent = "已连接 · " + modeLabel(state.mode);
      label.textContent = "暂停";
      setConnectIcon(true);
      orb.disabled = false;
    } else if (ui.paused) {
      pill.classList.add("paused");
      statusText.textContent = "已暂停 · 轻点继续";
      label.textContent = "继续";
      setConnectIcon(false);
      orb.disabled = false;
    } else {
      statusText.textContent = "已选优 · 待连接";
      label.textContent = "开始";
      setConnectIcon(false);
      orb.disabled = false;
    }

    document.querySelectorAll(".mode-btn").forEach((btn) => {
      const mode = btn.getAttribute("data-mode");
      btn.classList.toggle("active", mode === state.mode);
      btn.disabled = ui.connecting || ui.switching;
    });

    const keep = $("btn-keep");
    if (keep) {
      keep.classList.toggle("active", !!state.keepAlive);
      keep.setAttribute("aria-pressed", state.keepAlive ? "true" : "false");
      keep.disabled = ui.connecting || ui.switching;
      keep.title = state.keepAlive ? "关闭常驻后台" : "开启常驻后台";
    }
  }

  // ------------------------------------------------------------------ 节点切换面板
  function displayNodeName(name) {
    return String(name || "").replace(/^(?:[\u{1F1E6}-\u{1F1FF}]{2}|\u{1F3F4}[\u{E0061}-\u{E007A}]+)\s*/u, "").trim() || String(name || "");
  }

  function nodeLatencyInfo(node) {
    const ms = Number((node && node.latency) || 0);
    if (ms > 0) {
      const cls = ms <= 180 ? "fast" : ms <= 400 ? "mid" : "slow";
      return { text: ms + " ms", cls: cls };
    }
    return { text: ui.tested ? "不可达" : "待测速", cls: "dead" };
  }

  function renderNodeList(scrollToSelected) {
    const nodes = Array.isArray(state.nodes) ? state.nodes : [];
    const chips = $("node-chips");
    const list = $("node-list");
    if (!chips || !list) return;

    const countryMap = new Map();
    nodes.forEach((n) => {
      const code = String((n && n.country_code) || "").toLowerCase();
      if (!code) return;
      if (!countryMap.has(code)) countryMap.set(code, { code: code, name: (n.country_name || code.toUpperCase()), count: 0 });
      countryMap.get(code).count += 1;
    });
    const countries = Array.from(countryMap.values());
    if (ui.nodeFilter !== "all" && !countryMap.has(ui.nodeFilter)) ui.nodeFilter = "all";

    chips.hidden = countries.length <= 1;
    chips.innerHTML = "";
    if (countries.length > 1) {
      const allBtn = document.createElement("button");
      allBtn.type = "button";
      allBtn.className = "node-chip" + (ui.nodeFilter === "all" ? " active" : "");
      allBtn.setAttribute("role", "tab");
      allBtn.setAttribute("aria-selected", ui.nodeFilter === "all" ? "true" : "false");
      allBtn.textContent = "全部";
      allBtn.addEventListener("click", () => { ui.nodeFilter = "all"; renderNodeList(true); });
      chips.appendChild(allBtn);
      countries.forEach((c) => {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "node-chip" + (ui.nodeFilter === c.code ? " active" : "");
        btn.setAttribute("role", "tab");
        btn.setAttribute("aria-selected", ui.nodeFilter === c.code ? "true" : "false");
        btn.textContent = c.name;
        btn.addEventListener("click", () => { ui.nodeFilter = c.code; renderNodeList(true); });
        chips.appendChild(btn);
      });
    }

    const selectedName = (state.selectedInfo && state.selectedInfo.name) || "";
    const filtered = nodes
      .map((n, idx) => ({ n: n, idx: idx }))
      .filter((x) => ui.nodeFilter === "all" || String(x.n.country_code || "").toLowerCase() === ui.nodeFilter)
      .sort((a, b) => {
        const la = Number(a.n.latency || 0);
        const lb = Number(b.n.latency || 0);
        if (la > 0 && lb > 0) return la - lb || a.idx - b.idx;
        if (la > 0) return -1;
        if (lb > 0) return 1;
        return a.idx - b.idx;
      });

    $("node-count").textContent = ui.nodeFilter === "all"
      ? nodes.length + " 个节点"
      : filtered.length + " / " + nodes.length + " 个节点";

    list.innerHTML = "";
    if (!filtered.length) {
      const empty = document.createElement("div");
      empty.className = "node-empty";
      empty.textContent = "暂无可切换的节点";
      list.appendChild(empty);
      return;
    }

    const firstFast = filtered.find((x) => Number(x.n.latency || 0) > 0);
    filtered.forEach(({ n }) => {
      const name = String(n.name || "");
      const selected = name === selectedName;
      const lat = nodeLatencyInfo(n);
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "node-item" + (selected ? " selected" : "");
      btn.setAttribute("role", "option");
      btn.setAttribute("aria-selected", selected ? "true" : "false");
      btn.disabled = ui.nodeSwitching;

      const flagWrap = document.createElement("span");
      flagWrap.className = "node-flag";
      const cc = String(n.country_code || "").toLowerCase();
      if (cc) {
        const img = document.createElement("img");
        img.src = "assets/flags/" + cc + ".svg";
        img.alt = "";
        img.onerror = () => { img.remove(); flagWrap.classList.add("fallback"); };
        flagWrap.appendChild(img);
      } else {
        flagWrap.classList.add("fallback");
      }

      const textWrap = document.createElement("span");
      textWrap.className = "node-item-text";
      const nameEl = document.createElement("span");
      nameEl.className = "node-item-name";
      nameEl.textContent = displayNodeName(name);
      nameEl.title = name;
      textWrap.appendChild(nameEl);
      if (firstFast && firstFast.n === n) {
        const best = document.createElement("span");
        best.className = "node-best";
        best.textContent = "最快";
        textWrap.appendChild(best);
      }

      const latEl = document.createElement("span");
      latEl.className = "node-lat " + lat.cls;
      latEl.textContent = lat.text;

      btn.appendChild(flagWrap);
      btn.appendChild(textWrap);
      btn.appendChild(latEl);

      if (selected) {
        const check = document.createElement("span");
        check.className = "node-check";
        check.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12.5l4.2 4.2L19 7"/></svg>';
        btn.appendChild(check);
      }
      btn.addEventListener("click", () => onSelectNode(name));
      list.appendChild(btn);
    });

    if (scrollToSelected) {
      const selBtn = list.querySelector(".node-item.selected");
      if (selBtn) {
        requestAnimationFrame(() => {
          const top = selBtn.offsetTop - (list.clientHeight - selBtn.offsetHeight) / 2;
          list.scrollTop = Math.max(0, top);
        });
      } else {
        list.scrollTop = 0;
      }
    }
  }

  function openNodeSheet() {
    if (!state.nodes.length || ui.connecting || ui.switching || ui.parsing) return;
    ui.nodeFilter = "all";
    ui.nodeSheetOpen = true;
    const sheet = $("node-sheet");
    sheet.hidden = false;
    $("node-picker").setAttribute("aria-expanded", "true");
    renderNodeList(true);
  }

  function closeNodeSheet() {
    if (!ui.nodeSheetOpen) return;
    ui.nodeSheetOpen = false;
    $("node-sheet").hidden = true;
    $("node-picker").setAttribute("aria-expanded", "false");
  }

  async function onSelectNode(name) {
    if (!name || ui.nodeSwitching || ui.connecting) return;
    const current = (state.selectedInfo && state.selectedInfo.name) || "";
    if (name === current) { closeNodeSheet(); return; }
    ui.nodeSwitching = true;
    const list = $("node-list");
    if (list) list.classList.add("busy");
    try {
      const res = await bridgeApi("select_node", name);
      ui.nodeSwitching = false;
      if (list) list.classList.remove("busy");
      if (res && res.ok) {
        applyCoreState(res);
        renderPanel();
        closeNodeSheet();
        const info = state.selectedInfo || {};
        toast("已切换：" + (info.country_name || displayNodeName(info.name || name)));
      } else {
        renderPanel();
        toast((res && res.error) || "节点切换失败，请稍后重试");
        renderNodeList(false);
      }
    } catch (err) {
      ui.nodeSwitching = false;
      if (list) list.classList.remove("busy");
      toast("节点切换失败，请稍后重试");
      renderNodeList(false);
    }
  }

  // ------------------------------------------------------------------ 解析/连接流程
  function stopParseHint() {
    if (ui.parseHintTimer) {
      clearInterval(ui.parseHintTimer);
      ui.parseHintTimer = null;
    }
    const el = $("toast");
    if (el && el.classList.contains("show") && (el.textContent || "").indexOf("解析中 · 弱网") === 0) {
      if (ui.toastTimer) { clearTimeout(ui.toastTimer); ui.toastTimer = null; }
      el.classList.remove("show");
    }
  }

  function startParseHint() {
    stopParseHint();
    const started = Date.now();
    ui.parseHintTimer = setInterval(() => {
      if (!ui.parsing) { stopParseHint(); return; }
      const sec = Math.max(1, Math.round((Date.now() - started) / 1000));
      toast("解析中 · 弱网自动重试 " + sec + "s", 1600);
    }, 1000);
  }

  function setParseBusy(busy) {
    ui.parsing = busy;
    if (busy) startParseHint(); else stopParseHint();
    const shell = $("input-shell");
    const orb = $("btn-start");
    const label = $("start-label");
    shell.classList.toggle("parsing", busy);
    orb.classList.toggle("loading", busy);
    orb.disabled = busy;
    if (label) label.textContent = busy ? "解析中" : "开始";
    [$("btn-paste"), $("btn-image"), $("btn-qr"), $("btn-clear")].forEach((b) => {
      if (b) b.disabled = busy;
    });
    $("input-text").disabled = busy;
  }

  async function onStartParse() {
    if (ui.parsing || !ui.ready) return;
    const text = ($("input-text").value || "").trim();
    const img = ui.image;
    if (!text && !img) {
      showHomeError("请先粘贴节点内容，或导入截图 / 二维码");
      const shell = $("input-shell");
      shell.style.transform = "translateX(-5px)";
      setTimeout(() => { shell.style.transform = "translateX(5px)"; }, 70);
      setTimeout(() => { shell.style.transform = ""; }, 150);
      $("input-text").focus();
      return;
    }
    hideHomeError();
    setParseBusy(true);
    try {
      const res = await bridgeApi(
        "parse_all",
        text,
        img ? img.dataUrl : "",
        img ? img.name : "image.png"
      );
      setParseBusy(false);
      if (res && res.ok) {
        applyCoreState(res);
        ui.paused = false;
        resetSpeeds();
        hidePanelError();
        renderPanel();
        setPage("panel", true);
        scheduleLatencyRefresh();
      } else {
        // 解析失败：停留在第一页，保留输入内容，提示重试
        showHomeError((res && res.error) || "解析失败，请检查内容后重试");
        $("input-text").focus();
      }
    } catch (err) {
      setParseBusy(false);
      showHomeError("解析失败，请检查网络后重试");
    }
  }

  async function onConnectClick() {
    if (ui.connecting || ui.switching) return;
    hidePanelError();
    if (state.connected) {
      ui.connecting = true;
      renderPanel();
      try {
        const res = await bridgeApi("disconnect");
        ui.connecting = false;
        if (res && res.ok) {
          applyCoreState(res);
          ui.paused = true;
          resetSpeeds();
          renderPanel();
        } else {
          showPanelError((res && res.error) || "暂停失败，请稍后重试");
          renderPanel();
        }
      } catch (err) {
        ui.connecting = false;
        showPanelError("暂停失败，请稍后重试");
        renderPanel();
      }
      return;
    }

    ui.connecting = true;
    renderPanel();
    try {
      const res = await bridgeApi("connect");
      ui.connecting = false;
      if (res && res.ok) {
        applyCoreState(res);
        ui.paused = false;
        resetSpeeds();
        renderPanel();
      } else if (res && res.need_external && res.external_opened) {
        applyCoreState(res);
        ui.paused = false;
        hidePanelError();
        renderPanel();
        toast(res.error || "已交给 Shadowrocket");
      } else {
        showPanelError((res && res.error) || "连接失败，请检查节点后重试");
        renderPanel();
      }
    } catch (err) {
      ui.connecting = false;
      showPanelError("连接失败，请稍后重试");
      renderPanel();
    }
  }

  async function onModeClick(mode) {
    if (ui.connecting || ui.switching) return;
    if (!mode || mode === state.mode) return;
    ui.switching = true;
    hidePanelError();
    renderPanel();
    try {
      const res = await bridgeApi("set_mode", mode);
      ui.switching = false;
      if (res && res.ok) {
        applyCoreState(res);
        renderPanel();
        toast("已切换为" + modeLabel(state.mode));
      } else {
        showPanelError((res && res.error) || "模式切换失败，请稍后重试");
        renderPanel();
      }
    } catch (err) {
      ui.switching = false;
      showPanelError("模式切换失败，请稍后重试");
      renderPanel();
    }
  }

  async function onKeepClick() {
    if (ui.connecting || ui.switching) return;
    const next = !state.keepAlive;
    try {
      const res = await bridgeApi("set_keep_alive", next);
      if (res && res.ok) {
        applyCoreState(res);
        renderPanel();
        toast(state.keepAlive ? "已开启常驻后台" : "已关闭常驻后台");
      } else {
        toast((res && res.error) || "设置失败，请稍后重试");
      }
    } catch (err) {
      toast("设置失败，请稍后重试");
    }
  }

  async function onBackClick() {
    if (ui.connecting || ui.switching || ui.parsing) return;
    closeNodeSheet();
    hidePanelError();
    try {
      const res = await bridgeApi("back_home");
      if (res && res.ok) applyCoreState(res);
    } catch (err) { /* ignore */ }
    ui.paused = false;
    ui.tested = false;
    ui.nodeFilter = "all";
    state.connected = false;
    state.selectedInfo = {};
    state.nodes = [];
    resetSpeeds();
    setPage("home", false);
    hideHomeError();
    loadHistory();
  }

  // ------------------------------------------------------------------ 事件绑定
  function bindEvents() {
    $("btn-start").addEventListener("click", onStartParse);
    $("btn-clear").addEventListener("click", () => {
      if (ui.parsing) return;
      $("input-text").value = "";
      clearImage();
      hideHomeError();
      $("input-text").focus();
    });
    $("image-remove").addEventListener("click", (e) => {
      e.stopPropagation();
      if (ui.parsing) return;
      clearImage();
    });
    $("btn-image").addEventListener("click", () => { if (!ui.parsing) openFilePicker("image"); });
    $("btn-qr").addEventListener("click", () => { if (!ui.parsing) startAndroidScan(); });
    const historyBtn = $("btn-history");
    if (historyBtn) historyBtn.addEventListener("click", (e) => { e.stopPropagation(); openHistorySheet(); });
    const historyClose = $("history-sheet-close");
    if (historyClose) historyClose.addEventListener("click", closeHistorySheet);
    const historyBackdrop = $("history-sheet-backdrop");
    if (historyBackdrop) historyBackdrop.addEventListener("click", closeHistorySheet);
    const historyClear = $("history-clear");
    if (historyClear) historyClear.addEventListener("click", clearHistory);
    $("btn-paste").addEventListener("click", async () => {
      if (ui.parsing) return;
      try {
        const res = await bridgeApi("read_clipboard");
        if (res && res.ok && res.text) {
          const ta = $("input-text");
          const start = ta.selectionStart || 0;
          const end = ta.selectionEnd || 0;
          const val = ta.value || "";
          const hasFocus = document.activeElement === ta;
          if (hasFocus && (start > 0 || end < val.length)) {
            ta.value = val.slice(0, start) + res.text + val.slice(end);
            ta.selectionStart = ta.selectionEnd = start + res.text.length;
          } else {
            ta.value = res.text;
          }
          hideHomeError();
          ta.focus();
          toast("已从剪贴板粘贴");
        } else {
          toast((res && res.error) || "剪贴板里没有可粘贴的文字");
        }
      } catch (err) {
        toast("读取剪贴板失败");
      }
    });

    $("file-image").addEventListener("change", (e) => handleAnyFile(e.target.files[0], true));
    $("file-qr").addEventListener("change", (e) => handleAnyFile(e.target.files[0], true));
    $("file-open").addEventListener("change", (e) => handleAnyFile(e.target.files[0], false));

    const ta = $("input-text");
    ta.addEventListener("input", hideHomeError);
    ta.addEventListener("keydown", (e) => {
      if ((e.ctrlKey || e.metaKey) && e.key === "Enter") {
        e.preventDefault();
        onStartParse();
      }
    });
    ta.addEventListener("paste", (e) => {
      const items = (e.clipboardData && e.clipboardData.items) || [];
      for (let i = 0; i < items.length; i++) {
        if (items[i].type && items[i].type.indexOf("image/") === 0) {
          const file = items[i].getAsFile();
          if (file) {
            e.preventDefault();
            handleImageFile(file, "剪贴板截图");
            return;
          }
        }
      }
    });

    const shell = $("input-shell");
    let dragDepth = 0;
    shell.addEventListener("dragenter", (e) => {
      e.preventDefault();
      dragDepth += 1;
      shell.classList.add("dragging");
    });
    shell.addEventListener("dragover", (e) => {
      e.preventDefault();
      if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
    });
    shell.addEventListener("dragleave", (e) => {
      e.preventDefault();
      dragDepth = Math.max(0, dragDepth - 1);
      if (!dragDepth) shell.classList.remove("dragging");
    });
    shell.addEventListener("drop", (e) => {
      e.preventDefault();
      dragDepth = 0;
      shell.classList.remove("dragging");
      if (ui.parsing) return;
      const files = e.dataTransfer && e.dataTransfer.files;
      if (files && files.length) {
        handleAnyFile(files[0], false);
      } else if (e.dataTransfer) {
        const text = e.dataTransfer.getData("text");
        if (text) { ta.value = text; hideHomeError(); toast("已导入文字"); }
      }
    });

    $("btn-connect").addEventListener("click", onConnectClick);
    const latBtn = $("btn-refresh-latency");
    if (latBtn) latBtn.addEventListener("click", () => { refreshLatency(true); });
    const keepBtn = $("btn-keep");
    if (keepBtn) keepBtn.addEventListener("click", onKeepClick);
    $("btn-back").addEventListener("click", onBackClick);
    $("node-picker").addEventListener("click", openNodeSheet);
    $("node-sheet-close").addEventListener("click", closeNodeSheet);
    $("node-sheet-backdrop").addEventListener("click", closeNodeSheet);
    document.querySelectorAll(".mode-btn").forEach((btn) => {
      btn.addEventListener("click", () => onModeClick(btn.getAttribute("data-mode")));
    });

    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && ui.historyOpen) {
        closeHistorySheet();
        return;
      }
      if (e.key === "Escape" && ui.nodeSheetOpen) {
        closeNodeSheet();
        return;
      }
      if (e.key === "Escape" && state.page === "panel" && !ui.connecting && !ui.switching) {
        onBackClick();
      }
    });
  }

  // ------------------------------------------------------------------ 实时速度轮询
  async function pollTraffic() {
    if (ui.trafficBusy) return;
    if (state.page !== "panel" || !state.connected) {
      resetSpeeds();
      return;
    }
    ui.trafficBusy = true;
    try {
      const res = await bridgeApi("traffic");
      if (res && res.ok && state.connected) {
        $("val-down").textContent = formatSpeed(res.download);
        $("val-up").textContent = formatSpeed(res.upload);
      }
    } catch (err) { /* ignore */ } finally {
      ui.trafficBusy = false;
    }
  }

  // ------------------------------------------------------------------ 初始化
  async function init() {
    bindEvents();
    setInterval(pollTraffic, 1000);
    scheduleLatencyRefresh();
    const ok = await waitForBridge();
    if (!ok) {
      showHomeError("界面初始化失败，请关闭后重新打开松果云出海");
      return;
    }
    let bootPage = "home";
    try {
      const res = await bridgeApi("bootstrap");
      if (res) {
        applyCoreState(res);
        const hasNodes = state.nodes.length > 0;
        if (hasNodes && (res.connected || res.last_page === "panel")) bootPage = "panel";
      }
    } catch (err) { /* ignore */ }
    ui.ready = true;
    state.page = bootPage;
    setPage(state.page, false);
    renderPanel();
    loadHistory();
  }

  window.addEventListener("DOMContentLoaded", init);
  if (document.readyState === "interactive" || document.readyState === "complete") {
    // 以防 DOMContentLoaded 已经触发
    setTimeout(() => { if (!ui.ready) { /* init already scheduled by listener */ } }, 0);
  }
})();