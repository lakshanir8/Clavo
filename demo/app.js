// Clavo wired demo: a real model in the page, real decisions in the log.
// Everything here runs in the browser. The AHK engine cannot run in a page, so the rules are a
// faithful port of Engine.ahk's decisions, not the engine itself; see the gaps panel.
import { pipeline, env, TextStreamer } from "https://cdn.jsdelivr.net/npm/@huggingface/transformers@3/+esm";
env.allowLocalModels = false;

const $ = (id) => document.getElementById(id);
const ta = $("ta"), mirror = $("mirror"), card = $("card"), list = $("list"), logEl = $("log"),
      statsEl = $("stats"), routePill = $("routePill"), statePill = $("statePill");

const S = {
  paused: false, blocked: new Set(["terminal", "1password"]), refusePw: true, refuseRo: true,
  tier: "135", key: "", base: "https://api.openai.com/v1", route: "local",
  ghost: "", undo: null, model: null, modelId: "", loadMs: 0, firstTokenMs: 0, lastMs: 0,
  acceptedChars: 0, decisions: 0, app: "notepad", field: "text",
};
window.__demoStats = S;

const MODELS = {
  "135": "HuggingFaceTB/SmolLM2-135M-Instruct",
  "360": "HuggingFaceTB/SmolLM2-360M-Instruct",
};

function log(ev) {
  S.decisions++;
  const line = JSON.stringify(ev);
  logEl.textContent += line + "\n";
  logEl.scrollTop = logEl.scrollHeight;
  (window.__demoLog ||= []).push(ev);
}

function render() {
  routePill.textContent = "route: " + S.route;
  statePill.textContent = S.paused ? "paused" : "running";
  statePill.className = "pill " + (S.paused ? "bad" : "ok");
  statsEl.innerHTML = [
    "model: " + (S.model ? S.modelId.split("/").pop() : "loading…"),
    "load: " + (S.loadMs ? S.loadMs + " ms" : "…"),
    "first token: " + (S.firstTokenMs ? S.firstTokenMs + " ms" : "…"),
    "last suggestion: " + (S.lastMs ? S.lastMs + " ms" : "…"),
    "accepted: " + S.acceptedChars + " chars",
    "decisions: " + S.decisions,
  ].join(" &nbsp;|&nbsp; ");
  mirror.innerHTML = "";
  const t = ta.value, caret = ta.selectionStart;
  const before = document.createTextNode(t.slice(0, caret));
  const g = document.createElement("span"); g.className = "g"; g.textContent = S.ghost;
  const after = document.createTextNode(t.slice(caret));
  mirror.append(before, g, after);
  card.classList.toggle("hidden", !S.ghost);
  if (S.ghost) {
    $("q").value = t.slice(Math.max(0, caret - 24), caret);
    list.innerHTML = "";
    const row = document.createElement("div");
    row.className = "pp-row";
    row.innerHTML = `<b>Continue</b><div class="pp-sub">${S.ghost.replace(/[<>&]/g, "")}</div>`;
    list.append(row);
    $("count").textContent = "1 suggestion";
  }
}

async function loadModel(tier) {
  const id = MODELS[tier];
  if (S.model && S.modelId === id) return S.model;
  const t0 = performance.now();
  S.model = null; S.modelId = id; render();
  log({ event: "model-load-start", id, tier });
  let got = 0, total = 0;
  const pipe = await pipeline("text-generation", id, {
    dtype: "q8", device: "wasm",
    progress_callback: (p) => {
      if (p.status === "progress" && p.total) { got = p.loaded; total = p.total;
        statsEl.textContent = `model: downloading ${(got / 1e6).toFixed(1)} / ${(total / 1e6).toFixed(1)} MB`; }
    },
  });
  S.model = pipe;
  S.loadMs = Math.round(performance.now() - t0);
  log({ event: "model-load", id, ms: S.loadMs });
  render();
  return pipe;
}

function refuse(reason) {
  log({ event: "refuse", reason, app: S.app, field: S.field });
  S.ghost = ""; render();
  return true;
}

function blockedNow() {
  if (S.paused) return refuse("paused");
  if (S.blocked.has(S.app)) return refuse("blocked-app");
  if (S.field === "password" && S.refusePw) return refuse("password-field");
  if (S.field === "readonly" && S.refuseRo) return refuse("readonly-field");
  return false;
}

function clean(text, promptText) {
  let out = text.startsWith(promptText) ? text.slice(promptText.length) : text;
  out = out.split("\n")[0].replace(/<\|[^|]*\|>/g, "").replace(/^[\s"'`]+/, "").replace(/["'`]+$/, "").trim();
  const words = out.split(/\s+/).filter(Boolean).slice(0, 8);
  out = words.join(" ");
  // A ghost sits where the caret is: after a word it needs the space the person has not typed.
  const before = ta.value.slice(0, ta.selectionStart);
  if (out && before && !/\s$/.test(before)) out = " " + out;
  return out;
}

async function localSuggest(prefix) {
  const model = await loadModel(S.tier);
  // Plain continuation: the text so far is the prompt and the model writes what comes next.
  // return_full_text:false gives the continuation only, so a model that echoes the input cannot
  // pass an echo off as a suggestion. The chat-template route is in the gaps list: this tokenizer
  // round-trip came back as a prompt the model continued with the word "system".
  const prompt = prefix;
  const t0 = performance.now();
  let first = 0;
  let streamer = null;
  try {
    streamer = new TextStreamer(model.tokenizer, { skip_prompt: true, skip_special_tokens: true,
      callback_function: () => { if (!first) first = Math.round(performance.now() - t0); } });
  } catch { /* no streamer: first-token equals the whole call */ }
  const out = await model(prompt, Object.assign({ max_new_tokens: 12, do_sample: false, return_full_text: false },
    streamer ? { streamer } : {}));
  S.lastMs = Math.round(performance.now() - t0);
  S.firstTokenMs = first || S.lastMs;
  return clean(out[0].generated_text, prompt);
}

async function cloudSuggest(prefix) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), 1500);
  const t0 = performance.now();
  try {
    const r = await fetch(S.base.replace(/\/$/, "") + "/chat/completions", {
      method: "POST", signal: ctl.signal,
      headers: { "content-type": "application/json", authorization: "Bearer " + S.key },
      body: JSON.stringify({ model: "gpt-4o-mini", temperature: 0.2, max_tokens: 32,
        messages: [{ role: "user", content: `Continue the text with at most 12 words, answer with the continuation only: ${prefix}` }] }),
    });
    if (!r.ok) throw new Error("http " + r.status);
    const j = await r.json();
    S.lastMs = Math.round(performance.now() - t0);
    S.firstTokenMs = S.lastMs;
    return (j.choices?.[0]?.message?.content || "").trim().split("\n")[0];
  } finally { clearTimeout(timer); }
}

let timer = null;
async function suggest() {
  clearTimeout(timer);
  if (blockedNow()) return;
  const caret = ta.selectionStart;
  const prefix = ta.value.slice(Math.max(0, caret - 400), caret).trim();
  if (prefix.split(/\s+/).length < 2) { S.ghost = ""; render(); return; }
  timer = setTimeout(async () => {
    try {
      let text = "";
      if (S.key) {
        S.route = "cloud";
        try { text = await cloudSuggest(prefix); }
        catch (e) {
          S.route = "local (cloud fell back)";
          log({ event: "route-fallback", reason: String(e.message || e), ms: S.lastMs });
          text = await localSuggest(prefix);
        }
      } else { S.route = "local"; text = await localSuggest(prefix); }
      S.ghost = text || "";
      if (S.ghost) log({ event: "show", route: S.route, ms: S.lastMs, firstTokenMs: S.firstTokenMs, chars: S.ghost.length });
      render();
    } catch (e) {
      log({ event: "error", message: String(e.message || e) });
      S.ghost = ""; render();
    }
  }, 250);
}

async function accept() {
  if (!S.ghost) return;
  const caret = ta.selectionStart, v = ta.value, ghost = S.ghost;
  S.undo = { value: v, caret };
  // The clipboard is a convenience, never a precondition: a browser that denies it, or prompts
  // and waits, must not stop the accept. Every clipboard step races a short deadline and a miss
  // falls through to a direct insert, logged as such.
  const withDeadline = (p, ms) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error("clipboard-timeout")), ms))]);
  let restored = false, prev = null;
  try {
    prev = await withDeadline(navigator.clipboard.readText(), 250);
    await withDeadline(navigator.clipboard.writeText(ghost), 250);
    restored = true;
  } catch { /* clipboard blocked or slow: insert directly and say so */ }
  ta.value = v.slice(0, caret) + ghost + v.slice(caret);
  ta.selectionStart = ta.selectionEnd = caret + ghost.length;
  if (restored) { try { await withDeadline(navigator.clipboard.writeText(prev), 250); } catch { restored = false; } }
  S.acceptedChars += ghost.length;
  log({ event: "accept", chars: ghost.length, clipboard: restored ? "saved-and-restored" : "unavailable" });
  S.ghost = ""; render(); ta.focus();
}

function dismiss() {
  if (!S.ghost) return;
  log({ event: "dismiss", chars: S.ghost.length });
  S.ghost = ""; render();
}

function undo() {
  if (!S.undo) return;
  ta.value = S.undo.value; ta.selectionStart = ta.selectionEnd = S.undo.caret;
  log({ event: "undo", restoredChars: S.undo.value.length });
  S.undo = null; S.ghost = ""; render();
}

ta.addEventListener("input", () => { render(); suggest(); });
ta.addEventListener("keyup", render);
ta.addEventListener("keydown", (e) => {
  if (e.key === "Tab" && S.ghost) { e.preventDefault(); accept(); }
  else if (e.key === "Escape") { e.preventDefault(); dismiss(); }
});

$("accept").onclick = accept;
$("dismiss").onclick = dismiss;
$("undo").onclick = undo;
$("pause").onclick = () => {
  S.paused = !S.paused;
  log({ event: S.paused ? "paused" : "resumed" });
  $("pause").textContent = S.paused ? "Resume" : "Pause";
  if (S.paused) { S.ghost = ""; }
  render();
};
$("app").onchange = (e) => { S.app = e.target.value; log({ event: "focus", app: S.app }); S.ghost = ""; render(); };
$("fieldkind").onchange = (e) => { S.field = e.target.value; S.ghost = ""; render(); };
$("blockTerminal").onchange = (e) => { e.target.checked ? S.blocked.add("terminal") : S.blocked.delete("terminal"); log({ event: "blocklist", app: "terminal", blocked: e.target.checked }); };
$("block1p").onchange = (e) => { e.target.checked ? S.blocked.add("1password") : S.blocked.delete("1password"); log({ event: "blocklist", app: "1password", blocked: e.target.checked }); };
$("refusePw").onchange = (e) => { S.refusePw = e.target.checked; };
$("refuseRo").onchange = (e) => { S.refuseRo = e.target.checked; };
$("tier").onchange = async (e) => { S.tier = e.target.value; log({ event: "model-tier", tier: S.tier }); await loadModel(S.tier); };
$("key").oninput = (e) => { S.key = e.target.value.trim(); log({ event: "route", cloud: !!S.key }); };
$("base").oninput = (e) => { S.base = e.target.value.trim(); };
$("dark").onchange = (e) => { document.documentElement.dataset.theme = e.target.checked ? "dark" : "light"; };

$("gaps").innerHTML = [
  "The AHK engine itself: AutoHotkey cannot run in a page. The rules here are a port of Engine.ahk's decisions.",
  "Global hotkeys and typing in other apps: a page only sees its own text field.",
  "Per-app blocking as the OS sees it: the app picker stands in for the focused window.",
  "DPAPI key storage: the cloud key stays in memory and is never written to disk or logged.",
  "Cross-app undo: undo here restores the field's previous text, not another app's edit.",
].map((x) => `<li>${x}</li>`).join("");

log({ event: "ready", engine: "browser-port", tiers: Object.keys(MODELS) });
render();
loadModel(S.tier).then(() => { log({ event: "ready-model" }); suggest(); });
