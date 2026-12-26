// Writes down speech on the graphics chip of this computer, for voice.js, away from the page's own thread: Cohere Transcribe 2 Nano, run by ONNX Runtime.
// Neither is a part of the page. Each file is loaded once, from where voice.js says, and kept only if its bytes have the sum that stands there.
import {KEEP, RATE, files} from './voice.js';
const HOP = 160, WINDOW = 400, SIZE = 512, BINS = SIZE / 2 + 1, MELS = 128;
const BEGIN = 13764, END = 3, WORDS_MOST = 512, HEADS = 4, HEAD = 128;

/** The bytes of `one`, from what is kept here or else from the network, for which `told(count)` hears how many more came. */
async function bytes({url, size, sum}, cache, told) {
  const {host} = new URL(url), kept = await cache.match(url), other = () => new Error(`${host} sent another file than the one that is known here`);
  const answer = kept ?? await fetch(url, {referrerPolicy: 'no-referrer', credentials: 'omit'}).catch(() => { throw new Error(`${host} was not reached`); });
  if (!answer.ok) throw new Error(`${host} answered ${answer.status}`);
  const all = new Uint8Array(size), reader = answer.body.getReader();
  let at = 0;
  for (let part; !(part = await reader.read()).done; at += part.value.length) {
    if (at + part.value.length > size) throw other();
    all.set(part.value, at); if (!kept) told(part.value.length);
  }
  const hash = [...new Uint8Array(await crypto.subtle.digest('SHA-256', all))].map(byte => byte.toString(16).padStart(2, '0')).join('');
  if (hash !== sum) { await cache.delete(url); throw other(); }
  // Where there is no room to keep it, it serves this once.
  if (!kept) await cache.put(url, new Response(all)).catch(() => {});
  return all;
}

/** The weights by which each of MELS bands hears the BINS tones, by Slaney's scale: `{from, weights}`. */
const bands = (() => {
  const step = 200 / 3, knee = 1000 / step, log = Math.log(6.4) / 27, mel = 8000, top = knee + Math.log(mel / 1000) / log;
  const hertz = mels => mels < knee ? mels * step : 1000 * Math.exp(log * (mels - knee));
  const edges = Array.from({length: MELS + 2}, (_, i) => hertz(top * i / (MELS + 1)));
  return Array.from({length: MELS}, (_, i) => {
    const [low, mid, high] = edges.slice(i, i + 3), all = Array.from({length: BINS}, (_, k) => Math.max(0, Math.min((k * RATE / SIZE - low) / (mid - low), (high - k * RATE / SIZE) / (high - mid))) * 2 / (high - low));
    const from = all.findIndex(one => one > 0);
    return from < 0 ? {from: 0, weights: []} : {from, weights: all.slice(from, all.findLastIndex(one => one > 0) + 1)};
  });
})();
const turns = Array.from({length: SIZE / 2}, (_, i) => [Math.cos(2 * Math.PI * i / SIZE), -Math.sin(2 * Math.PI * i / SIZE)]);
/** The Fourier transform of `re` and `im`, in place. */
function transform(re, im) {
  for (let i = 1, j = 0; i < SIZE; i++) {
    let bit = SIZE >> 1;
    for (; j & bit; bit >>= 1) j ^= bit;
    j ^= bit;
    if (i < j) { [re[i], re[j]] = [re[j], re[i]]; [im[i], im[j]] = [im[j], im[i]]; }
  }
  for (let half = 1; half < SIZE; half *= 2) for (let start = 0; start < SIZE; start += 2 * half) for (let k = 0; k < half; k++) {
    const [c, s] = turns[k * SIZE / half / 2], a = start + k, b = a + half, x = re[b] * c - im[b] * s, y = re[b] * s + im[b] * c;
    re[b] = re[a] - x; im[b] = im[a] - y; re[a] += x; im[a] += y;
  }
}
/** How loud each band is in each hundredth of a second of `sound`, as the model was taught to hear it. */
function heard(sound) {
  const count = Math.floor(sound.length / HOP), all = new Float32Array(count * MELS), re = new Float64Array(SIZE), im = new Float64Array(SIZE), power = new Float64Array(BINS);
  for (let f = 0; f < count; f++) {
    re.fill(0); im.fill(0);
    for (let k = 0; k < WINDOW; k++) {
      const at = f * HOP - WINDOW / 2 + k;
      if (at >= 0 && at < sound.length) re[(SIZE - WINDOW) / 2 + k] = (sound[at] - (at ? 0.97 * sound[at - 1] : 0)) * (0.5 - 0.5 * Math.cos(2 * Math.PI * k / (WINDOW - 1)));
    }
    transform(re, im);
    for (let k = 0; k < BINS; k++) power[k] = re[k] ** 2 + im[k] ** 2;
    bands.forEach(({from, weights}, band) => { all[f * MELS + band] = Math.log(weights.reduce((sum, one, k) => sum + one * power[from + k], 2 ** -24)); });
  }
  for (let band = 0; band < MELS; band++) {
    let mean = 0, spread = 0;
    for (let f = 0; f < count; f++) mean += all[f * MELS + band] / count;
    for (let f = 0; f < count; f++) spread += (all[f * MELS + band] - mean) ** 2;
    const scale = 1 / (Math.sqrt(spread / (count - 1)) + 1e-5);
    for (let f = 0; f < count; f++) all[f * MELS + band] = (all[f * MELS + band] - mean) * scale;
  }
  return {all, count};
}

/** Loads all that is not kept yet, and makes `read(sound)` of it, which gives the words. */
async function open(told) {
  const all = await files();
  if (!all) throw new Error('this browser gives no graphics chip');
  const named = Object.entries(all), cache = await caches.open(KEEP), whole = named.reduce((sum, [, {size}]) => sum + size, 0), got = {};
  for (const old of await cache.keys()) if (!named.some(([, {url}]) => url === old.url)) await cache.delete(old);
  let came = 0;
  for (const [name, one] of named) got[name] = await bytes(one, cache, count => { came += count; told(came / whole); });
  // The sum above is what makes this script one of the page's own.
  const script = URL.createObjectURL(new Blob([got.runtime], {type: 'text/javascript'}));
  const ort = await import(script), tokens = JSON.parse(new TextDecoder().decode(got.tokens)), special = new Set(tokens.special);
  URL.revokeObjectURL(script);
  Object.assign(ort.env.wasm, {wasmBinary: got.wasm.buffer, numThreads: 1});
  const layers = [0, 1, 2, 3], caches_of = way => layers.flatMap(i => [`${way}_k_${i}`, `${way}_v_${i}`]);
  // What one run gives the next stays on the chip.
  const session = (name, stays) => ort.InferenceSession.create(got[name], {
    executionProviders: ['webgpu'], logSeverityLevel: 3, preferredOutputLocation: Object.fromEntries(stays.map(one => [one, 'gpu-buffer'])),
    externalData: [{path: all[name + '_data'].url.split('/').pop(), data: got[name + '_data']}],
  });
  const encoder = await session('encoder', ['cross_k', 'cross_v']);
  const decoder = await session('decoder', caches_of('present'));
  // What lies on the chip now is not held here as well.
  for (const name in got) delete got[name];
  const prompt = [BEGIN, ...['<|startofcontext|>', '<|startoftranscript|>', '<|pnc|>', '<|verbatim|>'].map(name => tokens.ids[name])];
  const text = ids => {
    const bytes = ids.filter(id => !special.has(id)).flatMap(id => { const piece = tokens.vocab[id], byte = /^<0x(..)>$/.exec(piece); return byte ? [parseInt(byte[1], 16)] : [...new TextEncoder().encode(piece.replaceAll('\u2581', ' '))]; });
    return new TextDecoder().decode(new Uint8Array(bytes)).trim();
  };
  return async (sound, language) => {
    const {all, count} = heard(sound), out = [], asked = [...prompt, tokens.ids[`<|${language}|>`]];
    const {cross_k, cross_v} = await encoder.run({features: new ort.Tensor('float32', all, [1, count, MELS])}, ['cross_k', 'cross_v']);
    let held = Object.fromEntries(caches_of('past').map(name => [name, new ort.Tensor('float32', new Float32Array(0), [1, HEADS, 0, HEAD])]));
    const frees = () => { for (const one of Object.values(held)) one.dispose(); };
    // No one says more words than this in a second: a model that goes on is saying one thing over and over.
    const most = Math.min(WORDS_MOST - asked.length, 10 + Math.ceil(count / 100 * 25));
    try {
      for (let ids = asked, past = 0; out.length < most;) {
        past += ids.length;
        const {logits, ...next} = await decoder.run({
          input_ids: new ort.Tensor('int64', BigInt64Array.from(ids, BigInt), [1, ids.length]), cross_k, cross_v, ...held,
          seqlens_k: new ort.Tensor('int32', Int32Array.of(past - 1), [1]), total_seq_len: new ort.Tensor('int32', Int32Array.of(past), []),
        });
        frees(); held = Object.fromEntries(Object.entries(next).map(([name, one]) => [name.replace('present', 'past'), one]));
        const best = logits.data.reduce((best, one, i, all) => one > all[best] ? i : best, 0);
        if (best === END) break;
        out.push(best); ids = [best];
      }
    } finally { frees(); cross_k.dispose(); cross_v.dispose(); }
    return text(out);
  };
}

let reads, turn = Promise.resolve();
// One at a time, as the chip has one place for what is read.
self.onmessage = ({data: {id, sound, language}}) => { turn = turn.then(async () => {
  try {
    reads ??= open(part => postMessage({part}));
    const read = await reads;
    postMessage({id, words: sound ? await read(sound, language) : ''});
  } catch (error) { postMessage({id, error: error.message}); }
}); };
