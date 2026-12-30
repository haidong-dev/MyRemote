(() => {
  const loginView = document.getElementById("login-view");
  const dashView = document.getElementById("dash-view");
  const remoteView = document.getElementById("remote-view");
  const takeoverView = document.getElementById("takeover-view");
  const takeoverReconnectBtn = document.getElementById("takeover-reconnect-btn");
  const takeoverHomeBtn = document.getElementById("takeover-home-btn");
  const loginForm = document.getElementById("login-form");
  const passInput = document.getElementById("pass-input");
  const loginError = document.getElementById("login-error");
  const wsStatus = document.getElementById("ws-status");
  const deviceList = document.getElementById("device-list");
  const deviceCountPill = document.getElementById("device-count-pill");
  const logoutBtn = document.getElementById("logout-btn");
  const hubShortcuts = document.getElementById("hub-shortcuts");
  const hubLinkCal = document.getElementById("hub-link-cal");
  const hubLinkOc = document.getElementById("hub-link-oc");
  const hubLinkAgy = document.getElementById("hub-link-agy");

  const videoWrap = document.getElementById("video-wrap");
  const videoEl = document.getElementById("remote-video");
  const hudEl = document.getElementById("hud");
  const hudTogglePill = document.getElementById("hud-toggle-pill");
  const pillStat = document.getElementById("pill-stat");
  const noopEl = () => ({ value: "ultra", textContent: "", classList: { add() {}, remove() {}, toggle() {} }, addEventListener() {} });
  const hudHideBtn = document.getElementById("hud-hide-btn") || noopEl();
  const connBadge = document.getElementById("conn-badge");
  const statText = document.getElementById("stat-text");
  const qualitySelect = document.getElementById("quality-select") || noopEl();
  const fontUpBtn = document.getElementById("font-up-btn") || noopEl();
  const fontDownBtn = document.getElementById("font-down-btn") || noopEl();
  const fontResetBtn = document.getElementById("font-reset-btn") || noopEl();
  const fabFontUp = document.getElementById("fab-font-up");
  const fabFontDown = document.getElementById("fab-font-down");
  const clipBtn = document.getElementById("clip-btn") || noopEl();
  const pullClipBtn = document.getElementById("pull-clip-btn") || noopEl();
  const toastEl = document.getElementById("toast");
  const zoomBtn = document.getElementById("zoom-btn") || noopEl();
  const touchTypeBtn = document.getElementById("touch-type-btn") || noopEl();
  const padToggleBtn = document.getElementById("pad-toggle-btn") || noopEl();
  const fsBtn = document.getElementById("fs-btn");
  const disconnectBtn = document.getElementById("disconnect-btn");
  const mobileBar = document.getElementById("mobile-bar");
  const trackpadDock = document.getElementById("trackpad-dock");
  const trackpadSurface = document.getElementById("trackpad-surface");
  const padLeftBtn = document.getElementById("pad-left-btn");
  const padRightBtn = document.getElementById("pad-right-btn");
  const openKbBtn = document.getElementById("open-kb-btn");
  const fabLeft = document.getElementById("fab-left");
  const fabAppsBtn = document.getElementById("fab-apps-btn");
  const appSheetBackdrop = document.getElementById("app-sheet-backdrop");
  const appSheetClose = document.getElementById("app-sheet-close");
  const tabRunning = document.getElementById("tab-running");
  const tabAll = document.getElementById("tab-all");
  const appGrid = document.getElementById("app-grid");
  const fabStack = document.getElementById("fab-stack");
  const kbFab = document.getElementById("kb-fab");
  const imeBar = document.getElementById("ime-bar");
  const imeProxy = document.getElementById("ime-proxy");

  let password = localStorage.getItem("myremote_pass") || "";
  let wsToken = "";
  let iceServers = [];
  let iceFetchedAt = 0;
  let iceExpiresAt = 0;
  let ws = null;
  let signalingGen = 0;
  let reconnectTimer = null;
  let wsReconnectAttempts = 0;
  let wsPingTimer = null;
  let wsPongDeadline = 0;

  let pc = null;
  let dc = null;
  let pointerDC = null;
  let fileDC = null;
  let pointerSeq = 0;
  let wsFallbackHoldUntil = 0;
  let pendingRemoteCandidates = [];
  let remoteAudioEnabled = false;
  let disconnectFallbackTimer = null;
  let connectWatchdogTimer = null;
  let sessionGen = 0;
  let iceRestartInFlight = false;
  let currentTargetId = null;
  let lastTargetId = null;
  let wakeLock = null;
  let toastTimer = null;
  let statsTimer = null;
  let statsInFlightPC = null;
  let lastBytes = 0;
  let lastBytesTs = 0;
  let lastPktsLost = 0;
  let lastPktsRecv = 0;
  let lastFreezeCount = 0;
  let zeroFpsStreak = 0;
  let lastAutoKeyframeAt = 0;
  const RELAY_MAX_KBPS = 4200;
  let badNetStreak = 0;
  let goodNetStreak = 0;
  let baselineRttMs = 0;
  let currentJitterTargetMs = 16;
  let congestionCeilingKbps = 0;
  let currentBitrateKbps = 3200;
  let activePairType = "";

  function isBlockedOverlayCandidate(cStr) {
    if (!cStr) return false;
    if (cStr.includes(" 169.254.") || cStr.includes(" fe80:") || cStr.includes(" fd7a:115c:a1e0:")) return true;
    const parts = cStr.trim().split(/\s+/);
    const ip = parts[4] || "";
    const m = ip.match(/^(\d+)\.(\d+)\.\d+\.\d+$/);
    if (m) {
      const a = Number(m[1]), b = Number(m[2]);
      // Block Tailscale CGNAT (100.64.0.0/10) & Clash Fake-IP (198.18.0.0/15) so WebRTC never routes via overseas DERP
      if (a === 100 && b >= 64 && b <= 127) return true;
      if (a === 198 && (b === 18 || b === 19)) return true;
    }
    return false;
  }

  function showToast(text) {
    toastEl.textContent = text;
    toastEl.classList.remove("hidden");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => toastEl.classList.add("hidden"), 2200);
  }

  function isNativeApp() {
    return Boolean(window.__MYREMOTE_NATIVE__ && window.webkit?.messageHandlers?.native);
  }

  function notifyNative(payload) {
    try {
      window.webkit?.messageHandlers?.native?.postMessage(payload);
    } catch (_) {}
  }

  let pendingAutoConnect = false;
  let lastOnlineDevices = [];

  async function requestWakeLock() {
    try {
      if ("wakeLock" in navigator && !wakeLock) {
        wakeLock = await navigator.wakeLock.request("screen");
        wakeLock.addEventListener("release", () => { wakeLock = null; });
      }
    } catch (_) {}
  }

  function releaseWakeLock() {
    if (wakeLock) {
      wakeLock.release().catch(() => {});
      wakeLock = null;
    }
  }

  if (hubShortcuts && !isNativeApp() && /^remote\./i.test(location.hostname)) {
    const baseDomain = location.hostname.replace(/^remote\./i, "");
    if (hubLinkCal) hubLinkCal.href = `https://cal.${baseDomain}`;
    if (hubLinkOc) hubLinkOc.href = `https://oc.${baseDomain}`;
    if (hubLinkAgy) hubLinkAgy.href = `https://agy.${baseDomain}`;
    hubShortcuts.classList.remove("hidden");
  }

  // Mobile touch mode: distinguish true touch phones/tablets via pointer: coarse (avoid breaking touchscreen Windows laptops!)
  const isTouchDevice = window.matchMedia
    ? window.matchMedia("(pointer: coarse)").matches
    : ("ontouchstart" in window || navigator.maxTouchPoints > 0);
  const isMacClient = /Mac|iPhone|iPad|iPod/i.test(navigator.platform || navigator.userAgent || "");
  // Stable per-tab controller ID so WS reconnects preserve ICE Restart & input_fallback identity
  let controllerId = sessionStorage.getItem("myremote_ctrl_id");
  if (!controllerId) {
    controllerId = "ctrl-" + (crypto.randomUUID ? crypto.randomUUID().slice(0, 12) : (Date.now().toString(36) + Math.random().toString(36).slice(2, 8)));
    sessionStorage.setItem("myremote_ctrl_id", controllerId);
  }
  let activeSessionId = "";
  let wsTokenExpiresAt = 0;
  let wsConsecutiveOpenFails = 0;
  let desiredPreset = "";
  let videoReceiverRef = null;
  let lastPairBytesMap = new Map();
  let touchMode = "direct";
  let macPortraitMode = false;
  let appZoomSteps = parseInt(localStorage.getItem("myremote_zoom_steps") || "0", 10) || 0;
  let savedViewScale = parseFloat(localStorage.getItem("myremote_view_scale") || "1") || 1;
  let vCursorX = 0.5;
  let vCursorY = 0.5;

  function showView(view) {
    loginView.classList.add("hidden");
    dashView.classList.add("hidden");
    remoteView.classList.add("hidden");
    if (takeoverView) takeoverView.classList.add("hidden");
    view.classList.remove("hidden");
    if (isNativeApp()) {
      notifyNative({ type: "remote_state", connected: view === remoteView });
    }
  }

  function showLocalTakeover(customSubtitle, titleText = null, skipDisconnectSignal = false) {
    pendingAutoConnect = false;
    if (isNativeApp()) {
      notifyNative({ type: "close_keyboard" });
      if (takeoverHomeBtn) takeoverHomeBtn.textContent = "返回工作台首页";
    }
    try { imeProxy.blur(); } catch (_) {}
    disconnectRemote(false, skipDisconnectSignal);
    if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
    if (takeoverView) {
      const h2 = takeoverView.querySelector("h2");
      if (h2) h2.textContent = titleText || "已切回电脑端控制";
      const sub = takeoverView.querySelector("p");
      if (sub) {
        sub.textContent = customSubtitle || "你在 Mac 上触发了三连 ESC 或另一端接管了控制，点击下方按钮可重新连接。";
      }
      showView(takeoverView);
    } else {
      showView(dashView);
    }
  }

  if (takeoverReconnectBtn) {
    takeoverReconnectBtn.addEventListener("click", () => {
      const target = lastTargetId || localStorage.getItem("myremote_last_device") || (lastOnlineDevices[0] && lastOnlineDevices[0].id);
      if (target) {
        manualDisconnect = false;
        autoReconnectAttempts = 0;
        autoReconnecting = false;
        clearTimeout(autoReconnectTimer);
        autoReconnectTimer = null;
        if (!ws || ws.readyState !== WebSocket.OPEN) {
          pendingConnectAfterWSOpen = target;
          connectSignaling();
        } else {
          startRemoteSession(target);
        }
      } else {
        showView(dashView);
      }
    });
  }
  if (takeoverHomeBtn) {
    takeoverHomeBtn.addEventListener("click", () => {
      lastTargetId = null;
      if (isNativeApp()) {
        notifyNative({ type: "go_home" });
      } else {
        showView(dashView);
      }
    });
  }

  let pendingConnectAfterWSOpen = null;

  async function authenticate(pass) {
    const res = await fetch("/api/auth", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: pass }),
    });
    if (res.status === 429) throw new Error("尝试次数过多，请稍后再试");
    if (!res.ok) throw new Error("密码错误");
    const data = await res.json();
    iceServers = data.ice_servers || [];
    iceFetchedAt = Date.now();
    iceExpiresAt = (data.ice_expires_at || 0) * 1000;
    wsToken = data.ws_token || "";
    wsTokenExpiresAt = (data.ws_token_expires_at || 0) * 1000;
    password = pass;
    localStorage.setItem("myremote_pass", pass);
  }

  async function ensureFreshICE(force = false) {
    if (!password) return;
    const now = Date.now();
    const expiredSoon = iceExpiresAt > 0 && now > iceExpiresAt - 2 * 3600 * 1000;
    const tokenExpiringSoon = wsTokenExpiresAt > 0 && now > wsTokenExpiresAt - 3600 * 1000;
    const stale = !iceFetchedAt || (now - iceFetchedAt) > 6 * 3600 * 1000;
    if (force || !iceServers.length || !wsToken || expiredSoon || tokenExpiringSoon || stale) {
      try {
        await authenticate(password);
      } catch (err) {
        console.warn("ICE refresh failed, keeping cached config:", err);
      }
    }
  }

  function clearWSPing() {
    clearInterval(wsPingTimer);
    wsPingTimer = null;
    wsPongDeadline = 0;
  }

  function connectSignaling() {
    const mySigGen = ++signalingGen;
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
    clearWSPing();
    if (ws) {
      ws.onopen = null;
      ws.onclose = null;
      ws.onmessage = null;
      ws.onerror = null;
      try { ws.close(); } catch (_) {}
    }
    if (!password) return;
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const authParam = wsToken
      ? `token=${encodeURIComponent(wsToken)}`
      : `pass=${encodeURIComponent(password)}`;
    const url = `${proto}//${location.host}/ws?role=controller&id=${encodeURIComponent(controllerId)}&${authParam}`;
    const socket = new WebSocket(url);
    let socketOpened = false;
    ws = socket;

    const needsNewPeerConnection = () =>
      !pc || pc.connectionState === "failed" || pc.connectionState === "closed" || pc.connectionState === "disconnected";

    socket.onopen = () => {
      if (ws !== socket || mySigGen !== signalingGen) return;
      socketOpened = true;
      wsConsecutiveOpenFails = 0;
      wsReconnectAttempts = 0;
      wsStatus.textContent = "信令已在线";
      wsStatus.classList.remove("offline");
      wsPongDeadline = Date.now() + 45000;
      wsPingTimer = setInterval(() => {
        if (ws !== socket || socket.readyState !== WebSocket.OPEN) return;
        if (wsPongDeadline > 0 && Date.now() > wsPongDeadline) {
          console.warn("[ws] pong timeout, forcing reconnect");
          try { socket.close(); } catch (_) {}
          return;
        }
        try { socket.send(JSON.stringify({ type: "ping" })); } catch (_) {}
      }, 20000);

      if (pendingConnectAfterWSOpen) {
        const t = pendingConnectAfterWSOpen;
        pendingConnectAfterWSOpen = null;
        if (needsNewPeerConnection()) {
          startRemoteSession(t);
        }
        return;
      }
      // If we were auto-reconnecting from a brief network/proxy drop, only rebuild when PeerConnection is not actively handshaking/connected
      if (autoReconnecting && lastTargetId && !manualDisconnect && !remoteView.classList.contains("hidden") && needsNewPeerConnection()) {
        clearTimeout(autoReconnectTimer);
        autoReconnectTimer = setTimeout(() => {
          autoReconnectTimer = null;
          if (autoReconnecting && lastTargetId && !manualDisconnect && !remoteView.classList.contains("hidden") && needsNewPeerConnection()) {
            startRemoteSession(lastTargetId, true);
          }
        }, 250);
      }
    };

    socket.onclose = () => {
      if (ws !== socket || mySigGen !== signalingGen) return;
      clearWSPing();
      wsStatus.textContent = "信令重连中...";
      wsStatus.classList.add("offline");
      if (!socketOpened) {
        wsConsecutiveOpenFails++;
        if (wsConsecutiveOpenFails >= 2) {
          wsToken = "";
          wsTokenExpiresAt = 0;
        }
      }
      const backoff = Math.min(15000, 1500 * Math.pow(1.6, wsReconnectAttempts++));
      clearTimeout(reconnectTimer);
      reconnectTimer = setTimeout(async () => {
        reconnectTimer = null;
        if (mySigGen !== signalingGen || !password) return;
        // Refresh short-lived wsToken if needed before reconnecting
        await ensureFreshICE(!wsToken);
        if (mySigGen !== signalingGen || !password) return;
        connectSignaling();
      }, backoff);
    };

    socket.onmessage = async (ev) => {
      if (ws !== socket) return;
      wsPongDeadline = Date.now() + 45000;
      let msg;
      try {
        msg = JSON.parse(ev.data);
      } catch (err) {
        console.warn("malformed signal json:", err);
        return;
      }
      if (msg.type === "pong") {
        return;
      }
      if (msg.type === "devices") {
        renderDevices(msg.payload || []);
      } else if (msg.type === "answer" && pc) {
        if (msg.from_id && currentTargetId && msg.from_id !== currentTargetId) return;
        if (msg.session_id && activeSessionId && msg.session_id !== activeSessionId) return;
        if (pc.signalingState !== "have-local-offer") {
          console.warn("[webrtc] ignoring stale answer in signalingState=", pc.signalingState);
          return;
        }
        iceRestartInFlight = false;
        const targetPC = pc;
        try {
          await targetPC.setRemoteDescription(new RTCSessionDescription(msg.payload));
          if (pc !== targetPC) return;
          // Flush any early ICE candidates that arrived before remoteDescription was applied
          while (pendingRemoteCandidates.length && pc === targetPC && targetPC.remoteDescription) {
            const c = pendingRemoteCandidates.shift();
            try {
              await targetPC.addIceCandidate(new RTCIceCandidate(c));
            } catch (err) {
              console.warn("flush addIceCandidate error:", err);
            }
          }
        } catch (err) {
          console.warn("setRemoteDescription error:", err);
        }
      } else if (msg.type === "ice_restart_rejected") {
        if (msg.session_id && activeSessionId && msg.session_id !== activeSessionId) return;
        iceRestartInFlight = false;
        if (!manualDisconnect && lastTargetId && !remoteView.classList.contains("hidden")) {
          console.info("[webrtc] agent rejected orphaned ice_restart -> rebuilding fresh PeerConnection immediately");
          clearTimeout(connectWatchdogTimer);
          connectWatchdogTimer = null;
          clearTimeout(disconnectFallbackTimer);
          disconnectFallbackTimer = null;
          clearTimeout(autoReconnectTimer);
          autoReconnectTimer = null;
          startRemoteSession(lastTargetId, true);
        }
      } else if (msg.type === "ice" && pc && msg.payload) {
        if (msg.from_id && currentTargetId && msg.from_id !== currentTargetId) return;
        if (msg.session_id && activeSessionId && msg.session_id !== activeSessionId) return;
        if (isBlockedOverlayCandidate(msg.payload.candidate || "")) return;
        if (!pc.remoteDescription || pc.signalingState === "have-local-offer") {
          pendingRemoteCandidates.push(msg.payload);
        } else {
          try {
            await pc.addIceCandidate(new RTCIceCandidate(msg.payload));
          } catch (err) {
            console.warn("addIceCandidate error:", err);
          }
        }
      } else if (msg.type === "takeover") {
        if (msg.session_id && activeSessionId && msg.session_id !== activeSessionId) return;
        if (!currentTargetId || remoteView.classList.contains("hidden")) return;
        if (takeoverView && !takeoverView.classList.contains("hidden")) return;
        // Another device (e.g., iPhone) took over -> NEVER auto-reconnect and steal the session back!
        manualDisconnect = true;
        autoReconnecting = false;
        clearTimeout(autoReconnectTimer);
        autoReconnectTimer = null;
        showLocalTakeover("另一台设备已接管控制，本端已自动让出（点击下方按钮可随时重新接管）", "另一台设备已接管", true);
      } else if (msg.type === "error") {
        const errCode = msg.payload?.error || "设备离线";
        if (errCode === "target_offline" && !manualDisconnect && lastTargetId && !remoteView.classList.contains("hidden")) {
          // If WebRTC is already healthy, ignore transient agent WS blips
          if (pc && pc.connectionState === "connected") return;
          // Transient agent WS reconnect: stay on remote view and retry smoothly instead of kicking user back to dashboard
          connBadge.textContent = "等待被控端重连…";
          connBadge.className = "badge badge-connecting";
          scheduleAutoReconnect();
        } else {
          showToast("连接失败: " + errCode);
          disconnectRemote(true);
        }
      }
    };
  }

  window.addEventListener("online", async () => {
    if (!password) return;
    const mySigGen = signalingGen;
    wsReconnectAttempts = 0;
    if (!ws || ws.readyState !== WebSocket.OPEN) {
      await ensureFreshICE();
      if (mySigGen !== signalingGen || !password) return;
      connectSignaling();
    }
    if (!manualDisconnect && lastTargetId && !remoteView.classList.contains("hidden")) {
      if (!pc || pc.connectionState === "disconnected" || pc.connectionState === "failed" || pc.connectionState === "closed") {
        attemptIceRestartOrReconnect();
      }
    }
  });

  function renderDevices(devices) {
    lastOnlineDevices = devices || [];
    const selfId = !isTouchDevice ? (localStorage.getItem("myremote_self_device") || "") : "";
    const visibleDevices = selfId ? lastOnlineDevices.filter((d) => d.id !== selfId) : lastOnlineDevices;
    if (deviceCountPill) {
      deviceCountPill.textContent = visibleDevices.length > 0 ? `${visibleDevices.length} 台可用` : "暂无在线";
    }

    if (pendingAutoConnect && visibleDevices.length > 0 && !currentTargetId) {
      pendingAutoConnect = false;
      const preferredId = localStorage.getItem("myremote_last_device");
      const target = visibleDevices.find((d) => d.id === preferredId) || visibleDevices[0];
      startRemoteSession(target.id);
      return;
    }
    if (!visibleDevices.length) {
      deviceList.innerHTML = `<div class="empty-state">暂无其他在线 Mac 设备${selfId ? '（已隐藏本机）' : '，请在被控端启动 mac-agent'}</div>`;
      if (selfId) {
        const resetBtn = document.createElement("button");
        resetBtn.className = "btn btn-ghost";
        resetBtn.style.marginTop = "12px";
        resetBtn.textContent = "取消隐藏本机";
        resetBtn.onclick = () => {
          localStorage.removeItem("myremote_self_device");
          renderDevices(lastOnlineDevices);
        };
        deviceList.appendChild(resetBtn);
      }
      return;
    }
    deviceList.innerHTML = "";
    visibleDevices.forEach((d) => {
      const el = document.createElement("div");
      el.className = "device-item";
      const resText = d.width && d.height ? `${d.width}×${d.height}` : "macOS";
      const isHome = /home|家/i.test(`${d.id || ""} ${d.name || ""}`);
      const iconBg = isHome ? "#ea580c" : "#2563eb";
      const tagText = isHome ? "家里" : "公司";
      const tagBg = isHome ? "#fff7ed" : "#eff6ff";
      const tagColor = isHome ? "#c2410c" : "#1d4ed8";
      const iconSvg = isHome
        ? '<svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="#fff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 10.5L12 3l9 7.5"/><path d="M5 9.5V20h14V9.5"/><path d="M9.5 20v-6h5v6"/></svg>'
        : '<svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="#fff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="4" y="3" width="16" height="18" rx="2"/><path d="M9 7h1m4 0h1M9 11h1m4 0h1M9 15h1m4 0h1M9 21v-3h6v3"/></svg>';
      el.innerHTML = `
        <div style="display:flex;align-items:center;gap:12px;min-width:0;">
          <div style="width:42px;height:42px;border-radius:12px;background:${iconBg};display:flex;align-items:center;justify-content:center;flex-shrink:0;box-shadow:0 4px 12px ${iconBg}44;">
            ${iconSvg}
          </div>
          <div class="device-meta" style="min-width:0;">
            <div style="display:flex;align-items:center;gap:6px;">
              <h3 style="margin:0;">${escapeHtml(d.name || d.id)}</h3>
              <span style="font-size:11px;font-weight:700;padding:2px 7px;border-radius:999px;background:${tagBg};color:${tagColor};border:1px solid ${iconBg}33;">${tagText}</span>
            </div>
            <p>ID: ${escapeHtml(d.id)} · ${resText} · 在线</p>
          </div>
        </div>
        <div style="display:flex;gap:8px;align-items:center;">
          ${!isTouchDevice ? '<button class="btn btn-ghost self-hide-btn" type="button" style="font-size:12px;padding:7px 10px;opacity:0.75;">设为本机</button>' : ''}
          <button class="btn connect-btn" type="button" style="background:${iconBg};">连接</button>
        </div>
      `;
      el.querySelector(".connect-btn").onclick = () => startRemoteSession(d.id);
      const hideBtn = el.querySelector(".self-hide-btn");
      if (hideBtn) {
        hideBtn.onclick = () => {
          localStorage.setItem("myremote_self_device", d.id);
          showToast(`已将「${d.name || d.id}」设为本机并隐藏`);
          renderDevices(lastOnlineDevices);
        };
      }
      deviceList.appendChild(el);
    });
    if (selfId && lastOnlineDevices.some((d) => d.id === selfId)) {
      const footer = document.createElement("div");
      footer.style.cssText = "text-align:center;margin-top:12px;font-size:12px;color:#64748b;";
      footer.innerHTML = `已自动隐藏本机 · <a href="#" style="color:#2563eb;text-decoration:none;">取消隐藏</a>`;
      footer.querySelector("a").onclick = (e) => {
        e.preventDefault();
        localStorage.removeItem("myremote_self_device");
        renderDevices(lastOnlineDevices);
      };
      deviceList.appendChild(footer);
    }
  }

  function escapeHtml(s) {
    return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  }

  function sendSignal(msg) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(msg));
    }
  }

  function setPortraitPad(enabled) {
    if (enabled && window.innerHeight > window.innerWidth) {
      remoteView.classList.add("portrait-pad");
      trackpadDock.classList.remove("hidden");
      padToggleBtn.classList.add("active");
    } else {
      remoteView.classList.remove("portrait-pad");
      trackpadDock.classList.add("hidden");
      padToggleBtn.classList.remove("active");
    }
  }

  function syncVisualViewport() {
    if (!window.visualViewport || remoteView.classList.contains("hidden")) return;
    const vv = window.visualViewport;
    remoteView.style.top = `${Math.round(vv.offsetTop)}px`;
    remoteView.style.height = `${Math.round(vv.height)}px`;
    remoteView.style.transform = "";
    window.scrollTo(0, 0);
  }

  if (window.visualViewport) {
    window.visualViewport.addEventListener("resize", syncVisualViewport);
    window.visualViewport.addEventListener("scroll", syncVisualViewport);
  }

  let imeComposing = false;
  let imeOpen = false;
  let imeOpenedAt = 0;

  function resetImeProxy() {
    imeProxy.value = " ";
    try {
      imeProxy.setSelectionRange(1, 1);
    } catch (_) {}
  }

  function openImeKeyboard() {
    if (isNativeApp()) {
      imeOpen = true;
      notifyNative({ type: "open_keyboard" });
      return;
    }
    imeOpen = true;
    imeOpenedAt = performance.now();
    setPortraitPad(false);
    mobileBar.classList.remove("active");
    fabLeft.classList.add("hidden");
    fabStack.classList.add("hidden");
    remoteView.classList.add("ime-open");
    resetImeProxy();
    imeProxy.focus({ preventScroll: true });
    setTimeout(syncVisualViewport, 120);
    setTimeout(syncVisualViewport, 360);
  }

  function closeImeKeyboard() {
    imeOpen = false;
    imeComposing = false;
    imeProxy.blur();
    remoteView.classList.remove("ime-open");
    videoWrap.scrollTop = 0;
    remoteView.style.top = "";
    remoteView.style.height = "";
    remoteView.style.transform = "";
    if (isTouchDevice && !isNativeApp()) {
      fabLeft.classList.remove("hidden");
      fabStack.classList.remove("hidden");
    }
    if (!macPortraitMode) applyOrientationLayout();
  }

  function applyOrientationLayout() {
    if (!isTouchDevice || remoteView.classList.contains("hidden")) return;
    if (imeOpen) {
      syncVisualViewport();
      return;
    }
    // Mobile always uses full-screen vertical portrait Mac mode (no landscape mode on phone)
    if (isNativeApp()) {
      fabLeft.classList.add("hidden");
      fabStack.classList.add("hidden");
    } else {
      fabLeft.classList.remove("hidden");
      fabStack.classList.remove("hidden");
    }
    setPortraitPad(false);
    mobileBar.classList.remove("active");
    hudEl.classList.add("hidden");
    hudTogglePill.classList.remove("hidden");
  }

  window.addEventListener("resize", applyOrientationLayout);
  window.addEventListener("orientationchange", () => setTimeout(applyOrientationLayout, 120));

  function detectBrowserHEVC() {
    try {
      const caps = RTCRtpReceiver.getCapabilities?.("video");
      if (!caps || !Array.isArray(caps.codecs)) return false;
      return caps.codecs.some((c) => /h265|hevc/i.test(c.mimeType || ""));
    } catch (_) {
      return false;
    }
  }

  function boostOfferSDP(sdp, isMobile) {
    if (!sdp) return sdp;
    const maxKbps = isMobile ? 12000 : 28000;
    const startKbps = isMobile ? 3200 : 4000;
    const params = `x-google-min-bitrate=800;x-google-start-bitrate=${startKbps};x-google-max-bitrate=${maxKbps}`;
    const lines = sdp.split("\r\n");
    const h265PTs = [];
    for (const line of lines) {
      const m = line.match(/^a=rtpmap:(\d+)\s+(?:H265|HEVC)\/90000/i);
      if (m) h265PTs.push(m[1]);
    }
    const h265WithFmtp = new Set();
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (!line.startsWith("a=fmtp:")) continue;
      if (line.includes("packetization-mode=1") && !line.includes("x-google-max-bitrate")) {
        lines[i] = `${line};${params}`;
      } else {
        for (const pt of h265PTs) {
          if (line.startsWith(`a=fmtp:${pt} `)) {
            h265WithFmtp.add(pt);
            if (!line.includes("x-google-max-bitrate")) {
              lines[i] = `${line};${params}`;
            }
          }
        }
      }
    }
    if (h265PTs.length > 0) {
      const expanded = [];
      for (const line of lines) {
        expanded.push(line);
        for (const pt of h265PTs) {
          if (!h265WithFmtp.has(pt) && line.startsWith(`a=rtpmap:${pt} `)) {
            expanded.push(`a=fmtp:${pt} ${params}`);
            h265WithFmtp.add(pt);
          }
        }
      }
      lines.length = 0;
      lines.push(...expanded);
    }
    // Ensure b=AS follows strict RFC 4566 order: m= -> c= -> b= -> a= (never inject unsupported playout-delay extmap)
    const videoIdx = lines.findIndex((l) => l.startsWith("m=video "));
    if (videoIdx >= 0) {
      let nextMediaIdx = lines.length;
      for (let i = videoIdx + 1; i < lines.length; i++) {
        if (lines[i].startsWith("m=")) { nextMediaIdx = i; break; }
      }
      // Remove duplicate b=AS / b=TIAS inside m=video before re-inserting
      for (let i = nextMediaIdx - 1; i > videoIdx; i--) {
        if (lines[i].startsWith("b=AS:") || lines[i].startsWith("b=TIAS:")) {
          lines.splice(i, 1);
          nextMediaIdx--;
        }
      }
      // Insert b=AS right after c= (or after m= if no section-level c=)
      let cIdx = -1;
      for (let i = videoIdx + 1; i < nextMediaIdx; i++) {
        if (lines[i].startsWith("c=")) { cIdx = i; break; }
      }
      const bInsertIdx = cIdx >= 0 ? cIdx + 1 : videoIdx + 1;
      lines.splice(bInsertIdx, 0, `b=AS:${maxKbps}`);
    }
    return lines.join("\r\n");
  }

  let offerSentForCurrentPC = false;
  let pendingLocalCandidates = [];

  function flushPendingLocalCandidates(targetId) {
    while (pendingLocalCandidates.length) {
      const c = pendingLocalCandidates.shift();
      sendSignal({
        type: "ice",
        target_id: targetId,
        session_id: activeSessionId,
        payload: c,
      });
    }
  }

  async function attemptIceRestartOrReconnect() {
    if (manualDisconnect || !lastTargetId || remoteView.classList.contains("hidden")) return;
    if (iceRestartInFlight) return;
    if (
      pc &&
      ws &&
      ws.readyState === WebSocket.OPEN &&
      pc.signalingState === "stable" &&
      (pc.connectionState === "disconnected" || pc.iceConnectionState === "disconnected")
    ) {
      const myGen = sessionGen;
      const restartPC = pc;
      iceRestartInFlight = true;
      offerSentForCurrentPC = false;
      pendingLocalCandidates = [];
      lastAdaptiveMode = "";
      activePairType = "";
      lastBytes = 0;
      lastPairBytesMap.clear();
      clearTimeout(autoReconnectTimer);
      try {
        connBadge.textContent = "快速恢复中…";
        connBadge.className = "badge badge-connecting";
        const offer = await restartPC.createOffer({ iceRestart: true });
        if (myGen !== sessionGen || pc !== restartPC || manualDisconnect) {
          iceRestartInFlight = false;
          return;
        }
        offer.sdp = boostOfferSDP(offer.sdp, isTouchDevice);
        await restartPC.setLocalDescription(offer);
        if (myGen !== sessionGen || pc !== restartPC || manualDisconnect) {
          iceRestartInFlight = false;
          return;
        }
        sendSignal({
          type: "offer",
          target_id: lastTargetId,
          session_id: activeSessionId,
          portrait: isTouchDevice,
          ice_restart: true,
          payload: offer,
        });
        offerSentForCurrentPC = true;
        flushPendingLocalCandidates(lastTargetId);
        // If agent restarted and declined the orphaned ICE restart (or WS lost the rejection), fall back quickly to a fresh PeerConnection
        clearTimeout(connectWatchdogTimer);
        connectWatchdogTimer = setTimeout(() => {
          iceRestartInFlight = false;
          if (myGen === sessionGen && pc === restartPC && !manualDisconnect && restartPC.connectionState !== "connected") {
            console.warn("[webrtc] ICE restart did not recover within 3.5s, rebuilding fresh PeerConnection");
            startRemoteSession(lastTargetId, true);
          }
        }, 3500);
        return;
      } catch (err) {
        iceRestartInFlight = false;
        offerSentForCurrentPC = true;
        console.warn("[webrtc] ICE restart failed, falling back to full reconnect:", err);
      }
    }
    scheduleAutoReconnect();
  }

  function syncAudioDrawerUI() {
    document.querySelectorAll("[data-uu-audio]").forEach((b) => {
      b.classList.toggle("active", (b.dataset.uuAudio === "on") === remoteAudioEnabled);
    });
  }

  function handleRemoteDCMessage(rawData) {
    try {
      const msg = JSON.parse(rawData);
      if (msg.type === "app_list") {
        cachedRunningApps = msg.apps || [];
        if (activeAppTab === "running") renderRunningApps(cachedRunningApps);
      } else if (msg.type === "all_apps") {
        cachedAllApps = msg.apps || [];
        if (activeAppTab === "all") renderAllApps(cachedAllApps);
      } else if (msg.type === "display_list") {
        window.__myremoteDisplays = msg.displays || [];
        renderDisplayList(window.__myremoteDisplays);
      } else if (msg.type === "focus_text" && msg.editable && isTouchDevice) {
        if (!imeOpen) {
          notifyNative({ type: "haptic", style: "light" });
          openImeKeyboard();
        }
      } else if (msg.type === "image_pasted") {
        notifyNative({ type: "haptic", style: "success" });
        showToast("图片已传到 Mac 并粘贴");
      } else if (msg.type === "file_saved") {
        if (msg.ok) {
          showToast(msg.pasted ? `✅ 已直贴到当前任务：${msg.name || "文件"}` : `✅ 已传到远程 Mac 桌面：${msg.name || "文件"}`);
        } else {
          showToast(`文件保存失败：${msg.name || ""}`);
        }
      } else if (msg.type === "resolution_list") {
        handleDesktopResolutionList(msg);
      } else if (msg.type === "screen_locked") {
        const ov = document.getElementById("mac-locked-overlay");
        if (ov) {
          ov.classList.toggle("hidden", !msg.locked);
          ov.style.display = msg.locked ? "flex" : "none";
          if (msg.locked) {
            const inp = document.getElementById("mac-locked-pwd");
            if (inp) setTimeout(() => inp.focus(), 80);
          }
        }
      } else if (msg.type === "local_takeover") {
        if (takeoverView && !takeoverView.classList.contains("hidden")) return;
        manualDisconnect = true;
        autoReconnecting = false;
        clearTimeout(autoReconnectTimer);
        autoReconnectTimer = null;
        const ov = document.getElementById("mac-locked-overlay");
        if (ov) { ov.classList.add("hidden"); ov.style.display = "none"; }
        const sub = msg.reason === "paused"
          ? "被控端 Mac 已在菜单栏暂停远程连接，恢复后点击下方按钮即可重连。"
          : "你在 Mac 上触发了三连 ESC 或另一端接管了控制，点击下方按钮可重新连接。";
        showLocalTakeover(sub, msg.reason === "paused" ? "被控端已暂停连接" : "已切回电脑端控制", true);
        return;
      } else if (msg.type === "remote_file_notice") {
        if (msg.message) showToast(msg.message);
      } else if (msg.type === "remote_file_start" || msg.type === "remote_image_start") {
        const isImg = msg.type === "remote_image_start" ? true : !!msg.is_image;
        incomingRemoteFile = {
          transferId: msg.transfer_id ? String(msg.transfer_id) : "",
          name: msg.name || (isImg ? "remote-image.png" : "remote-file"),
          isImage: isImg,
          chunks: [],
        };
      } else if (msg.type === "remote_file_chunk" || msg.type === "remote_image_chunk") {
        if (incomingRemoteFile && msg.data) {
          const tid = msg.transfer_id ? String(msg.transfer_id) : "";
          if (incomingRemoteFile.transferId && tid && tid !== incomingRemoteFile.transferId) return;
          incomingRemoteFile.chunks.push(msg.data);
        }
      } else if (msg.type === "remote_file_end" || msg.type === "remote_image_end") {
        if (!incomingRemoteFile) return;
        const tid = msg.transfer_id ? String(msg.transfer_id) : "";
        if (incomingRemoteFile.transferId && tid && tid !== incomingRemoteFile.transferId) return;
        const fileObj = incomingRemoteFile;
        incomingRemoteFile = null;
        const b64 = fileObj.chunks.join("");
        fileObj.chunks.length = 0;
        if (!b64) return;
        if (fileObj.isImage && !isNativeApp()) {
          copyBase64ImageToLocalClipboard(b64, fileObj.name);
        } else if (!fileObj.isImage && !isNativeApp()) {
          triggerRemoteFileDownload(b64, fileObj.name);
        }
      } else if (msg.type === "clipboard_data") {
        const txt = msg.text || "";
        const isAuto = msg.auto === true;
        let wasSilent = isAuto || msg.silent === true;
        if (msg.silent === true) {
          if (pendingSilentClipboardPulls > 0) pendingSilentClipboardPulls--;
        } else if (msg.silent === undefined && !isAuto && pendingSilentClipboardPulls > 0) {
          pendingSilentClipboardPulls--;
          wasSilent = true;
        }
        if (!txt) {
          if (!wasSilent) showToast("Mac 剪贴板为空");
          return;
        }
        if (isNativeApp()) {
          notifyNative({ type: "set_clipboard", text: txt });
          if (!isAuto) notifyNative({ type: "haptic", style: "success" });
          if (!wasSilent) showToast("已同步 Mac 剪贴板到手机");
        } else if (navigator.clipboard?.writeText) {
          navigator.clipboard.writeText(txt)
            .then(() => { if (!wasSilent) showToast("已同步远程 Mac 剪贴板"); })
            .catch(() => {
              // Never pop blocking window.prompt() for background auto/silent pulls!
              if (!wasSilent) prompt("Mac 剪贴板内容（请手动复制）：", txt);
            });
        } else if (!wasSilent) {
          prompt("Mac 剪贴板内容（请手动复制）：", txt);
        }
      }
    } catch (_) {}
  }

  async function startRemoteSession(targetId, isAutoReconnect = false) {
    clearTimeout(autoReconnectTimer);
    autoReconnectTimer = null;
    if (!isAutoReconnect) {
      autoReconnectAttempts = 0;
      autoReconnecting = false;
    }
    disconnectRemote(false, true);
    manualDisconnect = false;
    const myGen = ++sessionGen;
    iceRestartInFlight = false;
    await ensureFreshICE();
    if (myGen !== sessionGen || manualDisconnect) return;
    currentTargetId = targetId;
    lastTargetId = targetId;
    localStorage.setItem("myremote_last_device", targetId);
    requestWakeLock();
    showView(remoteView);
    viewScale = isTouchDevice ? Math.min(4, Math.max(1, savedViewScale)) : 1;
    viewPanX = 0;
    viewPanY = 0;
    macPortraitMode = isTouchDevice;
    applyViewTransform();
    if (isTouchDevice) {
      applyOrientationLayout();
    } else {
      // Desktop-to-Desktop: pure native landscape, auto-hide HUD after 2.4s to expose full Mac menu bar
      fabLeft.classList.add("hidden");
      fabStack.classList.add("hidden");
      setPortraitPad(false);
      mobileBar.classList.remove("active");
      hudEl.classList.remove("hidden");
      hudTogglePill.classList.add("hidden");
      touchTypeBtn.classList.add("hidden");
      padToggleBtn.classList.add("hidden");
      manualQualityPicked = false;
      lastAdaptiveMode = "";
      showDesktopHud();
    }

    connBadge.textContent = "打洞连接中...";
    connBadge.className = "badge badge-connecting";
    statText.textContent = "-- ms · -- fps · -- Mbps";

    if (!ws || ws.readyState !== WebSocket.OPEN) {
      pendingConnectAfterWSOpen = targetId;
      connBadge.textContent = "等待信令连接...";
      connectSignaling();
      return;
    }

    pendingRemoteCandidates = [];
    pendingLocalCandidates = [];
    offerSentForCurrentPC = false;
    activeSessionId = "s-" + Date.now().toString(36) + "-" + myGen;
    videoReceiverRef = null;
    lastPairBytesMap.clear();
    activePairType = "";
    lastPktsLost = 0;
    lastPktsRecv = 0;
    lastFreezeCount = 0;
    zeroFpsStreak = 0;
    badNetStreak = 0;
    goodNetStreak = 0;
    baselineRttMs = 0;
    congestionCeilingKbps = 0;
    currentBitrateKbps = isTouchDevice ? 2400 : 3200;

    let sessionPC;
    try {
      sessionPC = new RTCPeerConnection({
        iceServers,
        iceCandidatePoolSize: 4,
      });
    } catch (err) {
      console.warn("[webrtc] RTCPeerConnection init failed:", err);
      scheduleAutoReconnect();
      return;
    }
    pc = sessionPC;

    const videoTransceiver = sessionPC.addTransceiver("video", { direction: "recvonly" });
    sessionPC.addTransceiver("audio", { direction: "recvonly" });

    // Prefer hardware H.265/HEVC when browser natively supports it for sharper visuals at lower relay bandwidth
    let chosenCodec = "h264";
    try {
      const caps = RTCRtpReceiver.getCapabilities?.("video");
      if (caps && Array.isArray(caps.codecs) && typeof videoTransceiver.setCodecPreferences === "function") {
        const hevcCodecs = caps.codecs.filter((c) => /h265|hevc/i.test(c.mimeType || ""));
        if (hevcCodecs.length > 0 && detectBrowserHEVC()) {
          const rest = caps.codecs.filter((c) => !/h265|hevc/i.test(c.mimeType || ""));
          videoTransceiver.setCodecPreferences([...hevcCodecs, ...rest]);
          chosenCodec = "hevc";
        }
      }
    } catch (_) {}

    const sessionDC = sessionPC.createDataChannel("input", { ordered: true });
    const sessionPointerDC = sessionPC.createDataChannel("pointer", {
      ordered: false,
      maxRetransmits: 0,
    });
    const sessionFileDC = sessionPC.createDataChannel("file", { ordered: true });
    dc = sessionDC;
    pointerDC = sessionPointerDC;
    fileDC = sessionFileDC;
    pointerSeq = 0;
    wsFallbackHoldUntil = 0;
    sessionDC.onmessage = (ev) => {
      if (dc !== sessionDC) return;
      handleRemoteDCMessage(ev.data);
    };
    sessionFileDC.onmessage = (ev) => {
      if (fileDC !== sessionFileDC) return;
      handleRemoteDCMessage(ev.data);
    };
    sessionDC.onopen = () => {
      if (dc !== sessionDC) return;
      if (remoteAudioEnabled) {
        sendInput({ type: "audio_enabled", enabled: true });
      }
      if (isTouchDevice) {
        qualitySelect.value = "fast";
        sendQuality("fast");
        sendInput({ type: "display_mode", mode: "portrait" });
        if (appZoomSteps !== 0) {
          setTimeout(() => {
            const action = appZoomSteps > 0 ? "in" : "out";
            const count = Math.min(8, Math.abs(appZoomSteps));
            for (let i = 0; i < count; i++) {
              setTimeout(() => sendInput({ type: "app_zoom", action }), i * 110);
            }
          }, 1350);
        }
      } else {
        // Wait for pollStats to detect P2P vs Relay before requesting 24M (prevents flooding 5Mbps relay / cellular!)
        currentBitrateKbps = 3200;
        sendInput({ type: "quality", kbps: 3200 });
        videoEl.style.cursor = preferRemoteCursor ? "none" : "default";
        if (preferRemoteCursor) {
          sendInput({ type: "set_cursor", show: true });
        }
        setTimeout(() => pollStats(), 250);
      }
    };

    const remoteMediaStream = new MediaStream();
    videoEl.srcObject = remoteMediaStream;
    // Always start muted so browser autoplay policy NEVER blocks video playback (black screen) on reconnect!
    videoEl.muted = true;

    sessionPC.ontrack = (ev) => {
      if (pc !== sessionPC) return;
      if (ev.receiver && ev.track?.kind === "video") {
        videoReceiverRef = ev.receiver;
        // Use a realistic low-latency jitter buffer (16ms) instead of 0ms which causes relay/WAN micro-stutters; leave audio untouched
        if ("playoutDelayHint" in ev.receiver) ev.receiver.playoutDelayHint = 0.016;
        if ("jitterBufferTarget" in ev.receiver) ev.receiver.jitterBufferTarget = 16;
      }
      if (ev.track) {
        if (ev.track.kind === "video" && "contentHint" in ev.track) {
          ev.track.contentHint = isTouchDevice ? "motion" : "detail";
        }
        if (!remoteMediaStream.getTracks().includes(ev.track)) {
          remoteMediaStream.addTrack(ev.track);
        }
      }
      videoEl.muted = true;
      videoEl.play().then(async () => {
        if (pc !== sessionPC) return;
        if (remoteAudioEnabled) {
          try {
            videoEl.muted = false;
            await videoEl.play();
          } catch (_) {
            if (pc !== sessionPC) return;
            videoEl.muted = true;
            remoteAudioEnabled = false;
            syncAudioDrawerUI();
            sendInput({ type: "audio_enabled", enabled: false });
            videoEl.play().catch(() => {});
            showToast("🔇 浏览器已拦截自动播放声音，请在控制抽屉点击恢复 Mac 声音");
          }
        }
      }).catch(() => {});
    };

    sessionPC.onicecandidate = (ev) => {
      if (pc !== sessionPC) return;
      if (ev.candidate && currentTargetId) {
        const cStr = ev.candidate.candidate || "";
        if (isBlockedOverlayCandidate(cStr)) return;
        const candJson = ev.candidate.toJSON();
        // Never let local ICE candidates race ahead of the offer (otherwise host/early srflx candidates are dropped!)
        if (!offerSentForCurrentPC) {
          pendingLocalCandidates.push(candJson);
          return;
        }
        sendSignal({
          type: "ice",
          target_id: currentTargetId,
          session_id: activeSessionId,
          payload: candJson,
        });
      }
    };

    clearTimeout(disconnectFallbackTimer);
    clearTimeout(connectWatchdogTimer);
    manualDisconnect = false;

    // 18s connection watchdog (cellular + TURN relay negotiation can take 8-12s; avoid killing healthy handshakes at 7.5s)
    connectWatchdogTimer = setTimeout(() => {
      if (pc !== sessionPC || manualDisconnect) return;
      if (sessionPC.connectionState !== "connected") {
        console.warn("[webrtc] connect watchdog triggered, state=", sessionPC.connectionState);
        scheduleAutoReconnect();
      }
    }, 18000);

    sessionPC.onconnectionstatechange = () => {
      if (pc !== sessionPC) return;
      const st = sessionPC.connectionState;
      if (st === "connected") {
        clearTimeout(disconnectFallbackTimer);
        disconnectFallbackTimer = null;
        clearTimeout(connectWatchdogTimer);
        connectWatchdogTimer = null;
        autoReconnecting = false;
        autoReconnectAttempts = 0;
        clearTimeout(autoReconnectTimer);
        autoReconnectTimer = null;
      } else if (st === "disconnected") {
        clearTimeout(disconnectFallbackTimer);
        disconnectFallbackTimer = setTimeout(() => {
          if (pc === sessionPC && !manualDisconnect && (sessionPC.connectionState === "disconnected" || sessionPC.connectionState === "failed" || sessionPC.connectionState === "closed")) {
            attemptIceRestartOrReconnect();
          }
        }, 1600);
      } else if (st === "failed" || st === "closed") {
        clearTimeout(disconnectFallbackTimer);
        clearTimeout(connectWatchdogTimer);
        if (!manualDisconnect) {
          scheduleAutoReconnect();
        } else {
          connBadge.textContent = "已断开";
          connBadge.className = "badge badge-relay";
        }
      }
    };

    if (isTouchDevice) {
      videoEl.style.opacity = "0";
      setTimeout(() => {
        if (pc === sessionPC) videoEl.style.opacity = "1";
      }, 1200);
    } else {
      videoEl.style.opacity = "1";
    }

    try {
      const offer = await sessionPC.createOffer();
      if (myGen !== sessionGen || pc !== sessionPC || manualDisconnect) {
        try { sessionPC.close(); } catch (_) {}
        return;
      }
      offer.sdp = boostOfferSDP(offer.sdp, isTouchDevice);
      await sessionPC.setLocalDescription(offer);
      if (myGen !== sessionGen || pc !== sessionPC || manualDisconnect) {
        try { sessionPC.close(); } catch (_) {}
        return;
      }
      if (!ws || ws.readyState !== WebSocket.OPEN) {
        disconnectRemote(false, true);
        pendingConnectAfterWSOpen = targetId;
        connBadge.textContent = "等待信令连接...";
        connectSignaling();
        return;
      }

      sendSignal({
        type: "offer",
        target_id: targetId,
        session_id: activeSessionId,
        portrait: isTouchDevice,
        codec: chosenCodec,
        payload: offer,
      });
      offerSentForCurrentPC = true;
      flushPendingLocalCandidates(targetId);
    } catch (err) {
      console.warn("[webrtc] offer/SDP creation failed:", err);
      if (myGen === sessionGen && pc === sessionPC && !manualDisconnect) {
        disconnectRemote(false, true);
        scheduleAutoReconnect();
      } else {
        try { sessionPC.close(); } catch (_) {}
      }
      return;
    }

    lastBytes = 0;
    lastBytesTs = performance.now();
    statsTimer = setInterval(pollStats, 1000);
    videoEl.focus();
  }

  async function pollStats() {
    const targetPC = pc;
    if (!targetPC || statsInFlightPC === targetPC) return;
    statsInFlightPC = targetPC;
    try {
      const stats = await targetPC.getStats();
      if (pc !== targetPC) return;
      let rttMs = "--";
      let rttNum = null;
      let fps = "--";
      let fpsNum = null;
      let mbps = "--";
      let pairType = "";
      let activePair = null;
      let selectedPairId = null;
      let fallbackPair = null;
      let pktsLost = null;
      let pktsRecv = null;
      let jitterMs = 0;
      let freezeCount = null;
      const localCands = new Map();
      const remoteCands = new Map();
      const candPairs = new Map();

      let bestFallbackDelta = -1;
      let deltaBytesThisTick = 0;

      stats.forEach((r) => {
        if (r.type === "local-candidate") localCands.set(r.id, r);
        if (r.type === "remote-candidate") remoteCands.set(r.id, r);
        if (r.type === "transport" && r.selectedCandidatePairId) {
          selectedPairId = r.selectedCandidatePairId;
        }
        if (r.type === "candidate-pair") {
          candPairs.set(r.id, r);
          const prevBytes = lastPairBytesMap.get(r.id) || 0;
          const pairDelta = Math.max(0, (r.bytesReceived || 0) - prevBytes);
          lastPairBytesMap.set(r.id, r.bytesReceived || 0);
          if ((r.nominated || r.state === "succeeded") && (pairDelta > 0 || r.bytesReceived > 0)) {
            if (!fallbackPair || pairDelta > bestFallbackDelta || (pairDelta === bestFallbackDelta && r.nominated && !fallbackPair.nominated)) {
              fallbackPair = r;
              bestFallbackDelta = pairDelta;
            }
          }
        }
        if (r.type === "inbound-rtp" && r.kind === "video") {
          if (r.framesPerSecond !== undefined) {
            fpsNum = Math.round(r.framesPerSecond);
            fps = fpsNum;
          }
          if (typeof r.packetsLost === "number") pktsLost = r.packetsLost;
          if (typeof r.packetsReceived === "number") pktsRecv = r.packetsReceived;
          if (typeof r.jitter === "number" && r.jitter >= 0) jitterMs = r.jitter * 1000;
          if (typeof r.freezeCount === "number") freezeCount = r.freezeCount;
          const now = performance.now();
          if (lastBytes > 0 && now > lastBytesTs) {
            const deltaBytes = Math.max(0, r.bytesReceived - lastBytes);
            deltaBytesThisTick = deltaBytes;
            const deltaSec = (now - lastBytesTs) / 1000;
            mbps = ((deltaBytes * 8) / deltaSec / 1_000_000).toFixed(1);
          }
          lastBytes = r.bytesReceived;
          lastBytesTs = now;
        }
      });

      activePair = (selectedPairId && candPairs.get(selectedPairId)) || fallbackPair;

      if (activePair) {
        if (activePair.currentRoundTripTime !== undefined) {
          rttNum = Math.round(activePair.currentRoundTripTime * 1000);
          rttMs = rttNum;
        }
        const lc = localCands.get(activePair.localCandidateId);
        const rc = remoteCands.get(activePair.remoteCandidateId);
        const isRelay = lc?.candidateType === "relay" || rc?.candidateType === "relay";
        pairType = isRelay ? "relay" : "p2p";
        activePairType = pairType;
      }

      const deltaLost = (pktsLost !== null && lastPktsLost > 0) ? Math.max(0, pktsLost - lastPktsLost) : 0;
      const rttInflation = (rttNum !== null && baselineRttMs > 0) ? Math.max(0, rttNum - baselineRttMs) : 0;
      if (pairType === "p2p") {
        connBadge.textContent = "P2P 直连";
        connBadge.className = "badge badge-p2p";
      } else if (pairType === "relay") {
        connBadge.textContent = "上海中继";
        connBadge.className = "badge badge-relay";
      }
      if (pairType && videoReceiverRef) {
        const baseTarget = pairType === "relay" ? 30 : 16;
        const desiredTarget = Math.max(
          16,
          Math.min(85, Math.round(baseTarget + jitterMs * 2.5 + (deltaLost > 0 ? 18 : 0) + (rttInflation > 35 ? 14 : 0)))
        );
        // Fast attack on jitter/loss, smooth release back toward 16ms when network stabilizes
        const alpha = desiredTarget > currentJitterTargetMs ? 0.55 : 0.2;
        currentJitterTargetMs = currentJitterTargetMs * (1 - alpha) + desiredTarget * alpha;
        const targetMs = Math.round(currentJitterTargetMs);
        if ("jitterBufferTarget" in videoReceiverRef) videoReceiverRef.jitterBufferTarget = targetMs;
        if ("playoutDelayHint" in videoReceiverRef) videoReceiverRef.playoutDelayHint = targetMs / 1000;
      }

      const presetMap = { fast: 3000, low: RELAY_MAX_KBPS, balanced: 16000, ultra: 24000 };
      const baseMaxKbps = pairType === "relay" ? RELAY_MAX_KBPS : (isTouchDevice ? 12000 : 24000);
      const userDesiredKbps = (manualQualityPicked && desiredPreset && presetMap[desiredPreset]) ? presetMap[desiredPreset] : baseMaxKbps;
      const targetChannelKbps = Math.min(baseMaxKbps, userDesiredKbps);
      const maxAllowedKbps = congestionCeilingKbps > 0 ? Math.min(targetChannelKbps, congestionCeilingKbps) : targetChannelKbps;

      // Channel-based bitrate assignment: smoothly restore desired preset when upgrading from Relay back to P2P
      if (pairType && lastAdaptiveMode !== pairType) {
        lastAdaptiveMode = pairType;
        currentBitrateKbps = maxAllowedKbps;
        if (!isTouchDevice && !manualQualityPicked) {
          qualitySelect.value = pairType === "p2p" ? "ultra" : "low";
        }
        sendInput({ type: "quality", kbps: currentBitrateKbps });
      } else if (pairType === "relay" && currentBitrateKbps > RELAY_MAX_KBPS) {
        // Hard relay guardrail even if user manually picked a higher preset earlier
        currentBitrateKbps = RELAY_MAX_KBPS;
        sendInput({ type: "quality", kbps: RELAY_MAX_KBPS });
      }

      // Mac-side RTCP NACK/RR ABR is the single authoritative bitrate controller (no browser AIMD tug-of-war).
      // Only handle real decoder freeze (must have actual incoming bytes this tick, NOT a static idle screen!).
      if (pairType && targetPC.connectionState === "connected") {
        if (pktsLost !== null && pktsRecv !== null) {
          lastPktsLost = pktsLost;
          lastPktsRecv = pktsRecv;
        }
        if (rttNum !== null) {
          baselineRttMs = baselineRttMs === 0
            ? rttNum
            : (rttNum < baselineRttMs ? rttNum : baselineRttMs * 0.97 + rttNum * 0.03);
          sendInput({ type: "net_metrics", rttMs: rttNum });
        }

        // Auto keyframe recovery on decoder freeze or sustained 0fps WHILE receiving video bytes
        const nowMs = Date.now();
        const froze = freezeCount !== null && freezeCount > lastFreezeCount;
        if (freezeCount !== null) lastFreezeCount = freezeCount;
        if (fpsNum === 0 && deltaBytesThisTick > 4096) zeroFpsStreak++;
        else zeroFpsStreak = 0;
        const kfCooldown = pairType === "relay" ? 4000 : 3000;
        if ((froze || zeroFpsStreak >= 2) && nowMs - lastAutoKeyframeAt > kfCooldown) {
          lastAutoKeyframeAt = nowMs;
          zeroFpsStreak = 0;
          sendInput({ type: "keyframe" });
        }
      }

      statText.textContent = `${rttMs} ms · ${fps} fps · ${mbps}M`;
      pillStat.textContent = `${rttMs}ms · 菜单`;
    } catch (_) {
    } finally {
      if (statsInFlightPC === targetPC) statsInFlightPC = null;
    }
  }

  let manualDisconnect = false;
  let autoReconnecting = false;
  let autoReconnectAttempts = 0;
  let autoReconnectTimer = null;

  function scheduleAutoReconnect() {
    if (manualDisconnect || !lastTargetId || remoteView.classList.contains("hidden")) {
      return;
    }
    // Idempotent guard: multiple concurrent target_offline / failed events must NOT burn through all attempts!
    if (autoReconnecting && autoReconnectTimer) {
      return;
    }
    const delays = [1500, 2800, 4800, 7500];
    if (autoReconnectAttempts >= delays.length) {
      autoReconnecting = false;
      connBadge.textContent = "已断开";
      connBadge.className = "badge badge-relay";
      showLocalTakeover("网络连接已中断，自动重连未能恢复。确认网络正常后点击下方按钮重新连接。", "网络连接已中断", true);
      return;
    }
    const delay = delays[autoReconnectAttempts++];
    autoReconnecting = true;
    connBadge.textContent = `重连中(${autoReconnectAttempts})…`;
    connBadge.className = "badge badge-connecting";
    if (autoReconnectAttempts === 1) {
      showToast("网络波动，正在无感自动重连…");
    }
    clearTimeout(autoReconnectTimer);
    autoReconnectTimer = setTimeout(() => {
      autoReconnectTimer = null;
      if (manualDisconnect || !lastTargetId || remoteView.classList.contains("hidden")) return;
      if (pc && pc.connectionState === "connected") {
        autoReconnecting = false;
        autoReconnectAttempts = 0;
        return;
      }
      if (!ws || ws.readyState !== WebSocket.OPEN) {
        connectSignaling();
      } else {
        startRemoteSession(lastTargetId, true);
      }
    }, delay);
  }

  function disconnectRemote(returnToDash = true, skipDisconnectSignal = false) {
    sessionGen++;
    iceRestartInFlight = false;
    activeSessionId = "";
    if (returnToDash) {
      manualDisconnect = true;
      autoReconnecting = false;
      autoReconnectAttempts = 0;
      clearTimeout(autoReconnectTimer);
      autoReconnectTimer = null;
    }
    clearTimeout(disconnectFallbackTimer);
    disconnectFallbackTimer = null;
    clearTimeout(connectWatchdogTimer);
    connectWatchdogTimer = null;
    clearTimeout(hudAutoHideTimer);
    hudAutoHideTimer = null;
    clearTimeout(trailingMoveTimer);
    trailingMoveTimer = null;
    pendingMoveCoords = null;
    clearTimeout(wheelFlushTimer);
    wheelFlushTimer = null;
    wheelAccX = 0;
    wheelAccY = 0;
    clearTimeout(pinchResetTimer);
    pinchResetTimer = null;
    pinchAccum = 0;
    clearTimeout(pendingPasteTimer);
    pendingPasteTimer = null;
    pendingPastePayload = null;
    clearInterval(statsTimer);
    statsTimer = null;
    statsInFlightPC = null;
    stopScrollInertia();
    incomingRemoteFile = null;
    pendingRemoteImageBlob = null;
    pendingRemoteCandidates = [];
    pendingSilentClipboardPulls = 0;
    pressedMouseButtons.clear();
    pressedNonModifierKeys.clear();
    mappedOptionKeys.clear();
    suppressedEscapeKeyDown = false;
    dragDepth = 0;
    const dropOv = document.getElementById("drop-overlay");
    if (dropOv) dropOv.classList.add("hidden");
    closeUUPanel();
    closeAppSheet();
    desktopOriginalResId = null;
    pendingAspectMatch = false;
    manualQualityPicked = false;
    desiredPreset = "";
    qualitySelect.value = isTouchDevice ? "fast" : "ultra";
    document.querySelectorAll("[data-uu-aspect]").forEach((b) => {
      b.classList.toggle("active", b.dataset.uuAspect === "native");
    });
    document.querySelectorAll("[data-uu-quality]").forEach((b) => {
      b.classList.toggle("active", b.dataset.uuQuality === qualitySelect.value);
    });
    const dispList = document.getElementById("uu-display-list");
    if (dispList) {
      dispList.innerHTML = `<button class="uu-seg-btn active" type="button">主显示器</button>`;
    }
    releaseWakeLock();
    keyboardLocked = false;
    if (navigator.keyboard?.unlock) {
      try { navigator.keyboard.unlock(); } catch (_) {}
    }
    const lockOv = document.getElementById("mac-locked-overlay");
    if (lockOv) { lockOv.classList.add("hidden"); lockOv.style.display = "none"; }
    if (currentTargetId && !skipDisconnectSignal) {
      sendSignal({ type: "disconnect", target_id: currentTargetId });
    }
    if (fileDC) {
      fileDC.onopen = null;
      fileDC.onmessage = null;
      fileDC.onclose = null;
      fileDC.onerror = null;
      try { fileDC.close(); } catch (_) {}
      fileDC = null;
    }
    if (pointerDC) {
      pointerDC.onopen = null;
      pointerDC.onmessage = null;
      pointerDC.onclose = null;
      pointerDC.onerror = null;
      try { pointerDC.close(); } catch (_) {}
      pointerDC = null;
    }
    if (dc) {
      dc.onopen = null;
      dc.onmessage = null;
      dc.onclose = null;
      dc.onerror = null;
      try { dc.close(); } catch (_) {}
      dc = null;
    }
    if (pc) {
      pc.ontrack = null;
      pc.onicecandidate = null;
      pc.onconnectionstatechange = null;
      try { pc.close(); } catch (_) {}
      pc = null;
    }
    videoEl.srcObject = null;
    currentTargetId = null;
    if (returnToDash) {
      lastTargetId = null;
      if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
      showView(dashView);
    }
  }

  // Auto-reconnect seamlessly when returning to tab/Safari from background (strictly respects takeover/manualDisconnect!)
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState !== "visible") return;
    if (manualDisconnect) return;
    if (!remoteView.classList.contains("hidden") && lastTargetId) {
      requestWakeLock();
      const wsStale = !ws || ws.readyState !== WebSocket.OPEN || (wsPongDeadline > 0 && Date.now() > wsPongDeadline);
      const state = pc?.connectionState;
      if (wsStale) {
        pendingConnectAfterWSOpen = (!pc || state !== "connected") ? lastTargetId : null;
        connectSignaling();
      } else if (!pc || state === "failed" || state === "disconnected" || state === "closed") {
        showToast("正在自动重连...");
        attemptIceRestartOrReconnect();
      }
    }
  });

  const CRITICAL_CONTROL_TYPES = new Set([
    "mouse_down",
    "mouse_up",
    "key_down",
    "key_up",
    "text",
    "clipboard",
    "release_modifiers",
  ]);

  function sendInput(obj) {
    if (!obj || !obj.type) return;
    // Unreliable unordered pointer channel for high-frequency hover mouse_move & wheel so packet loss NEVER blocks clicks/keys;
    // keep active drag mouse_move (obj.drag === true) on reliable ordered dc so window dragging NEVER races mouse_down/mouse_up!
    if ((obj.type === "mouse_move" && !obj.drag) || obj.type === "wheel") {
      const payload = obj.type === "mouse_move" ? { ...obj, seq: ++pointerSeq } : obj;
      if (pointerDC && pointerDC.readyState === "open") {
        if (pointerDC.bufferedAmount > 8192) return;
        try { pointerDC.send(JSON.stringify(payload)); } catch (_) {}
        return;
      }
      if (dc && dc.readyState === "open" && dc.bufferedAmount < 4096) {
        try { dc.send(JSON.stringify(payload)); } catch (_) {}
      }
      return;
    }
    if (obj.type === "mouse_move" && obj.drag) {
      if (dc && dc.readyState === "open" && dc.bufferedAmount < 16384) {
        try { dc.send(JSON.stringify(obj)); } catch (_) {}
      }
      return;
    }
    // High-priority reliable controls: use reliable DataChannel when healthy, or bypass congested/reconnecting SCTP over WS!
    if (CRITICAL_CONTROL_TYPES.has(obj.type)) {
      const now = Date.now();
      const dcHealthy = dc && dc.readyState === "open" && dc.bufferedAmount < 8192 && now >= wsFallbackHoldUntil;
      if (dcHealthy) {
        try {
          dc.send(JSON.stringify(obj));
          return;
        } catch (_) {}
      }
      if (ws && ws.readyState === WebSocket.OPEN && currentTargetId) {
        wsFallbackHoldUntil = now + 800;
        sendSignal({
          type: "input_fallback",
          target_id: currentTargetId,
          payload: obj,
        });
        return;
      }
    }
    if (dc && dc.readyState === "open") {
      try { dc.send(JSON.stringify(obj)); } catch (_) {}
    }
  }

  function sendQuality(preset) {
    desiredPreset = preset;
    const map = { fast: 3000, low: RELAY_MAX_KBPS, balanced: 16000, ultra: 24000 };
    let target = map[preset] || 24000;
    if (activePairType === "relay") {
      target = Math.min(target, RELAY_MAX_KBPS);
    }
    congestionCeilingKbps = 0;
    currentBitrateKbps = target;
    sendInput({ type: "quality", kbps: target });
  }

  videoEl.addEventListener("resize", () => {
    if (!isTouchDevice) {
      remoteView.classList.remove("desktop-fill");
    }
    if (videoEl.videoWidth > 0 && videoEl.videoHeight > 0) {
      videoEl.style.opacity = "1";
    }
  });
  videoEl.addEventListener("playing", () => {
    videoEl.style.opacity = "1";
  });

  // Exact normalized coordinate mapping (supports desktop-fill, object-fit: contain AND object-fit: cover)
  function getVideoNormalizedCoords(clientX, clientY) {
    const rect = videoEl.getBoundingClientRect();
    let renderW, renderH, offsetX, offsetY;
    if (remoteView.classList.contains("desktop-fill")) {
      renderW = rect.width;
      renderH = rect.height;
      offsetX = 0;
      offsetY = 0;
    } else {
      const vw = videoEl.videoWidth || 1920;
      const vh = videoEl.videoHeight || 1080;
      const videoAspect = vw / vh;
      const elemAspect = rect.width / Math.max(1, rect.height);
      const isCover = (videoEl.style.objectFit || getComputedStyle(videoEl).objectFit) === "cover";
      if ((isCover && elemAspect < videoAspect) || (!isCover && elemAspect > videoAspect)) {
        renderH = rect.height;
        renderW = rect.height * videoAspect;
        offsetX = (rect.width - renderW) / 2;
        offsetY = 0;
      } else {
        renderW = rect.width;
        renderH = rect.width / videoAspect;
        offsetX = 0;
        offsetY = (rect.height - renderH) / 2;
      }
    }

    if (!Number.isFinite(renderW) || !Number.isFinite(renderH) || renderW <= 0 || renderH <= 0) {
      const fallbackX = Number.isFinite(lastMoveX) && lastMoveX >= 0 ? lastMoveX : 0.5;
      const fallbackY = Number.isFinite(lastMoveY) && lastMoveY >= 0 ? lastMoveY : 0.5;
      return { x: fallbackX, y: fallbackY, inside: false };
    }

    const rawX = (clientX - rect.left - offsetX) / renderW;
    const rawY = (clientY - rect.top - offsetY) / renderH;
    const inside = rawX >= 0 && rawX <= 1 && rawY >= 0 && rawY <= 1;
    const x = Math.min(1, Math.max(0, rawX));
    const y = Math.min(1, Math.max(0, rawY));
    return { x, y, inside };
  }

  // Desktop Mouse Events (60Hz cap + trailing-edge flush + dedupe + window-level drag/mouseup so dragging outside never sticks!)
  let lastMoveSent = 0;
  let lastMoveX = -1;
  let lastMoveY = -1;
  let pendingMoveCoords = null;
  let trailingMoveTimer = null;
  const pressedMouseButtons = new Set();

  function cancelPendingTrailingMove() {
    if (trailingMoveTimer) {
      clearTimeout(trailingMoveTimer);
      trailingMoveTimer = null;
    }
    pendingMoveCoords = null;
  }

  function flushMouseMove(x, y) {
    const isDragging = pressedMouseButtons.size > 0;
    if (!isDragging && Math.abs(x - lastMoveX) < 0.0004 && Math.abs(y - lastMoveY) < 0.0004) return;
    lastMoveSent = performance.now();
    lastMoveX = x;
    lastMoveY = y;
    if (isDragging) {
      const btn = pressedMouseButtons.has(0) ? 0 : (pressedMouseButtons.has(2) ? 2 : 1);
      sendInput({ type: "mouse_move", x, y, drag: true, button: btn });
    } else {
      sendInput({ type: "mouse_move", x, y, drag: false });
    }
  }

  function handleDesktopMouseMove(e) {
    if (isTouchDevice || remoteView.classList.contains("hidden")) return;
    const isDragging = pressedMouseButtons.size > 0;
    if (!isDragging) {
      if (e.target !== videoEl) return;
      if (isUUPanelOpen() || isAppSheetOpen() || isMacLockedOverlayOpen()) return;
    }
    const { x, y } = getVideoNormalizedCoords(e.clientX, e.clientY);
    const now = performance.now();
    const minIntervalMs = activePairType === "relay" ? 33 : 16;
    const elapsed = now - lastMoveSent;
    if (elapsed >= minIntervalMs) {
      cancelPendingTrailingMove();
      flushMouseMove(x, y);
    } else {
      pendingMoveCoords = { x, y };
      if (!trailingMoveTimer) {
        trailingMoveTimer = setTimeout(() => {
          trailingMoveTimer = null;
          if (pendingMoveCoords) {
            const p = pendingMoveCoords;
            pendingMoveCoords = null;
            flushMouseMove(p.x, p.y);
          }
        }, Math.max(4, minIntervalMs - elapsed));
      }
    }
  }

  if (!isTouchDevice) {
    window.addEventListener("mousemove", handleDesktopMouseMove);
  }

  videoEl.addEventListener("mousedown", (e) => {
    if (isTouchDevice) return;
    cancelPendingTrailingMove();
    if (e.button !== 0 && e.button !== 1 && e.button !== 2) {
      e.preventDefault();
      return;
    }
    e.preventDefault();
    videoEl.focus();
    const { x, y, inside } = getVideoNormalizedCoords(e.clientX, e.clientY);
    if (!inside) return;
    pressedMouseButtons.add(e.button);
    lastMoveX = x;
    lastMoveY = y;
    sendInput({ type: "mouse_down", button: e.button, x, y, meta: e.metaKey, ctrl: e.ctrlKey, alt: e.altKey, shift: e.shiftKey });
  });

  window.addEventListener("mouseup", (e) => {
    if (isTouchDevice) return;
    if (e.button !== 0 && e.button !== 1 && e.button !== 2) {
      if (!remoteView.classList.contains("hidden")) e.preventDefault();
      return;
    }
    if (!pressedMouseButtons.has(e.button) && e.target !== videoEl) return;
    cancelPendingTrailingMove();
    pressedMouseButtons.delete(e.button);
    const { x, y } = getVideoNormalizedCoords(e.clientX, e.clientY);
    sendInput({ type: "mouse_up", button: e.button, x, y });
  });

  videoEl.addEventListener("auxclick", (e) => {
    if (isTouchDevice) return;
    e.preventDefault();
  });
  window.addEventListener("auxclick", (e) => {
    if (isTouchDevice || remoteView.classList.contains("hidden")) return;
    if (e.button !== 0 && e.button !== 1 && e.button !== 2) {
      e.preventDefault();
    }
  });

  videoEl.addEventListener("contextmenu", (e) => e.preventDefault());

  // Trackpad Pinch-to-Zoom (ctrlKey + wheel) + DeltaMode-normalized 12ms coalesced wheel scrolling
  let pinchAccum = 0;
  let pinchResetTimer = null;
  let lastPinchSent = 0;
  let wheelAccX = 0;
  let wheelAccY = 0;
  let wheelFlushTimer = null;

  function flushWheelCoalesced() {
    wheelFlushTimer = null;
    const dx = Math.trunc(wheelAccX);
    const dy = Math.trunc(wheelAccY);
    wheelAccX -= dx;
    wheelAccY -= dy;
    if (dx !== 0 || dy !== 0) {
      sendInput({ type: "wheel", dx, dy });
    }
  }

  videoEl.addEventListener("wheel", (e) => {
    e.preventDefault();
    if (!isTouchDevice && e.ctrlKey) {
      pinchAccum += e.deltaY;
      clearTimeout(pinchResetTimer);
      pinchResetTimer = setTimeout(() => {
        pinchAccum = 0;
        pinchResetTimer = null;
      }, 250);
      const now = performance.now();
      if (Math.abs(pinchAccum) >= 18 && (now - lastPinchSent) >= 140) {
        sendInput({ type: "app_zoom", action: pinchAccum < 0 ? "in" : "out" });
        pinchAccum = 0;
        lastPinchSent = now;
      }
      return;
    }
    const mult = e.deltaMode === 1 ? 28 : (e.deltaMode === 2 ? 320 : 1);
    wheelAccX += -e.deltaX * mult;
    wheelAccY += -e.deltaY * mult;
    if (!wheelFlushTimer) {
      wheelFlushTimer = setTimeout(flushWheelCoalesced, 12);
    }
  }, { passive: false });

  // #1 Fullscreen Keyboard Lock (Cmd+W / Cmd+T / Cmd+N / Esc pass straight to remote Mac; hold Esc 2s to exit fullscreen!)
  let keyboardLocked = false;
  document.addEventListener("fullscreenchange", async () => {
    if (isTouchDevice) return;
    if (document.fullscreenElement) {
      if (navigator.keyboard?.lock) {
        try {
          await navigator.keyboard.lock();
          keyboardLocked = true;
          showToast("全屏快捷键已锁定（⌘W / ⌘T / Esc 直传远程，长按 Esc 退出全屏）");
        } catch (_) {
          keyboardLocked = false;
        }
      }
    } else {
      keyboardLocked = false;
      if (navigator.keyboard?.unlock) {
        try { navigator.keyboard.unlock(); } catch (_) {}
      }
    }
  });

  // #5 Match Local Screen Aspect Ratio (auto-pick closest HiDPI resolution on remote Mac)
  let pendingAspectMatch = false;
  let desktopOriginalResId = null;
  function handleDesktopResolutionList(msg) {
    const items = Array.isArray(msg.items) ? msg.items : [];
    if (!desktopOriginalResId) {
      const active = items.find((it) => it.active);
      if (active) desktopOriginalResId = active.id;
    }
    if (!pendingAspectMatch || !items.length) return;
    pendingAspectMatch = false;
    const targetW = document.fullscreenElement ? screen.width : window.innerWidth;
    const targetH = document.fullscreenElement ? screen.height : window.innerHeight;
    const targetRatio = targetW / Math.max(1, targetH);
    let best = items[0];
    let bestScore = Infinity;
    for (const it of items) {
      const r = (it.width || 1) / Math.max(1, it.height || 1);
      // Prefer closest aspect ratio, tie-break toward >= 1440px comfortable HiDPI width
      const ratioDiff = Math.abs(r - targetRatio);
      const widthPenalty = it.width < 1280 ? 0.15 : 0;
      const score = ratioDiff + widthPenalty;
      if (score < bestScore) {
        bestScore = score;
        best = it;
      }
    }
    if (best && best.id) {
      sendInput({ type: "set_display_resolution", id: best.id });
      showToast(`已匹配本机比例：${best.label || `${best.width}×${best.height}`}`);
    }
  }

  // Keyboard Events
  function buildKeyPayload(type, e) {
    return {
      type,
      code: e.code,
      key: e.key,
      meta: e.metaKey,
      ctrl: e.ctrlKey,
      alt: e.altKey,
      shift: e.shiftKey,
    };
  }

  let pendingSilentClipboardPulls = 0;
  let manualQualityPicked = false;
  let lastAdaptiveMode = "";
  const MODIFIER_CODES = new Set([
    "MetaLeft", "MetaRight", "ControlLeft", "ControlRight",
    "AltLeft", "AltRight", "ShiftLeft", "ShiftRight", "CapsLock",
  ]);
  const pressedNonModifierKeys = new Map();
  const mappedOptionKeys = new Set();
  let suppressedEscapeKeyDown = false;

  function isUUPanelOpen() {
    const el = document.getElementById("uu-panel-backdrop");
    return Boolean(el && !el.classList.contains("hidden"));
  }

  function isAppSheetOpen() {
    return Boolean(appSheetBackdrop && !appSheetBackdrop.classList.contains("hidden"));
  }

  function isMacLockedOverlayOpen() {
    const ov = document.getElementById("mac-locked-overlay");
    return Boolean(ov && !ov.classList.contains("hidden") && ov.style.display !== "none");
  }

  // Desktop Auto-Hide HUD (exposes 100% of remote Mac menu bar)
  const hudTopNotch = document.getElementById("hud-top-notch");
  let hudAutoHideTimer = null;

  function showDesktopHud() {
    if (isTouchDevice || remoteView.classList.contains("hidden")) return;
    hudEl.classList.add("desktop-autohide");
    hudEl.classList.remove("hud-collapsed");
    if (hudTopNotch) hudTopNotch.classList.add("hidden");
    clearTimeout(hudAutoHideTimer);
    hudAutoHideTimer = setTimeout(() => {
      if (!hudEl.matches(":hover") && !remoteView.classList.contains("hidden")) {
        hudEl.classList.add("hud-collapsed");
        if (hudTopNotch) hudTopNotch.classList.remove("hidden");
      }
    }, 2400);
  }

  if (!isTouchDevice) {
    window.addEventListener("mousemove", (e) => {
      if (remoteView.classList.contains("hidden")) return;
      if (pressedMouseButtons.size > 0) return;
      if (isUUPanelOpen() || isAppSheetOpen() || isMacLockedOverlayOpen()) return;
      if (e.clientX >= window.innerWidth - 14) showDesktopHud();
    }, { passive: true });
    hudEl.addEventListener("mouseenter", () => clearTimeout(hudAutoHideTimer));
    hudEl.addEventListener("mouseleave", () => showDesktopHud());
    if (hudTopNotch) {
      hudTopNotch.addEventListener("mouseenter", () => showDesktopHud());
      hudTopNotch.addEventListener("click", () => showDesktopHud());
    }
  }

  // Drag & Drop File Upload to Remote Mac Desktop
  const dropOverlay = document.getElementById("drop-overlay");
  let dragDepth = 0;

  function hideDropOverlay() {
    dragDepth = 0;
    if (dropOverlay) dropOverlay.classList.add("hidden");
  }

  remoteView.addEventListener("dragenter", (e) => {
    if (isTouchDevice || !e.dataTransfer?.types?.includes("Files")) return;
    e.preventDefault();
    dragDepth++;
    if (dropOverlay) dropOverlay.classList.remove("hidden");
  });
  remoteView.addEventListener("dragover", (e) => {
    if (isTouchDevice || !e.dataTransfer?.types?.includes("Files")) return;
    e.preventDefault();
  });
  remoteView.addEventListener("dragleave", () => {
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0 && dropOverlay) dropOverlay.classList.add("hidden");
  });
  remoteView.addEventListener("drop", async (e) => {
    if (isTouchDevice) return;
    e.preventDefault();
    hideDropOverlay();
    const files = Array.from(e.dataTransfer?.files || []);
    if (!files.length || !getFileTransferDC()) return;
    for (const file of files) {
      await sendFileToRemoteMac(file);
    }
  });
  window.addEventListener("dragend", hideDropOverlay);
  window.addEventListener("drop", (e) => {
    if (dragDepth > 0 || (dropOverlay && !dropOverlay.classList.contains("hidden"))) {
      hideDropOverlay();
    }
  });

  // Two-Way Mac <-> Mac Clipboard Image & File Sync
  let incomingRemoteFile = null;
  let pendingRemoteImageBlob = null;
  const FILE_CHUNK_SIZE = 12000;
  let uploadQueuePromise = Promise.resolve();

  function enqueueUpload(taskFn) {
    const run = uploadQueuePromise.then(() => taskFn());
    uploadQueuePromise = run.catch(() => {});
    return run;
  }

  function getFileTransferDC() {
    if (fileDC && fileDC.readyState === "open") return fileDC;
    if (dc && dc.readyState === "open") return dc;
    return null;
  }

  function sendOnTransferDC(ch, obj) {
    if (!ch || ch.readyState !== "open") {
      throw new Error("transfer_dc_closed");
    }
    ch.send(JSON.stringify(obj));
  }

  function detectMimeType(bytes, fileName = "") {
    if (bytes && bytes.length >= 12) {
      // PNG: 89 50 4E 47 0D 0A 1A 0A
      if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4E && bytes[3] === 0x47 &&
          bytes[4] === 0x0D && bytes[5] === 0x0A && bytes[6] === 0x1A && bytes[7] === 0x0A) {
        return "image/png";
      }
      // JPEG: FF D8 FF
      if (bytes[0] === 0xFF && bytes[1] === 0xD8 && bytes[2] === 0xFF) {
        return "image/jpeg";
      }
      // GIF: 47 49 46 38
      if (bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x38) {
        return "image/gif";
      }
      // WebP: RIFF....WEBP
      if (bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
          bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) {
        return "image/webp";
      }
      // BMP: 42 4D
      if (bytes[0] === 0x42 && bytes[1] === 0x4D) {
        return "image/bmp";
      }
      // TIFF: II*\0 or MM\0*
      if ((bytes[0] === 0x49 && bytes[1] === 0x49 && bytes[2] === 0x2A && bytes[3] === 0x00) ||
          (bytes[0] === 0x4D && bytes[1] === 0x4D && bytes[2] === 0x00 && bytes[3] === 0x2A)) {
        return "image/tiff";
      }
      // PDF: %PDF
      if (bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 && bytes[3] === 0x46) {
        return "application/pdf";
      }
      // ZIP: PK\x03\x04
      if (bytes[0] === 0x50 && bytes[1] === 0x4B && bytes[2] === 0x03 && bytes[3] === 0x04) {
        return "application/zip";
      }
    }
    const ext = (fileName.match(/\.([a-z0-9]+)$/i)?.[1] || "").toLowerCase();
    const extMap = {
      png: "image/png",
      jpg: "image/jpeg",
      jpeg: "image/jpeg",
      webp: "image/webp",
      gif: "image/gif",
      bmp: "image/bmp",
      tif: "image/tiff",
      tiff: "image/tiff",
      svg: "image/svg+xml",
      pdf: "application/pdf",
      zip: "application/zip",
      txt: "text/plain",
      json: "application/json",
      csv: "text/csv",
      mp4: "video/mp4",
      mov: "video/quicktime",
      mp3: "audio/mpeg",
    };
    return extMap[ext] || "application/octet-stream";
  }

  function decodeBase64ToBytes(b64) {
    const bin = atob(b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return bytes;
  }

  async function blobToPngBlob(blob) {
    if (blob.type === "image/png") return blob;
    const url = URL.createObjectURL(blob);
    try {
      const img = await new Promise((resolve, reject) => {
        const el = new Image();
        el.onload = () => resolve(el);
        el.onerror = reject;
        el.src = url;
      });
      const canvas = document.createElement("canvas");
      canvas.width = img.naturalWidth || img.width;
      canvas.height = img.naturalHeight || img.height;
      canvas.getContext("2d").drawImage(img, 0, 0);
      return await new Promise((resolve) => canvas.toBlob(resolve, "image/png"));
    } finally {
      URL.revokeObjectURL(url);
    }
  }

  async function writePngBlobToLocalClipboard(pngBlob) {
    if (!navigator.clipboard?.write || typeof ClipboardItem === "undefined") {
      showToast("当前浏览器不支持写入图片剪贴板");
      return false;
    }
    try {
      await navigator.clipboard.write([new ClipboardItem({ "image/png": pngBlob })]);
      pendingRemoteImageBlob = null;
      showToast("🖼️ 远程图片已同步到本机剪贴板（可直接 ⌘V）");
      return true;
    } catch (_) {
      pendingRemoteImageBlob = pngBlob;
      showToast("🖼️ 收到远程图片，点一下画面即可写入本机剪贴板");
      return false;
    }
  }

  async function copyBase64ImageToLocalClipboard(b64, fileName = "") {
    try {
      const bytes = decodeBase64ToBytes(b64);
      const detected = detectMimeType(bytes, fileName);
      const mime = detected.startsWith("image/") ? detected : "image/png";
      const rawBlob = new Blob([bytes], { type: mime });
      const pngBlob = await blobToPngBlob(rawBlob);
      if (pngBlob) await writePngBlobToLocalClipboard(pngBlob);
    } catch (err) {
      console.warn("copyBase64ImageToLocalClipboard failed:", err);
    }
  }

  function triggerRemoteFileDownload(b64, fileName = "remote-file") {
    try {
      const bytes = decodeBase64ToBytes(b64);
      const mime = detectMimeType(bytes, fileName);
      const blob = new Blob([bytes], { type: mime });
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = fileName || "remote-file";
      a.style.display = "none";
      document.body.appendChild(a);
      a.click();
      document.body.removeChild(a);
      setTimeout(() => URL.revokeObjectURL(url), 10000);
      showToast(`📥 已开始下载远程文件：${fileName}`);
    } catch (err) {
      console.warn("triggerRemoteFileDownload failed:", err);
      showToast(`下载远程文件失败：${fileName}`);
    }
  }

  async function waitForDcDrain(targetDc = null, limit = null) {
    const ch = targetDc || dc;
    const cap = limit ?? (activePairType === "relay" ? 64 * 1024 : 128 * 1024);
    if (!ch || ch.readyState !== "open") return false;
    if (ch.bufferedAmount <= cap) return true;
    return await new Promise((resolve) => {
      const check = () => {
        if (!ch || ch.readyState !== "open") resolve(false);
        else if (ch.bufferedAmount <= cap) resolve(true);
        else setTimeout(check, 12);
      };
      check();
    });
  }

  async function shrinkImageIfLarge(blob) {
    // Fast-compress large opaque images > 200KB; preserve PNG/alpha without white-fill JPEG conversion!
    if (blob.size <= 200 * 1024) return blob;
    const isPng = blob.type === "image/png" || /\.png$/i.test(blob.name || "");
    const mayHaveAlpha = isPng || blob.type === "image/webp" || /\.webp$/i.test(blob.name || "");
    const url = URL.createObjectURL(blob);
    try {
      const img = await new Promise((resolve, reject) => {
        const el = new Image();
        el.onload = () => resolve(el);
        el.onerror = reject;
        el.src = url;
      });
      const maxSide = 1920;
      const w = img.naturalWidth || img.width;
      const h = img.naturalHeight || img.height;
      const needsResize = w > maxSide || h > maxSide;
      if (mayHaveAlpha) {
        if (!needsResize) return blob;
        const scale = maxSide / Math.max(w, h);
        const canvas = document.createElement("canvas");
        canvas.width = Math.max(1, Math.round(w * scale));
        canvas.height = Math.max(1, Math.round(h * scale));
        const ctx = canvas.getContext("2d");
        ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
        const out = await new Promise((resolve) => canvas.toBlob(resolve, "image/png"));
        return out && out.size < blob.size ? out : blob;
      }
      const scale = Math.min(1, maxSide / Math.max(1, w, h));
      const canvas = document.createElement("canvas");
      canvas.width = Math.max(1, Math.round(w * scale));
      canvas.height = Math.max(1, Math.round(h * scale));
      const ctx = canvas.getContext("2d");
      ctx.fillStyle = "#fff";
      ctx.fillRect(0, 0, canvas.width, canvas.height);
      ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
      const out = await new Promise((resolve) => canvas.toBlob(resolve, "image/jpeg", 0.85));
      return out && out.size < blob.size ? out : blob;
    } catch (_) {
      return blob;
    } finally {
      URL.revokeObjectURL(url);
    }
  }

  function sendClipboardImageToRemote(srcBlob) {
    return enqueueUpload(async () => {
      const targetDc = getFileTransferDC();
      if (!targetDc) {
        showToast("远程未连接，无法粘贴图片");
        return;
      }
      showToast("🖼️ 正在极速粘贴图片…");
      const blob = await shrinkImageIfLarge(srcBlob);
      if (blob.size > 20 * 1024 * 1024) {
        showToast("剪贴板图片过大（上限 20MB）");
        return;
      }
      const buf = await blob.arrayBuffer();
      const bytes = new Uint8Array(buf);
      let bin = "";
      for (let i = 0; i < bytes.length; i += 0x8000) {
        bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
      }
      const b64 = btoa(bin);
      try {
        sendOnTransferDC(targetDc, { type: "image_start" });
        for (let i = 0; i < b64.length; i += FILE_CHUNK_SIZE) {
          if (!(await waitForDcDrain(targetDc))) {
            throw new Error("transfer_dc_closed");
          }
          sendOnTransferDC(targetDc, { type: "image_chunk", data: b64.slice(i, i + FILE_CHUNK_SIZE) });
        }
        if (!(await waitForDcDrain(targetDc))) {
          throw new Error("transfer_dc_closed");
        }
        sendOnTransferDC(targetDc, { type: "image_end", clipboardOnly: true });
        showToast(`🖼️ 图片已粘贴（${Math.round(blob.size / 1024)}KB）`);
      } catch (_) {
        showToast("连接已断开，图片传输中止");
      }
    });
  }

  function sendLocalFileToRemoteDesktop(file) {
    return enqueueUpload(async () => {
      const targetDc = getFileTransferDC();
      if (!targetDc) {
        showToast("远程未连接，无法发送文件");
        return;
      }
      if (file.size > 30 * 1024 * 1024) {
        showToast(`文件过大（上限 30MB）：${file.name}`);
        return;
      }
      showToast(`📎 正在直贴：${file.name}…`);
      const bytes = new Uint8Array(await file.arrayBuffer());
      let bin = "";
      for (let i = 0; i < bytes.length; i += 0x8000) {
        bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
      }
      const b64 = btoa(bin);
      try {
        sendOnTransferDC(targetDc, { type: "file_start", name: file.name });
        for (let i = 0; i < b64.length; i += FILE_CHUNK_SIZE) {
          if (!(await waitForDcDrain(targetDc))) {
            throw new Error("transfer_dc_closed");
          }
          sendOnTransferDC(targetDc, { type: "file_chunk", data: b64.slice(i, i + FILE_CHUNK_SIZE) });
        }
        if (!(await waitForDcDrain(targetDc))) {
          throw new Error("transfer_dc_closed");
        }
        sendOnTransferDC(targetDc, { type: "file_end", autoPaste: true });
      } catch (_) {
        showToast(`连接已断开，文件传输中止：${file.name}`);
      }
    });
  }

  window.addEventListener("pointerdown", () => {
    if (dragDepth > 0 || (dropOverlay && !dropOverlay.classList.contains("hidden"))) {
      hideDropOverlay();
    }
    if (pendingRemoteImageBlob) {
      const b = pendingRemoteImageBlob;
      pendingRemoteImageBlob = null;
      writePngBlobToLocalClipboard(b);
    }
  }, { passive: true });

  // Prompt-free paste: Cmd/Ctrl+V lets the browser fire a native `paste` event into a hidden sink,
  // so text/images are read from e.clipboardData WITHOUT Safari's "粘贴" bubble or Chrome's permission prompt.
  const pasteSink = document.createElement("textarea");
  pasteSink.setAttribute("aria-hidden", "true");
  pasteSink.tabIndex = -1;
  pasteSink.style.cssText = "position:fixed;left:-9999px;top:0;width:1px;height:1px;opacity:0;pointer-events:none;";
  document.body.appendChild(pasteSink);
  let pendingPastePayload = null;
  let pendingPasteTimer = null;

  function finishPendingPaste(sendKey) {
    clearTimeout(pendingPasteTimer);
    pendingPasteTimer = null;
    const payload = pendingPastePayload;
    pendingPastePayload = null;
    pasteSink.value = "";
    if (document.activeElement === pasteSink) pasteSink.blur();
    if (sendKey && payload) {
      // Send paired key_down + key_up so quick Cmd+V release NEVER sends key_up before key_down!
      sendInput(payload);
      const upPayload = { ...payload, type: "key_up" };
      setTimeout(() => sendInput(upPayload), 30);
    } else if (!sendKey) {
      sendInput({ type: "release_modifiers" });
    }
  }

  function releaseDesktopInputState() {
    clearTimeout(pendingPasteTimer);
    pendingPasteTimer = null;
    pendingPastePayload = null;
    pasteSink.value = "";
    if (document.activeElement === pasteSink) pasteSink.blur();
    cancelPendingTrailingMove();
    hideDropOverlay();
    for (const btn of Array.from(pressedMouseButtons)) {
      sendInput({ type: "mouse_up", button: btn, x: lastMoveX >= 0 ? lastMoveX : 0.5, y: lastMoveY >= 0 ? lastMoveY : 0.5 });
    }
    pressedMouseButtons.clear();
    pressedNonModifierKeys.clear();
    mappedOptionKeys.clear();
    suppressedEscapeKeyDown = false;
    sendInput({ type: "release_modifiers" });
  }

  window.addEventListener("blur", () => {
    if (!isTouchDevice && !remoteView.classList.contains("hidden")) {
      releaseDesktopInputState();
    }
  });
  document.addEventListener("visibilitychange", () => {
    if (document.hidden && !isTouchDevice && !remoteView.classList.contains("hidden")) {
      releaseDesktopInputState();
    }
  });

  window.addEventListener("paste", (e) => {
    if (isTouchDevice || remoteView.classList.contains("hidden")) return;
    if (document.activeElement === imeProxy) return;
    if (document.activeElement === document.getElementById("mac-locked-pwd")) return;
    if (isUUPanelOpen() || isAppSheetOpen() || isMacLockedOverlayOpen()) return;
    e.preventDefault();
    const cd = e.clipboardData;
    // Collect every pasted file: screenshots/WeChat/browser images (items) AND Finder-copied files (files)
    const files = [];
    for (const it of Array.from(cd?.items || [])) {
      if (it.kind === "file") {
        const f = it.getAsFile();
        if (f) files.push(f);
      }
    }
    for (const f of Array.from(cd?.files || [])) {
      if (!files.some((x) => x.name === f.name && x.size === f.size)) files.push(f);
    }
    const imgFile = files.find((f) => (f.type || "").startsWith("image/") || /\.(png|jpe?g|gif|webp|heic|tiff?|bmp)$/i.test(f.name || ""));
    if (imgFile) {
      // Remote agent auto-pastes images itself, so don't also send Cmd+V
      finishPendingPaste(false);
      sendClipboardImageToRemote(imgFile);
      return;
    }
    // <img src="data:image/..."> inside copied HTML (some apps/web pages)
    const html = cd?.getData("text/html") || "";
    const dataUrl = html.match(/src=["'](data:image\/[a-z+]+;base64,[^"']+)["']/i);
    if (dataUrl) {
      finishPendingPaste(false);
      fetch(dataUrl[1]).then((r) => r.blob()).then((b) => sendClipboardImageToRemote(b));
      return;
    }
    if (files.length) {
      // Non-image files copied in Finder -> send serially so chunks never interleave on Mac!
      finishPendingPaste(false);
      (async () => {
        for (const f of files) {
          await sendLocalFileToRemoteDesktop(f);
        }
      })();
      return;
    }
    const txt = cd?.getData("text/plain") || "";
    if (txt) sendInput({ type: "clipboard", text: txt });
    setTimeout(() => finishPendingPaste(true), txt ? 45 : 0);
  });

  window.addEventListener("keydown", (e) => {
    if (remoteView.classList.contains("hidden")) return;
    if (document.activeElement === imeProxy) return;
    if (document.activeElement === document.getElementById("mac-locked-pwd")) return;
    if (isUUPanelOpen()) {
      if (e.code === "Escape") {
        e.preventDefault();
        closeUUPanel();
      }
      return;
    }
    if (isAppSheetOpen()) {
      if (e.code === "Escape") {
        e.preventDefault();
        closeAppSheet();
      }
      return;
    }
    if (isMacLockedOverlayOpen()) return;
    if (!isTouchDevice && (e.isComposing || e.keyCode === 229)) return;

    // Multi-Monitor Keyboard Shortcuts: Ctrl+Alt+1..4 (direct display jump) & Ctrl+Alt+ArrowLeft/Right (adjacent display)
    if (!isTouchDevice && e.ctrlKey && e.altKey && !e.metaKey && !e.shiftKey) {
      const dispList = window.__myremoteDisplays || [];
      if (dispList.length > 1) {
        const directIdx = { Digit1: 0, Digit2: 1, Digit3: 2, Digit4: 3 }[e.code];
        if (directIdx !== undefined && dispList[directIdx]) {
          e.preventDefault();
          sendInput({ type: "switch_display", id: dispList[directIdx].id });
          showToast(`已切换至 ${dispList[directIdx].main ? "主屏" : "屏 " + dispList[directIdx].index}`);
          return;
        }
        if (e.code === "ArrowLeft" || e.code === "ArrowRight") {
          e.preventDefault();
          const curIdx = Math.max(0, dispList.findIndex((d) => d.active));
          const delta = e.code === "ArrowRight" ? 1 : -1;
          const nextIdx = (curIdx + delta + dispList.length) % dispList.length;
          sendInput({ type: "switch_display", id: dispList[nextIdx].id });
          showToast(`已切换至 ${dispList[nextIdx].main ? "主屏" : "屏 " + dispList[nextIdx].index}`);
          return;
        }
      }
    }

    // Allow Escape to pass to remote Mac when fullscreen keyboard lock is active (Chrome exits fullscreen on long-press Esc!)
    if (e.code === "Escape" && document.fullscreenElement && !keyboardLocked) {
      suppressedEscapeKeyDown = true;
      return;
    }

    const isPrimaryCopyPasteMod = isMacClient
      ? (e.metaKey && !e.ctrlKey && !e.altKey)
      : ((e.metaKey || e.ctrlKey) && !e.altKey);

    // Cmd+V (macOS) / Ctrl|Cmd+V (Windows/Linux): do NOT preventDefault -> browser fires a prompt-free `paste` event into pasteSink
    if (!isTouchDevice && isPrimaryCopyPasteMod && e.code === "KeyV") {
      if (e.repeat) { e.preventDefault(); return; }
      pendingPastePayload = buildKeyPayload("key_down", e);
      pasteSink.value = "";
      pasteSink.focus({ preventScroll: true });
      clearTimeout(pendingPasteTimer);
      // Fallback: wait up to 1800ms so Apple Universal Clipboard (iPhone -> Mac) can finish pulling before Cmd+V
      pendingPasteTimer = setTimeout(() => finishPendingPaste(true), 1800);
      return;
    }

    e.preventDefault();

    // Option+Tab -> Remote Cmd+Tab (App Switcher) | Option+Space -> Remote Cmd+Space (Spotlight)
    if (!isTouchDevice && e.altKey && (e.code === "Tab" || e.code === "Space")) {
      if (!mappedOptionKeys.has(e.code)) {
        mappedOptionKeys.add(e.code);
        sendInput({ type: "key_up", code: "AltLeft", key: "Alt", meta: false, ctrl: false, alt: false, shift: e.shiftKey });
      }
      sendInput({ type: "key_down", code: e.code, key: e.key, meta: true, ctrl: false, alt: false, shift: e.shiftKey });
      return;
    }

    if (!isTouchDevice && !MODIFIER_CODES.has(e.code)) {
      pressedNonModifierKeys.set(e.code, e.key);
    }
    sendInput(buildKeyPayload("key_down", e));

    // Seamless Auto-Clipboard on Cmd+C (macOS) / Ctrl|Cmd+C (non-macOS) -> pull remote Mac clipboard silently
    if (!isTouchDevice && isPrimaryCopyPasteMod && e.code === "KeyC") {
      setTimeout(() => {
        if (!dc || dc.readyState !== "open") return;
        pendingSilentClipboardPulls++;
        sendInput({ type: "get_clipboard", silent: true });
      }, 180);
    }
  });

  window.addEventListener("keyup", (e) => {
    if (remoteView.classList.contains("hidden")) return;
    if (document.activeElement === imeProxy) return;
    if (document.activeElement === document.getElementById("mac-locked-pwd")) return;
    if (isUUPanelOpen() || isAppSheetOpen() || isMacLockedOverlayOpen()) return;
    if (!isTouchDevice && (e.isComposing || e.keyCode === 229)) return;

    if (e.code === "Escape" && (suppressedEscapeKeyDown || (document.fullscreenElement && !keyboardLocked))) {
      suppressedEscapeKeyDown = false;
      return;
    }

    e.preventDefault();
    // Suppress raw KeyV keyup while pendingPastePayload is active (finishPendingPaste sends paired key_down/key_up)
    if (!isTouchDevice && e.code === "KeyV" && pendingPastePayload) {
      return;
    }
    if (!isTouchDevice && mappedOptionKeys.has(e.code)) {
      mappedOptionKeys.delete(e.code);
      sendInput({ type: "key_up", code: e.code, key: e.key, meta: true, ctrl: false, alt: false, shift: e.shiftKey });
      return;
    }
    if (!isTouchDevice && !MODIFIER_CODES.has(e.code)) {
      pressedNonModifierKeys.delete(e.code);
    }
    sendInput(buildKeyPayload("key_up", e));

    // macOS browsers swallow keyup for non-modifier keys released while Cmd is held -> flush lingering keys on Meta release!
    if (!isTouchDevice && (e.code === "MetaLeft" || e.code === "MetaRight") && pressedNonModifierKeys.size > 0) {
      for (const [code, key] of Array.from(pressedNonModifierKeys.entries())) {
        sendInput({ type: "key_up", code, key, meta: false, ctrl: e.ctrlKey, alt: e.altKey, shift: e.shiftKey });
      }
      pressedNonModifierKeys.clear();
    }
  });

  // Mobile Touch Control (Direct Touch, Trackpad, Pinch-to-Zoom & Pan)
  let touchStartTime = 0;
  let touchMoved = false;
  let lastTouchX = 0;
  let lastTouchY = 0;
  let touchCount = 0;
  let directDragging = false;
  let lastTapTime = 0;
  let lastTapX = 0;
  let lastTapY = 0;
  let scrollVelX = 0;
  let scrollVelY = 0;
  let lastMoveTs = 0;
  let scrollInertiaRaf = 0;

  function stopScrollInertia() {
    if (scrollInertiaRaf) {
      cancelAnimationFrame(scrollInertiaRaf);
      scrollInertiaRaf = 0;
    }
    scrollVelX = 0;
    scrollVelY = 0;
  }

  function startScrollInertia() {
    if (Math.hypot(scrollVelX, scrollVelY) < 1.2) return;
    const step = () => {
      scrollVelX *= 0.90;
      scrollVelY *= 0.90;
      const sx = Math.round(scrollVelX);
      const sy = Math.round(scrollVelY);
      if (Math.abs(scrollVelX) < 0.6 && Math.abs(scrollVelY) < 0.6) {
        scrollInertiaRaf = 0;
        return;
      }
      if (sx !== 0 || sy !== 0) {
        sendInput({ type: "wheel", dx: sx, dy: sy });
      }
      scrollInertiaRaf = requestAnimationFrame(step);
    };
    scrollInertiaRaf = requestAnimationFrame(step);
  }

  // Viewport Zoom & Pan state
  let viewScale = 1;
  let viewPanX = 0;
  let viewPanY = 0;
  let pinchStartDist = 0;
  let pinchStartScale = 1;
  let pinchStartMidX = 0;
  let pinchStartMidY = 0;
  let pinchStartPanX = 0;
  let pinchStartPanY = 0;

  function applyViewTransform() {
    if (viewScale <= 1.02) {
      viewScale = 1;
      viewPanX = 0;
      viewPanY = 0;
    } else {
      const rect = videoWrap.getBoundingClientRect();
      const maxX = (rect.width * (viewScale - 1)) / 2;
      const maxY = (rect.height * (viewScale - 1)) / 2;
      viewPanX = Math.max(-maxX, Math.min(maxX, viewPanX));
      viewPanY = Math.max(-maxY, Math.min(maxY, viewPanY));
    }
    if (viewScale === 1 && viewPanX === 0 && viewPanY === 0) {
      videoEl.style.transform = "";
    } else {
      const dpr = window.devicePixelRatio || 1;
      const px = Math.round(viewPanX * dpr) / dpr;
      const py = Math.round(viewPanY * dpr) / dpr;
      videoEl.style.transform = `translate(${px}px, ${py}px) scale(${viewScale})`;
    }
    zoomBtn.textContent = `${viewScale.toFixed(1)}x`;
    if (isTouchDevice) {
      savedViewScale = viewScale;
      localStorage.setItem("myremote_view_scale", String(Number(viewScale.toFixed(2))));
    }
  }

  function touchDist(t1, t2) {
    return Math.hypot(t2.clientX - t1.clientX, t2.clientY - t1.clientY);
  }

  videoWrap.addEventListener("touchstart", (e) => {
    stopScrollInertia();
    lastMoveTs = performance.now();
    // Do NOT call e.preventDefault() in touchstart on iOS: it cancels user-activation and blocks imeProxy.focus()!
    touchCount = e.touches.length;
    touchStartTime = performance.now();
    touchMoved = false;
    directDragging = false;

    if (e.touches.length === 2) {
      const [t1, t2] = [e.touches[0], e.touches[1]];
      pinchStartDist = touchDist(t1, t2) || 1;
      pinchStartScale = viewScale;
      pinchStartMidX = (t1.clientX + t2.clientX) / 2;
      pinchStartMidY = (t1.clientY + t2.clientY) / 2;
      pinchStartPanX = viewPanX;
      pinchStartPanY = viewPanY;
      return;
    }

    const t = e.touches[0];
    lastTouchX = t.clientX;
    lastTouchY = t.clientY;
    if (touchMode === "direct" && touchCount === 1) {
      const { x, y } = getVideoNormalizedCoords(t.clientX, t.clientY);
      vCursorX = x;
      vCursorY = y;
      sendInput({ type: "mouse_move", x, y });
    }
  }, { passive: false });

  videoWrap.addEventListener("touchmove", (e) => {
    e.preventDefault();

    if (e.touches.length === 2) {
      const [t1, t2] = [e.touches[0], e.touches[1]];
      const dist = touchDist(t1, t2);
      const midX = (t1.clientX + t2.clientX) / 2;
      const midY = (t1.clientY + t2.clientY) / 2;
      if (Math.abs(dist - pinchStartDist) > 6 || Math.hypot(midX - pinchStartMidX, midY - pinchStartMidY) > 6) {
        touchMoved = true;
      }
      viewScale = Math.min(4, Math.max(1, pinchStartScale * (dist / pinchStartDist)));
      viewPanX = pinchStartPanX + (midX - pinchStartMidX);
      viewPanY = pinchStartPanY + (midY - pinchStartMidY);
      applyViewTransform();
      return;
    }

    const t = e.touches[0];
    const dx = t.clientX - lastTouchX;
    const dy = t.clientY - lastTouchY;
    if (Math.abs(dx) > 3 || Math.abs(dy) > 3) touchMoved = true;
    lastTouchX = t.clientX;
    lastTouchY = t.clientY;

    if (touchMode === "direct") {
      // Natural iPhone-style 1-finger swipe = smooth scroll inside the remote Mac app!
      // Long-press (>350ms before moving) = left-button drag.
      const heldLong = !directDragging && (performance.now() - touchStartTime > 350);
      if (heldLong) {
        directDragging = true;
        sendInput({ type: "mouse_down", button: 0, x: vCursorX, y: vCursorY });
      }
      if (directDragging) {
        const { x, y } = getVideoNormalizedCoords(t.clientX, t.clientY);
        vCursorX = x;
        vCursorY = y;
        const nowMove = performance.now();
        if (nowMove - lastMoveSent >= 16) {
          lastMoveSent = nowMove;
          sendInput({ type: "mouse_move", x, y });
        }
      } else {
        // Natural 1:1 iOS-paced smooth wheel scroll coalesced to 16ms so 120Hz ProMotion never floods pointerDC
        const nowTs = performance.now();
        const dt = Math.max(8, nowTs - lastMoveTs);
        lastMoveTs = nowTs;
        const stepX = dx * 1.15;
        const stepY = dy * 1.15;
        scrollVelX = scrollVelX * 0.45 + (stepX * (16 / dt)) * 0.55;
        scrollVelY = scrollVelY * 0.45 + (stepY * (16 / dt)) * 0.55;
        wheelAccX += stepX;
        wheelAccY += stepY;
        if (!wheelFlushTimer) {
          wheelFlushTimer = setTimeout(flushWheelCoalesced, 16);
        }
      }
    } else {
      const rect = videoEl.getBoundingClientRect();
      vCursorX = Math.min(1, Math.max(0, vCursorX + (dx * 1.4) / rect.width));
      vCursorY = Math.min(1, Math.max(0, vCursorY + (dy * 1.4) / rect.height));
      const nowMove = performance.now();
      if (nowMove - lastMoveSent >= 16) {
        lastMoveSent = nowMove;
        sendInput({ type: "mouse_move", x: vCursorX, y: vCursorY });
      }
    }
  }, { passive: false });

  videoWrap.addEventListener("touchend", (e) => {
    if (directDragging) {
      e.preventDefault();
      directDragging = false;
      sendInput({ type: "mouse_up", button: 0, x: vCursorX, y: vCursorY });
      return;
    }
    if (touchMoved && touchMode === "direct" && !directDragging && e.touches.length === 0) {
      if (performance.now() - lastMoveTs < 90) {
        startScrollInertia();
      }
    }
    const elapsed = performance.now() - touchStartTime;
    if (!touchMoved && elapsed < 320 && e.touches.length === 0) {
      const btn = touchCount >= 2 ? 2 : 0;
      notifyNative({ type: "haptic", style: btn === 2 ? "medium" : "light" });
      sendInput({ type: "mouse_down", button: btn, x: vCursorX, y: vCursorY });
      setTimeout(() => sendInput({ type: "mouse_up", button: btn, x: vCursorX, y: vCursorY }), 35);

      // Synchronous double-tap on any textbox opens iOS keyboard 100% reliably (no preventDefault before focus!)
      if (btn === 0 && touchMode === "direct") {
        const now = performance.now();
        const dist = Math.hypot(vCursorX - lastTapX, vCursorY - lastTapY);
        if (now - lastTapTime < 420 && dist < 0.10) {
          lastTapTime = 0;
          if (!imeOpen) {
            openImeKeyboard();
            e.preventDefault();
            return;
          }
        } else {
          lastTapTime = now;
          lastTapX = vCursorX;
          lastTapY = vCursorY;
        }
      }
    }
    e.preventDefault();
  }, { passive: false });

  zoomBtn.addEventListener("click", () => {
    if (viewScale > 1.05) {
      viewScale = 1;
      viewPanX = 0;
      viewPanY = 0;
    } else {
      viewScale = 2.0;
    }
    applyViewTransform();
  });

  touchTypeBtn.addEventListener("click", () => {
    touchMode = touchMode === "direct" ? "trackpad" : "direct";
    touchTypeBtn.textContent = touchMode === "direct" ? "直触模式" : "触控板";
  });

  // Mobile Quick Keys
  mobileBar.querySelectorAll("[data-combo]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const combo = btn.dataset.combo;
      const parts = combo.split("+");
      const mainKey = parts[parts.length - 1];
      const meta = parts.includes("Meta");
      const ctrl = parts.includes("Ctrl");
      const alt = parts.includes("Alt");
      const shift = parts.includes("Shift");
      const code = mainKey.length === 1 ? "Key" + mainKey.toUpperCase() : mainKey;
      sendInput({ type: "key_down", code, key: mainKey, meta, ctrl, alt, shift });
      setTimeout(() => sendInput({ type: "key_up", code, key: mainKey, meta, ctrl, alt, shift }), 40);
    });
  });

  openKbBtn.addEventListener("click", openImeKeyboard);
  kbFab.addEventListener("click", openImeKeyboard);
  imeProxy.addEventListener("blur", () => {
    if (!imeOpen) return;
    // Ignore spurious focus bounce right after opening keyboard
    if (performance.now() - imeOpenedAt < 450) {
      setTimeout(() => { if (imeOpen) imeProxy.focus({ preventScroll: true }); }, 20);
      return;
    }
    closeImeKeyboard();
  });

  // Direct IME bridge: Pinyin / Voice / English / Backspace / Enter go straight into the remote Mac's active textbox!
  imeProxy.addEventListener("compositionstart", () => {
    imeComposing = true;
  });
  imeProxy.addEventListener("compositionend", () => {
    imeComposing = false;
    const text = imeProxy.value.startsWith(" ") ? imeProxy.value.slice(1) : imeProxy.value;
    if (text) sendInput({ type: "text", text });
    resetImeProxy();
  });
  imeProxy.addEventListener("input", () => {
    if (imeComposing) return;
    const val = imeProxy.value;
    if (val.length === 0) {
      sendInput({ type: "key_down", code: "Backspace", key: "Backspace" });
      setTimeout(() => sendInput({ type: "key_up", code: "Backspace", key: "Backspace" }), 30);
      resetImeProxy();
      return;
    }
    const text = val.startsWith(" ") ? val.slice(1) : val;
    if (text) sendInput({ type: "text", text });
    resetImeProxy();
  });
  imeProxy.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !imeComposing) {
      e.preventDefault();
      sendInput({ type: "key_down", code: "Enter", key: "Enter" });
      setTimeout(() => sendInput({ type: "key_up", code: "Enter", key: "Enter" }), 35);
    }
  });

  // Dedicated MacBook-style Trackpad Dock events (iPhone Portrait)
  let padStartTs = 0;
  let padMoved = false;
  let padLastX = 0;
  let padLastY = 0;
  let padFingerCount = 0;

  trackpadSurface.addEventListener("touchstart", (e) => {
    e.preventDefault();
    padFingerCount = e.touches.length;
    padStartTs = performance.now();
    padMoved = false;
    padLastX = e.touches[0].clientX;
    padLastY = e.touches[0].clientY;
  }, { passive: false });

  trackpadSurface.addEventListener("touchmove", (e) => {
    e.preventDefault();
    const t = e.touches[0];
    const dx = t.clientX - padLastX;
    const dy = t.clientY - padLastY;
    if (Math.abs(dx) > 2 || Math.abs(dy) > 2) padMoved = true;
    padLastX = t.clientX;
    padLastY = t.clientY;

    if (e.touches.length === 2) {
      sendInput({ type: "wheel", dx: Math.round(dx * 2.5), dy: Math.round(dy * 2.5) });
      return;
    }
    const rect = trackpadSurface.getBoundingClientRect();
    vCursorX = Math.min(1, Math.max(0, vCursorX + (dx * 1.45) / rect.width));
    vCursorY = Math.min(1, Math.max(0, vCursorY + (dy * 1.45) / rect.height));
    sendInput({ type: "mouse_move", x: vCursorX, y: vCursorY });
  }, { passive: false });

  trackpadSurface.addEventListener("touchend", (e) => {
    e.preventDefault();
    const elapsed = performance.now() - padStartTs;
    if (!padMoved && elapsed < 260 && e.touches.length === 0) {
      const btn = padFingerCount >= 2 ? 2 : 0;
      sendInput({ type: "mouse_down", button: btn, x: vCursorX, y: vCursorY });
      setTimeout(() => sendInput({ type: "mouse_up", button: btn, x: vCursorX, y: vCursorY }), 35);
    }
  }, { passive: false });

  padLeftBtn.addEventListener("touchstart", (e) => {
    e.preventDefault();
    sendInput({ type: "mouse_down", button: 0, x: vCursorX, y: vCursorY });
  }, { passive: false });
  padLeftBtn.addEventListener("touchend", (e) => {
    e.preventDefault();
    sendInput({ type: "mouse_up", button: 0, x: vCursorX, y: vCursorY });
  }, { passive: false });

  padRightBtn.addEventListener("touchstart", (e) => {
    e.preventDefault();
    sendInput({ type: "mouse_down", button: 2, x: vCursorX, y: vCursorY });
  }, { passive: false });
  padRightBtn.addEventListener("touchend", (e) => {
    e.preventDefault();
    sendInput({ type: "mouse_up", button: 2, x: vCursorX, y: vCursorY });
  }, { passive: false });

  function triggerAppZoom(action) {
    if (action === "in") {
      appZoomSteps = Math.min(8, appZoomSteps + 1);
    } else if (action === "out") {
      appZoomSteps = Math.max(-5, appZoomSteps - 1);
    } else {
      appZoomSteps = 0;
    }
    localStorage.setItem("myremote_zoom_steps", String(appZoomSteps));
    sendInput({ type: "app_zoom", action });
  }

  // Mac App Switcher & Quick Navigation Drawer (Running + All Installed Apps)
  let activeAppTab = "running";
  let cachedRunningApps = [];
  let cachedAllApps = [];

  function switchAppTab(tab) {
    activeAppTab = tab;
    tabRunning.classList.toggle("active", tab === "running");
    tabAll.classList.toggle("active", tab === "all");
    if (tab === "running") {
      if (cachedRunningApps.length) renderRunningApps(cachedRunningApps);
      else appGrid.innerHTML = `<div class="app-loading">正在读取运行中的应用...</div>`;
      sendInput({ type: "list_apps" });
    } else {
      if (cachedAllApps.length) renderAllApps(cachedAllApps);
      else appGrid.innerHTML = `<div class="app-loading">正在扫描 Mac 全部应用...</div>`;
      sendInput({ type: "list_all_apps" });
    }
  }

  function openAppSheet() {
    appSheetBackdrop.classList.remove("hidden");
    switchAppTab("running");
  }

  function closeAppSheet() {
    appSheetBackdrop.classList.add("hidden");
  }

  function renderRunningApps(apps) {
    if (!apps.length) {
      appGrid.innerHTML = `<div class="app-loading">未检测到运行中的应用</div>`;
      return;
    }
    appGrid.innerHTML = "";
    apps.forEach((app) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "app-card" + (app.active ? " active" : "");
      btn.textContent = (app.active ? "● " : "") + (app.name || "App");
      btn.onclick = () => {
        notifyNative({ type: "haptic", style: "light" });
        sendInput({ type: "activate_app", pid: app.pid });
        closeAppSheet();
      };
      appGrid.appendChild(btn);
    });
  }

  function renderAllApps(apps) {
    if (!apps.length) {
      appGrid.innerHTML = `<div class="app-loading">未扫描到已安装应用</div>`;
      return;
    }
    appGrid.innerHTML = "";
    apps.forEach((app) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "app-card";
      btn.textContent = app.name || "App";
      btn.onclick = () => {
        notifyNative({ type: "haptic", style: "medium" });
        sendInput({ type: "open_app", path: app.path });
        showToast("正在打开 " + (app.name || "应用"));
        closeAppSheet();
      };
      appGrid.appendChild(btn);
    });
  }

  tabRunning.addEventListener("click", () => switchAppTab("running"));
  tabAll.addEventListener("click", () => switchAppTab("all"));

  fabAppsBtn.addEventListener("click", openAppSheet);
  appSheetClose.addEventListener("click", closeAppSheet);
  appSheetBackdrop.addEventListener("click", (e) => {
    if (e.target === appSheetBackdrop) closeAppSheet();
  });
  appSheetBackdrop.querySelectorAll("[data-quick]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const action = btn.dataset.quick;
      sendInput({ type: "quick_action", action });
      closeAppSheet();
      if (action === "spotlight") {
        setTimeout(openImeKeyboard, 260);
      }
    });
  });

  // HUD buttons
  qualitySelect.addEventListener("change", () => {
    manualQualityPicked = true;
    sendQuality(qualitySelect.value);
  });
  fontUpBtn.addEventListener("click", () => triggerAppZoom("in"));
  fabFontUp.addEventListener("click", () => triggerAppZoom("in"));
  fontDownBtn.addEventListener("click", () => triggerAppZoom("out"));
  fabFontDown.addEventListener("click", () => triggerAppZoom("out"));
  fontResetBtn.addEventListener("click", () => triggerAppZoom("reset"));
  padToggleBtn.addEventListener("click", () => {
    const isOpen = !trackpadDock.classList.contains("hidden");
    setPortraitPad(!isOpen);
    if (!isOpen) mobileBar.classList.add("active");
  });
  hudHideBtn.addEventListener("click", () => {
    hudEl.classList.add("hidden");
    hudTogglePill.classList.remove("hidden");
  });
  hudTogglePill.addEventListener("click", () => {
    hudTogglePill.classList.add("hidden");
    hudEl.classList.remove("hidden");
  });
  fsBtn.addEventListener("click", () => {
    if (!document.fullscreenElement) {
      remoteView.requestFullscreen?.().catch(() => {});
    } else {
      document.exitFullscreen?.().catch(() => {});
    }
  });
  clipBtn.addEventListener("click", async () => {
    try {
      const text = await navigator.clipboard.readText();
      if (text) {
        sendInput({ type: "clipboard", text });
        showToast("已发送到 Mac 剪贴板");
      }
    } catch {
      const text = prompt("粘贴要发送到远程 Mac 的文字：");
      if (text) {
        sendInput({ type: "clipboard", text });
        showToast("已发送到 Mac 剪贴板");
      }
    }
  });
  pullClipBtn.addEventListener("click", () => {
    sendInput({ type: "get_clipboard", silent: false });
  });
  const hudAppsBtn = document.getElementById("hud-apps-btn");
  if (hudAppsBtn) {
    hudAppsBtn.addEventListener("click", () => openAppSheet());
  }

  disconnectBtn.addEventListener("click", () => disconnectRemote(true));

  // Login / Auto-login
  loginForm.addEventListener("submit", async (e) => {
    e.preventDefault();
    loginError.textContent = "";
    try {
      await authenticate(passInput.value.trim());
      showView(dashView);
      connectSignaling();
    } catch (err) {
      loginError.textContent = err.message || "登录失败";
    }
  });

  logoutBtn.addEventListener("click", () => {
    signalingGen++;
    manualDisconnect = true;
    pendingConnectAfterWSOpen = null;
    pendingAutoConnect = false;
    disconnectRemote(true, false);
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
    clearTimeout(autoReconnectTimer);
    autoReconnectTimer = null;
    clearWSPing();
    localStorage.removeItem("myremote_pass");
    password = "";
    wsToken = "";
    wsTokenExpiresAt = 0;
    if (ws) {
      ws.onopen = null;
      ws.onclose = null;
      ws.onmessage = null;
      ws.onerror = null;
      try { ws.close(); } catch (_) {}
      ws = null;
    }
    if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
    showView(loginView);
  });

  // Native iOS App JS Bridge (invoked by SwiftUI floating orb, edge swipe, clipboard & PhotosPicker)
  window.myremoteBridge = {
    openApps: () => {
      notifyNative({ type: "haptic", style: "light" });
      openAppSheet();
    },
    openKeyboard: () => {
      notifyNative({ type: "haptic", style: "light" });
      openImeKeyboard();
    },
    zoomIn: () => {
      notifyNative({ type: "haptic", style: "light" });
      triggerAppZoom("in");
    },
    zoomOut: () => {
      notifyNative({ type: "haptic", style: "light" });
      triggerAppZoom("out");
    },
    zoomReset: () => {
      notifyNative({ type: "haptic", style: "medium" });
      triggerAppZoom("reset");
    },
    sendBack: () => {
      notifyNative({ type: "haptic", style: "medium" });
      sendInput({ type: "key_down", code: "BracketLeft", key: "[", meta: true });
      setTimeout(() => sendInput({ type: "key_up", code: "BracketLeft", key: "[", meta: true }), 35);
      showToast("已返回上一页 (⌘[)");
    },
    showAllWindows: () => {
      notifyNative({ type: "haptic", style: "medium" });
      sendInput({ type: "quick_action", action: "mission_control" });
    },
    toggleDesktop: () => {
      notifyNative({ type: "haptic", style: "medium" });
      sendInput({ type: "quick_action", action: "desktop" });
    },
    openUUPanel: (tab) => {
      notifyNative({ type: "haptic", style: "light" });
      openUUPanel(tab || "display");
    },
    syncClipboardToMac: (text) => {
      if (text && dc && dc.readyState === "open") {
        sendInput({ type: "clipboard", text });
      }
    },
    pullClipboardFromMac: () => {
      notifyNative({ type: "haptic", style: "light" });
      sendInput({ type: "get_clipboard", silent: false });
    },
    sendImageBase64: (b64) => enqueueUpload(async () => {
      const targetDc = getFileTransferDC();
      if (!targetDc) {
        showToast("请先连接 Mac");
        return;
      }
      showToast("正在传图到 Mac...");
      try {
        sendOnTransferDC(targetDc, { type: "image_start" });
        for (let i = 0; i < b64.length; i += FILE_CHUNK_SIZE) {
          if (!(await waitForDcDrain(targetDc))) {
            throw new Error("transfer_dc_closed");
          }
          sendOnTransferDC(targetDc, { type: "image_chunk", data: b64.slice(i, i + FILE_CHUNK_SIZE) });
        }
        if (!(await waitForDcDrain(targetDc))) {
          throw new Error("transfer_dc_closed");
        }
        sendOnTransferDC(targetDc, { type: "image_end" });
      } catch (_) {
        showToast("连接已断开，图片传输中止");
      }
    }),
    sendDirectText: (text) => {
      if (text) sendInput({ type: "text", text });
    },
    sendDirectBackspace: () => {
      sendInput({ type: "key_down", code: "Backspace", key: "Backspace" });
      setTimeout(() => sendInput({ type: "key_up", code: "Backspace", key: "Backspace" }), 30);
    },
    sendDirectEnter: () => {
      sendInput({ type: "key_down", code: "Enter", key: "Enter" });
      setTimeout(() => sendInput({ type: "key_up", code: "Enter", key: "Enter" }), 35);
    },
    setNativeKeyboardHeight: (kbHeight) => {
      if (kbHeight > 0) {
        imeOpen = true;
        remoteView.classList.add("ime-open");
        remoteView.style.top = "0px";
        remoteView.style.height = `${Math.max(180, window.innerHeight - kbHeight)}px`;
      } else {
        imeOpen = false;
        remoteView.classList.remove("ime-open");
        remoteView.style.top = "";
        remoteView.style.height = "";
      }
    },
    autoConnectFirst: () => {
      if (currentTargetId) return;
      if (lastOnlineDevices.length > 0) {
        startRemoteSession(lastOnlineDevices[0].id);
      } else {
        pendingAutoConnect = true;
      }
    },
    disconnect: () => {
      disconnectRemote(false);
    },
  };

  // ==================== Remote Control Center Wiring ====================
  const uuBackdrop = document.getElementById("uu-panel-backdrop");
  const uuCloseBtn = document.getElementById("uu-panel-close");
  const uuDisplayList = document.getElementById("uu-display-list");
  const uuFileInput = document.getElementById("uu-file-input");
  const uuUploadBtn = document.getElementById("uu-upload-btn");
  const uuPanelUploadBtn = document.getElementById("uu-panel-upload-btn");
  const uuKeyframeBtn = document.getElementById("uu-keyframe-btn");
  const uuPanelDisconnectBtn = document.getElementById("uu-panel-disconnect-btn");

  function setUUTab(tabName) {
    document.querySelectorAll(".uu-ptab").forEach((b) => {
      b.classList.toggle("active", b.dataset.uuTab === tabName);
    });
    document.querySelectorAll(".uu-section").forEach((s) => {
      s.classList.toggle("hidden", s.dataset.uuSection !== tabName);
    });
    if (tabName === "display") {
      sendInput({ type: "list_displays" });
      document.querySelectorAll("[data-uu-screen]").forEach((b) => {
        b.classList.toggle("active", (b.dataset.uuScreen === "portrait") === macPortraitMode);
      });
      document.querySelectorAll("[data-uu-quality]").forEach((b) => {
        b.classList.toggle("active", b.dataset.uuQuality === qualitySelect.value);
      });
      document.querySelectorAll("[data-uu-cursor]").forEach((b) => {
        b.classList.toggle("active", (b.dataset.uuCursor === "show") === preferRemoteCursor);
      });
      syncAudioDrawerUI();
    }
  }

  function openUUPanel(tabName = "display") {
    if (!uuBackdrop) return;
    setUUTab(tabName);
    uuBackdrop.classList.remove("hidden");
  }

  function closeUUPanel() {
    if (!uuBackdrop) return;
    uuBackdrop.classList.add("hidden");
  }

  function renderDisplayList(displays) {
    if (!uuDisplayList) return;
    if (!displays.length) {
      uuDisplayList.innerHTML = `<button class="uu-seg-btn active" type="button">主显示器</button>`;
      return;
    }
    uuDisplayList.innerHTML = "";
    displays.forEach((d) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "uu-seg-btn" + (d.active ? " active" : "");
      btn.textContent = `${d.main ? "主显示器" : `显示器 ${d.index}`} (${d.width}×${d.height})`;
      btn.onclick = () => {
        macPortraitMode = false;
        sendInput({ type: "switch_display", id: d.id });
        showToast(`已切换到${d.main ? "主显示器" : `显示器 ${d.index}`}`);
        closeUUPanel();
      };
      uuDisplayList.appendChild(btn);
    });
  }

  async function sendFileToRemoteMac(file) {
    if (!getFileTransferDC()) {
      showToast("请先连接远程 Mac");
      return;
    }
    if (file.type && file.type.startsWith("image/")) {
      await sendClipboardImageToRemote(file);
    } else {
      await sendLocalFileToRemoteDesktop(file);
    }
  }

  document.querySelectorAll(".uu-trigger").forEach((btn) => {
    btn.addEventListener("click", () => openUUPanel(btn.dataset.uuTab || "display"));
  });
  document.querySelectorAll(".uu-ptab").forEach((btn) => {
    btn.addEventListener("click", () => setUUTab(btn.dataset.uuTab || "display"));
  });
  if (uuCloseBtn) uuCloseBtn.addEventListener("click", closeUUPanel);
  if (uuBackdrop) {
    uuBackdrop.addEventListener("click", (e) => {
      if (e.target === uuBackdrop) closeUUPanel();
    });
  }

  document.querySelectorAll("[data-uu-quality]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const preset = btn.dataset.uuQuality;
      manualQualityPicked = true;
      qualitySelect.value = preset;
      const presetMap = { fast: 3000, low: RELAY_MAX_KBPS, balanced: 16000, ultra: 24000 };
      const requestedKbps = presetMap[preset] || 24000;
      sendQuality(preset);
      document.querySelectorAll("[data-uu-quality]").forEach((b) => b.classList.toggle("active", b === btn));
      if (activePairType === "relay" && requestedKbps > RELAY_MAX_KBPS) {
        showToast(`当前中继上限 ${(RELAY_MAX_KBPS / 1000).toFixed(1)}M，切回 P2P 后自动升至 ${Math.round(requestedKbps / 1000)}M`);
      } else {
        showToast(`已切换画质：${btn.textContent}`);
      }
    });
  });

  document.querySelectorAll("[data-uu-fps]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const fpsVal = parseInt(btn.dataset.uuFps, 10) || 60;
      sendInput({ type: "set_fps", fps: fpsVal });
      document.querySelectorAll("[data-uu-fps]").forEach((b) => b.classList.toggle("active", b === btn));
      showToast(`已切换帧率上限：${fpsVal} FPS`);
    });
  });

  document.querySelectorAll("[data-uu-res]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const maxW = parseInt(btn.dataset.uuRes, 10) || 2560;
      sendInput({ type: "set_res", max_width: maxW });
      document.querySelectorAll("[data-uu-res]").forEach((b) => b.classList.toggle("active", b === btn));
      showToast(`已切换分辨率：${btn.textContent}`);
    });
  });

  document.querySelectorAll("[data-uu-screen]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const mode = btn.dataset.uuScreen;
      macPortraitMode = mode === "portrait";
      sendInput({ type: "display_mode", mode });
      document.querySelectorAll("[data-uu-screen]").forEach((b) => b.classList.toggle("active", b === btn));
      showToast(mode === "portrait" ? "已切换为手机竖屏定制模式" : "已切换为 Mac 横屏原屏（支持双指缩放）");
      closeUUPanel();
    });
  });

  document.querySelectorAll("[data-uu-fit]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const fit = btn.dataset.uuFit || "contain";
      videoEl.style.objectFit = fit;
      document.querySelectorAll("[data-uu-fit]").forEach((b) => b.classList.toggle("active", b === btn));
      showToast(fit === "cover" ? "画面已切换：铺满裁切" : "画面已切换：完整适应");
    });
  });

  // Match Local Screen Aspect Ratio toggle
  document.querySelectorAll("[data-uu-aspect]").forEach((b) => {
    b.addEventListener("click", () => {
      const mode = b.dataset.uuAspect;
      document.querySelectorAll("[data-uu-aspect]").forEach((btn) => btn.classList.toggle("active", btn === b));
      if (mode === "match") {
        pendingAspectMatch = true;
        sendInput({ type: "list_resolutions" });
      } else {
        pendingAspectMatch = false;
        if (desktopOriginalResId) {
          sendInput({ type: "set_display_resolution", id: desktopOriginalResId });
        }
        showToast("已恢复远程 Mac 原始屏幕比例");
      }
      closeUUPanel();
    });
  });

  let preferRemoteCursor = false;
  document.querySelectorAll("[data-uu-cursor]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const show = btn.dataset.uuCursor === "show";
      preferRemoteCursor = show;
      sendInput({ type: "set_cursor", show });
      videoEl.style.cursor = show ? "none" : "default";
      document.querySelectorAll("[data-uu-cursor]").forEach((b) => b.classList.toggle("active", b === btn));
      showToast(show ? "已开启远程光标" : "已隐藏远程光标（0ms 本机光标）");
    });
  });

  document.querySelectorAll("[data-uu-audio]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const enabled = btn.dataset.uuAudio === "on";
      remoteAudioEnabled = enabled;
      videoEl.muted = !enabled;
      if (enabled) {
        try {
          await videoEl.play();
        } catch (_) {
          videoEl.muted = true;
          remoteAudioEnabled = false;
          syncAudioDrawerUI();
          sendInput({ type: "audio_enabled", enabled: false });
          videoEl.play().catch(() => {});
          showToast("🔇 浏览器拦截自动播放声音，请点击画面后再试");
          return;
        }
      }
      sendInput({ type: "audio_enabled", enabled });
      syncAudioDrawerUI();
      showToast(enabled ? "🔊 已开启 Mac 系统声音" : "🔇 已静音 Mac 声音");
    });
  });

  document.querySelectorAll("[data-uu-action]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const action = btn.dataset.uuAction;
      sendInput({ type: "quick_action", action });
      showToast(`已执行：${btn.textContent.trim()}`);
      if (["esc", "close_win", "cmd_q", "cmd_tab", "spotlight", "mission_control", "desktop", "finder", "fit_window", "lock_screen"].includes(action)) {
        closeUUPanel();
      }
    });
  });

  const triggerFilePicker = () => {
    if (uuFileInput) {
      uuFileInput.value = "";
      uuFileInput.click();
    }
  };
  if (uuUploadBtn) uuUploadBtn.addEventListener("click", triggerFilePicker);
  if (uuPanelUploadBtn) uuPanelUploadBtn.addEventListener("click", () => { closeUUPanel(); triggerFilePicker(); });
  if (uuFileInput) {
    uuFileInput.addEventListener("change", async () => {
      const files = Array.from(uuFileInput.files || []);
      for (const f of files) {
        await sendFileToRemoteMac(f);
      }
    });
  }
  if (uuKeyframeBtn) {
    uuKeyframeBtn.addEventListener("click", () => {
      sendInput({ type: "keyframe" });
      showToast("已强制刷新画面关键帧");
      closeUUPanel();
    });
  }
  if (uuPanelDisconnectBtn) {
    uuPanelDisconnectBtn.addEventListener("click", () => {
      closeUUPanel();
      disconnectRemote(true);
    });
  }

  if (dashView) {
    let dStartX = 0, dStartY = 0;
    dashView.addEventListener("touchstart", (e) => {
      if (e.touches.length === 1) {
        dStartX = e.touches[0].clientX;
        dStartY = e.touches[0].clientY;
      }
    }, { passive: true });
    dashView.addEventListener("touchend", (e) => {
      if (!isNativeApp() || e.changedTouches.length !== 1) return;
      const dx = e.changedTouches[0].clientX - dStartX;
      const dy = e.changedTouches[0].clientY - dStartY;
      if (dx > 80 && Math.abs(dx) > Math.abs(dy) * 1.8) {
        notifyNative({ type: "swipe_prev" });
      }
    }, { passive: true });
  }

  const macLockedForm = document.getElementById("mac-locked-form");
  if (macLockedForm) {
    macLockedForm.addEventListener("submit", (e) => {
      e.preventDefault();
      const inp = document.getElementById("mac-locked-pwd");
      const pwd = (inp?.value || "").trim();
      if (!pwd) return;
      sendInput({ type: "unlock_screen", password: pwd });
      if (inp) inp.value = "";
      showToast("已发送解锁密码到 Mac…");
    });
  }

  if (password) {
    authenticate(password)
      .then(() => {
        // Never auto-connect on load: let the user manually confirm which Mac to connect to!
        pendingAutoConnect = false;
        showView(dashView);
        connectSignaling();
      })
      .catch(() => {
        showView(loginView);
      });
  } else {
    showView(loginView);
  }
})();
