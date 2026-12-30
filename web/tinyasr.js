// Voino on-device speech engine: TinyASR (Telegram, Apache-2.0) in WebAssembly.
//
// This replaces Whisper tiny behind the "On-device" engine. English uses the
// en-ru-uk pack, Hindi the hi-mr-ur pack (Devanagari output, English words kept
// in Latin script). Each pack is about 32 MB gzipped, downloaded once on first
// use and kept in the Cache API afterwards.
//
// The contract matches web/whisper.js so Dart can drive either one:
//   window.voinoTinyAsr = { supported, start, stop, setLanguage, language,
//                           variant, transcribeBuffer }
//
//   start(onText, onProgress, onError, onPartial, onStats, onRecover, onStatus)
//     onText(text)     a finished piece of text, to append to the transcript
//     onPartial(text)  the open sentence: shown live, never committed
//     onProgress(pct)  0..99 = model download, 100 = listening
//     onError(text)    a failure the user has to see
//     onStatus(text)   a plain-language line for the mic note
//     onStats/onRecover exist for signature parity with whisper.js and are unused
//   stop()            finishes the session; the last words arrive as onText first
//   setLanguage(c)    'auto' | 'en' | 'hi'  (the app maps its listening-language setting)
//
// Whisper tiny stays as the fallback (see web/asr.js): if this engine cannot
// load, the app falls back to it, and Gemini keeps its own route.
const VERSION = '1';
const CFG = globalThis.VOINO_TINYASR || {};
const WASM_BASE = CFG.wasmBase || 'https://cdn.jsdelivr.net/gh/dkaraush/tinyasr@main/web/';
const MODEL_BASE = CFG.modelBase || 'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/';
const CACHE = 'voino-tinyasr-v1';

// One pack per listening language. hi: Devanagari with inline English (the
// Hinglish case); the pack's pure-Devanagari code (hi-Deva) is not used.
const PACKS = {
  en: { file: 'en-ru-uk.tzf', code: 'en', name: 'English', mb: 33.4 },
  hi: { file: 'hi-mr-ur.tzf', code: 'hi', name: 'Hindi', mb: 31.8 },
};
const VAD = { file: 'silero_vad.onnx', mb: 1.9 };
const LID = { file: 'tinylid.bin', mb: 3.9 };
const RATE = 16000;
const CHUNK = 640;          // 40 ms pieces handed to the engine
const BEAM = CFG.beam === undefined ? 1 : CFG.beam; // 0: library default (4), 1: greedy (wasm default in tinyasr's demo)
// Language auto-detect checkpoints: [seconds of speech, confidence needed]. Same
// calibration as tinyasr's own demo (tinylid v14).
const LID_AT = [[1, 0.85], [2, 0.75], [5, 0.6]];
const LID_MOVE = 0.4;   // no confident answer by the last checkpoint: take the likeliest from here up

const supported = !!(
  globalThis.WebAssembly && globalThis.AudioWorkletNode && globalThis.DecompressionStream &&
  navigator.mediaDevices && navigator.mediaDevices.getUserMedia &&
  (globalThis.AudioContext || globalThis.webkitAudioContext) &&
  globalThis.Worker && globalThis.caches
);

const mem = () => new Uint8Array(MEM.buffer);
let MEM = null;

// ---- model files: one fetch, then the Cache API ----
function say(msg) { if (msg) console.info('voino tinyasr:', msg); }
async function gunzip(buf) {
  const b = new Uint8Array(buf, 0, Math.min(2, buf.byteLength));
  if (b[0] !== 0x1f || b[1] !== 0x8b) return buf;
  return new Response(new Blob([buf]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer();
}
async function cached(url, onProgress, label) {
  let cache = null;
  try { cache = await caches.open(CACHE); } catch (_) {}
  if (cache) {
    const hit = await cache.match(url);
    if (hit) return { buf: await hit.arrayBuffer(), cached: true };
  }
  const r = await fetch(url);
  if (!r.ok) throw new Error(`${label || url}: ${r.status} ${r.statusText}`);
  const total = +r.headers.get('content-length') || 0;
  let got = 0, parts = [];
  if (r.body && onProgress && total) {
    const rd = r.body.getReader();
    for (;;) {
      const { done, value } = await rd.read();
      if (done) break;
      parts.push(value); got += value.length;
      onProgress(Math.min(99, Math.round(99 * got / total)));
    }
  } else {
    parts = [new Uint8Array(await r.arrayBuffer())];
  }
  const buf = await new Blob(parts).arrayBuffer();
  if (cache) { try { await cache.put(url, new Response(buf.slice(0))); } catch (_) {} }
  return { buf, cached: false };
}
async function modelBytes(file, onProgress) {
  const { buf } = await cached(MODEL_BASE + file + '.gz', onProgress, file);
  return gunzip(buf);
}
// The relaxed-SIMD build where the browser validates it (same output, faster), else the plain one.
async function wasmBytes() {
  const relaxed = await cached(WASM_BASE + 'tinyasr-relaxed.wasm', null, 'tinyasr wasm').catch(() => null);
  if (relaxed && WebAssembly.validate(relaxed.buf)) return relaxed.buf;
  return (await cached(WASM_BASE + 'tinyasr.wasm', null, 'tinyasr wasm')).buf;
}

// ---- engine worker: TinyASR in WebAssembly, one Models per pack, one Session per recording ----
const WORKER_SRC = `
let x = null, MEM = null;
const mem = () => new Uint8Array(MEM.buffer);
function str(p) { if (!p) return null; const m = mem(); let e = p; while (m[e]) e++; return new TextDecoder().decode(m.slice(p, e)); }
const models = {};
function instantiate(buf) {
  const ex = new WebAssembly.Instance(new WebAssembly.Module(buf), { env: { now: () => performance.now() / 1000 } }).exports;
  x = ex; MEM = ex.memory;
}
function put(b) { const p = x.tinyasr_alloc(b.length); mem().set(b, p); return [p, b.length]; }
function cstr(s) { return put(new TextEncoder().encode(s + '\\0')); }
function free(a) { x.tinyasr_dealloc(a[0], a[1]); }
function withPcm(a, f) {
  const p = x.tinyasr_alloc(a.length * 4);
  new Float32Array(MEM.buffer, p, a.length).set(a);
  try { return f(p); } finally { x.tinyasr_dealloc(p, a.length * 4); }
}
let vad = null, S = 0, M = 0;
function load(file, buf) {
  if (models[file]) return 0;
  const t = performance.now();
  const a = put(new Uint8Array(buf)), v = put(vad), err = x.tinyasr_alloc(256);
  const m = x.tinyasr_load(a[0], a[1], v[0], v[1], err, 256);
  free(a); free(v);
  const e = str(err); x.tinyasr_dealloc(err, 256);
  if (!m) throw new Error(e || 'could not load ' + file);
  models[file] = m;
  return performance.now() - t;
}
function create(make, lang) {
  const l = cstr(lang || ''), err = x.tinyasr_alloc(512);
  mem()[err] = 0;
  const p = make(l[0], err, 512), e = str(err);
  free(l); x.tinyasr_dealloc(err, 512);
  if (!p) throw new Error(e || 'could not start recognition');
  return p;
}
function newSession(lang, beam) {
  return create((l, err, n) => x.tinyasr_session_new(M, l, x.tinyasr_clock(), beam, 0, err, n), lang);
}
function stop() {
  if (!S) return;
  postMessage({ type: 'events', ev: JSON.parse(str(x.tinyasr_session_finish(S))) });
  x.tinyasr_session_free(S); S = 0;
}
onmessage = ev => {
  const m = ev.data;
  try {
    if (m.type === 'init') {
      vad = new Uint8Array(m.vad);
      instantiate(m.wasm);
      postMessage({ type: 'ready' });
    } else if (m.type === 'model') {
      const ms = load(m.file, m.buf);
      postMessage({ type: 'loaded', file: m.file, ms });
    } else if (m.type === 'start') {
      stop();
      M = models[m.file];
      S = newSession(m.lang, m.beam);
      postMessage({ type: 'started', lang: m.lang });
    } else if (m.type === 'replay') {
      // the language was detected late: the old session is dropped without events and a new one
      // hears the audio recorded so far (nothing has been committed to the transcript yet)
      if (S) { x.tinyasr_session_free(S); S = 0; }
      M = models[m.file];
      S = newSession(m.lang, m.beam);
      const out = [];
      for (const c of m.chunks) out.push(...JSON.parse(str(withPcm(c, p => x.tinyasr_session_push(S, p, c.length)))));
      postMessage({ type: 'events', reset: true, ev: out, lang: m.lang });
    } else if (m.type === 'audio') {
      if (S) postMessage({ type: 'events', ev: JSON.parse(str(withPcm(m.x, p => x.tinyasr_session_push(S, p, m.x.length)))) });
    } else if (m.type === 'stop') {
      stop(); postMessage({ type: 'stopped' });
    } else if (m.type === 'file') {
      // one recording, full-context pass only (used by transcribeBuffer)
      stop();
      const totalSec = m.x.length / 16000, t = performance.now();
      const f = create((l, err, n) => x.tinyasr_file_new(models[m.file], l, m.beam, err, n), m.lang);
      const drain = () => {
        for (let r; (r = x.tinyasr_file_next(f));) {
          postMessage({ type: 'events', ev: [{ type: 'commit', words: JSON.parse(str(r)) }] });
          postMessage({ type: 'progress', done: totalSec > 0 ? Math.min(1, x.tinyasr_file_position(f) / totalSec) : 1 });
        }
      };
      for (let off = 0; off < m.x.length; off += 80000) {
        const ch = m.x.subarray(off, Math.min(off + 80000, m.x.length));
        withPcm(ch, p => x.tinyasr_file_push(f, p, ch.length));
        drain();
      }
      x.tinyasr_file_finish(f);
      drain();
      x.tinyasr_file_free(f);
      postMessage({ type: 'filedone', rtf: (performance.now() - t) / 1000 / totalSec, secs: totalSec });
    }
  } catch (err) { postMessage({ type: 'error', text: String((err && err.stack) || err) }); }
};
`;

// ---- tinylid worker: spoken language ID on the first seconds of speech ----
const LID_SRC = `
let ex = null, MEM = null, h = 0, n = 0;
const mem = () => new Uint8Array(MEM.buffer);
function str(p) { if (!p) return null; const m = mem(); let e = p; while (m[e]) e++; return new TextDecoder().decode(m.slice(p, e)); }
onmessage = ev => {
  const m = ev.data;
  try {
    if (m.type === 'init') {
      ex = new WebAssembly.Instance(new WebAssembly.Module(m.wasm), { env: { now: () => performance.now() / 1000 } }).exports;
      MEM = ex.memory;
      const b = new Uint8Array(m.model), p = ex.tinylid_alloc(b.length);
      mem().set(b, p);
      h = ex.tinylid_load(p, b.length); ex.tinylid_dealloc(p, b.length);
      n = ex.tinylid_num_languages(h);
      const langs = [];
      for (let i = 0; i < n; i++) langs.push(str(ex.tinylid_language(h, i)));
      postMessage({ type: 'ready', langs });
    } else if (m.type === 'predict') {
      const a = ex.tinylid_alloc(m.x.length * 4), o = ex.tinylid_alloc(n * 4);
      new Float32Array(MEM.buffer, a, m.x.length).set(m.x);
      const rc = ex.tinylid_predict(h, a, m.x.length, 16000, 0, o);
      const probs = new Float32Array(MEM.buffer, o, n).slice();
      ex.tinylid_dealloc(a, m.x.length * 4); ex.tinylid_dealloc(o, n * 4);
      postMessage({ type: 'probs', id: m.id, probs: rc === 0 ? probs : null });
    }
  } catch (err) { postMessage({ type: 'error', text: String((err && err.stack) || err) }); }
};
`;

// ---- main thread: state ----
let worker = null, lid = null, booting = null, lidBooting = null;
let lidLangs = null, lidSeq = 0, lastVerdict = null;
const lidWait = {};
let ready = false, listening = false, closing = false;
let lang = 'auto';              // 'auto' | 'en' | 'hi' (the app's listening-language setting)
let session = null;             // {lang: 'en'|'hi', file}
let cbs = {};
const packLoaded = {}, packLoading = {};
let mic = null;                 // {stream, ctx, node, src}
let micChunks = [];             // audio captured while the model or the language was still being decided
let micSamples = 0, lidStep = 0, lidBusy = false, lidDone = false;
// Some setups deliver silence until the browser's own input processing is on: open
// the mic raw (what the model was trained on) and reopen it processed once if silent.
let micRaw = true, micHeard = 0, micPeak = 0;
let noMic = false;              // test seam: the bench page feeds audio instead of the microphone

const known = () => Object.keys(PACKS);
const packFor = l => PACKS[l] || PACKS.en;

function engineWorker(src) {
  const url = URL.createObjectURL(new Blob([src], { type: 'text/javascript' }));
  const w = new Worker(url);
  w.addEventListener('message', () => URL.revokeObjectURL(url), { once: true });
  return w;
}

function boot() {
  booting ??= (async () => {
    const [wasm, vadGz] = await Promise.all([wasmBytes(), cached(MODEL_BASE + VAD.file + '.gz', null, VAD.file)]);
    const vad = await gunzip(vadGz.buf);
    worker = engineWorker(WORKER_SRC);
    const done = new Promise((res, rej) => {
      worker.onmessage = ev => {
        if (ev.data.type === 'ready') { ready = true; res(); }
        else if (ev.data.type === 'error') rej(new Error(ev.data.text));
      };
      worker.onerror = e => rej(new Error(e.message || 'engine worker failed'));
    });
    worker.postMessage({ type: 'init', wasm, vad }, [wasm, vad]);
    await done;
    worker.onmessage = onWorker;
    worker.onerror = e => { cbs.onError?.('Speech engine stopped: ' + (e.message || 'worker error')); };
  })();
  return booting;
}

function bootLid() {
  lidBooting ??= (async () => {
    const [wasm, model] = await Promise.all([wasmBytes(), modelBytes(LID.file, null)]);
    lid = engineWorker(LID_SRC);
    await new Promise((res, rej) => {
      lid.onmessage = ev => {
        const m = ev.data;
        if (m.type === 'ready') { lidLangs = m.langs; res(); }
        else if (m.type === 'error') rej(new Error(m.text));
      };
      lid.onerror = e => rej(new Error(e.message || 'language worker failed'));
      // post inside the promise: waiting for 'ready' before sending init deadlocks the worker
      lid.postMessage({ type: 'init', wasm, model }, [wasm, model]);
    });
    lid.onmessage = ev => {
      const m = ev.data;
      if (m.type === 'probs') { lidWait[m.id]?.(m.probs); delete lidWait[m.id]; }
      else if (m.type === 'error') { for (const k in lidWait) lidWait[k](null); }
    };
  })().catch(err => { lid = null; console.warn('voino tinyasr: language ID unavailable', err); });
  return lidBooting;
}

function getPack(p, onProgress) {
  if (packLoaded[p.file]) return Promise.resolve();
  packLoading[p.file] ??= (async () => {
    const buf = await modelBytes(p.file, onProgress);
    await new Promise((res, rej) => {
      const once = ev => {
        if (ev.data.type === 'loaded') { worker.removeEventListener('message', once); res(); }
        else if (ev.data.type === 'error') { worker.removeEventListener('message', once); rej(new Error(ev.data.text)); }
      };
      worker.addEventListener('message', once);
      worker.postMessage({ type: 'model', file: p.file, buf }, [buf]);
    });
    packLoaded[p.file] = true;
  })().finally(() => { delete packLoading[p.file]; });
  return packLoading[p.file];
}

// words -> text (a word with join:true is stuck to the one before it, e.g. Khmer syllables)
const wordsText = ws => (ws || []).map((w, i) => (i && !w.join ? ' ' : '') + w.text).join('');

function onWorker(ev) {
  const m = ev.data;
  if (m.type === 'error') { cbs.onError?.('Speech engine error: ' + m.text); return; }
  if (m.type !== 'events') return;
  for (const e of m.ev || []) {
    if (e.type === 'commit') {
      const t = wordsText(e.words);
      if (t) cbs.onText?.(t);
    } else if (e.type === 'replace') {
      // only with tinypar (not loaded here): the session's text as whole paragraphs
      const t = wordsText(e.words);
      if (t) cbs.onText?.(t);
    } else if (e.type === 'partial') {
      const t = wordsText(e.open) + (e.tail && e.tail.length ? ' ' + wordsText(e.tail) : '');
      cbs.onPartial?.(t.trim());
    }
  }
}

// ---- microphone: the device's own rate, resampled to 16 kHz in the audio thread ----
const MIC_PROC = `class P extends AudioWorkletProcessor{constructor(){super();this.r=sampleRate/16000;this.t=0;this.p=0;this.q=0;this.o=[]}
process(i){const c=i[0][0];if(!c)return true;const r=this.r,n=c.length,x=new Float32Array(n);
for(let j=0;j<n;j++){const a=j>0?c[j-1]:this.p,b=c[j],d=j+1<n?c[j+1]:c[j];x[j]=r>=2?(a+b+d)/3:b}
let t=this.t;while(t<n-1){const k=Math.floor(t),f=t-k,a=k<0?this.q:x[k];this.o.push(a+(x[k+1]-a)*f);t+=r}
this.t=t-n;this.p=c[n-1];this.q=x[n-1];
if(this.o.length>=640){const o=Float32Array.from(this.o);this.o=[];this.port.postMessage(o,[o.buffer])}return true}}
registerProcessor("p",P)`;

async function openMic(raw) {
  const stream = await navigator.mediaDevices.getUserMedia({
    audio: raw ? { echoCancellation: false, noiseSuppression: false, autoGainControl: false } : true,
  });
  const ctx = new AudioContext();
  await ctx.audioWorklet.addModule(URL.createObjectURL(new Blob([MIC_PROC], { type: 'text/javascript' })));
  const src = ctx.createMediaStreamSource(stream), node = new AudioWorkletNode(ctx, 'p');
  node.port.onmessage = ev => onAudio(ev.data);
  src.connect(node);
  if (ctx.state === 'suspended') await ctx.resume();
  return { stream, ctx, src, node };
}
function closeMic(m) {
  try { m.node.port.onmessage = null; m.stream.getTracks().forEach(t => t.stop()); m.ctx.close(); } catch (_) {}
}

function onAudio(x) {
  if (!listening) return;
  for (const v of x) micPeak = Math.max(micPeak, Math.abs(v));
  micHeard += x.length;
  if (micRaw && micHeard >= 2 * RATE && micPeak < 0.001) {
    micRaw = false; micHeard = 0;
    const old = mic;
    openMic(false).then(m => { if (listening) mic = m; else closeMic(m); if (old) closeMic(old); })
      .catch(err => cbs.onError?.('Microphone: ' + err.message));
    return;
  }
  if (!session) {                       // still deciding the language, or the model is downloading
    micChunks.push(x); micSamples += x.length;
    if (lang === 'auto' && !lidDone) autoStep();
    return;
  }
  worker.postMessage({ type: 'audio', x }, [x.buffer]);
}

// ---- spoken language ID on the first seconds of speech ----
function speechOnly(a) {
  const hop = 480, nf = Math.floor(a.length / hop);
  if (!nf) return a.subarray(0, 0);
  const db = new Float32Array(nf);
  for (let f = 0; f < nf; f++) {
    let e = 0;
    for (let i = f * hop; i < (f + 1) * hop; i++) e += a[i] * a[i];
    db[f] = 10 * Math.log10(e / hop + 1e-12);
  }
  const floor = [...db].sort((x, y) => x - y)[Math.floor(nf * 0.1)];
  const thr = Math.max(floor + 12, -55), pad = Math.round(0.2 / 0.03);
  const keep = new Uint8Array(nf);
  for (let f = 0; f < nf; f++) if (db[f] > thr) for (let g = Math.max(0, f - pad); g <= Math.min(nf - 1, f + pad); g++) keep[g] = 1;
  const out = new Float32Array(keep.reduce((s, k) => s + k, 0) * hop);
  let o = 0;
  for (let f = 0; f < nf; f++) if (keep[f]) { out.set(a.subarray(f * hop, (f + 1) * hop), o); o += hop; }
  return out;
}
function detect(x) {
  if (!lid || !lidLangs) return Promise.resolve(null);
  const id = ++lidSeq;
  return new Promise(res => {
    lidWait[id] = probs => {
      if (!probs) return res(null);
      const top = [...probs].map((p, i) => ({ lang: lidLangs[i], p })).sort((a, b) => b.p - a.p).slice(0, 5);
      res({ lang: top[0].lang, p: top[0].p, top });
    };
    lid.postMessage({ type: 'predict', id, x }, [x.buffer]);
  });
}
function audioSoFar() {
  const n = micSamples, x = new Float32Array(n);
  let k = 0;
  for (const c of micChunks) { x.set(c, k); k += c.length; }
  return x;
}
// One check at a time, at 1, 2 and 5 s of speech (pauses do not count). The first
// confident answer decides; after the last checkpoint the likeliest language wins.
async function autoStep() {
  if (lidBusy || lidDone || lidStep >= LID_AT.length || !listening) return;
  const [sec, minP] = LID_AT[lidStep];
  if (micSamples < sec * RATE) return;
  lidBusy = true;
  try {
    const x = audioSoFar(), sp = speechOnly(x);
    if (sp.length < sec * RATE) { return; }
    const r = await detect(sp.slice(0, sec * RATE));
    if (!r) { lidDone = true; return; }              // tinylid unavailable: keep the app's own choice
    lidStep++;
    const wanted = r.top.filter(t => t.lang in PACKS);
    const best = wanted[0];
    lastVerdict = best || null;
    if (best && best.p >= minP) { lidDone = true; return startSession(best.lang, true); }
    if (lidStep >= LID_AT.length) {
      lidDone = true;
      const pick = best && best.p >= LID_MOVE ? best.lang : 'en';
      return startSession(pick, true);
    }
  } finally { lidBusy = false; }
}

// ---- session control ----
async function startSession(l, replay) {
  const p = packFor(l);
  if (!packLoaded[p.file]) cbs.onStatus?.(`Downloading the ${p.name} speech model (${p.mb} MB, first time only)…`);
  await getPack(p, pct => cbs.onProgress?.(pct));
  if (!listening) return;
  const chunks = replay ? micChunks.slice() : [];
  micChunks = [];
  worker.postMessage({ type: 'replay', file: p.file, lang: p.code, beam: BEAM, chunks }, chunks.map(c => c.buffer));
  session = { lang: l, file: p.file };
  cbs.onProgress?.(100);
  cbs.onStatus?.(`Listening on-device (${p.name}).`);
}

async function start(onText, onProgress, onError, onPartial, onStats, onRecover, onStatus) {
  if (listening) await stop();
  cbs = { onText, onProgress, onError, onPartial, onStatus };
  listening = true;
  micChunks = []; micSamples = 0; lidStep = 0; lidBusy = false; lidDone = false; session = null;
  micRaw = true; micHeard = 0; micPeak = 0;
  try {
    cbs.onStatus?.('Starting the on-device engine…');
    if (!noMic) mic = await openMic(true);
    await boot();
    if (lang === 'auto') {
      await bootLid();
      if (lid) cbs.onStatus?.('Listening: picking English or Hindi from your first words…');
      else await startSession('en', true);
    } else {
      await startSession(lang, true);
    }
  } catch (err) {
    listening = false;
    if (mic) { closeMic(mic); mic = null; }
    cbs.onError?.(String((err && err.message) || err));
    throw err;          // Dart falls back to Whisper tiny when this rejects
  }
}

function stop() {
  if (!listening) return Promise.resolve();
  // Stopped before the language was decided (a short first sentence): pick the
  // likeliest language and transcribe what was heard, rather than losing it.
  const pending = (!session && micChunks.length)
    ? startSession(lastVerdict && lastVerdict.p >= LID_MOVE ? lastVerdict.lang : 'en', true)
    : Promise.resolve();
  return pending.then(() => {
  listening = false;
  if (mic) { closeMic(mic); mic = null; }
  if (!session) { cbs = {}; return; }
  const done = new Promise(res => {
    const once = ev => {
      if (ev.data && ev.data.type === 'stopped') { worker.removeEventListener('message', once); res(); }
    };
    worker.addEventListener('message', once);
    setTimeout(res, 15000);   // a wedged finish must not freeze Stop
    worker.postMessage({ type: 'stop' });
  });
  return done.then(() => { session = null; cbs = {}; });
  });
}

function setLanguage(choice) {
  const map = { auto: 'auto', en: 'en', hi: 'hi', en_IN: 'en', hi_IN: 'hi', en_US: 'en' };
  const next = map[choice] || 'auto';
  if (next !== lang && !listening) { lang = next; lidDone = false; lidStep = 0; }
  else if (next !== lang && listening) { /* applies to the next session */ lang = next; }
  return lang;
}

// Full-context transcription of one buffer (16 kHz mono float32). Not used by the
// live path; it is the reference this engine is measured against, and a place for
// "import a recording" later.
async function transcribeBuffer(pcm, l, onProgress) {
  await boot();
  const p = packFor(l || 'en');
  await getPack(p, pct => onProgress?.(pct));
  const res = await new Promise((resolve, reject) => {
    let text = '';
    const onMsg = ev => {
      const m = ev.data;
      if (m.type === 'events') {
        for (const e of m.ev || []) if (e.type === 'commit') text += (text ? ' ' : '') + wordsText(e.words);
      } else if (m.type === 'progress') onProgress?.(100 + Math.round(m.done * 0));
      else if (m.type === 'filedone') { worker.removeEventListener('message', onMsg); resolve({ text, rtf: m.rtf }); }
      else if (m.type === 'error') { worker.removeEventListener('message', onMsg); reject(new Error(m.text)); }
    };
    worker.addEventListener('message', onMsg);
    worker.postMessage({ type: 'file', file: p.file, lang: p.code, beam: BEAM, x: pcm }, [pcm.buffer]);
  });
  return res;
}

globalThis.voinoTinyAsr = {
  version: VERSION,
  supported,
  start,
  stop,
  setLanguage,
  language: () => session?.lang || (lang === 'auto' ? 'auto' : lang),
  variant: () => 'tinyasr',
  packs: () => known().map(k => ({ lang: k, ...PACKS[k] })),
  transcribeBuffer,
  // test seams for the bench page: feed audio without a microphone, and report state
  _setNoMic: on => { noMic = !!on; },
  _push: x => onAudio(x),
  _state: () => ({ ready, listening, lang, session, packLoaded: Object.keys(packLoaded) }),
};
