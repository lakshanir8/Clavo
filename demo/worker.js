// The model runs here, not on the page's thread: a suggestion takes about a second and a half, and
// a page that freezes for that long on every keystroke is not a demo anyone can judge.
import { pipeline, env, TextStreamer } from "https://cdn.jsdelivr.net/npm/@huggingface/transformers@3/+esm";
env.allowLocalModels = false;

let pipe = null, loaded = "";
const post = (m) => self.postMessage(m);

self.onmessage = async (e) => {
  const m = e.data;
  if (m.type === "load") {
    if (pipe && loaded === m.modelId) { post({ type: "loaded", rid: m.rid, modelId: m.modelId, ms: 0, cached: true }); return; }
    const t0 = performance.now();
    try {
      pipe = await pipeline("text-generation", m.modelId, {
        dtype: "q8", device: "wasm",
        progress_callback: (p) => { if (p.status === "progress" && p.total) post({ type: "progress", loaded: p.loaded, total: p.total }); },
      });
      loaded = m.modelId;
      post({ type: "loaded", rid: m.rid, modelId: m.modelId, ms: Math.round(performance.now() - t0) });
    } catch (err) {
      post({ type: "error", rid: m.rid, message: String((err && err.message) || err) });
    }
    return;
  }
  if (m.type === "gen") {
    if (!pipe) { post({ type: "error", rid: m.rid, message: "no model loaded" }); return; }
    const t0 = performance.now();
    let first = 0;
    let streamer = null;
    try {
      streamer = new TextStreamer(pipe.tokenizer, { skip_prompt: true, skip_special_tokens: true,
        callback_function: () => { if (!first) first = Math.round(performance.now() - t0); } });
    } catch { /* first token equals the whole call */ }
    try {
      const out = await pipe(m.prompt, Object.assign({ max_new_tokens: m.max || 12, do_sample: false, return_full_text: false },
        streamer ? { streamer } : {}));
      post({ type: "gen", rid: m.rid, text: out[0].generated_text || "",
        ms: Math.round(performance.now() - t0), firstTokenMs: first || Math.round(performance.now() - t0) });
    } catch (err) {
      post({ type: "error", rid: m.rid, message: String((err && err.message) || err) });
    }
  }
};
