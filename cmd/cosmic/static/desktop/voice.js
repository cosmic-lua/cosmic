// Speech written down on this computer while it is said, so that the sound goes to no company: what hears is voice-worker.js, on the graphics chip.
// Its model is no part of the page: it is loaded when the person says so, and the browser keeps it.
export const KEEP = 'voice';
const RUNTIME = 'https://cdn.jsdelivr.net/npm/onnxruntime-web@1.31.1/dist/', MODEL = 'https://huggingface.co/rjwittams/cohere-transcribe-2-nano-onnx-q4/resolve/9cc0018099d977756fb517f2f03c118a7661b661/',
  TOKENS = 'https://raw.githubusercontent.com/rjwittams/earshot/1bbe47eaa50618d6bcc0599a164a4c35a00ba17f/app/assets/tokenizer.json';
const file = (url, size, sum) => ({url, size, sum});
const FILES = {
  runtime: file(RUNTIME + 'ort.webgpu.bundle.min.mjs', 122_491, 'c90275ffcd0e74e8929f527840ce9339399bfd45f11a74887e4b81a893907b70'),
  wasm: file(RUNTIME + 'ort-wasm-simd-threaded.asyncify.wasm', 28_747_738, 'ca319e9539cd0f1e291cf56074760121eaf39650f5dbf84b6e52c07f4b2944ec'),
  tokens: file(TOKENS, 174_739, '7f70ce599e9f1d768ad1bc2fade074711718893584993d1e947ac4417694d3e9'),
  decoder: file(MODEL + 'decoder.onnx', 36_711, 'f08f34ae80458cd74e5a5eae16947b8eeb0f3a569c5df50ce80955e72d35748e'),
  decoder_data: file(MODEL + 'decoder.onnx.data', 54_906_880, '2de24f541f534126dbda64d8d4eb2aa6dac2bcd8f210143736a7383e36d5405e'),
};
/** What turns sound into what the decoder reads: with numbers of 16 bits, or of 32 for a chip that has none of those. */
const ENCODERS = {
  half: {encoder: file(MODEL + 'encoder-fp16.onnx', 728_663, '6cedf12c12bf5105f14f8ce2c8147cb3b3ea50bd3279c280c15daea279fe8a70'), encoder_data: file(MODEL + 'encoder-fp16.onnx.data', 213_176_832, 'cf98a431871280f6ebd481d92f6f43577186950a5318e548567c0dea9f36152b')},
  full: {encoder: file(MODEL + 'encoder.onnx', 863_923, '54c4b2730e5ab9d4aa07fe8fe5f2c12d6119be672cfe2fab8a3dab5e4caff162'), encoder_data: file(MODEL + 'encoder.onnx.data', 237_529_088, 'e16816f27c11cfb0eb1f18ea5b74cf679a46cbea73710607368637e0b7ef63ff')},
};
export const RATE = 16_000;
/** How much new sound is read again with what came before it, how much of its time the chip reads at most, how long a piece grows before it is cut
 *  where it is quietest, how long one may speak, and when an engine that no one uses gives its memory back. */
const STEP = 0.3 * RATE, SHARE = 0.6, PIECE = 12 * RATE, MOST = 150 * RATE, REST_MS = 300_000;

/** The files for this computer, by what they are to voice-worker.js, or null where its browser gives no graphics chip. */
export async function files() {
  const adapter = await navigator.gpu?.requestAdapter().catch(() => null);
  // One that is played by the processor is far too slow.
  if (!adapter || adapter.info?.isFallbackAdapter) return null;
  return {...FILES, ...adapter.features.has('shader-f16') ? ENCODERS.half : ENCODERS.full};
}
/** How many bytes are to be loaded before it hears: 0 where all are here, and null where this computer cannot. */
export async function missing() {
  // What the disk has no room for serves until the engine rests.
  if (engine?.ready) return 0;
  const all = self.caches && self.AudioWorkletNode && navigator.mediaDevices ? await files() : null;
  if (!all) return null;
  const cache = await caches.open(KEEP), left = await Promise.all(Object.values(all).map(async ({url, size}) => await cache.match(url) ? 0 : size));
  return left.reduce((sum, size) => sum + size, 0);
}

/** The worker with the model, while one runs: `asks` holds who waits for an answer. */
let engine = null, count = 0, resting;
const told = new Set();
/** The words in `sound`, or with none '' once the model is there. */
function read(sound) {
  clearTimeout(resting);
  if (!engine) {
    const mine = engine = {worker: new Worker(new URL('voice-worker.js', import.meta.url), {type: 'module'}), asks: new Map()};
    // One that failed is not asked again: the next press starts another.
    mine.ends = why => { mine.worker.terminate(); if (engine === mine) engine = null; for (const {fail} of mine.asks.values()) fail(new Error(why)); mine.asks.clear(); };
    mine.worker.onerror = event => mine.ends(event.message ?? 'its program did not load');
    mine.worker.onmessage = ({data: {part, id, words, error}}) => {
      if (part != null) { for (const one of told) one(part); return; }
      if (error != null) return mine.ends(error);
      mine.ready = true; mine.asks.get(id)?.done(words); mine.asks.delete(id);
      clearTimeout(resting); if (!mine.asks.size) resting = setTimeout(() => mine.ends('it rests'), REST_MS);
    };
  }
  const id = ++count, {worker, asks} = engine;
  return new Promise((done, fail) => { asks.set(id, {done, fail}); worker.postMessage({id, sound}); });
}
/** Loads what is missing; `tells(part)` hears how much of it is here, of 1. */
export async function load(tells) { told.add(tells); try { await read(); } finally { told.delete(tells); } }

/** Where `sound` is cut in two: at its quietest tenth of a second, in its second half but not at the end, which may be the middle of a word. */
function quietest(sound) {
  const wide = RATE / 10;
  let best = Infinity, cut = sound.length >> 1;
  for (let at = cut; at + wide < sound.length - RATE; at += wide / 2) {
    let loud = 0;
    for (let i = at; i < at + wide; i++) loud += sound[i] ** 2;
    if (loud < best) { best = loud; cut = at + wide / 2; }
  }
  return cut;
}

/** What hears on this computer, with the parts of a browser's SpeechRecognition that hear.js uses. */
export class Recognition {
  static by = 'This computer';
  static missing = missing;
  /** How long the last words may take: the model may have to be made ready first. */
  static last = 60_000;
  start() {
    this.sound = new Float32Array(MOST); this.size = 0;
    // The model is made ready while the first words are said. Without it there is nothing to wait for.
    Promise.race([this.runs(), read().then(() => new Promise(() => {}))])
      .catch(error => { if (!this.over) this.onerror({error: error.name === 'NotAllowedError' ? 'not-allowed' : error.message}); })
      .finally(() => { const {over} = this; this.over = true; this.ends(); if (!over) this.onend(); });
  }
  // The end of the last word is on its way still.
  stop() { setTimeout(() => this.ends(), 150); }
  abort() { this.over = true; this.ends(); }
  ends() { this.stopped = true; this.leaves(); this.wakes?.(); }
  /** Ends the engine, which did not answer: the next press starts another. */
  static resets() { engine?.ends('it did not answer'); }
  leaves() { for (const track of this.stream?.getTracks() ?? []) track.stop(); this.context?.close().catch(() => {}); this.stream = this.context = null; }
  async runs() {
    this.stream = await navigator.mediaDevices.getUserMedia({audio: {channelCount: 1}});
    if (this.stopped) return this.leaves();
    // One that is unplugged.
    for (const track of this.stream.getTracks()) track.onended = () => this.ends();
    const context = this.context = new AudioContext({sampleRate: RATE});
    try { await context.audioWorklet.addModule(new URL('voice-ear.js', import.meta.url)); } catch (error) { if (!this.stopped) throw error; }
    if (this.stopped) return;
    const ear = new AudioWorkletNode(context, 'ear', {numberOfOutputs: 0});
    ear.port.onmessage = ({data}) => { if (this.stopped) return; const room = data.subarray(0, MOST - this.size); this.sound.set(room, this.size); this.size += room.length; if (this.size === MOST) this.ends(); this.wakes?.(); };
    context.createMediaStreamSource(this.stream).connect(ear);
    const heard = [], shows = last => { if (!this.over) this.onresult({results: [...heard, last].filter(Boolean).map(transcript => [{transcript}])}); };
    let from = 0, seen = 0;
    const more = enough => new Promise(done => { const looks = () => { if (this.stopped || enough()) { this.wakes = null; done(); } }; this.wakes = looks; looks(); });
    while (!this.over) {
      await more(() => this.size - seen >= STEP);
      if (this.over) return;
      const last = this.stopped, piece = this.sound.subarray(from, seen = this.size), began = performance.now();
      if (piece.length > PIECE) { const cut = quietest(piece.subarray(0, PIECE)); heard.push(await words(piece.slice(0, cut))); from += cut; seen = from; continue; }
      const got = await words(piece.slice());
      // The model ends what it reads with a full stop, also where the person has not ended.
      shows(last ? got : got.replace(/[.,。]+$/, ''));
      if (last) return;
      const until = performance.now() + (performance.now() - began) * (1 / SHARE - 1), timer = setTimeout(() => this.wakes?.(), until - performance.now());
      await more(() => performance.now() >= until);
      clearTimeout(timer);
    }
  }
}
/** The words in `sound`: none where it is too short to hold one, or silent. */
const words = sound => sound.length < RATE / 4 || sound.every(one => Math.abs(one) < 0.002) ? '' : read(sound);
