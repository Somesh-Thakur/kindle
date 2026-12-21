// Kindle Desk web app. Data lives in a private GitHub repo; the access key never leaves this browser
// (except inside the "Add a device" QR, which the user shows on purpose).
"use strict";
const REPO = "Somesh-Thakur/kindle-desk-data";
const MAX = 50 * 1024 * 1024;
const PIN_LEN = 6, MAX_TRIES = 10;
const NOTE_COLORS = ["yellow", "green", "blue", "pink", "lilac"];
const $ = id => document.getElementById(id);
const ls = {
  get: k => { try { return JSON.parse(localStorage.getItem(k)); } catch { return null; } },
  set: (k, v) => localStorage.setItem(k, JSON.stringify(v)),
  del: k => localStorage.removeItem(k),
};

let cfg = null;                       // {token, repo} in memory only once unlocked
let view = ls.get("kd.view") || "tasks";
const state = { todos: ls.get("kd.todos") || [], notes: ls.get("kd.notes") || [] };
let files = [], uploading = [];

// ---------- helpers ----------
function h(tag, props = {}, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === "class") e.className = v;
    else if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else if (k in e && typeof v !== "string") e[k] = v;
    else e.setAttribute(k, v);
  }
  e.append(...kids.flat().filter(x => x != null && x !== false));
  return e;
}
function icon(name, cls = "i") {
  const s = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  s.setAttribute("class", cls); s.setAttribute("aria-hidden", "true");
  const u = document.createElementNS("http://www.w3.org/2000/svg", "use");
  u.setAttribute("href", "#i-" + name); s.append(u); return s;
}
let toastTimer;
function toast(msg) {
  const t = $("toast"); t.textContent = msg; t.classList.remove("hidden");
  clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.add("hidden"), 2600);
}
const b64 = bytes => { let s = ""; for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000)); return btoa(s); };
const unb64 = s => Uint8Array.from(atob(s.replace(/\s/g, "")), c => c.charCodeAt(0));
const fmtSize = n => n >= 1048576 ? (n / 1048576).toFixed(1) + " MB" : Math.max(1, Math.round(n / 1024)) + " KB";
const live = list => list.filter(i => !i.deleted);

// ---------- GitHub ----------
async function gh(path, opts = {}) {
  const r = await fetch(`https://api.github.com/repos/${cfg.repo}/contents/${path}`, {
    cache: "no-store", ...opts,
    headers: { Authorization: `Bearer ${cfg.token}`, Accept: "application/vnd.github+json", ...(opts.headers || {}) },
  });
  if (r.status === 401) { toast("Your access key expired or was revoked. Sign in again."); signOut(); throw new Error("signed out"); }
  return r;
}

// ---------- sync (to-dos and notes) ----------
const busy = {}, again = {}, timers = {};
let syncError = null, lastSync = null;
async function sync(kind) {
  if (busy[kind]) { again[kind] = true; return; }
  busy[kind] = true; paintSync();
  try {
    for (let attempt = 0; attempt < 4; attempt++) {
      const r = await gh(`${kind}.json`);
      let remote = [], sha;
      if (r.ok) { const j = await r.json(); sha = j.sha; remote = toList(JSON.parse(new TextDecoder().decode(unb64(j.content))).items); }
      else if (r.status !== 404) throw new Error(`GitHub error ${r.status}`);
      const merged = mergeItems(state[kind], remote);
      state[kind] = merged; ls.set("kd." + kind, merged);
      if (JSON.stringify(merged) === JSON.stringify(remote)) break;
      const body = { message: `web: update ${kind}`, content: b64(new TextEncoder().encode(JSON.stringify({ items: merged }, null, 1))) };
      if (sha) body.sha = sha;
      const p = await gh(`${kind}.json`, { method: "PUT", body: JSON.stringify(body) });
      if (p.ok) break;
      if (p.status !== 409 && p.status !== 422) throw new Error(`GitHub error ${p.status}`);
    }
    syncError = null; lastSync = new Date();
  } catch (e) { if (e.message !== "signed out") syncError = navigator.onLine ? e.message : "Offline"; }
  busy[kind] = false; render();
  if (again[kind]) { again[kind] = false; sync(kind); }
}
const soon = kind => { clearTimeout(timers[kind]); timers[kind] = setTimeout(() => sync(kind), 600); };
const syncAll = () => { sync("todos"); sync("notes"); loadFiles(); };

function add(kind, fields) {
  const now = Date.now();
  state[kind].push({ id: now.toString(36) + Math.random().toString(36).slice(2, 7), rev: 1, created: now, updated: now, ...fields });
  ls.set("kd." + kind, state[kind]); render(); soon(kind);
}
function edit(kind, id, patch) {
  const it = state[kind].find(i => i.id === id); if (!it) return;
  Object.assign(it, patch, { rev: (it.rev || 0) + 1, updated: Date.now() });
  ls.set("kd." + kind, state[kind]); render(); soon(kind);
}

// ---------- files ----------
async function loadFiles() {
  try {
    const r = await gh("files");
    files = r.ok ? (await r.json()).filter(f => f.type === "file" && f.name !== ".keep") : [];
  } catch (e) { if (e.message !== "signed out") syncError = e.message; }
  render();
}
const readB64 = file => new Promise((ok, bad) => { const fr = new FileReader(); fr.onload = () => ok(fr.result.split(",")[1]); fr.onerror = bad; fr.readAsDataURL(file); });
async function upload(list) {
  for (const file of list) {
    if (file.size > MAX) { toast(`${file.name} is over 50 MB, so it wasn't uploaded.`); continue; }
    const name = file.name.replace(/[\\/:*?"<>|#%]/g, "_").trim();
    const existing = files.find(f => f.name === name);
    if (existing && !confirm(`Replace “${name}” on the Kindle?`)) continue;
    uploading.push({ name, size: file.size }); render();
    try {
      const body = { message: `web: upload ${name}`, content: await readB64(file) };
      if (existing) body.sha = existing.sha;
      const r = await gh("files/" + encodeURIComponent(name), { method: "PUT", body: JSON.stringify(body) });
      toast(r.ok ? `Uploaded ${name}` : `Couldn't upload ${name} (error ${r.status})`);
    } catch (e) { if (e.message !== "signed out") toast(`Couldn't upload ${name}: ${e.message}`); }
    uploading = uploading.filter(u => u.name !== name);
    await loadFiles();
  }
}
async function removeFile(f) {
  if (!confirm(`Delete “${f.name}”? It's also removed from the Kindle at its next sync.`)) return;
  const r = await gh("files/" + encodeURIComponent(f.name), { method: "DELETE", body: JSON.stringify({ message: `web: delete ${f.name}`, sha: f.sha }) });
  toast(r.ok ? `Deleted ${f.name}` : `Couldn't delete (error ${r.status})`);
  loadFiles();
}

// ---------- rendering ----------
function paintSync() {
  const pill = $("syncPill"), busyNow = Object.values(busy).some(Boolean);
  pill.classList.toggle("busy", busyNow); pill.classList.toggle("err", !!syncError && !busyNow);
  $("syncText").textContent = busyNow ? "Syncing" : syncError ? syncError : lastSync
    ? "Synced " + lastSync.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" }) : "Ready";
}

function render() {
  if ($("app").classList.contains("hidden")) return;
  document.querySelectorAll("[data-view]").forEach(b => b.setAttribute("aria-selected", b.dataset.view === view));
  const open = live(state.todos).filter(t => !t.done), done = live(state.todos).filter(t => t.done);
  const counts = { tasks: open.length || "", notes: live(state.notes).length || "", files: files.length || "" };
  document.querySelectorAll("[data-count]").forEach(c => c.textContent = counts[c.dataset.count]);
  paintSync();

  const v = $("view");
  if (view === "notes" && v.contains(document.activeElement) && document.activeElement.tagName === "TEXTAREA") return; // don't rebuild under the cursor
  const date = new Date().toLocaleDateString([], { weekday: "long", day: "numeric", month: "long" });
  if (view === "tasks") {
    $("title").textContent = "Tasks";
    $("subtitle").textContent = open.length ? `${date}. ${open.length} to do.` : `${date}. All done.`;
    v.replaceChildren(...renderTasks(open, done));
  } else if (view === "notes") {
    $("title").textContent = "Notes";
    $("subtitle").textContent = "Shown on the Kindle under Notes.";
    v.replaceChildren(renderNotes());
  } else {
    $("title").textContent = "Files";
    $("subtitle").textContent = "Anything here downloads to the Kindle's KindleDesk folder.";
    v.replaceChildren(...renderFiles());
  }
}

function taskRow(t) {
  const row = h("div", { class: "task" + (t.done ? " done" : "") });
  const check = h("button", { class: "check", "aria-label": (t.done ? "Mark not done: " : "Mark done: ") + t.text, onclick: () => edit("todos", t.id, { done: !t.done }) }, icon("check"));
  const text = h("button", { class: "text", title: "Edit", onclick: () => {
    const input = h("input", { class: "text", value: t.text, "aria-label": "Edit task" });
    const save = () => { const val = input.value.trim(); if (val && val !== t.text) edit("todos", t.id, { text: val }); else render(); };
    input.addEventListener("keydown", e => { if (e.key === "Enter") input.blur(); if (e.key === "Escape") { input.value = t.text; input.blur(); } });
    input.addEventListener("blur", save, { once: true });
    text.replaceWith(input); input.focus(); input.select();
  } }, t.text);
  const del = h("button", { class: "icon-btn del", "aria-label": "Delete " + t.text, onclick: () => edit("todos", t.id, { deleted: true }) }, icon("trash"));
  row.append(check, text, del);
  return row;
}

function renderTasks(open, done) {
  const input = h("input", { placeholder: "New task", "aria-label": "New task", enterkeyhint: "done" });
  const form = h("form", { class: "add-row", onsubmit: e => {
    e.preventDefault(); const val = input.value.trim(); if (!val) return;
    add("todos", { text: val, done: false }); setTimeout(() => document.querySelector(".add-row input")?.focus(), 0);
  } }, icon("plus-circle"), input);
  const out = [h("div", { class: "group" }, form, open.map(taskRow))];
  if (!open.length && !done.length) out[0].append(h("div", { class: "empty" }, "Add a task and it shows up on the Kindle."));
  if (done.length) {
    out.push(h("div", { class: "group-label", style: "display:flex;align-items:center;justify-content:space-between" },
      `Completed (${done.length})`,
      h("button", { class: "btn quiet", onclick: () => done.forEach(t => edit("todos", t.id, { deleted: true })) }, "Clear")));
    out.push(h("div", { class: "group" }, done.map(taskRow)));
  }
  return out;
}

function renderNotes() {
  const grid = h("div", { class: "notes" });
  grid.append(h("button", { class: "new-note", onclick: () => {
    add("notes", { text: "", color: NOTE_COLORS[live(state.notes).length % NOTE_COLORS.length] });
    setTimeout(() => { const t = document.querySelectorAll(".note textarea"); t[t.length - 1]?.focus(); }, 0);
  } }, h("span", {}, icon("plus"), h("div", {}, "New note"))));
  for (const n of live(state.notes)) {
    const color = NOTE_COLORS.includes(n.color) ? n.color : "yellow";
    const ta = h("textarea", { placeholder: "Write something…", "aria-label": "Note" });
    ta.value = n.text || "";
    let timer;
    ta.addEventListener("input", () => { clearTimeout(timer); timer = setTimeout(() => edit("notes", n.id, { text: ta.value }), 700); });
    ta.addEventListener("blur", () => { clearTimeout(timer); if (ta.value !== (n.text || "")) edit("notes", n.id, { text: ta.value }); else render(); });
    const bar = h("div", { class: "note-bar" },
      NOTE_COLORS.map(c => h("button", { class: "swatch", style: `background:var(--note-${c})`, "aria-label": c + " note", "aria-pressed": String(c === color),
        onmousedown: e => e.preventDefault(), onclick: () => { document.activeElement.blur(); edit("notes", n.id, { color: c }); } })),
      h("button", { class: "icon-btn", "aria-label": "Delete note", onmousedown: e => e.preventDefault(), onclick: () => { document.activeElement.blur(); if (!n.text || confirm("Delete this note?")) edit("notes", n.id, { deleted: true }); } }, icon("trash")));
    grid.append(h("div", { class: "note", style: `background:var(--note-${color})` }, ta, bar));
  }
  return grid;
}

function renderFiles() {
  const drop = h("div", { class: "drop" },
    h("div", {}, "Send PDFs, Word files or EPUBs to your Kindle"),
    h("button", { class: "btn plain", onclick: () => $("picker").click() }, icon("upload"), " Choose files"),
    h("small", {}, "Up to 50 MB each"));
  drop.addEventListener("dragover", e => { e.preventDefault(); drop.classList.add("over"); });
  drop.addEventListener("dragleave", () => drop.classList.remove("over"));
  drop.addEventListener("drop", e => { e.preventDefault(); drop.classList.remove("over"); upload([...e.dataTransfer.files]); });
  const out = [drop];
  if (files.length || uploading.length) {
    const ext = n => (n.split(".").pop() || "").slice(0, 4).toUpperCase();
    out.push(h("div", { class: "group-label" }, "On the Kindle"));
    out.push(h("div", { class: "group" },
      uploading.map(u => h("div", { class: "file" }, h("div", { class: "file-badge" }, ext(u.name)),
        h("div", { class: "meta" }, h("div", { class: "name" }, u.name), h("div", { class: "sub" }, `Uploading ${fmtSize(u.size)}`), h("div", { class: "progress" }, h("span"))))),
      files.map(f => h("div", { class: "file" }, h("div", { class: "file-badge" }, ext(f.name)),
        h("div", { class: "meta" }, h("div", { class: "name" }, f.name), h("div", { class: "sub" }, fmtSize(f.size))),
        h("button", { class: "icon-btn", "aria-label": "Delete " + f.name, onclick: () => removeFile(f) }, icon("trash"))))));
  }
  out.push(h("p", { class: "footnote" }, "Deleting a file here removes it from the Kindle too. Old uploads stay in the repo's history, so deleting doesn't free up space."));
  return out;
}

// ---------- settings sheet ----------
let installPrompt = null;
addEventListener("beforeinstallprompt", e => { e.preventDefault(); installPrompt = e; });

function openSettings() {
  const close = () => scrim.remove();
  const locked = !!ls.get("kd.vault");
  const isIOS = /iphone|ipad|ipod/i.test(navigator.userAgent);
  const standalone = matchMedia("(display-mode: standalone)").matches || navigator.standalone;
  const qrBox = h("div");
  const sheet = h("div", { class: "sheet", role: "dialog", "aria-modal": "true", "aria-label": "Settings" },
    h("div", { class: "sheet-head" }, h("h2", {}, "Settings"), h("button", { class: "icon-btn", "aria-label": "Close", onclick: close }, icon("close"))),
    h("div", { class: "group-label" }, "Sync"),
    h("div", { class: "group" },
      h("button", { class: "row link", onclick: () => { syncAll(); toast("Syncing"); } }, h("span", { class: "grow" }, "Sync now")),
      h("div", { class: "row" }, h("span", { class: "grow" }, "Last synced"), h("span", { class: "sub" }, lastSync ? lastSync.toLocaleString() : "Not yet"))),
    h("div", { class: "group-label" }, "This device"),
    h("div", { class: "group" },
      h("div", { class: "row" }, h("span", { class: "grow" }, "Lock with PIN", h("div", { class: "sub" }, "Ask for a 6-digit PIN each time the app opens")),
        h("button", { class: "switch", role: "switch", "aria-checked": String(locked), "aria-label": "Lock with PIN", onclick: () => {
          close();
          if (locked) { ls.set("kd.cfg", cfg); ls.del("kd.vault"); toast("PIN lock turned off"); }
          else showLock("set");
        } })),
      !standalone && h("button", { class: "row link", onclick: async () => {
        if (installPrompt) { installPrompt.prompt(); installPrompt = null; }
        else alert(isIOS ? "In Safari, tap Share, then Add to Home Screen." : "Use your browser menu and choose Install app (or Add to Home screen).");
      } }, h("span", { class: "grow" }, "Install app")),
      h("button", { class: "row link", onclick: () => showQR(qrBox) }, h("span", { class: "grow" }, "Add a device", h("div", { class: "sub" }, "Sign in your phone by scanning a QR code")))),
    qrBox,
    h("div", { class: "group-label" }, "Kindle"),
    h("div", { class: "group" },
      h("button", { class: "row link", onclick: downloadKindleFile }, h("span", { class: "grow" }, "Download Kindle settings file",
        h("div", { class: "sub" }, "Copy it to the top of the Kindle drive, next to the documents folder")))),
    h("div", { class: "group", style: "margin-top:26px" },
      h("button", { class: "row danger", onclick: () => { if (confirm("Sign out of Kindle Desk on this device?")) { close(); signOut(); } } }, "Sign out of this device")),
    h("p", { class: "footnote" }, `Data is stored in the private GitHub repo ${cfg.repo}.`));
  const scrim = h("div", { class: "scrim", onclick: e => { if (e.target === scrim) close(); } }, sheet);
  scrim.addEventListener("keydown", e => { if (e.key === "Escape") close(); });
  document.body.append(scrim);
  sheet.querySelector("button").focus();
}

function showQR(box) {
  if (box.childElementCount) { box.replaceChildren(); return; }
  const payload = btoa(JSON.stringify({ t: cfg.token, r: cfg.repo })).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const url = `${location.origin}${location.pathname}#add=${payload}`;
  const q = qrcode(0, "L"); q.addData(url); q.make();
  const qr = h("div", { class: "qr" }); qr.innerHTML = q.createSvgTag(4, 0); // library output, built from our own URL
  box.append(h("div", { class: "group", style: "margin-top:8px;padding:6px 16px 14px;text-align:center" }, qr,
    h("p", { class: "footnote" }, "Scan with your phone's camera to sign in there. This code contains your access key, so only show it to your own devices. It hides in 60 seconds.")));
  setTimeout(() => box.replaceChildren(), 60000);
}

function downloadKindleFile() {
  const [owner, repo] = cfg.repo.split("/");
  const a = h("a", { href: URL.createObjectURL(new Blob([JSON.stringify({ token: cfg.token, owner, repo }, null, 1)], { type: "application/json" })), download: "kindledesk.json" });
  a.click(); toast("Saved kindledesk.json");
}

// ---------- sign in, PIN lock ----------
function show(id) { for (const s of ["signin", "lock", "app"]) $(s).classList.toggle("hidden", s !== id); }

$("signinForm").addEventListener("submit", async e => {
  e.preventDefault();
  const token = $("keyIn").value.trim(); $("signinErr").textContent = ""; $("signinBtn").disabled = true;
  try {
    const r = await fetch(`https://api.github.com/repos/${REPO}`, { headers: { Authorization: `Bearer ${token}` }, cache: "no-store" });
    if (!r.ok) throw new Error(r.status === 401 ? "That access key isn't valid." : `That key can't open ${REPO}. Check its repository access.`);
    cfg = { token, repo: REPO }; ls.set("kd.cfg", cfg); $("keyIn").value = "";
    start();
  } catch (err) { $("signinErr").textContent = err.message.includes("fetch") ? "No connection. Check your internet and try again." : err.message; }
  $("signinBtn").disabled = false;
});

function signOut() {
  for (const k of ["kd.cfg", "kd.vault", "kd.todos", "kd.notes", "kd.view"]) ls.del(k);
  cfg = null; state.todos = []; state.notes = []; files = [];
  show("signin");
}

async function pinKey(pin, salt) {
  const base = await crypto.subtle.importKey("raw", new TextEncoder().encode(pin), "PBKDF2", false, ["deriveKey"]);
  return crypto.subtle.deriveKey({ name: "PBKDF2", salt, iterations: 310000, hash: "SHA-256" }, base, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
}
async function lockWithPin(pin) {
  const salt = crypto.getRandomValues(new Uint8Array(16)), iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = await crypto.subtle.encrypt({ name: "AES-GCM", iv }, await pinKey(pin, salt), new TextEncoder().encode(JSON.stringify(cfg)));
  ls.set("kd.vault", { salt: b64(salt), iv: b64(iv), ct: b64(new Uint8Array(ct)), tries: 0 });
  ls.del("kd.cfg");
}
async function unlockWithPin(pin) {
  const v = ls.get("kd.vault");
  try {
    const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: unb64(v.iv) }, await pinKey(pin, unb64(v.salt)), unb64(v.ct));
    cfg = JSON.parse(new TextDecoder().decode(pt)); v.tries = 0; ls.set("kd.vault", v); return true;
  } catch {
    v.tries = (v.tries || 0) + 1; ls.set("kd.vault", v); return MAX_TRIES - v.tries;
  }
}

function showLock(mode) { // mode: unlock | set | confirm
  let entry = "", first = "";
  const dots = $("pinDots"), err = $("lockErr");
  const titles = { unlock: ["Enter PIN", "Kindle Desk is locked on this device."], set: ["Choose a PIN", "Use 6 digits. You'll enter it when the app opens."], confirm: ["Confirm PIN", "Enter the same 6 digits again."] };
  const setMode = m => { mode = m; entry = ""; [$("lockTitle").textContent, $("lockLead").textContent] = titles[m]; paint(); };
  const paint = () => dots.replaceChildren(...Array.from({ length: PIN_LEN }, (_, i) => h("span", { class: i < entry.length ? "on" : "" })));
  const fail = msg => { err.textContent = msg; dots.classList.add("shake"); setTimeout(() => dots.classList.remove("shake"), 400); entry = ""; paint(); };
  async function full() {
    if (mode === "set") { first = entry; setMode("confirm"); return; }
    if (mode === "confirm") {
      if (entry !== first) { setMode("set"); fail("The PINs didn't match. Try again."); return; }
      await lockWithPin(entry); toast("PIN lock is on"); start(); return;
    }
    $("lockLead").textContent = "Checking…";
    const res = await unlockWithPin(entry);
    if (res === true) { start(); return; }
    $("lockLead").textContent = titles.unlock[1];
    if (res <= 0) { signOut(); $("signinErr").textContent = "Too many wrong PINs, so this device was signed out."; return; }
    fail(`Wrong PIN. ${res} ${res === 1 ? "try" : "tries"} left before this device signs out.`);
  }
  const press = d => { if (entry.length >= PIN_LEN) return; err.textContent = ""; entry += d; paint(); if (entry.length === PIN_LEN) setTimeout(full, 120); };
  const keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", mode === "unlock" ? "Sign out" : "Cancel", "0", "Delete"];
  $("keypad").replaceChildren(...keys.map(k => h("button", { class: /\d/.test(k) ? "" : "text", "aria-label": k, onclick: () => {
    if (/\d/.test(k)) press(k);
    else if (k === "Delete") { entry = entry.slice(0, -1); paint(); }
    else if (k === "Cancel") start();
    else if (confirm("Sign out of this device? You'll need your access key to sign in again.")) signOut();
  } }, k)));
  document.onkeydown = e => { if ($("lock").classList.contains("hidden")) return; if (/^\d$/.test(e.key)) press(e.key); if (e.key === "Backspace") { entry = entry.slice(0, -1); paint(); } };
  err.textContent = ""; setMode(mode); show("lock");
}

// ---------- start ----------
let started = false;
function start() {
  show("app"); render(); syncAll();
  if (started) return;
  started = true;
  setInterval(() => { if (!document.hidden && cfg) { sync("todos"); sync("notes"); } }, 30000);
  document.addEventListener("visibilitychange", () => { if (!document.hidden && cfg) syncAll(); });
}

document.querySelectorAll("[data-view]").forEach(b => b.addEventListener("click", () => { view = b.dataset.view; ls.set("kd.view", view); render(); scrollTo(0, 0); }));
document.querySelectorAll("[data-open=settings]").forEach(b => b.addEventListener("click", openSettings));
$("syncPill").addEventListener("click", syncAll);
$("picker").addEventListener("change", e => { upload([...e.target.files]); e.target.value = ""; });
addEventListener("online", () => cfg && syncAll());

(function boot() {
  const m = location.hash.match(/^#add=([\w-]+)$/);
  if (m) {
    history.replaceState(null, "", location.pathname); // drop the key from the address bar
    try {
      const j = JSON.parse(atob(m[1].replace(/-/g, "+").replace(/_/g, "/")));
      if (j.t && j.r) { cfg = { token: j.t, repo: j.r }; ls.del("kd.vault"); ls.set("kd.cfg", cfg); start(); toast("Signed in on this device"); return; }
    } catch { /* fall through to normal start */ }
  }
  if (ls.get("kd.vault")) return showLock("unlock");
  cfg = ls.get("kd.cfg");
  if (cfg) start(); else show("signin");
})();

if ("serviceWorker" in navigator) navigator.serviceWorker.register("sw.js");
