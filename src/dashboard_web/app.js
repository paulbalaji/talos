"use strict";

const byId = (id) => document.getElementById(id);
const list = (value) => Array.isArray(value) ? value : [];
const numbers = new Intl.NumberFormat();
const compactNumbers = new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });
const dates = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
const shortDays = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", timeZone: "UTC" });
const repoPattern = /^[a-z0-9_.-]+\/[a-z0-9_.-]+$/i;
const views = new Set(["queue", "human", "history", "followups", "usage"]);
const queueMotion = matchMedia("(prefers-reduced-motion: no-preference)");
const narrowLayout = matchMedia("(max-width: 61rem)");
const labelNames = {
  all_models: "All models",
  fast_disabled_default_tier: "Fast off, default tier",
  fast_disabled: "Fast off",
  model_only: "Model only",
  approve: "Approval",
  baseline: "Baselined",
  claude: "Claude",
  codex: "Codex",
  comment: "Comment",
  complete: "Complete",
  completion: "Evidence pass",
  evidence: "Evidence pass",
  failed: "Failed",
  focused: "Focused",
  ignored: "Ignored",
  kimi: "Kimi",
  local: "Local only",
  multi: "Multi-model",
  pending: "Pending",
  published: "Published",
  screen: "Screening",
  screening: "Screening",
  synthesis: "Synthesis",
  uncertain: "Checking publication",
  verified: "Published",
  preview: "Preview",
  success: "Finished",
  interrupted: "Interrupted",
  timed_out: "Timed out",
  rate_limited: "Rate limited",
  no_material_change: "No material change",
  repeated_finding: "Finding already reported",
  already_published: "Already published",
  ready_to_publish: "Publication pending",
  repository_policy: "Repository publishing policy",
  own_pr: "Self approval excluded",
  unknown_author: "PR author could not be verified",
  insufficient_evidence: "Insufficient evidence",
};

let view = "queue";
let snapshot = null;
let historySnapshot = null;
let historyTruncated = false;
let followupsSnapshot = null;
let humanSnapshot = null;
let humanSending = null;
let humanArmed = null;
// The selected head as repo#number@head, and the order it was shown in.
let humanSelected = null;
let humanOrder = [];
let humanNeedsOpen = false;
// Threads read live from GitHub, by repo, PR and head.
const humanThreads = new Map();
// Human review shows held heads or shadow checks.
let humanTab = "held";
let shadowSnapshot = null;
let shadowSending = null;
let shadowSelected = null;
let shadowOrder = [];
let shadowCheckedOpen = false;
// Draft notes by item, kept across refreshes.
const shadowNotes = new Map();
let stateUnavailable = false;
let queueRenderVersion = 0;
let stateRequest = null;
let metricsRequest = null;
let metricsSnapshot = null;
let detailSelection = null;
let detailRequest = null;
let displayChart = "calls";
let chartObserver = null;
let pollTimer = null;
let refreshIndicatorTimer = null;
let tooltipAnchor = null;
let tooltipTimer = null;
let tooltipClock = null;
let queueLookup = null;
let queueSending = null;
const renderKeys = new Map();
const openStacks = new Set();

function element(tag, classes, value) {
  const node = document.createElement(tag);
  if (classes) node.className = classes;
  if (value != null) node.textContent = String(value);
  return node;
}

function humanize(value) {
  if (!value) return "";
  const lower = String(value).toLowerCase();
  if (Object.hasOwn(labelNames, lower)) return labelNames[lower];
  return String(value).replaceAll(/([a-z])([A-Z])/g, "$1 $2").replaceAll(/[_-]/g, " ").replace(/^./, (char) => char.toUpperCase());
}

function count(value) {
  return Number.isFinite(value) ? numbers.format(value) : "—";
}

function estimatedCost(value) {
  if (!Number.isFinite(value)) return "—";
  if (value > 0 && value < 0.01) return "<$0.01";
  return "$" + value.toFixed(2);
}

function tokenCount(value) {
  if (!Number.isFinite(value) || value < 1000) return count(value);
  const exact = count(value);
  const display = element("span");
  display.title = exact;
  const compact = element("span", null, compactNumbers.format(value));
  compact.setAttribute("aria-hidden", "true");
  display.append(compact, element("span", "sr-only", exact));
  return display;
}

function batchAmount(first, second) {
  if (!Number.isFinite(first) && !Number.isFinite(second)) return null;
  return (first ?? 0) + (second ?? 0);
}

function date(seconds) {
  return seconds > 0 ? dates.format(seconds * 1000) : "—";
}

function age(seconds, now = Math.floor(Date.now() / 1000)) {
  const span = Math.max(0, now - seconds);
  if (span < 60) return "just now";
  if (span < 3600) return `${Math.floor(span / 60)}m ago`;
  if (span < 86400) return `${Math.floor(span / 3600)}h ago`;
  return `${Math.floor(span / 86400)}d ago`;
}

function duration(ms) {
  if (!Number.isFinite(ms)) return "—";
  if (ms < 1000) return `${count(ms)} ms`;
  if (ms < 60000) return `${(ms / 1000).toFixed(ms < 10000 ? 1 : 0)} s`;
  const whole = Math.round(ms / 1000);
  return `${Math.floor(whole / 60)}m ${whole % 60}s`;
}

function phrase(parts) {
  return parts.filter(Boolean).join(" · ");
}

function plural(value, unit, pluralUnit = `${unit}s`) {
  return `${count(value)} ${value === 1 ? unit : pluralUnit}`;
}

function validNumber(value) {
  return Number.isInteger(value) && value > 0 && value <= 2147483647;
}

function parseTarget(value, fallback = "") {
  const text = value.trim();
  const bareLink = /^github\.com\//i.test(text);
  if (bareLink || /^https?:\/\//i.test(text)) {
    try {
      const url = new URL(bareLink ? `https://${text}` : text);
      if (url.origin !== "https://github.com" || url.username || url.password) return null;
      const parts = url.pathname.replace(/\/$/, "").split("/").slice(1);
      const [owner, repository, type, id, detail] = parts;
      const repo = `${owner}/${repository}`;
      const kind = type === "pull" ? "pr" : ["stack", "stacks"].includes(type) ? "stack" : "";
      const number = Number(id);
      const validPath = parts.length === 4 ||
        (kind === "pr" && parts.length === 5 && ["files", "commits", "checks", "changes"].includes(detail));
      if (validPath && repoPattern.test(repo) && kind && /^\d+$/.test(id) && validNumber(number)) {
        return { repo, number, kind };
      }
    } catch {
      return null;
    }
    return null;
  }
  const named = /^([a-z0-9_.-]+\/[a-z0-9_.-]+)(?:\s*#\s*|\s+)(\d+)$/i.exec(text);
  const unqualified = /^#?(\d+)$/.exec(text);
  const number = Number(named?.[2] || unqualified?.[1]);
  if (!validNumber(number)) return null;
  return { repo: named?.[1] || fallback, number, kind: null };
}

function sameRepo(first, second) {
  return String(first).toLowerCase() === String(second).toLowerCase();
}

function keyOf(repo, number) {
  return `${repo}#${number}`;
}

function stackAccent(repo, identity) {
  let hash = 0;
  for (const char of `${repo.toLowerCase()}#${identity}`) {
    hash = (Math.imul(31, hash) + char.charCodeAt(0)) >>> 0;
  }
  return `stack-color-${hash % 8}`;
}

function gitHubLink(repo, number, reviewId = null) {
  if (!repoPattern.test(repo) || !validNumber(number)) return null;
  const path = repo.split("/").map(encodeURIComponent).join("/");
  const fragment = Number.isSafeInteger(reviewId) && reviewId > 0 ? `#pullrequestreview-${reviewId}` : "";
  const link = element("a", null, fragment ? "Open GitHub review" : "Open pull request");
  link.href = `https://github.com/${path}/pull/${number}${fragment}`;
  link.target = "_blank";
  link.rel = "noopener noreferrer";
  return link;
}

const errorLabels = {
  AlreadyRunning: "Talos is busy updating the queue. Try again in a moment.",
  UnknownRepository: "This repository is not registered with Talos.",
  PullRequestNotReady: "That pull request is not open.",
  NoOpenStackMembers: "The stack has no open pull requests.",
  InvalidRequest: "Check the repository and pull request or stack number.",
  Forbidden: "The dashboard rejected the request origin.",
};

async function request(path, options = {}) {
  const response = await fetch(path, { cache: "no-store", credentials: "same-origin", ...options });
  const data = await response.json().catch(() => null);
  if (!response.ok || !data) {
    const code = data?.error;
    const message = typeof code === "string" ?
      (Object.hasOwn(errorLabels, code) ? errorLabels[code] : humanize(code)) : `Request failed (${response.status}).`;
    throw Object.assign(new Error(message), { status: response.status });
  }
  return data;
}

function update(key, value, render) {
  const encoded = JSON.stringify(value);
  if (renderKeys.get(key) === encoded) return;
  renderKeys.set(key, encoded);
  render();
}

function replace(container, content) {
  if (tooltipAnchor && container.contains(tooltipAnchor)) hideTooltip();
  const focus = document.activeElement;
  const key = container.contains(focus) ? focus?.dataset?.reviewKey : null;
  const opened = new Set([...container.querySelectorAll("details[data-detail-id][open]")].map((item) => item.dataset.detailId));
  for (const item of content.querySelectorAll("details[data-detail-id]")) item.open = opened.has(item.dataset.detailId);
  container.replaceChildren(content);
  if (key) {
    const next = Array.from(container.querySelectorAll("[data-review-key]")).find((node) => node.dataset.reviewKey === key);
    next?.focus({ preventScroll: true });
  }
}

function hideTooltip() {
  clearTimeout(tooltipTimer);
  clearInterval(tooltipClock);
  tooltipAnchor?.removeAttribute("aria-describedby");
  tooltipAnchor = null;
  byId("dashboard-tooltip").hidden = true;
}

function revealTooltip(anchor, title, rows, point = null) {
  hideTooltip();
  const tip = byId("dashboard-tooltip");
  const host = anchor.closest("dialog[open]") || document.body;
  if (tip.parentElement !== host) host.append(tip);
  tip.classList.toggle("progress-tooltip", anchor.classList.contains("job-progress"));
  const grid = element("dl");
  const liveRows = [];
  const now = Date.now();
  for (const [name, value] of rows) {
    const live = typeof value === "function";
    const text = live ? value(now) : value;
    if (!text) continue;
    const detail = element("dd", null, text);
    grid.append(element("dt", null, name), detail);
    if (live) liveRows.push([detail, value]);
  }
  tip.replaceChildren(element("strong", null, title), grid);
  tip.hidden = false;
  const position = () => {
    const rect = anchor.getBoundingClientRect();
    const edge = 8;
    const left = Math.max(edge, Math.min(point?.x ?? rect.left, document.documentElement.clientWidth - tip.offsetWidth - edge));
    const below = (point?.y ?? rect.bottom) + edge;
    const top = below + tip.offsetHeight <= window.innerHeight - edge ? below : (point?.y ?? rect.top) - tip.offsetHeight - edge;
    tip.style.left = `${left}px`;
    tip.style.top = `${Math.max(edge, top)}px`;
  };
  position();
  tooltipAnchor = anchor;
  anchor.setAttribute("aria-describedby", tip.id);
  if (liveRows.length) tooltipClock = setInterval(() => {
    if (document.hidden) return;
    const tick = Date.now();
    for (const [detail, value] of liveRows) detail.textContent = value(tick);
    position();
  }, 1000);
}

function delayTooltipHide(anchor) {
  clearTimeout(tooltipTimer);
  tooltipTimer = setTimeout(() => {
    if (tooltipAnchor === anchor) hideTooltip();
  }, 130);
}

function tooltipFor(anchor, title, rows) {
  anchor.tabIndex = 0;
  const show = () => revealTooltip(anchor, title, rows);
  anchor.addEventListener("pointerenter", show);
  anchor.addEventListener("focus", show);
  anchor.addEventListener("pointerleave", () => delayTooltipHide(anchor));
  anchor.addEventListener("blur", () => delayTooltipHide(anchor));
  return anchor;
}

function note(container, message, tone = "") {
  if (container.textContent !== message) container.textContent = message;
  container.hidden = !message;
  container.dataset.tone = tone;
}

function setConnection(connected, message) {
  const indicator = byId("sync-state");
  const text = connected ? "Local connection" : "Disconnected";
  if (indicator.textContent !== text) indicator.textContent = text;
  indicator.dataset.tone = connected ? "online" : "offline";
  note(byId("connection-error"), message || "");
}

function syncRefreshIndicator() {
  clearTimeout(refreshIndicatorTimer);
  const indicator = byId("sync-state");
  if (stateRequest || metricsRequest) indicator.dataset.refreshing = "true";
  else refreshIndicatorTimer = setTimeout(() => { delete indicator.dataset.refreshing; }, 360);
}

function publicationStatus(verdict) {
  const transport = verdict?.publication;
  if (transport === "verified") return { key: "published", label: "Published", tone: "good" };
  if (transport === "pending") return { key: "pending", label: "Checking publication", tone: "warning" };
  if (transport !== "local") return { key: transport, label: humanize(transport) };
  const disposition = verdict.disposition || (verdict.complete === false ? "insufficient_evidence" : null);
  const reason = humanize(disposition) || "Original decision unavailable";
  if (!disposition || ["insufficient_evidence", "unknown_author"].includes(disposition)) {
    return { key: "local", label: "Local only", reason, tone: "warning" };
  }
  return { key: "skipped", label: "Decided not to publish", reason };
}

function chooseStage(job, now) {
  const active = list(job.active_providers);
  const stage = humanize(job.stage);
  const verdict = job.verdict;
  if (job.phase === "ignored") return { title: "Ignored" };
  if (job.phase === "baseline") return { title: "Baselined" };
  if (job.phase === "complete") {
    const status = publicationStatus({ ...verdict, complete: verdict?.coverage_complete });
    return { title: status.label || "Review finished", tone: status.tone,
      detail: status.reason || phrase([status.key === "published" && humanize(verdict.event),
        verdict?.coverage_complete === false && "Limited coverage"]) };
  }
  if (job.phase === "failed") return { title: "Failed", tone: "error", detail: humanize(job.last_error) };
  if (active.length) {
    const shared = [...new Set(active.map((provider) => humanize(provider.stage)).filter(Boolean))];
    return { title: "Running", tone: "active", detail: shared.length === 1 ? shared[0] : "Multiple passes" };
  }
  if (job.wait === "stack_publication") {
    return { title: "Waiting to publish", detail: job.blocked_by ? `Depends on #${job.blocked_by}` : "Pinned heads changed" };
  }
  if (job.blocked_by) return { title: "Waiting for stack", detail: `Depends on #${job.blocked_by}` };
  if (job.wait === "stack") return { title: "Waiting for stack", detail: "Pinned heads changed" };
  if (job.wait === "receipt_exhausted") {
    return { title: "Publication unconfirmed", tone: "warning", detail: "Retries exhausted" };
  }
  if (job.wait === "paused" || stage === "Paused") {
    return { title: "Paused", tone: "warning" };
  }
  const eligible = job.eligible_at ?? job.next_at;
  if (job.phase === "uncertain") {
    return { title: "Checking publication", tone: "warning", detail: eligible > now ? `Next check ${date(eligible)}` : "" };
  }
  if (job.wait === "more_providers") return { title: "Needs another provider", tone: "warning" };
  if (job.wait === "unavailable") return { title: "Waiting for reviewer", tone: "warning" };
  if (eligible > now) {
    const delay = job.wait === "github_cooldown" ? "GitHub cooldown" :
      job.wait === "provider_cooldown" ? "Reviewer cooldown" : job.attempts > 0 ? "Retry scheduled" : "Scheduled";
    return { title: delay, tone: "warning", detail: date(eligible) };
  }
  return { title: stage && stage !== "Pending" ? stage : "Queued", detail: job.attempts > 0 ? humanize(job.last_error) : "" };
}

function phaseLabel(status) {
  const output = element("div");
  const main = element("span", "phase-text", status.title);
  main.dataset.tone = status.tone || "";
  if (status.completed) {
    const check = element("span", null, "✓ ");
    check.setAttribute("aria-hidden", "true");
    main.prepend(check);
  }
  output.append(main);
  if (status.detail) output.append(element("span", "phase-note", status.detail));
  return output;
}

function passSection(item) {
  return item.section != null ? `Section ${item.section}` : "";
}

function timedPass(label, at) {
  return at > 0 ? (now) => phrase([label, `${duration(Math.max(0, now - at * 1000))} elapsed`]) : label;
}

function progressLabel(job, inspect = true) {
  const wrap = element("div", "job-progress");
  const percent = Number.isFinite(job.percent) ? Math.max(0, Math.min(100, Math.round(job.percent))) : null;
  const completed = job.completed_sections || 0;
  const sectionCount = job.total_sections > 0 ? `${completed}/${job.total_sections} sections` : "";
  const labels = element("div", "progress-meta");
  if (sectionCount) labels.append(element("span", null, sectionCount));
  if (percent != null) labels.append(element("span", "mono", `${percent}%`));
  if (percent == null && !sectionCount) labels.append(element("span", "minor", "—"));
  wrap.append(labels);
  if (percent != null) {
    const track = element("div", "progress-track");
    const bar = element("progress");
    bar.value = percent;
    bar.max = 100;
    bar.setAttribute("aria-label", `Planned diff sections reviewed for #${job.number}`);
    track.append(bar);
    if (percent > 0 && percent < 100 && list(job.active_providers).length > 0) {
      const shimmer = element("span", "progress-shimmer");
      shimmer.setAttribute("aria-hidden", "true");
      shimmer.style.width = `${percent}%`;
      track.append(shimmer);
    }
    wrap.append(track);
  }
  const active = list(job.active_providers);
  const recent = job.last_pass;
  if (inspect && (active.length || recent)) {
    const stage = (item) => phrase([passSection(item), humanize(item.stage)]);
    wrap.dataset.reviewKey = `${keyOf(job.repo, job.number)}:${job.head}:progress`;
    return tooltipFor(wrap, `PR #${job.number}`, active.length ? active.map((item) => [
      item.model || humanize(item.engine), timedPass(stage(item), item.at),
    ]) : [[
      `Last pass · ${recent.model || humanize(recent.engine)}`,
      phrase([stage(recent), Number.isFinite(recent.duration_ms) && duration(recent.duration_ms), humanize(recent.outcome)]),
    ]]);
  }
  return wrap;
}

const providerMarks = new Set(["codex", "claude", "kimi"]);

function providerLabel(engine, model, calls = 1, compact = false) {
  const hasIcon = providerMarks.has(engine);
  const name = humanize(engine);
  const label = element("span", compact ? "provider-label provider-compact" : "provider-label");
  if (hasIcon) {
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const mark = document.createElementNS(svg.namespaceURI, "use");
    svg.setAttribute("class", "provider-icon");
    svg.setAttribute("aria-hidden", "true");
    mark.setAttribute("href", `/providers.svg#${engine}`);
    svg.append(mark);
    label.append(svg);
  }
  const quantity = calls > 1 ? ` ×${calls}` : "";
  const text = element("span", "provider-name");
  if (compact && hasIcon && model) {
    text.append(element("span", "sr-only", `${name} `), document.createTextNode(model));
  } else {
    text.textContent = name;
    if (model) text.append(element("span", "provider-model", ` · ${model}`));
  }
  label.append(text);
  if (quantity) label.append(element("span", "provider-count", quantity.trim()));
  return label;
}

function providersLabel(job) {
  const values = list(job.active_providers);
  if (!values.length) return element("span", "minor", job.all_models ? "All models" : "—");
  const group = element("div", "providers");
  const providers = new Map();
  for (const item of values) {
    const key = `${item.engine}:${item.model || ""}`;
    if (!providers.has(key)) providers.set(key, []);
    providers.get(key).push(item);
  }
  for (const [key, passes] of providers) {
    const { engine, model } = passes[0];
    const label = providerLabel(engine, model, passes.length, true);
    label.classList.add("inspectable");
    label.dataset.reviewKey = `${keyOf(job.repo, job.number)}:${job.head}:provider:${key}`;
    const rows = passes.map((item, index) => [
      passSection(item) || `Pass ${index + 1}`,
      timedPass(humanize(item.stage) || "Running", item.at),
    ]);
    group.append(tooltipFor(label, phrase([humanize(engine), model, plural(passes.length, "active pass", "active passes")]), rows));
  }
  return group;
}

function hasClickModifier(event) {
  return event.metaKey || event.ctrlKey || event.shiftKey || event.altKey;
}

function reviewKey(item, head = null, showDetails = true, stack = null, github = null) {
  const wrap = element("div", "review-key");
  const title = showDetails && item.title;
  const label = github || element("button");
  if (!github) label.type = "button";
  label.className = "review-link";
  label.setAttribute("aria-label", `Review details for ${item.repo} #${item.number}${title ? ` ${title}` : ""}`);
  label.replaceChildren(element("span", "review-number", `#${item.number}`));
  if (title) label.append(element("span", "review-title", title));
  label.dataset.reviewKey = phrase([keyOf(item.repo, item.number), head, item.at]);
  label.addEventListener("click", (event) => {
    if (github && hasClickModifier(event)) return;
    event.preventDefault();
    openReview(item.repo, item.number, head, item.at ?? null, item.review_id ?? null, item.review_key ?? null);
  });
  wrap.append(label);
  if (showDetails) {
    const metadata = element("span", "review-repo", phrase([item.repo, item.draft && "Draft"]));
    if (stack) {
      const label = element("span", "stack-label", ` · ${stack.label}`);
      if (stack.position) {
        const badge = element("span", "stack-position", `${stack.position}/${stack.total}`);
        badge.title = `PR ${stack.position} of ${stack.total}, bottom to top`;
        badge.setAttribute("aria-hidden", "true");
        label.append(badge, element("span", "sr-only", `, ${badge.title}`));
      }
      metadata.append(label);
    }
    wrap.append(metadata);
  }
  return wrap;
}

function renderTable(headers, rows, emptyMessage, rowClasses = []) {
  if (!rows.length) return element("p", "empty", emptyMessage);
  const table = element("table");
  const header = element("thead");
  const headRow = element("tr");
  for (const col of headers) {
    const label = typeof col === "string" ? col : col[0];
    const th = element("th", typeof col === "string" ? "" : col[1], label);
    th.scope = "col";
    headRow.append(th);
  }
  header.append(headRow);
  const body = element("tbody");
  for (const [rowIndex, row] of rows.entries()) {
    const tr = element("tr", rowClasses[rowIndex]);
    for (const [index, cell] of row.entries()) {
      const col = headers[index];
      const td = element("td", typeof col === "string" ? "" : col[1]);
      if (cell instanceof Node) td.append(cell);
      else td.textContent = cell == null ? "—" : String(cell);
      tr.append(td);
    }
    body.append(tr);
  }
  table.append(header, body);
  return table;
}

function filterRows(rows, query) {
  if (!query.trim()) return rows;
  const target = parseTarget(query);
  if (target && target.kind !== "stack") {
    return rows.filter((row) => row.number === target.number && (!target.repo || sameRepo(row.repo, target.repo)));
  }
  const words = query.toLowerCase().trim().split(/\s+/);
  return rows.filter((row) => {
    const searchable = `${row.repo} ${row.title || ""} #${row.number} ${row.head || ""} ${row.phase || ""}`.toLowerCase();
    return words.every((word) => searchable.includes(word));
  });
}

function activateQueueRow(event) {
  if (event.defaultPrevented || event.target.closest("a, button, input, select, textarea, summary") ||
      document.getSelection()?.isCollapsed === false) return;

  const link = event.currentTarget.querySelector(".review-link");
  if (!hasClickModifier(event)) link.focus({ preventScroll: true });
  // Pass the modifier keys through to the browser's link handling.
  link.dispatchEvent(new MouseEvent("click", event));
}

function replaceQueue(table, jobs, animate) {
  const container = byId("queue-results");
  const nextRows = [...table.querySelectorAll("tbody > tr")];
  for (const [index, job] of jobs.entries()) {
    const row = nextRows[index];
    row.dataset.queueJob = `${keyOf(job.repo, job.number)}:${job.head}`;
    row.addEventListener("click", activateQueueRow);
  }

  const version = ++queueRenderVersion;
  if (!animate || !queueMotion.matches || document.hidden ||
      view !== "queue" || byId("review-dialog").open || typeof container.animate !== "function") {
    replace(container, table);
    return;
  }

  const previousRows = [...container.querySelectorAll("[data-queue-job]")];
  const previousKeys = new Set(previousRows.map((row) => row.dataset.queueJob));
  const nextKeys = new Set(nextRows.map((row) => row.dataset.queueJob));
  const render = () => {
    if (queueRenderVersion !== version) return;
    replace(container, table);
    if (!queueMotion.matches || document.hidden || view !== "queue" || byId("review-dialog").open) return;
    for (const row of nextRows) {
      if (previousKeys.has(row.dataset.queueJob)) continue;
      row.animate([
        { opacity: .25, transform: "translateY(4px)" },
        { opacity: 1, transform: "translateY(0)" },
      ], { duration: 180, easing: "ease-out" });
    }
  };

  const exits = previousRows.filter((row) => !nextKeys.has(row.dataset.queueJob));
  if (!exits.length) {
    render();
    return;
  }
  // Preserve the table layout while outgoing rows fade. A newer render
  // invalidates this callback before it can put stale rows back.
  Promise.allSettled(exits.map((row) => row.animate([
    { opacity: 1 },
    { opacity: 0 },
  ], { duration: 110, easing: "ease-in", fill: "forwards" }).finished)).then(render);
}

function renderQueue({ animate = false } = {}) {
  const jobs = list(snapshot?.jobs);
  const memberships = new Map();
  for (const stack of list(snapshot?.stacks)) {
    const label = stack.number ? `Stack #${stack.number}` : `Stack ${stack.name}`;
    const accent = stackAccent(stack.repo, stack.number || stack.name);
    const members = list(stack.members);
    for (const [index, member] of members.entries()) {
      memberships.set(keyOf(stack.repo, member.number), { label, accent, position: index + 1, total: members.length });
    }
  }
  const active = jobs.filter((job) => !["baseline", "complete", "ignored"].includes(job.phase));
  const running = active.filter((job) => list(job.active_providers).length > 0);
  const attention = active.filter((job) => job.phase === "failed" || ["receipt_exhausted", "more_providers"].includes(job.wait)).length;
  const pending = active.length - running.length - attention;
  const totals = [["Running", running.length], ["Waiting", pending], ["Attention", attention]];
  if (snapshot) update("queue-summary", totals, () => {
    byId("queue-summary").replaceChildren(...totals.map(([label, amount]) => {
      const field = element("span", "queue-stat");
      if (amount > 0) field.dataset.tone = label.toLowerCase();
      field.append(element("strong", "mono", count(amount)), element("span", null, label));
      return field;
    }));
  });
  const rows = byId("queue-filter").value === "active" ? active : jobs;
  const selected = filterRows(rows, byId("queue-search").value);
  const now = snapshot?.at || 0;
  const rank = (job) => {
    if (list(job.active_providers).length) return 0;
    if (job.phase === "pending") return job.blocked_by ? 3 : (job.eligible_at ?? job.next_at) > now ? 2 : 1;
    return { uncertain: 2, failed: 4, complete: 5, baseline: 6 }[job.phase] ?? 7;
  };
  const ordered = [...selected].sort((first, second) => rank(first) - rank(second) ||
    first.repo.localeCompare(second.repo) || second.number - first.number);
  const statuses = ordered.map((job) => [job, chooseStage(job, now), memberships.get(keyOf(job.repo, job.number)) ||
    (job.stack ? { label: `Stack #${job.stack}`, accent: stackAccent(job.repo, job.stack) } : null)]);
  const empty = snapshot ? (rows.length ? "No matching reviews." : "The review queue is empty.") :
    stateUnavailable ? "Queue unavailable. Retrying…" : "Loading queue…";
  update("queue", statuses.length ? statuses : [empty], () => {
    const table = renderTable(["Pull request", "State", "Progress", "Reviewers"], statuses.map(([job, status, stack]) => [
      reviewKey(job, null, true, stack, gitHubLink(job.repo, job.number)),
      phaseLabel(status), progressLabel(job), providersLabel(job),
    ]), empty, statuses.map(([, , stack]) => stack ? `linked-row ${stack.accent}` : ""));
    replaceQueue(table, ordered, animate);
  });

  const activeKeys = new Set(active.map((job) => keyOf(job.repo, job.number)));
  const stackJobs = new Map(jobs.filter((job) => job.phase !== "uncertain").map((job) => [keyOf(job.repo, job.number), job]));
  const stacks = list(snapshot?.stacks).filter((stack) => list(stack.members).some((member) => activeKeys.has(keyOf(stack.repo, member.number))));
  byId("stacks-panel").hidden = !stacks.length;
  update("stacks", stacks.map((stack) => [stack, list(stack.members).map((member) => {
    const job = stackJobs.get(keyOf(stack.repo, member.number));
    return [job?.blocked_by, job?.publication_blocked_by, job?.wait];
  })]), () => {
    const group = element("div", "stack-items");
    for (const stack of stacks) {
      const details = element("details", `stack ${stackAccent(stack.repo, stack.number || stack.name)}`);
      const stackKey = phrase([stack.repo, stack.number || stack.name]);
      details.open = openStacks.has(stackKey);
      details.addEventListener("toggle", () => {
        if (details.open) openStacks.add(stackKey);
        else openStacks.delete(stackKey);
      });
      const title = element("summary", null, stack.number ? `Stack #${stack.number}` : stack.name);
      title.append(element("span", "minor", ` ${stack.repo}`));
      const members = element("ol", "stack-list");
      for (const member of list(stack.members)) {
        const row = element("li", null);
        const job = stackJobs.get(keyOf(stack.repo, member.number));
        const state = phrase([humanize(member.phase), member.draft && "Draft",
          job?.publication_blocked_by && (!job.blocked_by || job.wait === "stack_publication") ?
            `Publish after #${job.publication_blocked_by}` :
            member.blocked_by && `Depends on #${member.blocked_by}`]);
        row.append(reviewKey({ ...member, repo: stack.repo }, null, false), element("span", "phase-note", state));
        members.append(row);
      }
      details.append(title, members);
      group.append(details);
    }
    replace(byId("stacks"), group);
  });
}

function renderRepos() {
  const repos = list(snapshot?.repos);
  byId("repo-count").textContent = count(repos.length);
  const rows = repos.map((repo) => ({ ...repo, label: repo.paused ? "Paused" : repo.scan_error === "GitHubIdentityFailed" ?
    "GitHub error" : repo.scan_attempts > 0 ? "Scan delayed" : repo.last_scan_at > 0 ?
    age(repo.last_scan_at, snapshot.at) : "Awaiting first scan" }));
  update("repos", rows, () => {
    const nodes = document.createDocumentFragment();
    for (const repo of rows) {
      const description = element("span", "repo-status", repo.label);
      if (repo.paused || repo.scan_attempts > 0) description.dataset.tone = "warning";
      description.title = phrase([
        repo.last_scan_at > 0 && `Last scan ${date(repo.last_scan_at)}`,
        repo.scan_error && humanize(repo.scan_error),
        repo.scan_attempts > 0 && repo.next_scan_at > 0 && `Next scan ${date(repo.next_scan_at)}`,
      ]);
      const item = element("li");
      const name = element("span", "repo-name", repo.name.split("/").at(-1));
      name.title = repo.name;
      item.append(name, description);
      nodes.append(item);
    }
    if (rows.length === 0) nodes.append(element("li", "repo-status", "No registered repositories"));
    byId("repositories").replaceChildren(nodes);
  });
  update("repo-options", repos.map((repo) => repo.name), () => {
    const select = byId("queue-repo");
    const prior = select.value;
    const placeholder = element("option", null, "Select a repository");
    placeholder.value = "";
    select.replaceChildren(placeholder, ...repos.map((repo) => {
      const option = element("option", null, repo.name);
      option.value = repo.name;
      return option;
    }));
    const selected = repos.find((repo) => sameRepo(repo.name, prior));
    if (selected) select.value = selected.name;
    else if (repos.length === 1) select.value = repos[0].name;
    syncTarget();
  });
}

function historyStatus(row) {
  const status = publicationStatus(row);
  return phrase([status.label || "Saved", status.key === "published" && humanize(row.event)]);
}

function historyVerdict(row) {
  const status = publicationStatus(row);
  const verdict = phaseLabel({ title: historyStatus(row), detail: status.reason, tone: status.tone });
  verdict.classList.add("inspectable");
  verdict.dataset.reviewKey = `${keyOf(row.repo, row.number)}:${row.head}:${row.at}:verdict`;
  return tooltipFor(verdict, `Verdict for #${row.number}`, [
    ["Head", row.head?.slice(0, 12)], ["Depth", humanize(row.route)],
    ["Coverage", row.complete === true ? "Complete" : row.complete === false ? "Limited" : "Unknown"],
    ["GitHub review", row.review_id ? `#${row.review_id}` : ""], ["Saved", date(row.at)],
  ]);
}

function renderHistory() {
  const history = list(historySnapshot);
  const desired = byId("history-filter").value;
  const filtered = filterRows(history, byId("history-search").value).filter((item) =>
    desired === "" || publicationStatus(item).key === desired);
  const ordered = [...filtered].sort((first, second) => second.at - first.at || second.number - first.number);
  byId("history-summary").textContent = history.length ?
    `${historyTruncated ? "Latest " : ""}${plural(history.length, "saved verdict")}` : "Saved verdicts";
  const empty = historySnapshot ? "No matching saved verdicts." :
    stateUnavailable ? "History unavailable. Retrying…" : "Loading saved verdicts…";
  update("history", ordered.length ? ordered : [empty], () => {
    replace(byId("history-results"), renderTable(["Pull request", "Verdict", "Depth", "Coverage", ["Saved", "time-cell"]], ordered.map((item) => [
      reviewKey(item, item.head, true, null, gitHubLink(item.repo, item.number)), historyVerdict(item), humanize(item.route) || "—",
      item.complete === true ? "Complete" : item.complete === false ? "Limited" : "—", date(item.at),
    ]), empty));
  });
}

function renderFollowups() {
  const rows = list(followupsSnapshot);
  const empty = followupsSnapshot ? "No tracked follow-ups." : stateUnavailable ? "Follow-ups unavailable. Retrying…" : "Loading follow-ups…";
  update("followups", rows.length ? rows : [empty], () => {
    replace(byId("followup-results"), renderTable(["Source", "Follow-up PR", "State"], rows.map((row) => {
      const source = element("a", null, `${row.repo} #${row.source_pr}`);
      source.href = row.source_url;
      source.target = "_blank";
      source.rel = "noopener";
      const draft = gitHubLink(row.repo, row.draft);
      if (draft) draft.textContent = `View pull request #${row.draft}`;
      const merged = !row.paused && row.stage === "merged";
      return [source, draft || "—",
        phaseLabel({ title: row.paused ? "Paused" : humanize(row.stage), detail: row.note,
          tone: merged ? "good" : "", completed: merged })];
    }), empty));
  });
}

const humanChoices = { approve: "Approve", hold: "Hold", accept_decline: "Accept decline", keep_open: "Keep open" };
const humanStatuses = {
  recorded: ["Recorded", "good"],
  requested: ["Waiting for Talos", "warning"],
  pending: ["Posting", "warning"],
  verified: ["Approved on GitHub", "good"],
  refused: ["Not posted", "error"],
  unconfirmed: ["Unconfirmed", "error"],
};

async function decide(item, decision, thread = null) {
  if (humanSending) return;
  humanSending = phrase([keyOf(item.repo, item.number), decision, thread]);
  humanArmed = null;
  renderHuman();
  try {
    const result = await request("/api/human-decision", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Talos-Request": "1" },
      body: JSON.stringify({ repo: item.repo, number: item.number, head: item.head, decision, ...(thread ? { thread } : {}) }),
    });
    note(byId("human-message"), `#${item.number}: ${result.message}`);
    humanSending = null;
    if (thread) humanThreads.delete(`${keyOf(item.repo, item.number)}:${item.head}`);
    if (view === "human") await refreshState();
  } catch (error) {
    note(byId("human-message"), `#${item.number}: ${error.message}`, "error");
  } finally {
    humanSending = null;
    renderHuman();
  }
}

function humanButton(item, decision, label, primary = false, thread = null) {
  const button = element("button", `button ${primary ? "button-primary" : "button-secondary"}`, label);
  button.type = "button";
  const key = phrase([keyOf(item.repo, item.number), item.head, decision, thread]);
  button.disabled = humanSending !== null;
  if (decision === "approve") {
    // A GitHub write takes a second click.
    if (!item.approvals) {
      button.disabled = true;
      button.title = "Approvals are off for this repository.";
    } else if (humanArmed === key) {
      button.textContent = "Confirm approve";
    } else {
      button.title = "Posts an approval as your GitHub account, after Talos rechecks the head, checks and discussion.";
    }
  }
  button.addEventListener("click", () => {
    if (decision === "approve" && humanArmed !== key) {
      humanArmed = key;
      renderHuman();
      setTimeout(() => {
        if (humanArmed !== key) return;
        humanArmed = null;
        renderHuman();
      }, 4000);
      return;
    }
    decide(item, decision, thread);
  });
  return button;
}

function humanKey(item) {
  return `${keyOf(item.repo, item.number)}@${item.head}`;
}

// Keep the selection across refreshes. When the selected head leaves the
// queue, take the one that now sits where it was.
function humanSelection(items) {
  const keys = items.map(humanKey);
  if (!keys.includes(humanSelected)) {
    const index = Math.max(0, humanOrder.indexOf(humanSelected));
    humanSelected = keys[Math.min(index, keys.length - 1)] ?? null;
    if (items[keys.indexOf(humanSelected)]?.ready === false) humanNeedsOpen = true;
  }
  humanOrder = keys;
  return items.find((item) => humanKey(item) === humanSelected) || null;
}

function selectHuman(key, reveal = false) {
  const item = list(humanSnapshot?.items).find((candidate) => humanKey(candidate) === key);
  if (!item) return;
  if (key !== humanSelected) {
    humanSelected = key;
    humanArmed = null;
    if (!item.ready) humanNeedsOpen = true;
    renderHuman();
  }
  if (reveal && narrowLayout.matches) byId("human-detail").scrollIntoView({ block: "start" });
}

function moveHumanSelection(event) {
  if ((event.key !== "ArrowDown" && event.key !== "ArrowUp") || hasClickModifier(event)) return;
  const shadow = humanTab === "shadow";
  const container = byId(shadow ? "shadow-list" : "human-list");
  const rows = [...container.querySelectorAll("[data-human-key]")].filter((row) => !row.closest("details:not([open])"));
  if (!rows.length) return;
  event.preventDefault();
  const current = rows.findIndex((row) => row.dataset.humanKey === (shadow ? shadowSelected : humanSelected));
  const step = event.key === "ArrowDown" ? 1 : -1;
  const next = rows[current < 0 ? 0 : Math.max(0, Math.min(rows.length - 1, current + step))];
  (shadow ? selectShadow : selectHuman)(next.dataset.humanKey);
  const selected = shadow ? shadowSelected : humanSelected;
  const row = [...container.querySelectorAll("[data-human-key]")].find((node) => node.dataset.humanKey === selected);
  row?.focus({ preventScroll: true });
  row?.scrollIntoView({ block: "nearest" });
}

function chip(label, tone = "", title = "") {
  const node = element("span", "chip", label);
  node.dataset.tone = tone;
  if (title) node.title = title;
  return node;
}

function humanHeldOn(item) {
  return item.class === "threads" ? "Open threads" : "Coverage";
}

function humanReadiness(item) {
  if (item.ready) {
    return chip(item.shadow_clean ? "Shadow clean" : "Ready", "good",
      item.shadow_clean ? "The shadow gate found nothing to hold on." : "No reviewer gap blocks this head.");
  }
  return chip(`${count(item.blocking_gaps)} blocking`, "warning", plural(item.blocking_gaps, "blocking reviewer gap"));
}

function humanRow(item) {
  const key = humanKey(item);
  const row = element("button", "human-row");
  row.type = "button";
  row.dataset.humanKey = key;
  row.dataset.reviewKey = key;
  if (key === humanSelected) row.setAttribute("aria-current", "true");
  const heading = element("span", "human-row-title");
  heading.append(element("span", "review-number", `#${item.number}`), element("span", "review-title", item.title));
  const meta = element("span", "human-row-meta");
  const repo = element("span", "review-repo", item.repo.split("/")[1] || item.repo);
  repo.title = item.repo;
  meta.append(repo);
  if (item.draft) meta.append(chip("Draft"));
  meta.append(chip(humanHeldOn(item), "", list(item.causes).map(humanize).join(", ")), humanReadiness(item));
  row.append(heading, meta);
  row.addEventListener("click", () => selectHuman(key, true));
  const entry = element("li");
  entry.append(row);
  return entry;
}

function humanList(items, empty) {
  if (!items.length) return element("p", "empty", empty);
  const ready = items.filter((item) => item.ready);
  const rest = items.filter((item) => !item.ready);
  const wrap = element("div");
  const title = element("h2", "human-group-title", `Ready · ${count(ready.length)}`);
  title.title = "Shadow clean or no blocking reviewer gaps. Newest first.";
  const rows = element("ul", "human-rows");
  rows.append(...ready.map(humanRow));
  wrap.append(title, ready.length ? rows : element("p", "human-group-empty", "Nothing ready yet."));
  if (rest.length) {
    const group = element("details", "human-group");
    group.open = humanNeedsOpen;
    group.addEventListener("toggle", () => { humanNeedsOpen = group.open; });
    const summary = element("summary", "human-group-title", `Needs more · ${count(rest.length)}`);
    summary.title = "Blocking reviewer gaps. Fewest first.";
    const more = element("ul", "human-rows");
    more.append(...rest.map(humanRow));
    group.append(summary, more);
    wrap.append(group);
  }
  return wrap;
}

function facts(rows) {
  const grid = element("dl", "human-facts");
  for (const [name, value] of rows) {
    if (!value) continue;
    const detail = element("dd");
    detail.append(value);
    grid.append(element("dt", null, name), detail);
  }
  return grid;
}

function humanSection(title, ...content) {
  const section = element("section", "human-section");
  section.append(element("h3", null, title), ...content);
  return section;
}

function humanHold(item) {
  const plan = item.coverage_plan;
  const omitted = Object.entries(item.evidence_omitted || {}).filter(([, value]) => value > 0)
    .map(([name, value]) => `${humanize(name)} ${value}`).join(", ");
  return humanSection("Held on", facts([
    ["Held on", humanHeldOn(item)],
    ["Blockers", list(item.blockers).map(humanize).join(", ")],
    ["Causes", list(item.causes).map(humanize).join(", ")],
    ["Snapshot", list(item.coverage_reasons).join("; ")],
    ["Source units", plan ? `${count(plan.planned_source_units + plan.reused_source_units)} of ${count(plan.required_source_units)}` : ""],
    ["Missing files", plan?.missing_changed_files ? count(plan.missing_changed_files) : ""],
    ["Evidence omitted", omitted],
    ["Per-file delivery", "Not recorded yet"],
    ["Saved", date(item.at)],
  ]));
}

function gapList(label, texts, tone) {
  const heading = element("p", "human-gap-label", `${label} · ${count(texts.length)}`);
  heading.dataset.tone = tone;
  const items = element("ul", "coverage-list");
  for (const text of texts) items.append(element("li", null, text));
  return [heading, items];
}

function humanGaps(item) {
  const engines = list(item.gaps).filter((gap) => list(gap.blocking).length || list(gap.nonblocking).length);
  if (!engines.length) return humanSection("Reviewer gaps", element("p", "minor", "No reviewer gaps."));
  return humanSection("Reviewer gaps", ...engines.map((gap) => {
    const engine = element("div", "human-engine");
    const name = element("h4", null, humanize(gap.engine));
    if (gap.complete !== undefined) name.append(element("span", "minor", gap.complete ? " · complete" : " · incomplete"));
    engine.append(name);
    if (list(gap.blocking).length) engine.append(...gapList("Blocking", gap.blocking, "warning"));
    if (list(gap.nonblocking).length) engine.append(...gapList("Non-blocking", gap.nonblocking, ""));
    return engine;
  }));
}

function humanShadow(item) {
  const title = item.shadow_would_approve ? "Would approve" : item.shadow_clean ? "Clean" : "Held";
  const verdict = element("span", "phase-text", title);
  verdict.dataset.tone = item.shadow_would_approve ? "good" : "";
  return humanSection("Shadow gate", facts([
    ["Verdict", verdict],
    ["Material evidence", item.material_complete ? "Complete" : "Incomplete"],
    ["Clean", item.shadow_clean ? "Yes" : "No"],
    ["Would approve", item.shadow_would_approve ? "Yes" : "No"],
    ["Unseen non-blocking gaps", item.nonblocking_unseen ? count(item.nonblocking_unseen) : ""],
  ]));
}

function humanActions(item) {
  const cell = element("div", "human-decision");
  const actions = element("div", "human-actions");
  actions.append(humanButton(item, "approve", "Approve", true), humanButton(item, "hold", "Hold"));
  cell.append(actions);
  if (item.approval_issue) cell.append(element("span", "phase-note", `Last approval not posted: ${item.approval_issue}`));
  return cell;
}

function humanThreadList(item) {
  const threads = list(item.threads);
  if (!threads.length) return null;
  const section = humanSection(`Open threads · ${count(threads.length)}`);
  const key = `${keyOf(item.repo, item.number)}:${item.head}`;
  const loaded = humanThreads.get(key);
  if (!Array.isArray(loaded)) {
    const load = element("button", "button button-secondary", loaded === "loading" ? "Reading threads…" : `Read ${plural(threads.length, "open thread")}`);
    load.type = "button";
    load.disabled = loaded === "loading";
    load.title = "Reads the author's latest reply on each thread from GitHub.";
    load.addEventListener("click", () => loadHumanThreads(item));
    const actions = element("div", "human-actions");
    actions.append(load);
    section.append(actions);
    if (loaded?.error) section.append(element("span", "phase-note", loaded.error));
    return section;
  }
  const rows = element("ul", "human-threads");
  for (const thread of loaded) {
    const row = element("li");
    const where = thread.path ? `${thread.path}${thread.line ? `:${thread.line}` : ""}` : "Review thread";
    const label = element("span", "phase-text inspectable", where);
    tooltipFor(label, where, [["Thread", thread.id], ["Talos note", thread.note], ["State", humanize(thread.disposition)]]);
    row.append(label);
    if (thread.finding) row.append(element("span", "phase-note", thread.finding));
    if (thread.reply) row.append(element("span", "human-reply", `${item.author}: ${thread.reply}`));
    if (thread.decision) {
      row.append(element("span", "phase-note", humanChoices[thread.decision]));
    } else if (thread.resolved) {
      row.append(element("span", "phase-note", "Resolved on GitHub"));
    } else if (!thread.reply) {
      row.append(element("span", "phase-note", "No author reply yet"));
    } else {
      const choices = element("div", "human-actions");
      choices.append(humanButton(item, "accept_decline", "Accept decline", false, thread.id),
        humanButton(item, "keep_open", "Keep open", false, thread.id));
      row.append(choices);
    }
    rows.append(row);
  }
  section.append(rows);
  return section;
}

function commitLink(item) {
  const pull = gitHubLink(item.repo, item.number);
  if (!pull || !/^[0-9a-f]{40}$/i.test(item.head)) return item.head?.slice(0, 12) || "";
  pull.href += `/commits/${item.head}`;
  pull.textContent = item.head.slice(0, 12);
  pull.title = "Open this head on GitHub";
  return pull;
}

function humanDetail(item) {
  const pane = element("div", "human-pane");
  const title = element("h2");
  title.append(element("span", "review-number", `#${item.number}`), element("span", null, item.title));
  const meta = element("div", "detail-meta");
  const review = element("button", "review-link", "Talos review");
  review.type = "button";
  review.addEventListener("click", () => openReview(item.repo, item.number, item.head, item.at ?? null));
  meta.append(element("span", null, item.repo), commitLink(item), element("span", null, `by ${item.author}`));
  if (item.draft) meta.append(chip("Draft"));
  meta.append(review, gitHubLink(item.repo, item.number) || "");
  pane.append(title, meta, humanActions(item), humanHold(item), humanGaps(item), humanShadow(item));
  const threads = humanThreadList(item);
  if (threads) pane.append(threads);
  return pane;
}

async function loadHumanThreads(item) {
  const key = `${keyOf(item.repo, item.number)}:${item.head}`;
  humanThreads.set(key, "loading");
  renderHuman();
  const query = new URLSearchParams({ repo: item.repo, number: String(item.number), head: item.head });
  try {
    const threads = await request(`/api/human-threads?${query}`, { headers: { "X-Talos-Request": "1" } });
    humanThreads.set(key, list(threads));
  } catch (error) {
    humanThreads.set(key, { error: error.message });
  }
  renderHuman();
}

function shadowKey(item) {
  const pull = item.candidate;
  return `${item.source}:${keyOf(pull.repo, pull.number)}@${pull.head}:${pull.build}`;
}

// Keep the selection across refreshes, like the held list.
function shadowSelection(items) {
  const keys = items.map(shadowKey);
  if (!keys.includes(shadowSelected)) {
    const index = Math.max(0, shadowOrder.indexOf(shadowSelected));
    shadowSelected = keys[Math.min(index, keys.length - 1)] ?? null;
    if (items[keys.indexOf(shadowSelected)]?.check) shadowCheckedOpen = true;
  }
  shadowOrder = keys;
  return items.find((item) => shadowKey(item) === shadowSelected) || null;
}

function selectShadow(key, reveal = false) {
  const item = list(shadowSnapshot?.items).find((candidate) => shadowKey(candidate) === key);
  if (!item) return;
  if (key !== shadowSelected) {
    shadowSelected = key;
    if (item.check) shadowCheckedOpen = true;
    renderHuman();
  }
  if (reveal && narrowLayout.matches) byId("shadow-detail").scrollIntoView({ block: "start" });
}

function shadowVerdict(check) {
  return check.right ? chip("Right", "good") : chip("Wrong", "error");
}

function shadowSource(item) {
  return item.source === "live" ? "Live" : "Replay";
}

function shadowBuild(item) {
  return item.candidate.build ? item.candidate.build.slice(0, 12) : "Not recorded for live verdicts";
}

function shadowRow(item) {
  const key = shadowKey(item);
  const pull = item.candidate;
  const row = element("button", "human-row");
  row.type = "button";
  row.dataset.humanKey = key;
  row.dataset.reviewKey = key;
  if (key === shadowSelected) row.setAttribute("aria-current", "true");
  const heading = element("span", "human-row-title");
  heading.append(element("span", "review-number", `#${pull.number}`), element("span", "review-title", pull.title));
  const meta = element("span", "human-row-meta");
  const repo = element("span", "review-repo", pull.repo.split("/")[1] || pull.repo);
  repo.title = pull.repo;
  meta.append(repo, chip(shadowSource(item), "", `Build ${shadowBuild(item)}`));
  if (pull.own_pr_would_approve) meta.append(chip("Own PR", "", "Talos posts as this account, so it can only check these."));
  if (item.check) meta.append(shadowVerdict(item.check));
  row.append(heading, meta);
  row.addEventListener("click", () => selectShadow(key, true));
  const entry = element("li");
  entry.append(row);
  return entry;
}

function shadowList(items, empty) {
  if (!items.length) return element("p", "empty", empty);
  const open = items.filter((item) => !item.check);
  const done = items.filter((item) => item.check);
  const wrap = element("div");
  wrap.append(element("h2", "human-group-title", `To check · ${count(open.length)}`));
  if (open.length) {
    const rows = element("ul", "human-rows");
    rows.append(...open.map(shadowRow));
    wrap.append(rows);
  } else {
    wrap.append(element("p", "human-group-empty", "Every listed would-approve is checked."));
  }
  if (done.length) {
    const group = element("details", "human-group");
    group.open = shadowCheckedOpen;
    group.addEventListener("toggle", () => { shadowCheckedOpen = group.open; });
    const rows = element("ul", "human-rows");
    rows.append(...done.map(shadowRow));
    group.append(element("summary", "human-group-title", `Checked · ${count(done.length)}`), rows);
    wrap.append(group);
  }
  return wrap;
}

async function recordShadowCheck(item, verdict) {
  if (shadowSending) return;
  const key = shadowKey(item);
  const pull = item.candidate;
  const items = list(shadowSnapshot?.items);
  // After a first check, move on to the next item still to check.
  const after = items.slice(items.findIndex((candidate) => shadowKey(candidate) === key) + 1);
  const next = item.check ? null : [...after, ...items].find((candidate) => !candidate.check && shadowKey(candidate) !== key);
  const text = (shadowNotes.get(item.evidence) || "").trim();
  shadowSending = key;
  renderHuman();
  try {
    const result = await request("/api/shadow-check", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Talos-Request": "1" },
      body: JSON.stringify({ evidence: item.evidence, verdict, ...(text ? { note: text } : {}) }),
    });
    note(byId("human-message"), `#${pull.number}: ${result.message}`);
    shadowNotes.delete(item.evidence);
    if (next) shadowSelected = shadowKey(next);
    shadowSending = null;
    if (view === "human") await refreshState();
  } catch (error) {
    note(byId("human-message"), `#${pull.number}: ${error.message}`, "error");
  } finally {
    shadowSending = null;
    renderHuman();
  }
}

function shadowActions(item) {
  const key = item.evidence;
  const cell = element("div", "human-decision");
  if (item.check) {
    const done = element("span", "phase-note");
    done.append(shadowVerdict(item.check), ` ${phrase([date(item.check.at), item.check.note])}`);
    cell.append(done);
  }
  const actions = element("div", "human-actions");
  for (const [verdict, label, primary] of [["right", "Right to approve", true], ["wrong", "Wrong to approve", false]]) {
    const button = element("button", `button ${primary ? "button-primary" : "button-secondary"}`, label);
    button.type = "button";
    button.disabled = shadowSending !== null;
    button.title = item.check ? "Replaces the earlier check. Nothing is posted to GitHub." : "Recorded locally. Nothing is posted to GitHub.";
    button.addEventListener("click", () => recordShadowCheck(item, verdict));
    actions.append(button);
  }
  const field = element("input", "shadow-note");
  field.type = "text";
  field.maxLength = 500;
  field.placeholder = "What Talos missed (optional)";
  field.setAttribute("aria-label", "Note on this would-approve");
  field.value = shadowNotes.get(key) ?? "";
  field.disabled = shadowSending !== null;
  field.addEventListener("input", () => shadowNotes.set(key, field.value));
  cell.append(actions, field);
  return cell;
}

function shadowFacts(item) {
  const pull = item.candidate;
  return humanSection("Would approve", facts([
    ["Source", item.source === "live" ? "Live verdict" : "Replay on the build below"],
    ["Build", shadowBuild(item)],
    ["Gate", phrase([pull.shadow_would_approve && "Shadow", pull.own_pr_would_approve && "Own PR"])],
    ["Event", humanize(pull.event)],
    ["Blockers", list(pull.blockers).map(humanize).join(", ")],
    ["Causes", list(pull.causes).map(humanize).join(", ")],
    ["Material evidence", pull.shadow_material_complete ? "Complete" : "Incomplete"],
    ["Shadow clean", pull.shadow_clean ? "Yes" : "No"],
    ["Saved", item.at ? date(item.at) : ""],
    ["Import note", pull.note || ""],
  ]));
}

function shadowFindings(item) {
  const findings = list(item.candidate.findings);
  if (!findings.length) return humanSection("Findings posted", element("p", "minor", "None."));
  const rows = element("ul", "human-threads");
  for (const finding of findings) {
    const row = element("li");
    row.append(element("span", "phase-text", phrase([finding.severity, `${finding.path}:${finding.line}`])),
      element("span", "phase-note", finding.body));
    rows.append(row);
  }
  return humanSection(`Findings posted · ${count(findings.length)}`, rows);
}

function shadowDelivery(item) {
  const files = list(item.candidate.delivery);
  if (!files.length) {
    return humanSection("Per-file delivery", element("p", "minor", item.source === "live" ? "Not recorded for live verdicts." : "None listed."));
  }
  const tones = { whole: "good", partial: "warning", unseen: "error" };
  const rows = element("ul", "human-threads");
  for (const file of files) {
    const line = element("span", "human-row-meta");
    line.append(chip(humanize(file.state), tones[file.state] || ""), element("span", "phase-text", file.path));
    const row = element("li");
    row.append(line);
    rows.append(row);
  }
  return humanSection(`Per-file delivery · ${count(files.length)}`, rows);
}

function shadowDetail(item) {
  const pull = item.candidate;
  const pane = element("div", "human-pane");
  const title = element("h2");
  title.append(element("span", "review-number", `#${pull.number}`), element("span", null, pull.title));
  const meta = element("div", "detail-meta");
  meta.append(element("span", null, pull.repo), commitLink({ repo: pull.repo, number: pull.number, head: pull.head }));
  if (pull.author) meta.append(element("span", null, `by ${pull.author}`));
  meta.append(chip(shadowSource(item)));
  if (item.source === "live") {
    const review = element("button", "review-link", "Talos review");
    review.type = "button";
    review.addEventListener("click", () => openReview(pull.repo, pull.number, pull.head, item.at));
    meta.append(review);
  }
  meta.append(gitHubLink(pull.repo, pull.number) || "");
  const gaps = item.gaps_stored ? humanGaps(pull) :
    humanSection("Reviewer gaps", element("p", "minor", "The saved result no longer holds this verdict's gap text."));
  pane.append(title, meta, shadowActions(item), shadowFacts(item), gaps, shadowFindings(item), shadowDelivery(item));
  return pane;
}

function renderShadow() {
  const items = list(shadowSnapshot?.items);
  const tally = shadowSnapshot;
  byId("human-summary").textContent = tally ?
    `${count(tally.checked)} of ${count(tally.goal)} checked (${count(tally.right)} right, ${count(tally.wrong)} wrong)` : "Loading would-approves…";
  const empty = tally ? "No would-approves to check. Import replay candidates with talos shadow-candidates import." :
    stateUnavailable ? "Shadow checks unavailable. Retrying…" : "Loading would-approves…";
  const selected = shadowSelection(items);
  update("shadow-list", items.length ? [items, shadowSelected, shadowCheckedOpen] : [empty], () => {
    replace(byId("shadow-list"), shadowList(items, empty));
  });
  update("shadow-detail", selected ? [selected, shadowSending] : null, () => {
    const pane = byId("shadow-detail");
    const moved = pane.dataset.shown !== (selected?.evidence ?? "");
    pane.dataset.shown = selected?.evidence ?? "";
    replace(pane, selected ? shadowDetail(selected) : element("p", "empty", "Nothing selected."));
    if (moved) pane.scrollTop = 0;
  });
}

function selectHumanTab(tab) {
  if (tab === humanTab) return;
  humanTab = tab;
  note(byId("human-message"), "");
  renderHuman();
  if (view === "human") refreshState();
}

function renderHuman() {
  for (const tab of document.querySelectorAll("[data-human-tab]")) tab.setAttribute("aria-selected", String(tab.dataset.humanTab === humanTab));
  byId("human-held").hidden = humanTab !== "held";
  byId("shadow-checks").hidden = humanTab !== "shadow";
  if (humanTab === "shadow") return renderShadow();
  const items = list(humanSnapshot?.items);
  const recent = list(humanSnapshot?.recent);
  const ready = items.filter((item) => item.ready).length;
  byId("human-summary").textContent = humanSnapshot ?
    phrase([`${plural(items.length, "head")} waiting`, items.length && `${count(ready)} ready`]) : "Loading held reviews…";
  const empty = humanSnapshot ? "Nothing is waiting for a human call." :
    stateUnavailable ? "Human review unavailable. Retrying…" : "Loading held reviews…";
  const selected = humanSelection(items);
  update("human-list", items.length ? [items, humanSelected, humanNeedsOpen] : [empty], () => {
    replace(byId("human-list"), humanList(items, empty));
  });
  const threads = selected ? humanThreads.get(`${keyOf(selected.repo, selected.number)}:${selected.head}`) ?? null : null;
  update("human-detail", selected ? [selected, humanSending, humanArmed, threads] : null, () => {
    const pane = byId("human-detail");
    const moved = pane.dataset.shown !== (humanSelected ?? "");
    pane.dataset.shown = humanSelected ?? "";
    replace(pane, selected ? humanDetail(selected) : element("p", "empty", "No head selected."));
    if (moved) pane.scrollTop = 0;
  });
  update("human-recent", humanSnapshot ? recent : null, () => {
    replace(byId("human-recent"), renderTable(["Pull request", "Decision", "Status", ["When", "time-cell"]], recent.map((row) => {
      const [label, tone] = humanStatuses[row.status] || [humanize(row.status), ""];
      const link = row.github_review_id ? gitHubLink(row.repo, row.pr, row.github_review_id) : null;
      const status = phaseLabel({ title: label, detail: row.detail, tone });
      if (link) status.append(link);
      return [`${row.repo} #${row.pr}`, phrase([humanChoices[row.decision], row.thread_id && "thread"]), status, date(row.at)];
    }), humanSnapshot ? "No decisions yet." : "Loading decisions…"));
  });
}

function metric(label, value, description) {
  const group = element("dl", "panel metric");
  const total = element("dd", "primary-value");
  total.append(value);
  group.append(element("dt", null, label), total);
  if (description) {
    const detail = element("dd", "metric-detail");
    detail.append(description);
    group.append(detail);
  }
  return group;
}

function tableBox(table) {
  const container = element("div", "table-wrap");
  container.append(table);
  return container;
}

function chartDay(value) {
  const milliseconds = Date.parse(`${value}T00:00:00Z`);
  return Number.isFinite(milliseconds) ? shortDays.format(milliseconds) : String(value || "");
}

function drawChart(canvas, series) {
  if (!canvas.isConnected || !series.length) return;
  const context = canvas.getContext("2d");
  if (!context) return;
  const width = canvas.clientWidth;
  const height = canvas.clientHeight;
  if (width < 90 || height < 70) return;
  const scale = Math.min(2, window.devicePixelRatio || 1);
  const colors = getComputedStyle(canvas);
  const color = (name) => colors.getPropertyValue(`--${name}`).trim();
  canvas.width = Math.round(width * scale);
  canvas.height = Math.round(height * scale);
  context.scale(scale, scale);
  const axes = { top: 12, right: 8, bottom: 25 };
  const tokenMode = displayChart === "tokens";
  const totals = series.map((point) => tokenMode ? batchAmount(point.input_tokens, point.output_tokens) : point.attempts);
  const max = Math.max(1, ...totals.map((n) => Number.isFinite(n) ? n : 0));
  const ticks = [...new Set([0, Math.round(max / 2), max])];
  context.font = `12px ${colors.fontFamily}`;
  const labelWidth = Math.max(...ticks.map((tick) => context.measureText(compactNumbers.format(tick)).width));
  const left = Math.ceil(labelWidth + 11);
  const top = axes.top;
  const bottom = height - axes.bottom;
  const plot = width - left - axes.right;
  const step = plot / series.length;
  const thickness = Math.max(1, Math.min(18, step * .72));
  const y = (n) => bottom - (bottom - top) * n / max;

  context.textBaseline = "middle";
  for (const tick of ticks) {
    const level = y(tick);
    context.fillStyle = color("muted");
    context.textAlign = "right";
    context.fillText(compactNumbers.format(tick), left - 7, level);
    context.strokeStyle = color("line");
    context.beginPath();
    context.moveTo(left, level + .5);
    context.lineTo(width - axes.right, level + .5);
    context.stroke();
  }
  for (const [index, point] of series.entries()) {
    const total = totals[index];
    if (!(total > 0)) continue;
    const x = left + step * (index + .5) - thickness / 2;
    const first = tokenMode ? Math.min(total, point.input_tokens ?? 0) : Math.min(total, point.reported ?? 0);
    context.fillStyle = color("chart-secondary");
    context.fillRect(x, y(total), thickness, bottom - y(total));
    if (first) {
      context.fillStyle = color("accent");
      context.fillRect(x, y(first), thickness, bottom - y(first));
    }
  }
  context.fillStyle = color("muted");
  context.textBaseline = "bottom";
  context.textAlign = "left";
  context.fillText(chartDay(series[0].day), left, height - 3);
  if (series.length > 1) {
    context.textAlign = "right";
    context.fillText(chartDay(series.at(-1).day), width - axes.right, height - 3);
  }
  if (width >= 530 && series.length > 3) {
    context.textAlign = "center";
    context.fillText(chartDay(series[Math.floor(series.length / 2)].day), left + plot / 2, height - 3);
  }
  return { left, step, top, bottom };
}

function renderMetrics() {
  const metrics = metricsSnapshot;
  if (!metrics) return;
  const { through, ledger, ...display } = metrics;
  update("metrics", display, () => {
    chartObserver?.disconnect();
    const content = document.createDocumentFragment();
    const totals = element("div", "metric-grid");
    const observations = `${count(metrics.reported ?? 0)} of ${count(metrics.attempts ?? 0)} calls with token counts`;
    const tokenSplit = document.createDocumentFragment();
    tokenSplit.append(tokenCount(metrics.input_tokens), " input · ", tokenCount(metrics.output_tokens), " output");
    totals.append(
      metric("Model calls", count(metrics.attempts), observations),
      metric("Reported tokens", tokenCount(batchAmount(metrics.input_tokens, metrics.output_tokens)),
        metrics.reported > 0 ? tokenSplit : "No provider counts in this period"),
      metric("Saved verdicts", count(metrics.review_count),
        Number.isFinite(metrics.review_published) ? `${count(metrics.review_published)} published` : "Local and published"),
      metric("Reviewed heads", count(metrics.reviewed_heads), metrics.coverage ?
        phrase([`${count(metrics.coverage.complete)} complete`, `${count(metrics.coverage.limited)} limited`,
          metrics.coverage.unknown > 0 && `${count(metrics.coverage.unknown)} unknown`]) : "")
    );
    content.append(totals);

    const series = list(metrics.series);
    const daily = element("section", "panel chart-panel");
    const title = element("header", "section-heading");
    title.append(element("h2", null, "Daily activity"));
    const chooser = element("select");
    chooser.setAttribute("aria-label", "Daily activity metric");
    for (const [value, label] of [["calls", "Model calls"], ["tokens", "Reported tokens"]]) {
      const option = element("option", null, label);
      option.value = value;
      chooser.append(option);
    }
    chooser.value = displayChart;
    title.append(chooser);
    daily.append(title);
    const chart = element("canvas", "chart-canvas");
    chart.setAttribute("role", "img");
    chart.tabIndex = 0;
    chart.dataset.reviewKey = "usage-chart";
    let geometry = null;
    let activeDay = -1;
    const showDay = (index) => {
      const point = series[index];
      if (!point || !geometry) return;
      const rect = chart.getBoundingClientRect();
      activeDay = index;
      revealTooltip(chart, `${chartDay(point.day)} UTC`, [
        ["Model calls", count(point.attempts)], ["Token reports", `${count(point.reported)} / ${count(point.attempts)}`],
        ["Input tokens", count(point.input_tokens)], ["Output tokens", count(point.output_tokens)],
      ], { x: rect.left + geometry.left + geometry.step * (index + .5), y: rect.top + geometry.top });
    };
    chart.addEventListener("pointermove", (event) => {
      if (!geometry) return;
      const rect = chart.getBoundingClientRect();
      const index = Math.floor((event.clientX - rect.left - geometry.left) / geometry.step);
      const y = event.clientY - rect.top;
      if (index < 0 || index >= series.length || y < geometry.top || y > geometry.bottom) {
        if (tooltipAnchor === chart) hideTooltip();
        return;
      }
      if (index !== activeDay || tooltipAnchor !== chart) showDay(index);
    });
    chart.addEventListener("pointerleave", () => delayTooltipHide(chart));
    chart.addEventListener("focus", () => showDay(activeDay < 0 ? series.length - 1 : activeDay));
    chart.addEventListener("blur", () => delayTooltipHide(chart));
    chart.addEventListener("keydown", (event) => {
      const steps = { ArrowLeft: -1, ArrowRight: 1 };
      if (!Object.hasOwn(steps, event.key)) return;
      event.preventDefault();
      showDay(Math.max(0, Math.min(series.length - 1, activeDay + steps[event.key])));
    });
    const explanation = element("p", "chart-guide");
    const refreshChart = () => {
      const tokens = displayChart === "tokens";
      const empty = tokens ? !series.some((point) => point.input_tokens > 0 || point.output_tokens > 0) : !series.some((point) => point.attempts > 0);
      chart.setAttribute("aria-label", `${tokens ? "Reported input and output tokens" : "Model calls and token reports"} by UTC day. Use the arrow keys to inspect days.`);
      explanation.textContent = empty ? (tokens ? "No reported token totals in this period." : "No model calls in this period.") :
        tokens ? "Light bars show input tokens. Dark sections show output tokens. Days are UTC." :
          "Bars show calls. Light sections show calls with token counts. Days are UTC.";
      chart.hidden = empty;
      geometry = empty ? null : drawChart(chart, series);
      if (document.activeElement === chart) showDay(activeDay < 0 ? series.length - 1 : activeDay);
    };
    chooser.addEventListener("change", () => {
      displayChart = chooser.value;
      refreshChart();
    });
    daily.append(chart, explanation);
    if (series.length) {
      const details = element("details");
      details.dataset.detailId = "daily-totals";
      const summary = element("summary", null, "View daily totals");
      summary.dataset.reviewKey = "daily-totals-summary";
      details.append(summary);
      details.append(tableBox(renderTable(["UTC day", ["Calls", "numeric"], ["Token reports", "numeric"], ["Input tokens", "numeric"], ["Output tokens", "numeric"]],
        series.map((point) => [chartDay(point.day), count(point.attempts), count(point.reported), tokenCount(point.input_tokens), tokenCount(point.output_tokens)]),
        "No daily activity.")));
      daily.append(details);
    }
    content.append(daily);

    const providers = element("section");
    const providerTitle = element("header", "section-heading");
    providerTitle.append(element("h2", null, "CLI calls by invocation profile"));
    providers.append(providerTitle, tableBox(renderTable([
      "Provider / model", ["Calls", "numeric"], ["Failures", "numeric"], ["Token reports", "numeric"],
      ["Input tokens", "numeric"], ["Output tokens", "numeric"], ["Median / p95", "numeric"],
    ], list(metrics.providers).map((item) => [
      providerLabel(item.engine, item.model), count(item.attempts), count(item.failures),
      `${count(item.reported)} / ${count(item.attempts)}`,
      tokenCount(item.input_tokens), tokenCount(item.output_tokens), item.measured > 0 ?
        `${duration(item.p50_duration_ms)} / ${duration(item.p95_duration_ms)}` : "—",
    ]), "Provider calls will appear here as they finish.")));
    providers.append(element("p", "chart-guide", "Latency uses calls with recorded durations. Failures include rate limits, timeouts, and interrupted calls."));
    content.append(providers);

    const service = list(metrics.service);
    if (service.length) {
      const section = element("section", "subsection");
      const heading = element("header", "section-heading");
      heading.append(element("h2", null, "Speed and cost by invocation profile"));
      section.append(heading, tableBox(renderTable([
        "Provider / model", "Effort", "Speed controls", "Reported speed", "Reported tier",
        ["Cost reports / calls", "numeric"], ["Estimated USD", "numeric"],
      ], service.map((row) => [
        providerLabel(row.engine, row.model), humanize(row.effort), humanize(row.speed_policy) || "Unknown",
        row.speed ?? "—", row.service_tier ?? "—", `${count(row.cost_reports)} / ${count(row.attempts)}`,
        estimatedCost(row.total_cost_usd),
      ]), "No calls in this period.")));
      section.append(element("p", "chart-guide", "Controls describe the launch settings. A dash means the CLI supplied no usable value. Estimates cover only calls with a reported cost. Actual charges may differ."));
      content.append(section);
    }

    const modelUsage = list(metrics.models);
    if (modelUsage.length) {
      const models = element("section", "subsection");
      const heading = element("header", "section-heading");
      heading.append(element("h2", null, "Reported model usage"));
      models.append(heading, tableBox(renderTable([
        "Provider / model", ["Calls involving model", "numeric"], ["Input tokens", "numeric"], ["Output tokens", "numeric"],
      ], modelUsage.map((model) => [
        providerLabel(model.engine, model.model), count(model.participations), tokenCount(model.input_tokens), tokenCount(model.output_tokens),
      ]), "No model-specific counts.")));
      models.append(element("p", "chart-guide", "A CLI call can use more than one model."));
      content.append(models);
    }

    const ancillary = [
      ["Cached input", metrics.cached_input_tokens],
      ["Cache write input", metrics.cache_write_input_tokens],
      ["Reasoning output", metrics.reasoning_output_tokens],
    ].filter(([, value]) => Number.isFinite(value));
    if (ancillary.length) {
      const guide = element("p", "chart-guide");
      for (const [index, [name, value]] of ancillary.entries()) {
        guide.append(`${index ? " · " : ""}${name} `, tokenCount(value));
      }
      content.append(guide);
    }

    const splits = [
      { label: "Review stages", list: list(metrics.stages), name: "stage", value: "attempts" },
      { label: "Review depth", list: list(metrics.routes), name: "route", value: "count" },
      { label: "Review mode", list: list(metrics.modes), name: "mode", value: "count" },
      { label: "CLI call outcomes", list: list(metrics.outcomes), name: "outcome", value: "attempts" },
    ];
    const group = element("div", "metrics-splits");
    for (const split of splits) {
      if (!split.list.length) continue;
      const panel = element("section");
      const header = element("header", "section-heading");
      header.append(element("h2", null, split.label));
      panel.append(header, tableBox(renderTable(["Type", ["Count", "numeric"]], split.list.map((item) => [
        humanize(item[split.name]), count(item[split.value] ?? item.attempts),
      ]), "No matching activity.")));
      group.append(panel);
    }
    if (group.childElementCount) content.append(group);
    replace(byId("metrics-results"), content);
    refreshChart();
    chartObserver = new ResizeObserver(refreshChart);
    chartObserver.observe(chart);
    if (document.fonts.status === "loading") document.fonts.ready.then(refreshChart);
  });
}

function reviewVerdict(result, target) {
  if (!result || !target.head) return result;
  const all = [result, ...list(result.history)];
  if (target.reviewId != null) {
    return all.find((candidate) => candidate.commit_id === target.head && candidate.explanation?.github_review_id === target.reviewId) || null;
  }
  return all.find((candidate) => candidate.commit_id === target.head &&
    (target.reviewKey == null || candidate.explanation?.followup_id === target.reviewKey) &&
    (target.at == null || candidate.explanation?.at === target.at || (candidate === result && !candidate.explanation))) || null;
}

function planSummary(plan) {
  return phrase([
    plan.scope === "discussion" && "Discussion follow-up",
    plan.scope === "publication" && "Ready for review",
    plan.required_source_units > 0 && plan.scope === "full" &&
      `${count(plan.planned_source_units)} of ${count(plan.required_source_units)} diff entries planned`,
    plan.reused_source_units > 0 && `${count(plan.reused_source_units)} reused`,
    plan.open_human_threads > 0 && plural(plan.open_human_threads, "open human thread"),
    plan.missing_changed_files > 0 && plural(plan.missing_changed_files, "changed file missing from the diff", "changed files missing from the diff"),
  ]);
}

function renderCoverage(coverage, blockers) {
  const section = element("details", "detail-section review-coverage");
  section.dataset.detailId = "coverage";
  section.append(element("summary", null, coverage.complete ? "Coverage complete" : "Coverage limited"));
  if (coverage.coverage_plan) {
    const summary = planSummary(coverage.coverage_plan);
    if (summary) section.append(element("p", "detail-meta", summary));
  }
  const gaps = [...list(coverage.snapshot_reasons)];
  if (coverage.supplemental_limited) gaps.push("Some requested source excerpts were unavailable or exceeded the evidence budget.");
  if (coverage.truncated_open_threads > 0) gaps.push(plural(coverage.truncated_open_threads, "truncated open thread"));
  if (coverage.unassessed_thread) {
    const thread = coverage.unassessed_thread;
    gaps.push(phrase([humanize(thread.engine), "Unassessed thread", thread.path && `${thread.path}${thread.line ? `:${thread.line}` : ""}`]));
  }
  for (const provider of list(coverage.reviewers)) {
    const nonblocking = new Set(list(provider.nonblocking_gaps));
    for (const gap of list(provider.gaps)) gaps.push(phrase([humanize(provider.engine), nonblocking.has(gap) && "Non-blocking", gap]));
  }
  if (gaps.length) {
    const entries = element("ul", "coverage-list");
    for (const gap of new Set(gaps)) entries.append(element("li", null, gap));
    section.append(entries);
  }
  for (const reason of list(coverage.historical_reasons)) {
    section.append(element("p", "detail-meta", `Earlier comparison · ${reason}`));
  }
  if (blockers.length) section.append(element("p", "chart-guide", `Approval blockers · ${blockers.map(humanize).join(", ")}`));
  if (!coverage.complete && coverage.shadow_would_approve) section.append(element("p", "chart-guide", "Shadow material gate · would approve"));
  return section;
}

function appendReviewInline(parent, text) {
  // Review text is untrusted. Render the syntax emitted by Talos with DOM nodes.
  const inline = /\\([\\\[\]`*_])|&(lt|gt|amp|#64);|`([^`\n]+)`|\[((?:\\.|[^\]\\\n])+)\]\((https:\/\/github\.com\/[^()\s]+)\)|\*\*(P[0-3]\.)\*\*/g;
  const entities = { lt: "<", gt: ">", amp: "&", "#64": "@" };
  let offset = 0;
  for (const part of text.matchAll(inline)) {
    parent.append(text.slice(offset, part.index));
    if (part[1]) parent.append(part[1]);
    else if (part[2]) parent.append(entities[part[2]]);
    else if (part[3]) parent.append(element("code", null, part[3]));
    else if (part[6]) parent.append(element("strong", null, part[6]));
    else {
      const link = element("a");
      link.href = part[5];
      link.target = "_blank";
      link.rel = "noopener noreferrer";
      appendReviewInline(link, part[4]);
      parent.append(link);
    }
    offset = part.index + part[0].length;
  }
  parent.append(text.slice(offset));
}

function reviewProse(text) {
  const content = element("div", "review-prose");
  for (const block of text.trim().split(/\n\s*\n/)) {
    let bullets;
    for (const line of block.split("\n")) {
      if (!line.trim()) continue;
      if (line.startsWith("- ")) {
        if (!bullets) {
          bullets = element("ul");
          content.append(bullets);
        }
        const item = element("li");
        appendReviewInline(item, line.slice(2));
        bullets.append(item);
      } else {
        bullets = null;
        const paragraph = element("p");
        appendReviewInline(paragraph, line);
        content.append(paragraph);
      }
    }
  }
  return content;
}

function findingCards(comments) {
  const notes = [];
  for (const comment of comments) {
    let note;
    for (const block of (comment.body || "").trim().split(/\n\s*\n/)) {
      const mark = /^\*\*(P[0-3])\.\*\*\s*/.exec(block);
      if (mark || !note) {
        note = { comment, severity: mark?.[1], body: mark ? block.slice(mark[0].length) : block };
        notes.push(note);
      } else note.body += `\n\n${block}`;
    }
  }
  const section = element("section", "detail-section");
  const heading = element("header", "review-section-heading");
  heading.append(element("h3", null, "Findings"), element("span", "minor", count(notes.length)));
  const cards = element("ul", "review-findings");
  for (const { comment, severity, body } of notes) {
    const card = element("li", "review-finding");
    if (severity) card.dataset.severity = severity;
    const header = element("header", "review-finding-head");
    header.append(element("code", "finding-location", `${comment.path}${comment.line ? `:${comment.line}` : ""}`));
    if (severity) header.append(element("span", "review-severity", severity));
    card.append(header, reviewProse(body));
    cards.append(card);
  }
  section.append(heading, cards);
  return section;
}

function savedVerdictCard(result) {
  const explanation = result.explanation;
  const coverage = explanation?.coverage;
  const blockers = list(explanation?.blockers);
  const publication = publicationStatus({ publication: explanation?.publication,
    disposition: explanation?.disposition, complete: coverage?.complete });
  const verifiedApproval = publication.key === "published" && result.event === "APPROVE";
  const hasFindings = blockers.includes("new_findings") || blockers.includes("open_findings") || list(result.comments).length > 0;
  const title = hasFindings ? "Concerns found" : verifiedApproval ? "Approved" :
    coverage?.complete === false ? "Coverage limited" : "Review saved";
  const card = element("div", "review-verdict-card");
  card.dataset.tone = hasFindings || coverage?.complete === false ? "warning" : verifiedApproval ? "good" : "neutral";
  const header = element("header", "review-verdict-head");
  const meta = element("div", "review-verdict-meta");
  if (result.commit_id) meta.append(element("code", null, result.commit_id.slice(0, 10)));
  if (explanation?.route) meta.append(element("span", null, humanize(explanation.route)));
  if (explanation?.at) meta.append(element("span", null, date(explanation.at)));
  header.append(element("strong", "review-verdict-title", title), meta);
  card.append(header);
  if (publication.label || result.event) {
    const status = element("div", "review-verdict-publication");
    const label = element("span", "phase-text", publication.label || "Saved locally");
    label.dataset.tone = publication.tone || "";
    status.append(label);
    if (result.event && !verifiedApproval) status.append(element("span", null, humanize(result.event)));
    if (publication.reason) status.append(element("span", null, publication.reason));
    card.append(status);
  }
  if (result.body) {
    const text = result.body.replace(/^(?:Review|Focused review|Performance review|Reliability review|Security review|Simplicity review) of `[a-f0-9]{10}`\.\s*/, "");
    if (text) card.append(reviewProse(text));
  } else if (!Object.hasOwn(result, "body")) {
    card.append(element("p", "review-verdict-publication", "This earlier verdict retains its summary only."));
  }
  return card;
}

function usageSummary(label, data) {
  const total = batchAmount(data?.input_tokens, data?.output_tokens);
  const summary = element("p", "detail-meta");
  const line = element("span");
  line.append(`${label} · ${plural(data?.attempts ?? 0, "call")}`);
  if (total != null) line.append(" · ", tokenCount(total), " reported tokens");
  line.append(` · ${count(data?.reported ?? 0)} with token counts`);
  summary.append(line);
  return summary;
}

function renderDetail(data, target) {
  const holder = document.createDocumentFragment();
  const job = data.job;
  const result = reviewVerdict(data.result, target);
  const top = element("div", "detail-heading");
  const jobsLabel = job ? phaseLabel(chooseStage(job, Math.floor(Date.now() / 1000))) :
    element("span", "minor", data.tracked ? "Tracked" : "No queue entry");
  const link = gitHubLink(target.repo, target.number, result?.explanation?.github_review_id ?? target.reviewId);
  top.append(jobsLabel);
  if (link) top.append(link);
  holder.append(top);

  if (job) {
    const details = element("div", "detail-meta");
    details.append(element("span", "mono", job.head?.slice(0, 10) || "—"));
    if (job.draft) details.append(element("span", null, "Draft"));
    if (job.stack) details.append(element("span", null, `Stack #${job.stack}`));
    if (job.all_models) details.append(element("span", null, "All models"));
    if (job.route) details.append(element("span", null, humanize(job.route)));
    if (job.attempts > 0) details.append(element("span", null, plural(job.attempts, "retry", "retries")));
    holder.append(details);
    if (job.last_error && (job.phase === "failed" || job.attempts > 0)) {
      holder.append(element("p", "detail-note", phrase([humanize(job.last_error),
        job.last_error_at > 0 && date(job.last_error_at)])));
    }
    if (job.coverage_plan && !result?.explanation?.coverage?.coverage_plan) {
      const summary = planSummary(job.coverage_plan);
      if (summary) holder.append(element("p", "detail-note", summary));
    }
    if (job.publication_blocked_by && !job.blocked_by) {
      holder.append(element("p", "detail-note", `Publication waits on stack PR #${job.publication_blocked_by}.`));
    }
    if (Number.isFinite(job.percent) || job.total_sections > 0) holder.append(progressLabel(job, false));
    if (list(job.active_providers).length) holder.append(providersLabel(job));
  }

  if (result) {
    const section = element("section", "detail-section");
    const explanation = result.explanation;
    const older = job?.head && (job.head !== result.commit_id ||
      (job.review_key || "") !== (result.explanation?.followup_id || ""));
    section.append(element("h3", null, older ? "Previous saved verdict" : "Saved verdict"));
    section.append(savedVerdictCard(result));
    holder.append(section);
    if (list(result.comments).length) holder.append(findingCards(result.comments));
    if (explanation?.coverage) holder.append(renderCoverage(explanation.coverage, list(explanation.blockers)));
  } else {
    const section = element("section", "detail-section");
    section.append(element("h3", null, "Saved verdict"));
    const retained = target.head ? null : job?.verdict;
    if (retained) {
      section.append(element("p", "detail-meta", phrase([
        historyStatus(retained), retained.at && date(retained.at), humanize(retained.disposition),
      ])));
    } else {
      section.append(element("p", "minor", target.head ? "No retained verdict for this selection." : "No saved verdict yet."));
    }
    holder.append(section);
  }

  const groups = list(data.review_usage);
  const attempts = list(data.attempts);
  if (data.usage?.attempts > 0 || groups.length || attempts.length) {
    const exactHead = target.head || job?.head || result?.commit_id;
    const exactKey = target.head ?
      target.reviewKey ?? result?.explanation?.followup_id ?? "" :
      job?.review_key ?? result?.explanation?.followup_id ?? "";
    const headUsage = groups.filter((group) => group.head === exactHead);
    const current = headUsage.find((group) => (group.review_key || "") === exactKey && group.mode === "scheduled");
    const section = element("section", "detail-section");
    section.append(element("h3", null, "Reviewer usage"));
    if (data.activity_truncated) section.append(element("p", "chart-guide", "Showing the newest recorded activity."));
    if (data.usage?.attempts > 0) section.append(usageSummary("All heads", data.usage));
    if (current) section.append(usageSummary("Selected review", current.totals));
    if (groups.length > 1 || (!current && groups.length)) {
      const revisions = element("details", "detail-section");
      revisions.dataset.detailId = "runs";
      const summary = element("summary", null, "Review runs");
      summary.dataset.reviewKey = "review-run-summary";
      revisions.append(summary);
      revisions.append(tableBox(renderTable(["Head / mode", ["Calls", "numeric"], ["Token reports", "numeric"], ["Reported tokens", "numeric"]], groups.map((group) => [
        phrase([group.head?.slice(0, 10), humanize(group.mode), date(group.at)]), count(group.totals?.attempts),
        count(group.totals?.reported), tokenCount(batchAmount(group.totals?.input_tokens, group.totals?.output_tokens)),
      ]), "No recorded runs.")));
      section.append(revisions);
    }

    const relevant = attempts.filter((item) =>
      item.head === exactHead && (item.review_key || "") === exactKey && item.mode === "scheduled");
    if (relevant.length > 0) {
      const table = tableBox(renderTable(["Provider / stage", "Outcome", ["Started", "time-cell"], ["Duration", "numeric"], ["Input", "numeric"], ["Output", "numeric"]], relevant.map((item) => {
        const info = element("div");
        info.append(providerLabel(item.engine, item.model));
        info.append(element("span", "phase-note", phrase([humanize(item.stage), item.section != null && `Section ${item.section}`])));
        const outcome = phaseLabel({
          title: humanize(item.outcome),
          detail: item.error_name && humanize(item.error_name),
          tone: item.outcome === "running" ? "active" : item.outcome === "success" ? "" : "warning",
        });
        const service = phrase([
          item.speed_policy && humanize(item.speed_policy), item.speed && `Speed ${item.speed}`,
          item.service_tier && `Tier ${item.service_tier}`, item.total_cost_usd != null && `${estimatedCost(item.total_cost_usd)} estimated`,
        ]);
        if (service) info.append(element("span", "phase-note", service));
        const models = list(item.model_usage);
        if (models.length > 1 || (models.length === 1 && models[0].model !== item.model)) {
          for (const model of models) {
            const tokens = model.tokens;
            const usage = element("span", "phase-note", model.model);
            if (Number.isFinite(tokens?.input) || Number.isFinite(tokens?.output)) {
              usage.append(" · ", tokenCount(tokens.input), " in / ", tokenCount(tokens.output), " out");
            }
            info.append(usage);
          }
        }
        return [info, outcome, date(item.at), duration(item.duration_ms), tokenCount(item.tokens?.input), tokenCount(item.tokens?.output)];
      }), "No model calls for this review."));
      table.classList.add("detail-section");
      section.append(table);
    }
    holder.append(section);
  }
  const container = byId("detail-body");
  const scroll = container.scrollTop;
  replace(container, holder);
  container.scrollTop = scroll;
}

function refreshDetail() {
  if (!detailSelection || !byId("review-dialog").open || detailRequest?.selection === detailSelection) return;
  const selection = detailSelection;
  const params = new URLSearchParams({ repo: selection.repo, number: String(selection.number) });
  const flight = { selection };
  detailRequest = flight;
  request(`/api/review?${params}`).then((data) => {
    if (detailSelection !== selection) return;
    update("detail", data, () => renderDetail(data, selection));
  }).catch((error) => {
    if (detailSelection !== selection) return;
    renderKeys.delete("detail");
    byId("detail-body").replaceChildren(element("p", "notice", error.message));
  }).finally(() => {
    if (detailRequest === flight) detailRequest = null;
  });
}

function openReview(repo, number, head = null, at = null, reviewId = null, reviewKey = null) {
  if (!repoPattern.test(repo) || !validNumber(number)) return;
  detailSelection = { repo, number, head, at, reviewId, reviewKey };
  renderKeys.delete("detail");
  byId("detail-repo").textContent = repo;
  byId("detail-title").textContent = `Pull request #${number}`;
  byId("detail-body").replaceChildren(element("p", "minor", "Loading review…"));
  const dialog = byId("review-dialog");
  if (!dialog.open) dialog.showModal();
  refreshDetail();
}

function queueTarget() {
  const parsed = parseTarget(byId("queue-target").value);
  if (!parsed) return null;
  const fallback = !parsed.repo;
  const repo = parsed.repo || byId("queue-repo").value;
  return { ...parsed, fallback, repo, kind: parsed.kind || (fallback ? byId("queue-form").elements.kind.value : "pr") };
}

function lookupKey(target) {
  return target?.kind === "pr" && repoPattern.test(target.repo) ? keyOf(target.repo.toLowerCase(), target.number) : null;
}

function renderQueueTarget() {
  const target = queueTarget();
  const valid = target && repoPattern.test(target.repo);
  const key = lookupKey(target);
  const matching = key && queueLookup?.key === key ? queueLookup : null;
  const primary = byId("queue-submit");
  const stack = byId("queue-stack-submit");
  const status = byId("queue-target-status");
  const suggestion = validNumber(matching?.stack);
  const soleRepo = list(snapshot?.repos).length === 1 && byId("queue-repo").value;
  byId("queue-repo-field").hidden = !target?.fallback || Boolean(soleRepo);
  byId("queue-kind-field").hidden = !target?.fallback;
  const action = valid ? `Queue ${target.kind === "stack" ? "stack" : "PR"} #${target.number}` : "Queue review";
  primary.textContent = queueSending?.wholeStack === false ? "Queueing…" : action;
  primary.disabled = Boolean(queueSending);
  stack.hidden = !suggestion;
  stack.textContent = queueSending?.wholeStack ? "Queueing…" : suggestion ? `Queue whole stack #${matching.stack}` : "Queue whole stack";
  stack.disabled = Boolean(queueSending);
  if (matching?.state === "waiting") note(status, "Checking stack membership…");
  else if (matching?.state === "unavailable") note(status, "Stack membership unavailable.");
  else note(status, "");
}

function syncTarget(refreshMembership = false) {
  const target = queueTarget();
  const key = lookupKey(target);
  if (!refreshMembership && key === (queueLookup?.key ?? null)) {
    renderQueueTarget();
    return;
  }
  if (queueLookup) {
    clearTimeout(queueLookup.timer);
    queueLookup.controller.abort();
  }
  queueLookup = null;
  if (key) {
    const lookup = { key, state: "waiting", stack: null, controller: new AbortController(), timer: null };
    queueLookup = lookup;
    const query = new URLSearchParams({ repo: target.repo, number: String(target.number) });
    lookup.timer = setTimeout(async () => {
      try {
        const result = await request(`/api/queue-target?${query}`, {
          headers: { "X-Talos-Request": "1" },
          signal: lookup.controller.signal,
        });
        if (queueLookup !== lookup) return;
        lookup.stack = validNumber(result.stack_number) ? result.stack_number : null;
        lookup.state = "done";
      } catch {
        if (queueLookup !== lookup) return;
        lookup.state = "unavailable";
      }
      renderQueueTarget();
    }, 300);
  }
  renderQueueTarget();
}

function queueInputChanged() {
  note(byId("queue-message"), "");
  syncTarget();
}

function queuePayload(target, wholeStack, form) {
  if (!target) return;
  const payload = { repo: target.repo, number: target.number, kind: target.kind, all_models: form.elements.all_models.checked };
  const modes = new FormData(form).getAll("mode");
  if (modes.length) payload.modes = modes;
  if (wholeStack) {
    const key = lookupKey(target);
    if (!key || queueLookup?.key !== key || !validNumber(queueLookup.stack)) return;
    payload.number = queueLookup.stack;
    payload.kind = "stack";
    payload.member = target.number;
  }
  return payload;
}

function findPull(event) {
  event.preventDefault();
  const target = parseTarget(byId("queue-search").value);
  const holder = byId("find-message");
  if (target?.kind === "stack") {
    note(holder, "Find PR opens a pull request. Active stacks are listed below.");
    return;
  }
  if (target?.repo) {
    note(holder, "");
    openReview(target.repo, target.number);
    return;
  }
  const matches = filterRows(list(snapshot?.jobs), byId("queue-search").value);
  if (matches.length === 1) {
    note(holder, "");
    openReview(matches[0].repo, matches[0].number);
    return;
  }
  if (target && !matches.length && byId("queue-repo").value) {
    note(holder, "");
    openReview(byId("queue-repo").value, target.number);
    return;
  }
  note(holder, "Enter a GitHub PR link or a repository and PR number to open its details.");
}

async function queueReview(event) {
  event.preventDefault();
  const form = byId("queue-form");
  const input = byId("queue-target");
  const message = byId("queue-message");
  if (queueSending) return;
  const target = queueTarget();
  if (!target || !repoPattern.test(target.repo)) {
    note(message, "Enter a GitHub link or select a repository and enter a number.", "error");
    return;
  }
  const wholeStack = event.submitter === byId("queue-stack-submit");
  const payload = queuePayload(target, wholeStack, form);
  if (!payload) {
    note(message, "Select a current stack to queue.", "error");
    syncTarget();
    return;
  }
  queueSending = { wholeStack };
  for (const control of form.elements) control.disabled = true;
  renderQueueTarget();
  note(message, "");
  try {
    const queued = await request("/api/queue", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Talos-Request": "1" },
      body: JSON.stringify(payload),
    });
    const description = payload.kind === "stack" ? `Stack #${payload.number}` : `#${payload.number}`;
    note(message, queued.message || `Queued ${description} in ${payload.repo}.`);
    input.value = "";
    syncTarget();
    if (view === "queue") await refreshState();
  } catch (error) {
    note(message, error.message, "error");
    if (wholeStack && error.status === 409) syncTarget(true);
  } finally {
    queueSending = null;
    for (const control of form.elements) control.disabled = false;
    renderQueueTarget();
  }
}

function stateScope() {
  return view === "human" ? `human:${humanTab}` : view;
}

function refreshState() {
  if (stateRequest?.scope === stateScope()) return stateRequest.promise;
  const flight = { scope: stateScope(), promise: null };
  stateRequest = flight;
  syncRefreshIndicator();
  const humanPath = humanTab === "shadow" ? "/api/shadow-checks" : "/api/human-queue";
  const path = view === "queue" ? "/api/state" : view === "human" ? humanPath : `/api/${view}`;
  flight.promise = request(path).then((data) => {
    if (stateRequest !== flight || stateScope() !== flight.scope) return;
    stateUnavailable = false;
    setConnection(true);
    if (view === "queue") {
      const animate = snapshot !== null;
      snapshot = data;
      renderQueue({ animate });
      renderRepos();
    } else if (view === "human") {
      if (humanTab === "shadow") shadowSnapshot = data;
      else humanSnapshot = data;
      renderHuman();
    } else if (view === "history") {
      historySnapshot = list(data.rows);
      historyTruncated = data.truncated === true;
      renderHistory();
    } else {
      followupsSnapshot = list(data);
      renderFollowups();
    }
  }).catch(() => {
    if (stateRequest !== flight || stateScope() !== flight.scope) return;
    stateUnavailable = true;
    const human = humanTab === "shadow" ? shadowSnapshot : humanSnapshot;
    const saved = view === "queue" ? snapshot : view === "human" ? human : view === "history" ? historySnapshot : followupsSnapshot;
    setConnection(false, saved ? "Connection lost. Showing the last saved dashboard state." : "Talos could not be reached. Retrying shortly.");
    if (view === "queue" && !saved) renderQueue();
    if (view === "human" && !saved) renderHuman();
    if (view === "history" && !saved) renderHistory();
    if (view === "followups" && !saved) renderFollowups();
  }).finally(() => {
    if (stateRequest === flight) {
      stateRequest = null;
      syncRefreshIndicator();
    }
  });
  return flight.promise;
}

function refreshMetrics() {
  const days = Number(byId("metrics-range").value);
  if (metricsRequest?.days === days) return;
  const flight = { days };
  metricsRequest = flight;
  syncRefreshIndicator();
  if (metricsSnapshot?.days !== days) note(byId("metrics-notice"), "Loading usage…");
  request(`/api/metrics?days=${days}`).then((data) => {
    if (metricsRequest !== flight || view !== "usage") return;
    metricsSnapshot = data;
    setConnection(true);
    if (data.truncated) note(byId("metrics-notice"), "This range exceeds the history query limit. Choose a shorter range or use the Talos CLI to query an older period.");
    else note(byId("metrics-notice"), "");
    renderMetrics();
  }).catch((error) => {
    if (metricsRequest !== flight || view !== "usage") return;
    setConnection(false, metricsSnapshot ? "Connection lost. Showing the last saved usage." : "Talos could not be reached. Retrying shortly.");
    note(byId("metrics-notice"), error.message);
  }).finally(() => {
    if (metricsRequest === flight) {
      metricsRequest = null;
      syncRefreshIndicator();
    }
  });
}

function poll() {
  clearTimeout(pollTimer);
  if (document.hidden) return;
  if (view === "usage") refreshMetrics();
  else refreshState();
  refreshDetail();
  const interval = view === "usage" ? 20000 : view === "history" || view === "human" ? 12000 : 6000;
  pollTimer = setTimeout(poll, detailSelection ? Math.min(interval, 6000) : interval);
}

function navigate() {
  if (tooltipAnchor) hideTooltip();
  const hash = window.location.hash.slice(1);
  if (views.has(hash)) view = hash;
  for (const name of views) byId(`${name}-view`).hidden = view !== name;
  for (const link of document.querySelectorAll("[data-view]")) {
    if (link.dataset.view === view) link.setAttribute("aria-current", "page");
    else link.removeAttribute("aria-current");
  }
  if (view === "queue") {
    renderQueue();
    renderRepos();
  } else if (view === "human") {
    renderHuman();
  } else if (view === "history") {
    renderHistory();
  } else if (view === "followups") {
    renderFollowups();
  } else {
    renderMetrics();
  }
  poll();
}

byId("find-form").addEventListener("submit", findPull);
byId("queue-search").addEventListener("input", () => {
  note(byId("find-message"), "");
  renderQueue();
});
byId("queue-filter").addEventListener("change", renderQueue);
byId("queue-form").addEventListener("submit", queueReview);
byId("queue-target").addEventListener("input", queueInputChanged);
byId("queue-repo").addEventListener("change", queueInputChanged);
byId("queue-kind-field").addEventListener("change", queueInputChanged);
byId("queue-focuses").addEventListener("change", ({ target, currentTarget }) => {
  if (!target.checked) return;
  for (const checked of currentTarget.querySelectorAll("input:checked")) {
    if (checked !== target && (checked.value === "general" || target.value === "general")) checked.checked = false;
  }
});
byId("history-search").addEventListener("input", renderHistory);
byId("history-filter").addEventListener("change", renderHistory);
byId("metrics-range").addEventListener("change", refreshMetrics);
byId("human-list").addEventListener("keydown", moveHumanSelection);
byId("shadow-list").addEventListener("keydown", moveHumanSelection);
for (const tab of document.querySelectorAll("[data-human-tab]")) tab.addEventListener("click", () => selectHumanTab(tab.dataset.humanTab));
// The stacked layout scrolls the page, so arrows keep scrolling there.
document.addEventListener("keydown", (event) => {
  if (view === "human" && event.target === document.body && !narrowLayout.matches) moveHumanSelection(event);
});
const reviewDialog = byId("review-dialog");
let pressedBackdrop = false;
function hitReviewBackdrop(event) {
  if (event.target !== reviewDialog) return false;
  const bounds = reviewDialog.getBoundingClientRect();
  return event.clientX < bounds.left || event.clientX >= bounds.right ||
    event.clientY < bounds.top || event.clientY >= bounds.bottom;
}
reviewDialog.addEventListener("pointerdown", (event) => { pressedBackdrop = hitReviewBackdrop(event); });
reviewDialog.addEventListener("click", (event) => {
  const dismiss = pressedBackdrop && hitReviewBackdrop(event);
  pressedBackdrop = false;
  if (dismiss) reviewDialog.close();
});
reviewDialog.addEventListener("close", () => {
  pressedBackdrop = false;
  if (reviewDialog.contains(tooltipAnchor)) hideTooltip();
  detailSelection = null;
  renderKeys.delete("detail");
});
window.addEventListener("hashchange", navigate);
window.addEventListener("scroll", () => { if (tooltipAnchor) hideTooltip(); }, true);
window.addEventListener("resize", () => { if (tooltipAnchor) hideTooltip(); });
document.addEventListener("keydown", (event) => { if (event.key === "Escape" && tooltipAnchor) hideTooltip(); });
byId("dashboard-tooltip").addEventListener("pointerenter", () => clearTimeout(tooltipTimer));
byId("dashboard-tooltip").addEventListener("pointerleave", hideTooltip);
document.addEventListener("visibilitychange", poll);
navigate();
