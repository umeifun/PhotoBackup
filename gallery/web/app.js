(() => {
  "use strict";

  const $ = (id) => document.getElementById(id);
  const state = {
    items: [],
    filtered: [],
    selected: new Set(),
    busy: false,
    searchTimer: null,
    renderLimit: 200,
    refreshing: false,
    pollTimer: null,
  };

  const grid = $("grid");
  const empty = $("empty");
  const loadMoreBtn = $("loadMoreBtn");
  const modal = $("modal");
  const modalMedia = $("modalMedia");
  const modalTitle = $("modalTitle");
  const modalMeta = $("modalMeta");
  const rawLink = $("rawLink");
  const toast = $("toast");
  let toastTimer = null;

  function esc(value) {
    return String(value).replace(/[&<>"']/g, (ch) => ({
      "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
    }[ch]));
  }

  function formatBytes(bytes) {
    const n = Number(bytes) || 0;
    if (n < 1024) return `${n} B`;
    if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
    if (n < 1024 ** 3) return `${(n / 1024 ** 2).toFixed(1)} MB`;
    return `${(n / 1024 ** 3).toFixed(2)} GB`;
  }

  function showToast(message, kind = "ok", duration = 4200) {
    toast.textContent = message;
    toast.className = `toast ${kind}`;
    toast.classList.remove("hidden");
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => toast.classList.add("hidden"), duration);
  }

  function subtitleText() {
    const photos = state.items.filter((item) => item.kind === "image").length;
    const videos = state.items.filter((item) => item.kind === "video").length;
    const suffix = state.refreshing ? " · 后台刷新索引中…" : "";
    return `共 ${state.items.length} 项 · 照片 ${photos} · 视频 ${videos}${suffix}`;
  }

  function updateSelectionUI() {
    const count = state.selected.size;
    $("selectionText").textContent = `已选 ${count} 项`;
    $("syncBtn").disabled = count === 0 || state.busy;
    $("downloadBtn").disabled = count === 0 || state.busy;
    $("refreshBtn").disabled = state.busy;

    const visible = state.filtered;
    const visibleSelected = visible.filter((item) => state.selected.has(item.key)).length;
    const selectAll = $("selectAll");
    selectAll.checked = visible.length > 0 && visibleSelected === visible.length;
    selectAll.indeterminate = visibleSelected > 0 && visibleSelected < visible.length;
    selectAll.disabled = state.busy || visible.length === 0;
  }

  function cardHtml(item) {
    const checked = state.selected.has(item.key);
    const encodedKey = encodeURIComponent(item.key);
    const badge = item.kind === "video" ? '<span class="badge">▶ 视频</span>' : "";
    return `
      <article class="card${checked ? " selected" : ""}" data-key="${esc(item.key)}">
        <input class="card-check" type="checkbox" ${checked ? "checked" : ""} aria-label="选择 ${esc(item.name)}">
        <button class="thumb-btn" type="button" data-open="1" aria-label="预览 ${esc(item.name)}">
          <span class="thumb-placeholder">预览生成中 / 不可用</span>
          <img loading="lazy" src="/api/thumb?key=${encodedKey}" alt="" onerror="this.classList.add('broken')">
          ${badge}
        </button>
        <div class="card-meta" data-open="1">
          <div class="name" title="${esc(item.name)}">${esc(item.name)}</div>
          <div class="sub">${formatBytes(item.size)} · ${esc(item.date || "未知日期")}</div>
        </div>
      </article>`;
  }

  function render() {
    $("subtitle").textContent = subtitleText();
    const visible = state.filtered.slice(0, state.renderLimit);
    empty.classList.toggle("hidden", state.filtered.length > 0);
    grid.innerHTML = visible.map(cardHtml).join("");
    if (state.filtered.length > state.renderLimit) {
      loadMoreBtn.textContent = `加载更多（已显示 ${visible.length} / ${state.filtered.length}）`;
      loadMoreBtn.classList.remove("hidden");
    } else {
      loadMoreBtn.classList.add("hidden");
    }
    updateSelectionUI();
  }

  function applyFilter(resetLimit = true) {
    if (resetLimit) state.renderLimit = 200;
    const query = $("search").value.trim().toLowerCase();
    const kind = $("kindFilter").value;
    state.filtered = state.items.filter((item) => {
      if (kind !== "all" && item.kind !== kind) return false;
      if (!query) return true;
      return item.name.toLowerCase().includes(query)
        || item.key.toLowerCase().includes(query)
        || (item.date || "").toLowerCase().includes(query);
    });
    render();
  }

  function scheduleRefreshPoll() {
    if (state.pollTimer) {
      clearTimeout(state.pollTimer);
      state.pollTimer = null;
    }
    if (!state.refreshing) return;
    state.pollTimer = setTimeout(() => {
      loadItems({ clearSelection: false, forceRefresh: false, silent: true });
    }, 8000);
  }

  async function loadItems(options = {}) {
    const { clearSelection = false, forceRefresh = false, silent = false } = options;
    if (!silent) {
      state.busy = true;
      updateSelectionUI();
    }
    try {
      const url = forceRefresh ? "/api/items?refresh=1" : "/api/items";
      const response = await fetch(url, { cache: "no-store" });
      const payload = await response.json();
      if (!response.ok) throw new Error(payload.error || "读取 MinIO 对象失败");
      state.items = payload.items || [];
      state.refreshing = Boolean(payload.refreshing);
      if (clearSelection) state.selected.clear();
      else {
        const valid = new Set(state.items.map((item) => item.key));
        state.selected = new Set([...state.selected].filter((key) => valid.has(key)));
      }
      applyFilter(false);
      scheduleRefreshPoll();
    } catch (error) {
      if (silent) {
        console.warn(error);
      } else {
        showToast(error.message || "读取失败", "error", 6000);
        $("subtitle").textContent = "读取失败";
      }
    } finally {
      if (!silent) {
        state.busy = false;
        updateSelectionUI();
      }
    }
  }

  async function loadConfig() {
    try {
      const response = await fetch("/api/health", { cache: "no-store" });
      const payload = await response.json();
      if (response.ok) {
        $("localPath").textContent = `本地同步目录：${payload.localDir}`;
      }
    } catch (_) { /* the items request will show a useful error */ }
  }

  function setSelected(key, checked) {
    if (checked) state.selected.add(key);
    else state.selected.delete(key);
    const card = grid.querySelector(`.card[data-key="${cssEscape(key)}"]`);
    if (card) {
      card.classList.toggle("selected", checked);
      const box = card.querySelector(".card-check");
      if (box) box.checked = checked;
    }
    updateSelectionUI();
  }

  function cssEscape(value) {
    if (window.CSS && typeof window.CSS.escape === "function") return window.CSS.escape(value);
    return String(value).replace(/["\\]/g, "\\$&");
  }

  async function syncSelected() {
    const keys = [...state.selected];
    if (!keys.length) return;
    state.busy = true;
    updateSelectionUI();
    showToast("正在同步到本地…", "ok", 8000);
    try {
      const response = await fetch("/api/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ keys }),
      });
      const payload = await response.json();
      if (!response.ok) throw new Error(payload.error || "同步失败");
      let message = `已同步 ${payload.synced} 项，跳过 ${payload.skipped} 项`;
      if (payload.failed) message += `，失败 ${payload.failed} 项`;
      showToast(message, payload.failed ? "warn" : "ok", 6000);
      if (payload.failed && Array.isArray(payload.errors)) console.warn(payload.errors);
    } catch (error) {
      showToast(error.message || "同步失败", "error", 6000);
    } finally {
      state.busy = false;
      updateSelectionUI();
    }
  }

  function downloadSelected() {
    const keys = [...state.selected];
    if (!keys.length) return;
    const form = document.createElement("form");
    form.method = "POST";
    form.action = "/api/download";
    form.target = "_blank";
    form.style.display = "none";
    keys.forEach((key) => {
      const input = document.createElement("input");
      input.type = "hidden";
      input.name = "key";
      input.value = key;
      form.appendChild(input);
    });
    document.body.appendChild(form);
    form.submit();
    form.remove();
    showToast(`正在打包 ${keys.length} 项下载…`, "ok", 4000);
  }

  function openModal(item) {
    modal.classList.remove("hidden");
    modalTitle.textContent = item.name;
    modalMeta.textContent = `${item.kind === "video" ? "视频" : "照片"} · ${formatBytes(item.size)} · ${item.key}`;
    rawLink.href = `/api/raw?key=${encodeURIComponent(item.key)}`;
    const encodedKey = encodeURIComponent(item.key);
    if (item.kind === "video") {
      modalMedia.innerHTML = `<video controls autoplay playsinline preload="metadata" src="/api/video?key=${encodedKey}"></video><p class="hint">首次播放会在电脑上转码为 H.264，可能需要等待；如果播放失败，请使用下方“打开 / 下载原文件”。</p>`;
    } else {
      modalMedia.innerHTML = `<img src="/api/preview?key=${encodedKey}" alt="">`;
    }
    document.body.style.overflow = "hidden";
  }

  function closeModal() {
    modal.classList.add("hidden");
    modalMedia.innerHTML = "";
    document.body.style.overflow = "";
  }

  grid.addEventListener("change", (event) => {
    const box = event.target.closest(".card-check");
    if (!box) return;
    const card = box.closest(".card");
    if (card) setSelected(card.dataset.key, box.checked);
  });

  grid.addEventListener("click", (event) => {
    if (event.target.closest(".card-check")) return;
    const opener = event.target.closest("[data-open]");
    if (!opener) return;
    const card = opener.closest(".card");
    if (!card) return;
    const item = state.items.find((entry) => entry.key === card.dataset.key);
    if (item) openModal(item);
  });

  $("selectAll").addEventListener("change", (event) => {
    const checked = event.target.checked;
    state.filtered.forEach((item) => {
      if (checked) state.selected.add(item.key);
      else state.selected.delete(item.key);
    });
    render();
  });

  $("search").addEventListener("input", () => {
    if (state.searchTimer) clearTimeout(state.searchTimer);
    state.searchTimer = setTimeout(applyFilter, 120);
  });
  $("kindFilter").addEventListener("change", () => applyFilter(true));
  $("refreshBtn").addEventListener("click", () => loadItems({ forceRefresh: true }));
  $("syncBtn").addEventListener("click", syncSelected);
  $("downloadBtn").addEventListener("click", downloadSelected);
  loadMoreBtn.addEventListener("click", () => {
    state.renderLimit += 200;
    render();
  });

  modal.addEventListener("click", (event) => {
    if (event.target.closest("[data-close]")) closeModal();
  });
  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape") closeModal();
  });

  loadConfig();
  loadItems({ clearSelection: true });
})();
