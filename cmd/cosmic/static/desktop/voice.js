// Writes down what a person says in the tab itself, for one who has no key of a company that hears: the sound goes nowhere.
// The engine (desktop/voice) and its model are no part of the page: they are loaded when a person says so, and kept.
const FILES = [
  {url: 'https://use.cosmic.as/voice/d09db0e805.wasm', size: 1_047_487, sum: 'd09db0e8057d54d7c9b8ebc37b511c784084f078be6b090f6f24370d0f5e56b8'},
  // Moonshine base for English, of the MIT licence.
  {url: 'https://huggingface.co/handy-computer/moonshine-base-gguf/resolve/124f8cf8d3c1c56ad0f6ebc44aaafc0622e62d97/moonshine-base-Q8_0.gguf', size: 77_476_480, sum: '7f0027dfd857d310b63a85ef57cadf183da712cc374f85a648f8bc18aaa2efc8'},
];
export const KEEP = 'voice', MB = Math.ceil(FILES.reduce((all, {size}) => all + size, 0) / 1e6);

/** Whether all that it needs is kept here. */
export async function ready() {
  const cache = await caches.open(KEEP);
  return (await Promise.all(FILES.map(({url}) => cache.match(url)))).every(Boolean);
}

/** The words in `sound`, a recording of the browser's, or '' where there are none. `told(part)` hears how much is loaded, of 1. */
export async function hear(sound, told) {
  const pcm = (await new OfflineAudioContext(1, 1, 16_000).decodeAudioData(sound.buffer)).getChannelData(0);
  // A worker for each: the memory of the model is not held between them.
  const worker = new Worker(new URL('voice-worker.js', import.meta.url), {type: 'module'});
  try {
    return await new Promise((done, fail) => {
      worker.onerror = event => fail(new Error(`The engine that hears did not run: ${event.message}`));
      worker.onmessage = ({data}) => { if (data.part != null) told(data.part); else if (data.error) fail(new Error(data.error)); else done(data.words); };
      worker.postMessage({pcm, files: FILES, keep: KEEP});
    });
  } finally { worker.terminate(); }
}
