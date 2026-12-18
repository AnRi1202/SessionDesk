"use strict";
const el = (id) => document.getElementById(id);
const groups = ["操作待ち", "実行中", "要確認・エラー", "最近の結果", "履歴"];
const labels = {
  draft: "返信下書き",
  note: "作業メモ",
  file: "テキストファイル",
};
const formats = new Intl.DateTimeFormat("ja-JP", {
  month: "numeric",
  day: "numeric",
  hour: "2-digit",
  minute: "2-digit",
});
const memory = new Map();
let rows = [],
  workingOrder = new Map(),
  selected = null,
  lastOpenedSessionID = null,
  host = "",
  tab = "draft",
  limit = 80,
  detailVersion = 0;
let opened = null,
  fileBusy = false;
const buffer = el("body");

async function request(path, action) {
  const headers = { "X-Session-Desk": "1" };
  const res = await fetch(path, action ? {
    method: "POST",
    headers: { ...headers, "Content-Type": "application/json" },
    body: JSON.stringify(action),
  } : { headers });
  const result = await res.json().catch(() => null);
  if (!res.ok || !result) throw new Error(result?.error || "Session Desk に接続できませんでした");
  return result;
}
const get = (path) => request(path);
const action = (name, fields = {}) => request("/api/action", { action: name, ...fields });
const hostNames = ["Mac", "myDesktop"];
const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");
const statusClasses = ["waiting", "working", "review", "unread", "history"];
const statusIcons = ["♧", "◌", "△", "▤", "◷"];
const appIcons = { Codex: "Co", Claude: "Cl", "Grok Bot": "Gr", Cursor: "Cu", Antigravity: "Ag" };
let sources = {},
  quotas = [],
  codexRecommendation = null,
  overallRecommendation = null,
  cursorUsage = null,
  usageAccountID = "",
  monitorState = {},
  settings = {},
  searching = false,
  searchRows = [],
  searchVersion = 0,
  searchTimer,
  searchPending = false,
  historyFilter = "all",
  refreshTimer,
  loading = false,
  refreshAgain = false,
  lastStateText = "",
  syncing = false,
  asking = false,
  macWidth = readMacWidth();

function node(tag, className, text) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (text != null) element.textContent = text;
  return element;
}
function provider(row) {
  return (
    row.provider || (row.channel.startsWith("Claude") ? "Claude" : row.channel)
  );
}
function renderServiceFilter() {
  const select = el("service");
  const previous = select.value;
  const services = [...new Set(rows.map(provider).filter(Boolean))].sort();
  select.replaceChildren(new Option("サービス", ""), ...services.map(name => new Option(name, name)));
  select.value = services.includes(previous) ? previous : "";
  el("openService").hidden = !select.value;
}
function renderMeters() {
  const selectedAccount = quotas.find((q) => q.id === usageAccountID);
  const services = ["Codex", "Claude", "Cursor"].map((name) => {
    const quota = node("span", "quota");
    quota.append(node("strong", "", name));
    const selected = selectedAccount?.service === name;
    const account = selected ? selectedAccount : quotas.find((q) => q.active && q.service === name);
    if (selected) {
      const label = node("small", "quotaAccount", account.name);
      label.title = [account.name, account.workspace].filter(Boolean).join(" · ");
      quota.append(label);
    }
    const meters = name === "Cursor" ? [cursorUsage?.meter].filter(Boolean)
      : account?.meters.filter((m) => m.name === "5時間" || m.name === "週") || [];
    if (!meters.length) quota.append(node("small", "", sources.Mac?.checked ? "—" : "取得中"));
    for (const m of meters) {
      const tag = node("span", "meter" + (m.used >= 90 ? " high" : m.used >= 70 ? " warn" : ""));
      tag.title = [name, m.name, m.nextReset, m.paceText].filter(Boolean).join(" · ");
      if (name !== "Cursor") tag.append(node("span", "", m.name === "5時間" ? "5h" : m.name));
      if (m.used != null) tag.append(meterBar(m));
      tag.append(node("b", "", percent(m.used)), node("span", "pace", m.pace));
      quota.append(tag);
    }
    return quota;
  });
  const usage = el("usage");
  const meters = node("span", "usageMeters");
  meters.append(...services);
  const recommendations = node("span", "usageRecommendations");
  recommendations.append(
    renderRecommendation("Codex の推奨", codexRecommendation),
    renderRecommendation("全体の推奨", overallRecommendation),
  );
  usage.replaceChildren(meters, recommendations);
  const cursorMeter = cursorUsage?.meter;
  el("cursorUsageValue").textContent = cursorMeter
    ? cursorMeter.name + " " + percent(cursorMeter.used)
    : cursorUsage?.note || "取得中…";
  usage.setAttribute("aria-description", selectedAccount
    ? selectedAccount.service + " · " + selectedAccount.name + "の使用量を表示中。アカウント別の使用量を開く"
    : "アカウント別の使用量を開く");
  usage.removeAttribute("aria-label");
}
function renderRecommendation(label, candidate) {
  const item = node("span", "usageRecommendation");
  item.append(node("strong", "", label));
  if (candidate) {
    const remaining = "残" + candidate.remaining;
    item.append(node("span", "recommendationName", candidate.name), node("span", "", remaining));
    item.title = candidate.name + " · " + remaining + "（最も厳しい枠の残り割合）";
  } else {
    item.append(node("span", "noRecommendation", "候補なし"));
  }
  return item;
}
function percent(value) {
  return value == null ? "—" : Math.round(value) + "%";
}
function meterBar(meter) {
  const rail = node("span", "meterRail");
  const fill = node("span", "meterFill");
  fill.style.width = meter.used + "%";
  rail.setAttribute("role", "meter");
  rail.setAttribute("aria-label", meter.name);
  rail.setAttribute("aria-valuenow", meter.used);
  rail.setAttribute("aria-valuemin", "0");
  rail.setAttribute("aria-valuemax", "100");
  rail.append(fill);
  if (meter.expected != null) {
    const marker = node("span", "meterMarker");
    marker.style.left = "clamp(0px, " + meter.expected + "%, calc(100% - 1px))";
    rail.append(marker);
  }
  return rail;
}
function relativeTime(epoch) {
  const minutes = Math.max(0, Math.floor((Date.now() / 1000 - epoch) / 60));
  if (!minutes) return "たった今";
  if (minutes < 60) return minutes + "分前";
  if (minutes < 1440) return Math.floor(minutes / 60) + "時間前";
  return new Date(epoch * 1000).toLocaleDateString("ja-JP", {
    month: "numeric",
    day: "numeric",
  });
}
function rowAction(label, symbol, kind) {
  const button = node("button", "rowTool", symbol);
  button.type = "button";
  button.dataset.rowAction = kind;
  button.title = label;
  button.setAttribute("aria-label", label);
  return button;
}
function markSessionButton(button, id) {
  button.dataset.sessionId = id;
  if (id === lastOpenedSessionID) button.setAttribute("aria-current", "true");
}

function createRow(row, index) {
  const container = node("div", "rowFrame");
  container.dataset.key = row.id;
  const button = node("button", "row");
  button.type = "button";
  button.dataset.rowAction = "open";
  markSessionButton(button, row.id);
  button.classList.toggle("detail-current", !el("editingPane").hidden && row.id === selected?.id);
  const icon = appIcons[provider(row)];
  const badge = node("span", "fallback", icon || "⌃");
  badge.setAttribute("aria-hidden", "true");
  button.append(badge);
  const content = node("span");
  content.append(node("strong", "", (row.pinned ? "⌖ " : "") + row.title));
  if (row.preview) {
    const working = row.group === groups[1];
    content.append(node("span", working ? "preview workingPreview" : "preview",
      (working ? "作業内容  " : "") + row.preview));
  }
  const meta = node("small");
  meta.append(node("span", "state " + statusClasses[index === 3 && row.status !== "未読" ? 4 : index], row.status), "　" + relativeTime(row.updated));
  content.append(meta, node("small", "", [row.channel, row.account, row.host].filter(Boolean).join(" · ")));
  if (!row.currentSource && row.group === "操作待ち")
    content.append(node("small", "waiting", "前回取得時点"));
  button.append(content);
  button.title = row.title + " · " + formats.format(row.updated * 1000);
  container.append(button, rowAction("詳細を表示", "ⓘ", "detail"));
  if (row.group === groups[3]) container.append(rowAction("最近の結果からアーカイブ", "📥", "acknowledge"));
  else if (row.acknowledgeable) container.append(rowAction("この一覧で確認済みにする", "✓", "acknowledge"));
  return container;
}
function renderList(animate = false) {
  const matchesQuery = searching && el("query").value.trim();
  const displayed = matchesQuery ? searchRows : rows;
  const service = el("service").value;
  for (const name of hostNames) {
    let machine = el("list").querySelector('[data-machine="' + name + '"]');
    if (!machine) {
      machine = node("section", "machine");
      machine.dataset.machine = name;
      const head = node("div", "machinehead");
      head.append(
        node("span", "computer " + (name === "Mac" ? "" : "desktop")),
        node("strong", "", name),
        node("span", "stamp"),
      );
      machine.append(head, node("div", "machinebody"));
      el("list").append(machine);
    }
    const source = sources[name] || {};
    machine.hidden =
      (!!host && name !== host) ||
      (name === "myDesktop" && source.notice === "設定で無効");
    if (machine.hidden) {
      machine.querySelector(".machinebody").replaceChildren();
      continue;
    }
    const stamp = machine.querySelector(".stamp");
    stamp.textContent =
      source.notice ||
      (source.checked
        ? new Date(source.checked * 1000).toLocaleTimeString("ja-JP")
        : "取得中");
    stamp.classList.toggle("problem", !!source.notice);
    const scoped = displayed.filter(
      (r) =>
        r.host === name &&
        (!service || provider(r) === service) &&
        (!searching ||
          historyFilter === "all" ||
          (historyFilter === "pinned" && r.pinned) ||
          (historyFilter === "links" && r.link) ||
          (historyFilter === "attention" && r.attention)),
    );
    const body = machine.querySelector(".machinebody"),
      fragment = document.createDocumentFragment();
    let remaining = limit;
    for (const [index, group] of groups.entries()) {
      if (group === "履歴" && !searching) continue;
      const matches = scoped.filter((r) => r.group === group);
      if (
        !matches.length ||
        !remaining ||
        (!searching && source.notice === "未接続")
      )
        continue;
      if (!searching && index === 1)
        matches.sort((a, b) => workingOrder.get(a.id) - workingOrder.get(b.id));
      const heading = node("h3", "sectionhead " + statusClasses[index]);
      heading.append(
        node("span", "", statusIcons[index]),
        group,
        node("small", "", matches.length + " 件"),
      );
      fragment.append(heading);
      const batch = matches.slice(0, remaining);
      for (const row of batch) fragment.append(createRow(row, index));
      remaining -= batch.length;
    }
    if (!fragment.childNodes.length)
      fragment.append(
        node(
          "p",
          "empty",
          matchesQuery && searchPending ? "検索中…" : source.notice === "未接続"
            ? "セッションを取得できません"
            : source.checked
              ? "表示するセッションはありません"
              : "セッションを取得中…",
        ),
      );
    if (
      !remaining &&
      scoped.filter((r) => searching || r.group !== "履歴").length > limit
    ) {
      const more = node("button", "", "さらに表示");
      more.onclick = () => {
        limit += 80;
        renderList();
      };
      fragment.append(more);
    }
    const previous = [...body.children];
    const next = [...fragment.children];
    if (previous.length === next.length && previous.every((child, index) => child.isEqualNode(next[index])))
      continue;
    const orderChanged = previous.length !== next.length || previous.some((child, index) =>
      (child.dataset.key || child.className) !== (next[index].dataset.key || next[index].className));
    const before = animate && orderChanged && !reducedMotion.matches && !document.hidden
      ? rowPositions(body) : null;
    const focused = document.activeElement.closest?.("[data-row-action]");
    const focusedID = focused?.closest("[data-key]")?.dataset.key;
    const focusedKind = focused?.dataset.rowAction;
    const y = body.scrollTop;
    body.replaceChildren(fragment);
    if (focusedID) body.querySelector('[data-key="' + CSS.escape(focusedID) + '"] [data-row-action="' + focusedKind + '"]')
      ?.focus({ preventScroll: true });
    body.scrollTop = y;
    if (before?.size) animateRows(body, before);
  }
  applyMacWidth();
}
function rowPositions(body) {
  const top = body.getBoundingClientRect().top;
  return new Map([...body.querySelectorAll(".rowFrame")].map((row) => {
    const rect = row.getBoundingClientRect();
    return [row.dataset.key, { top: rect.top - top, height: rect.height }];
  }));
}
function animateRows(body, before) {
  const top = body.getBoundingClientRect().top;
  const height = body.clientHeight;
  if (!height) return;
  const moves = [];
  for (const row of body.querySelectorAll(".rowFrame")) {
    const start = before.get(row.dataset.key);
    if (!start) continue;
    const rect = row.getBoundingClientRect();
    const end = rect.top - top;
    if ((start.top >= height || start.top + start.height <= 0) &&
        (end >= height || end + rect.height <= 0)) continue;
    const distance = Math.max(-start.height, Math.min(height, start.top)) - end;
    if (Math.abs(distance) >= 1) moves.push([row, distance]);
  }
  for (const [row, distance] of moves)
    row.animate([{ transform: "translateY(" + distance + "px)" }, { transform: "translateY(0)" }],
      { duration: 220, easing: "ease-in-out" });
}
const monitorDrafts = new Map();
function renderPriorities() {
  const panel = el("priorities");
  const toggle = el("morePriorities");
  const byID = new Map(rows.map((row) => [row.id, row]));
  const items = (monitorState.priorities || []).map((id) => byID.get(id)).filter(Boolean);
  panel.hidden = !items.length || !el("countPanel").hidden;
  const expanded = toggle.getAttribute("aria-expanded") === "true";
  toggle.hidden = items.length <= 2;
  toggle.textContent = expanded ? "閉じる" : "全" + items.length + "件を見る";
  const visible = expanded ? items : items.slice(0, 2);
  const signature = JSON.stringify(visible.map((item) => [item.id, item.title, item.status, item.host]));
  if (panel.dataset.signature === signature) return;
  panel.dataset.signature = signature;
  el("priorityList").replaceChildren(...visible.map((item) => {
    const button = node("button", "priorityRow");
    markSessionButton(button, item.id);
    button.title = "元の会話を開く";
    const label = item.status === "承認を待ってる" ? "承認待ち" : item.status;
    const status = node("small", statusClasses[groups.indexOf(item.group)], label);
    button.append(status, node("span", "", item.title), node("small", "", item.host + " ↗"));
    button.onclick = () => run("openSession", { id: item.id }, button);
    return button;
  }));
}
el("morePriorities").onclick = (event) => {
  const button = event.currentTarget;
  button.setAttribute("aria-expanded", String(button.getAttribute("aria-expanded") !== "true"));
  renderPriorities();
};
function renderMonitor() {
  const totals = groups.slice(0, 4).map((g) => rows.filter((r) => r.group === g && r.currentSource).length);
  el("liveState").textContent = !sources.Mac?.checked ? "取得中"
    : "操作待ち " + totals[0] + "　実行中 " + totals[1];
  renderPriorities();
  const counts = node("div", "counts");
  totals.forEach((total, i) => {
    const line = node("div");
    line.append(node("span", statusClasses[i], statusIcons[i] + "　" + groups[i]), node("strong", "", String(total)));
    counts.append(line);
  });
  el("countPanel").replaceChildren(counts);
  const thread = el("monitorThread");
  const threads = monitorState.threads || [];
  const signatureThreads = JSON.stringify([threads, monitorState.latest]);
  if (thread.dataset.signature !== signatureThreads) {
    thread.dataset.signature = signatureThreads;
    thread.replaceChildren(...threads.map((item) =>
      new Option((item.id === monitorState.latest ? "最新の報告 · " : "") + item.title, item.id)));
  }
  thread.value = monitorState.selected || "";
  el("latestReport").hidden = monitorState.latest === monitorState.selected ||
    (!monitorState.latest && !(monitorState.messages?.length && monitorState.narrative));
  el("latestReport").textContent = monitorState.latest ? "最新の報告を見る ↑" : "現在の状況を見る ↑";
  const transcript = el("transcript");
  const messages = monitorState.messages || [];
  const signature = JSON.stringify([monitorState.selected, messages.map((m) => m.id),
    !messages.length && monitorState.narrative, !!sources.Mac?.checked]);
  if (transcript.dataset.signature !== signature) {
    const atBottom = transcript.scrollHeight - transcript.scrollTop - transcript.clientHeight < 32;
    transcript.dataset.signature = signature;
    const content = el("monitorBody");
    if (!messages.length) {
      const report = node("article", "report");
      report.append(node("h3", "", "現在の状況"),
        node("p", "", monitorState.narrative || (sources.Mac?.checked ? "今は進行中の作業や最近の更新がありません。作業が始まると、ここに報告が届きます。" : "セッションを確認中…")));
      content.replaceChildren(report);
    } else content.replaceChildren();
    el("conversation").replaceChildren(...messages.map((m) => {
      const bubble = node("article", "bubble " + m.role);
      bubble.append(node("small", "", m.author + " · " + formats.format(m.at * 1000)), node("p", "", m.text));
      return bubble;
    }));
    if (atBottom || transcript.dataset.thread !== monitorState.selected || messages.at(-1)?.role === "user")
      transcript.scrollTop = transcript.scrollHeight;
    transcript.dataset.thread = monitorState.selected;
  }
  const events = monitorState.events || [];
  el("eventsPanel").hidden = !events.length;
  el("events").replaceChildren(...events.map((item) => {
    const button = node("button", "eventRow");
    markSessionButton(button, item.key);
    button.append(node("strong", "", item.title), node("small", "", item.label + " · " + item.origin));
    button.onclick = () => run("openSession", { id: item.key }, button);
    return button;
  }));
  syncComposer();
}
function syncComposer() {
  const working = asking || monitorState.answering;
  el("questionStatus").textContent = working ? "回答を作成中…"
    : monitorState.refreshing ? "最新の状況を確認中…" : monitorState.status || "";
  el("question").disabled = !monitorState.canAsk && !!monitorState.status && !monitorState.reporting && !working;
  el("suggestions").hidden = !monitorState.canAsk || working || !monitorState.narrative || !!el("question").value;
  el("monitorThread").disabled = working || !el("monitorThread").options.length;
  el("latestReport").disabled = working;
  el("ask").disabled = !monitorState.canAsk || working || !el("question").value.trim();
  el("newThread").disabled = working || !monitorState.selected;
  el("refreshMonitor").disabled = working || syncing || !!monitorState.refreshing;
}
el("toggleCounts").onclick = () => {
  const panel = el("countPanel");
  panel.hidden = !panel.hidden;
  el("toggleCounts").setAttribute("aria-expanded", String(!panel.hidden));
  renderPriorities();
};
el("newThread").onclick = async () => {
  if (await run("newThread", {}, el("newThread"))) el("question").focus();
  syncComposer();
};
async function switchThread(id) {
  if (!await run("selectThread", { id }, el("monitorThread"))) el("monitorThread").value = monitorState.selected;
  syncComposer();
}
el("monitorThread").onchange = () => switchThread(el("monitorThread").value);
el("latestReport").onclick = () => monitorState.latest ? switchThread(monitorState.latest) : el("newThread").click();
for (const button of el("suggestions").querySelectorAll("button")) {
  button.onclick = () => {
    el("question").value = button.dataset.prompt;
    el("question").focus();
    syncComposer();
  };
}
el("refreshMonitor").onclick = () => run("refreshMonitor", {}, el("refreshMonitor"));
el("question").oninput = syncComposer;
el("composer").onsubmit = async (event) => {
  event.preventDefault();
  if (el("ask").disabled) return;
  const question = el("question").value.trim();
  asking = true;
  syncComposer();
  const id = monitorState.selected;
  if (await run("question", { id, value: question })) {
    if (monitorState.selected === id && el("question").value.trim() === question) el("question").value = "";
    if (monitorDrafts.get(id)?.trim() === question) monitorDrafts.delete(id);
  }
  asking = false;
  syncComposer();
};
function workspaceMode(edit, enter) {
  el("editingPane").hidden = !edit;
  el("monitor").hidden = edit;
  el("toMonitor").hidden = !edit;
  if (enter) document.body.classList.add("editing");
}
function searchMode(on) {
  searching = on;
  el("query").value = "";
  limit = 80;
  el("searchBox").hidden = el("historyFilter").hidden = !on;
  el("historyFilter").value = historyFilter = "all";
  searchRows = [];
  searchPending = false;
  searchVersion++;
  clearTimeout(searchTimer);
  el("searchToggle").setAttribute("aria-expanded", String(on));
  el("boardTitle").textContent = on ? "セッション履歴" : "セッションの稼働状況";
  document.body.classList.remove("editing");
  if (on) el("query").focus();
  renderList();
}
el("searchToggle").onclick = () => searchMode(!searching);
document.addEventListener("keydown", (e) => {
  if (document.querySelector("dialog[open]")) return;
  if ((e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey) {
    const key = e.key.toLowerCase();
    if (["f", "r", "n"].includes(key)) {
      e.preventDefault();
      if (key === "f") searching ? el("query").focus() : searchMode(true);
      if (key === "r") sync("refresh");
      if (key === "n") addLinkDialog();
    }
  }
  if (e.key === "Escape" && searching && document.activeElement === el("query")) searchMode(false);
});
el("toMonitor").onclick = el("monitorToggle").onclick = () => {
  workspaceMode(false, true);
  renderList();
};
el("service").onchange = () => {
  el("openService").hidden = !el("service").value;
  limit = 80;
  renderList();
};
el("openService").onclick = () => run("openApp", { id: el("service").value }, el("openService"), false);
el("historyFilter").onchange = () => {
  historyFilter = el("historyFilter").value;
  el("boardTitle").textContent = el("historyFilter").selectedOptions[0].text;
  limit = 80;
  renderList();
};
el("refresh").onclick = () => sync("refresh");
el("resetSync").onclick = () => sync("reset");
const split = el("split");
function resizeBoard(percent) {
  const value = Math.min(75, Math.max(40, Math.round(percent)));
  document
    .querySelector("main")
    .style.setProperty("--board-width", value + "%");
  split.setAttribute("aria-valuenow", value);
  try {
    localStorage.setItem("sessiondesk.boardWidth", String(value));
  } catch {}
}
try {
  const width = Number(localStorage.getItem("sessiondesk.boardWidth"));
  if (width) resizeBoard(width);
} catch {}
split.onpointerdown = (e) => {
  split.setPointerCapture(e.pointerId);
  e.preventDefault();
};
split.onpointermove = (e) => {
  if (split.hasPointerCapture(e.pointerId))
    resizeBoard((e.clientX / window.innerWidth) * 100);
};
split.onkeydown = (e) => {
  if (["ArrowLeft", "ArrowRight"].includes(e.key)) {
    e.preventDefault();
    resizeBoard(
      Number(split.getAttribute("aria-valuenow")) +
        (e.key === "ArrowLeft" ? -2 : 2),
    );
  }
};
function updateDetailHeader(row) {
  selected = row;
  el("origin").textContent = [row.host, row.channel, row.status, row.account].filter(Boolean).join(" · ");
  el("title").textContent = row.title;
  el("path").textContent = row.folder;
  el("context").hidden = false;
  el("pinSession").textContent = row.pinned ? "ピン留めを外す" : "ピン留め";
  el("pinSession").setAttribute("aria-pressed", String(row.pinned));
  el("ackSession").textContent = row.group === groups[3] ? "アーカイブ" : "確認済みにする";
  el("ackSession").hidden = !row.acknowledgeable;
  el("removeLink").hidden = !row.link;
  el("handoffSession").hidden = !row.handoff;
}
async function showDetail(row, enter) {
  const changed = selected?.id !== row.id;
  const version = ++detailVersion;
  updateDetailHeader(row);
  if (enter) workspaceMode(true, true);
  if (changed) {
    delete el("request").dataset.copy;
    delete el("response").dataset.copy;
    el("request").textContent = el("response").textContent = "取得中";
    el("related").hidden = true;
    renderEditor();
  }
  try {
    const detail = await get("/api/session?id=" + encodeURIComponent(row.id));
    if (version !== detailVersion) return;
    el("request").textContent = detail.request || "依頼の抜粋はありません";
    el("response").textContent = detail.detail || "応答の抜粋はありません";
    el("request").dataset.copy = detail.request;
    el("response").dataset.copy = detail.detail;
    el("related").hidden = !detail.related.length;
    el("relatedItems").replaceChildren(...detail.related.map((item) => {
      const button = node("button", "eventRow", item.title);
      button.onclick = () => {
        showDetail({ ...item, host: item.id.startsWith("myDesktop/") ? "myDesktop" : "Mac" }, true);
        renderList();
      };
      return button;
    }));
  } catch {
    if (version === detailVersion) {
      el("request").textContent = el("response").textContent = "抜粋を取得できません";
      delete el("request").dataset.copy;
      delete el("response").dataset.copy;
    }
  }
}
function flatRows(data) {
  return Object.entries(data)
    .flatMap(([name, source]) => source.rows.map((row) => ({ ...row, host: name })))
    .sort((a, b) => b.updated - a.updated || a.id.localeCompare(b.id));
}
async function search(animate = false) {
  const query = el("query").value.trim();
  if (!searching || !query) return;
  const version = ++searchVersion;
  try {
    const data = await get("/api/sessions?query=" + encodeURIComponent(query));
    if (version !== searchVersion) return;
    searchRows = flatRows(data.sources);
  } catch (error) {
    if (version === searchVersion) feedback(error.message, true);
  } finally {
    if (version === searchVersion) {
      searchPending = false;
      renderList(animate);
    }
  }
}
async function refresh(force = false) {
  clearTimeout(refreshTimer);
  if (loading) {
    refreshAgain ||= force;
    return;
  }
  loading = true;
  try {
    const path = document.hidden ? "/api/sessions?hidden=1" : "/api/sessions";
    const res = await fetch(path, { headers: { "X-Session-Desk": "1" } });
    const rawText = await res.text();
    if (!res.ok || !rawText) throw new Error("Session Desk に接続できませんでした");
    if (!force && rawText === lastStateText) {
      el("connection").hidden = true;
      return;
    }
    const data = JSON.parse(rawText);
    lastStateText = rawText;
    const previous = sources;
    const previousPrivate = settings.privateView;
    sources = data.sources;
    rows = flatRows(sources);
    const working = rows.filter((row) => row.group === groups[1]).map((row) => row.id);
    const active = new Set(working);
    const ordered = [
      ...working.filter((id) => !workingOrder.has(id)),
      ...[...workingOrder.keys()].filter((id) => active.has(id)),
    ];
    workingOrder = new Map(ordered.map((id, index) => [id, index]));
    quotas = data.quotas;
    codexRecommendation = data.codexRecommendation ?? null;
    overallRecommendation = data.overallRecommendation ?? null;
    cursorUsage = data.cursorUsage ?? null;
    if (!quotas.some((quota) => quota.id === usageAccountID)) usageAccountID = "";
    settings = data.settings;
    const input = el("question");
    if (previousPrivate != null && previousPrivate !== settings.privateView) {
      monitorDrafts.clear();
      input.value = "";
      if (settings.privateView && el("handoffDialog").open) el("handoffDialog").close();
    } else if (monitorState.selected && monitorState.selected !== data.monitor.selected) {
      // An automatic update follows the latest report. Keep the draft in the input.
      const newReport = data.monitor.selected === data.monitor.latest &&
        !monitorState.threads.some((thread) => thread.id === data.monitor.selected);
      if (!newReport) {
        monitorDrafts.set(monitorState.selected, input.value);
        input.value = monitorDrafts.get(data.monitor.selected) || "";
      }
    }
    monitorState = data.monitor;
    if (!settings.remote && host === "myDesktop") selectHost("");
    el("connection").hidden = true;
    renderMeters();
    renderServiceFilter();
    renderMonitor();
    updateSettings();
    ingestAlerts(data.alerts);
    if (el("usageDialog").open) renderAccounts();
    if (selected) {
      const next = rows.find((r) => r.id === selected.id);
      if (next) {
        const updated = next.updated !== selected.updated || next.status !== selected.status;
        updateDetailHeader(next);
        if (updated && !el("editingPane").hidden) showDetail(next, false);
      } else el("origin").textContent = selected.host + " · 前回取得時点";
    }
    if (force || hostNames.some((name) => previous[name]?.checked !== sources[name]?.checked)) {
      if (!searchPending) await search(true);
    }
    renderList(true);
  } catch {
    el("connection").hidden = false;
    el("connection").textContent = "接続が切れました · 再試行中";
  } finally {
    loading = false;
    if (refreshAgain) {
      refreshAgain = false;
      refresh(true);
    } else {
      const active = monitorState.answering || monitorState.reporting || monitorState.refreshing;
      const delay = document.hidden ? 30000 : active || !sources.Mac?.checked ? 1000 : 10000;
      refreshTimer = setTimeout(refresh, delay);
    }
  }
}
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) refresh();
});
function feedback(message, warning = false) {
  const label = document.querySelector("dialog[open] .dialogStatus") || el("feedback");
  label.textContent = message;
  label.hidden = !message;
  label.classList.toggle("warning", warning);
}
async function run(name, data = {}, button, reload = true) {
  if (name === "openSession") {
    lastOpenedSessionID = data.id;
    document.querySelectorAll("button[data-session-id]").forEach((entry) => {
      if (entry.dataset.sessionId === data.id) entry.setAttribute("aria-current", "true");
      else entry.removeAttribute("aria-current");
    });
  }
  if (button) button.disabled = true;
  try {
    await action(name, data);
    if (reload || name === "openSession") await refresh(true);
    return true;
  } catch (error) {
    feedback(error.message, true);
    return false;
  } finally {
    if (button) button.disabled = false;
  }
}
async function sync(name) {
  if (syncing) return;
  syncing = el("refresh").disabled = el("resetSync").disabled = true;
  syncComposer();
  feedback(name === "reset" ? "同期をリセット中…" : "セッションを更新中…");
  try {
    await action(name);
    const updated = await get("/api/sessions");
    feedback([updated.feedback, ...updated.failures].filter(Boolean).join(" · "), !!updated.failures.length);
    await refresh(true);
  } catch (error) {
    feedback(error.message, true);
  } finally {
    syncing = el("refresh").disabled = el("resetSync").disabled = false;
    syncComposer();
  }
}
function key() {
  return "sessiondesk.web.v1/" + tab + "/" + selected.id;
}
function renderEditor() {
  const file = tab === "file";
  document
    .querySelectorAll("[data-tab]")
    .forEach((b) =>
      b.setAttribute("aria-pressed", String(b.dataset.tab === tab)),
    );
  el("label").textContent = file && opened ? opened.name : labels[tab];
  buffer.disabled = file ? !opened || fileBusy : !selected;
  buffer.placeholder = file
    ? "編集する UTF-8 ファイルを開く"
    : selected
      ? labels[tab] + "を書く…"
      : "一覧からセッションを選択";
  el("copy").hidden = file;
  el("openFile").hidden = el("writeFile").hidden = !file;
  el("openFile").disabled = fileBusy;
  if (file) {
    buffer.value = opened?.text ?? "";
    el("saved").textContent = opened?.message ?? "";
    el("writeFile").textContent = opened?.handle
      ? "ファイルに保存"
      : "コピーをダウンロード";
    el("writeFile").disabled = !opened || !opened.dirty || fileBusy;
  } else {
    buffer.value = "";
    el("saved").textContent = "";
    if (selected) {
      try {
        buffer.value = memory.get(key()) ?? localStorage.getItem(key()) ?? "";
        el("saved").textContent = memory.has(key())
          ? "未保存"
          : buffer.value
            ? "保存済み"
            : "";
      } catch {
        buffer.value = memory.get(key()) ?? "";
        el("saved").textContent = "端末保存が使えません";
      }
    }
    el("copy").disabled = !buffer.value;
  }
}
buffer.oninput = () => {
  if (tab === "file") {
    opened.text = buffer.value;
    opened.dirty = opened.text !== opened.initial;
    opened.message = opened.dirty ? "未保存" : "";
    el("saved").textContent = opened.message;
    el("writeFile").disabled = !opened.dirty;
    return;
  }
  const id = key();
  try {
    if (buffer.value) localStorage.setItem(id, buffer.value);
    else localStorage.removeItem(id);
    memory.delete(id);
    el("saved").textContent = "このブラウザに保存済み";
  } catch {
    memory.set(id, buffer.value);
    el("saved").textContent = "未保存 · コピーで退避できます";
  }
  el("copy").disabled = !buffer.value;
};
window.addEventListener("storage", (e) => {
  if (tab !== "file" && selected && (!e.key || e.key === key())) renderEditor();
});
el("copy").onclick = async () => {
  try {
    await navigator.clipboard.writeText(buffer.value);
    el("saved").textContent = "コピーしました";
  } catch {
    buffer.select();
    el("saved").textContent = "⌘C でコピー";
  }
};
el("list").onclick = (event) => {
  const button = event.target.closest("[data-row-action]");
  const id = button?.closest("[data-key]")?.dataset.key;
  const row = rows.find((r) => r.id === id) ?? searchRows.find((r) => r.id === id);
  if (!row) return;
  switch (button.dataset.rowAction) {
    case "open": run("openSession", { id }, button); break;
    case "acknowledge": run("acknowledge", { id }, button); break;
    case "detail": showDetail(row, true); renderList(); break;
  }
};
el("list").oncontextmenu = (event) => {
  const id = event.target.closest("[data-key]")?.dataset.key;
  const row = rows.find((r) => r.id === id) ?? searchRows.find((r) => r.id === id);
  if (!row) return;
  event.preventDefault();
  showDetail(row, true);
  renderList();
};
el("back").onclick = () => document.body.classList.remove("editing");
el("openSession").onclick = () => selected && run("openSession", { id: selected.id }, el("openSession"));
el("handoffSession").onclick = () => selected?.handoff && beginHandoff({ id: selected.id });
el("pinSession").onclick = () => selected && run("pin", { id: selected.id, enabled: !selected.pinned }, el("pinSession"));
el("ackSession").onclick = () => selected && run("acknowledge", { id: selected.id }, el("ackSession"));
el("removeLink").onclick = async () => {
  if (selected && await run("removeLink", { id: selected.id }, el("removeLink"))) {
    selected = null;
    detailVersion++;
    workspaceMode(false, false);
    renderEditor();
  }
};
function selectText(element) {
  const range = document.createRange();
  range.selectNodeContents(element);
  const selection = getSelection();
  selection.removeAllRanges();
  selection.addRange(range);
}
async function copyText(text, fallback) {
  if (!text) return;
  try {
    await navigator.clipboard.writeText(text);
    feedback("コピーしました");
  } catch {
    if (fallback) selectText(fallback);
    feedback(fallback ? "選択した内容を ⌘C でコピーしてください" : "コピーできませんでした", true);
  }
}
el("copyID").onclick = () => selected && copyText(selected.key);
document.querySelectorAll("[data-copy-text]").forEach((button) => {
  button.onclick = () => {
    const output = el(button.dataset.copyText);
    copyText(output.dataset.copy, output);
  };
});
el("query").oninput = () => {
  limit = 80;
  searchVersion++;
  clearTimeout(searchTimer);
  searchRows = [];
  searchPending = !!el("query").value.trim();
  if (searchPending) searchTimer = setTimeout(search, 160);
  renderList();
};
function selectHost(name) {
  host = name;
  limit = 80;
  document.querySelectorAll("[data-host]").forEach((button) =>
    button.setAttribute("aria-pressed", String(button.dataset.host === name)));
  renderList();
}
document.querySelectorAll("[data-host]").forEach((button) => {
  button.onclick = () => selectHost(button.dataset.host);
});
document.querySelectorAll("[data-tab]").forEach(
  (b) =>
    (b.onclick = () => {
      tab = b.dataset.tab;
      renderEditor();
    }),
);

async function readFile(file, handle = null) {
  if (file.size > 2 * 1024 * 1024)
    throw new Error("2 MB 以下のファイルを選んでください");
  const bytes = new Uint8Array(await file.arrayBuffer());
  let raw;
  try {
    raw = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    throw new Error("UTF-8 のテキストを選んでください");
  }
  if (raw.includes("\0")) throw new Error("バイナリファイルは編集できません");
  const endings = new Set(raw.match(/\r\n|\n|\r/g) || []);
  if (endings.size > 1)
    throw new Error("改行コードが混在するファイルは編集できません");
  const text = raw.replace(/\r\n|\r/g, "\n");
  opened = {
    name: file.name,
    handle,
    bytes,
    eol: [...endings][0] || "\n",
    bom: bytes[0] === 239 && bytes[1] === 187 && bytes[2] === 191,
    text,
    initial: text,
    dirty: false,
    message: "",
  };
}
function fileMessage(message) {
  if (opened) opened.message = message;
  if (tab === "file") el("saved").textContent = message;
}
el("openFile").onclick = async () => {
  if (
    opened?.dirty &&
    !confirm("編集中の変更を破棄して別のファイルを開きますか？")
  )
    return;
  if (!window.showOpenFilePicker) {
    el("fileInput").click();
    return;
  }
  try {
    const [handle] = await window.showOpenFilePicker();
    await readFile(await handle.getFile(), handle);
    renderEditor();
  } catch (e) {
    if (e.name === "SecurityError" || e.name === "NotAllowedError")
      el("fileInput").click();
    else if (e.name !== "AbortError") fileMessage(e.message);
  }
};
el("fileInput").onchange = async (e) => {
  const file = e.target.files[0];
  e.target.value = "";
  if (!file) return;
  try {
    await readFile(file);
    renderEditor();
  } catch (error) {
    fileMessage(error.message);
  }
};
el("writeFile").onclick = async () => {
  if (!opened || !opened.dirty || fileBusy) return;
  const f = opened;
  const bytes = new TextEncoder().encode(
    (f.bom ? "\uFEFF" : "") + f.text.replace(/\n/g, f.eol),
  );
  fileBusy = true;
  renderEditor();
  try {
    if (f.handle) {
      const current = new Uint8Array(
        await (await f.handle.getFile()).arrayBuffer(),
      );
      if (
        current.length !== f.bytes.length ||
        current.some((v, i) => v !== f.bytes[i])
      )
        throw new Error(
          "元ファイルが変更されました。編集中の内容をコピーして開き直してください",
        );
      const writer = await f.handle.createWritable();
      await writer.write(bytes);
      await writer.close();
      f.bytes = bytes;
    } else {
      const url = URL.createObjectURL(new Blob([bytes]));
      const a = document.createElement("a");
      a.href = url;
      a.download = f.name;
      a.click();
      setTimeout(() => URL.revokeObjectURL(url), 30000);
    }
    f.initial = f.text;
    f.dirty = false;
    f.message = f.handle
      ? "ファイルに保存済み"
      : "コピーをダウンロードしました";
  } catch (e) {
    f.message = e.message;
  } finally {
    fileBusy = false;
    renderEditor();
  }
};
window.addEventListener("beforeunload", (e) => {
  if (opened?.dirty || memory.size) {
    e.preventDefault();
    e.returnValue = "";
  }
});
renderEditor();

const macSplit = node("div", "machineSplit");
macSplit.setAttribute("role", "separator");
macSplit.setAttribute("aria-label", "Mac と myDesktop の幅");
macSplit.setAttribute("aria-orientation", "vertical");
macSplit.setAttribute("aria-valuemin", "30");
macSplit.setAttribute("aria-valuemax", "70");
macSplit.tabIndex = 0;
function readMacWidth() {
  try {
    return Number(localStorage.getItem("sessiondesk.macWidth")) || null;
  } catch {
    return null;
  }
}
function applyMacWidth() {
  const target = el("list");
  const machine = target.querySelector('[data-machine="Mac"]');
  const remote = target.querySelector('[data-machine="myDesktop"]');
  if (!machine || !remote) return;
  if (!macSplit.isConnected) target.insertBefore(macSplit, remote);
  macSplit.hidden = machine.hidden || remote.hidden;
  const visible = rows.filter((row) => row.group !== "履歴");
  const mac = visible.filter((row) => row.host === "Mac").length;
  const ratio = macWidth ?? (visible.length ? 50 + (mac / visible.length - 0.5) * 25 : 50);
  target.style.setProperty("--mac-width", ratio + "%");
  macSplit.setAttribute("aria-valuenow", String(Math.round(ratio)));
}
function resizeMac(value) {
  macWidth = Math.min(70, Math.max(30, Math.round(value)));
  try { localStorage.setItem("sessiondesk.macWidth", String(macWidth)); } catch {}
  applyMacWidth();
}
macSplit.onpointerdown = (event) => {
  macSplit.setPointerCapture(event.pointerId);
  event.preventDefault();
};
macSplit.onpointermove = (event) => {
  if (!macSplit.hasPointerCapture(event.pointerId)) return;
  const rect = el("list").getBoundingClientRect();
  resizeMac(100 * (event.clientX - rect.left) / rect.width);
};
macSplit.onkeydown = (event) => {
  if (!["ArrowLeft", "ArrowRight"].includes(event.key)) return;
  event.preventDefault();
  resizeMac(Number(macSplit.getAttribute("aria-valuenow")) + (event.key === "ArrowLeft" ? -2 : 2));
};

function openDialog(id) {
  const dialog = el(id);
  dialog.querySelector(".dialogStatus").textContent = "";
  dialog.showModal();
}
function updateSettings() {
  document.querySelectorAll("[data-setting]").forEach((input) => {
    if (!input.disabled && settings[input.dataset.setting] != null) input.checked = settings[input.dataset.setting];
  });
  const service = el("monitorService");
  if (service && settings.monitorService) service.value = settings.monitorService;
  const hours = el("unreadHours");
  if (document.activeElement !== hours) hours.value = settings.unreadHours ?? 24;
  el("grokPermission").hidden = !settings.grokPermission;
  el("registerRaycast").disabled = !!settings.raycastRegistered;
  el("registerRaycast").textContent = settings.raycastRegistered ? "アプリケーションに追加済み" : "Raycast 用に追加";
  const permission = el("notificationPermission");
  permission.disabled = !("Notification" in window) || Notification.permission !== "default";
  permission.textContent = !("Notification" in window) ? "このブラウザはシステム通知に非対応"
    : Notification.permission === "granted" ? "システム通知を許可済み"
      : Notification.permission === "denied" ? "ブラウザの設定でシステム通知を許可" : "システム通知を許可";
}
el("settingsToggle").onclick = () => {
  updateSettings();
  openDialog("settingsDialog");
};
document.querySelectorAll("[data-setting]").forEach((input) => {
  input.onchange = async () => {
    await run("settings", { id: input.dataset.setting, enabled: input.checked }, input);
    updateSettings();
  };
});
if (el("monitorService")) {
  el("monitorService").onchange = async () => {
    await run("settings", { id: "monitorService", value: el("monitorService").value }, el("monitorService"));
    updateSettings();
  };
}
el("unreadSettings").onsubmit = async (event) => {
  event.preventDefault();
  if (await run("settings", { id: "unreadHours", hours: el("unreadHours").valueAsNumber }, event.submitter))
    feedback("最近の結果の表示期間を保存しました");
};
el("autoWidth").onclick = () => {
  macWidth = null;
  try { localStorage.removeItem("sessiondesk.macWidth"); } catch {}
  applyMacWidth();
  feedback("Mac と myDesktop の幅を自動調整に戻しました");
};
el("grokPermission").onclick = () => run("grokPermission", {}, el("grokPermission"));
el("registerRaycast").onclick = async () => {
  if (await run("registerRaycast", {}, el("registerRaycast"))) {
    updateSettings();
    feedback("Raycast で「Session Desk」を検索できます");
  }
};
function addLinkDialog() {
  if (el("settingsDialog").open) el("settingsDialog").close();
  el("linkForm").reset();
  openDialog("linkDialog");
}
el("addLink").onclick = addLinkDialog;
el("cancelLink").onclick = () => el("linkDialog").close();
el("linkForm").onsubmit = async (event) => {
  event.preventDefault();
  if (await run("addLink", { title: el("linkName").value, value: el("linkURL").value }, event.submitter)) {
    el("linkDialog").close();
    searchMode(true);
    el("historyFilter").value = "links";
    el("historyFilter").onchange();
  }
};

function labelledButton(label, onClick) {
  const button = node("button", "", label);
  button.type = "button";
  button.onclick = () => onClick(button);
  return button;
}
function renderAccounts(force = false) {
  const selector = el("usageAccount");
  const selected = usageAccountID;
  const cards = el("accountCards");
  const signature = JSON.stringify([selected, quotas.map((q) =>
    [q.id, q.name, q.alias, q.workspace, q.plan, q.profileReady, q.observed, q.meters.map((m) => [m.name, m.used])])]);
  if (!force && cards.dataset.signature === signature) return;
  if (!force && document.activeElement.closest?.("#accountCards")) return;
  cards.dataset.signature = signature;
  selector.replaceChildren(new Option("すべて", ""), ...quotas.map((q) =>
    new Option([q.service, q.name, q.workspace].filter(Boolean).join(" · "), q.id)));
  selector.value = selected;
  const accounts = quotas.filter((q) => !selected || q.id === selected);
  cards.replaceChildren(...accounts.map((quota) => {
    const card = node("article", "accountCard");
    const detail = node("details");
    detail.append(node("summary", "", quota.service + " · " + quota.name));
    detail.append(node("p", "", [quota.workspace, quota.plan].filter(Boolean).join(" · ")));
    detail.append(node("p", "accountSource", quota.service === "Codex"
      ? "この Mac の Codex の記録から取得" : "Claude CLI のステータスラインが保存した値"));
    if (quota.observed) detail.append(node("p", "", "最終記録 " + formats.format(quota.observed * 1000)));
    if (quota.account) detail.append(node("p", "", "ID " + quota.account),
      labelledButton("アカウント ID をコピー", () => copyText(quota.account, detail)));
    const rename = node("form", "renameAccount");
    const alias = node("input");
    alias.setAttribute("aria-label", quota.name + "の表示名");
    alias.placeholder = "表示名";
    alias.maxLength = 120;
    alias.value = quota.alias;
    const save = node("button", "", "名前を変更");
    rename.append(alias, save);
    rename.onsubmit = async (event) => {
      event.preventDefault();
      if (await run("renameAccount", { id: quota.id, value: alias.value }, save)) {
        renderAccounts(true);
        feedback("表示名を保存しました");
      }
    };
    detail.append(rename);
    card.append(detail);
    if (quota.meters.length) {
      for (const meter of quota.meters) {
        const display = node("div", "quotaDetail");
        display.append(node("strong", "", meter.name + " · " + percent(meter.used)));
        if (meter.used != null) display.append(meterBar(meter));
        display.append(node("small", "", [meter.nextReset, meter.paceText].filter(Boolean).join(" · ")));
        card.append(display);
      }
    } else card.append(node("p", "accountSource", "使用量の記録なし"));
    if (quota.profileReady != null) {
      const controls = node("div", "detailActions");
      if (quota.service === "Codex")
        controls.append(labelledButton(quota.profileReady ? "デスクトップで開く" : "デスクトップでログイン…",
          (button) => run("openAccount", { id: quota.id, value: "desktop" }, button, false)));
      controls.append(labelledButton(quota.profileReady ? "CLIで開始" : "ログイン…",
        (button) => run("openAccount", { id: quota.id, value: "cli" }, button, false)));
      card.append(controls);
    }
    return card;
  }));
  if (!accounts.length) cards.append(node("p", "empty", sources.Mac?.checked ? "使用量の記録がありません" : "取得中…"));
}
el("usage").onclick = () => {
  renderAccounts(true);
  openDialog("usageDialog");
};
el("usageAccount").onchange = (event) => {
  usageAccountID = event.currentTarget.value;
  renderMeters();
  renderAccounts(true);
};

let knownAlerts = null;
let unseenAlerts = 0;
let alertItems = [];
let testAlert = null;
let testUnread = false;
function showNotification(item) {
  if (!("Notification" in window) || Notification.permission !== "granted") return;
  try {
    const notice = new Notification(item.title, { body: item.body, tag: item.id });
    notice.onclick = () => {
      window.focus();
      if (item.key) run("openSession", { id: item.key }, null);
      else if (item.usageSource) beginHandoff({ notice: item.id });
      notice.close();
    };
  } catch {}
}
function ingestAlerts(items) {
  const ids = new Set(items.map((item) => item.id));
  if (knownAlerts) {
    const fresh = items.filter((item) => !knownAlerts.has(item.id));
    unseenAlerts += fresh.length;
    fresh.forEach(showNotification);
  }
  knownAlerts = ids;
  alertItems = items;
  updateAlertCount();
  if (el("alertsDialog").open) renderAlerts();
}
function updateAlertCount() {
  el("alertCount").textContent = String(unseenAlerts);
  el("alertCount").hidden = !unseenAlerts;
  el("alertsToggle").setAttribute("aria-label", unseenAlerts ? "通知 " + unseenAlerts + " 件" : "通知");
}
function renderAlerts() {
  const list = el("alertsList");
  const items = testAlert ? [testAlert, ...alertItems.slice().reverse()] : alertItems.slice().reverse();
  const id = items.map((item) => item.id).join(",");
  if (list.hasChildNodes() && list.dataset.signature === id) return;
  list.dataset.signature = id;
  list.replaceChildren(...items.map((item) => {
    const row = item.key
      ? labelledButton(item.title, (button) => run("openSession", { id: item.key }, button))
      : item.usageSource
        ? labelledButton(item.title, () => beginHandoff({ notice: item.id }))
        : node("div", "", item.title);
    if (item.key) markSessionButton(row, item.key);
    row.className = "eventRow";
    row.append(node("small", "", item.body));
    return row;
  }));
  if (!items.length) list.append(node("p", "empty", "新しい通知はありません"));
}
el("alertsToggle").onclick = () => {
  unseenAlerts = 0;
  testUnread = false;
  updateAlertCount();
  renderAlerts();
  openDialog("alertsDialog");
};
el("notificationPermission").onclick = async () => {
  try {
    await Notification.requestPermission();
    updateSettings();
    if (Notification.permission !== "granted") feedback("ブラウザでシステム通知を許可してください", true);
  } catch {
    feedback("このブラウザではシステム通知を利用できません", true);
  }
};
el("testNotification").onclick = () => {
  if (!testUnread) unseenAlerts++;
  testUnread = true;
  testAlert = { id: crypto.randomUUID(), title: "Session Desk のテスト通知", body: "Web 版の通知を確認しました" };
  showNotification(testAlert);
  updateAlertCount();
  feedback("ツールバーの「通知」にテスト通知を追加しました");
};
refresh();

// ページ上で指した部品と要望を、チャットに貼り付ける依頼文にまとめる。
const changeParts = [
  ["service","サービス"], ["usage","使用量"],
  ["searchToggle","セッションを探す"], ["refresh","一覧を更新"], ["hostFilter","端末切り替え"],
  ["settingsToggle","設定"], ["historyFilter","履歴の種類"], ["list","セッション一覧"], ["boardTitle","セッションの稼働状況"], ["split","ペインの境界"],
  ["composer","スマート監視 の質問欄"], ["monitor","スマート監視"], ["context","依頼と最新の応答"],
  ["editor","編集欄"], ["editingPane","セッション詳細"]
];
const areas = el("changeArea"), menuItems = el("changeOption"), picking = el("pickLayer");
const changeDialog = el("changeDialog"), note = el("changeNote");
let highlight;
for (const [id, name] of changeParts) {
  el(id).dataset.changePart = id;
  areas.add(new Option(name, id));
}
function endPicking() {
  highlight?.classList.remove("changeTarget");
  highlight = null;
  picking.hidden = el("pickBar").hidden = true;
}
function pickAt(event) {
  return document.elementsFromPoint(event.clientX, event.clientY)
    .map(element => element.closest("[data-change-part]")).find(Boolean);
}
function loadMenuItems() {
  const target = el(areas.value);
  const isSelect = target instanceof HTMLSelectElement;
  menuItems.hidden = el("changeOptionLabel").hidden = !isSelect;
  menuItems.replaceChildren(new Option("メニュー全体", ""));
  if (isSelect) {
    for (const opt of target.options) menuItems.add(new Option(opt.text, opt.text));
    if (target.value) menuItems.value = target.selectedOptions[0].text;
  }
  el("manualCopy").hidden = true;
  el("changeHint").textContent = "依頼をコピーして Codex のチャットに貼り付けます。";
}
function beginNote(id) {
  endPicking();
  areas.value = id;
  loadMenuItems();
  changeDialog.showModal();
  note.focus();
}
el("askChange").onclick = () => {
  picking.hidden = el("pickBar").hidden = false;
  el("chooseArea").focus();
};
picking.onpointermove = event => {
  const next = pickAt(event);
  if (next === highlight) return;
  highlight?.classList.remove("changeTarget");
  highlight = next;
  highlight?.classList.add("changeTarget");
};
picking.onclick = event => {
  const target = pickAt(event);
  if (target) beginNote(target.dataset.changePart);
};
el("chooseArea").onclick = () => beginNote(areas.value);
el("cancelPick").onclick = () => {endPicking();el("askChange").focus();};
document.addEventListener("keydown", event => {
  if (event.key === "Escape" && !picking.hidden) el("cancelPick").click();
});
areas.onchange = loadMenuItems;
note.oninput = () => {el("copyChange").disabled = !note.value.trim();el("manualCopy").hidden = true;};
el("closeChange").onclick = () => changeDialog.close();
changeDialog.onclose = () => el("askChange").focus();
el("copyChange").onclick = async () => {
  const target = [areas.selectedOptions[0].text, menuItems.hidden ? "" : menuItems.value].filter(Boolean).join(" → ");
  const request = "Session Desk Web の「" + target + "」を変更してください。\n" + note.value.trim();
  try {
    await navigator.clipboard.writeText(request);
    el("changeHint").textContent = "コピーしました。Codex のチャットに貼り付けて送信してください。";
  } catch {
    const output = el("manualCopy");
    output.hidden = false; output.value = request; output.focus(); output.select();
    el("changeHint").textContent = "選択した依頼文を ⌘C でコピーしてチャットに貼り付けてください。";
  }
};
