// Runs the engine of voice.js, away from the page's own thread.
const say = message => self.postMessage(message);

/** The bytes of `file`, checked against its sum, from `cache` or else from where it lies, for which `told(count)` hears what came. */
async function load({url, size, sum}, cache, told) {
  const kept = await cache.match(url), host = new URL(url).host, other = () => new Error(`${host} sent another file than the one that is known here`);
  const answer = kept ?? await fetch(url, {referrerPolicy: 'no-referrer', credentials: 'omit'}).catch(() => { throw new Error(`${host} was not reached`); });
  if (!answer.ok) throw new Error(`${host} answered ${answer.status}`);
  const bytes = new Uint8Array(size), reader = answer.body.getReader();
  let at = 0;
  for (let part; !(part = await reader.read()).done;) {
    if (at + part.value.length > size) throw other();
    bytes.set(part.value, at); at += part.value.length;
    if (!kept) told(at);
  }
  const hash = [...new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))].map(byte => byte.toString(16).padStart(2, '0')).join('');
  if (hash !== sum) { await cache.delete(url); throw other(); }
  // Where there is no room to keep it, it serves this once.
  if (!kept) await cache.put(url, new Response(bytes)).catch(() => {});
  return bytes;
}

self.onmessage = async ({data: {pcm, files, keep}}) => {
  try {
    const cache = await caches.open(keep), [engine, model] = files, all = engine.size + model.size;
    for (const old of await cache.keys()) if (!files.some(({url}) => url === old.url)) await cache.delete(old);
    // First, as a browser that cannot run it need not load the model.
    const module = await WebAssembly.compile(await load(engine, cache, count => say({part: count / all})));
    let x;
    const at = () => new DataView(x.memory.buffer);
    // All that the engine asks of a system: a clock, an empty environment, and somewhere to complain.
    const wasi = {
      clock_time_get: (_clock, _precision, to) => { at().setBigUint64(to, BigInt(Math.round(performance.now() * 1e6)), true); return 0; },
      environ_sizes_get: (count, size) => { at().setUint32(count, 0, true); at().setUint32(size, 0, true); return 0; }, environ_get: () => 0,
      fd_write: (_fd, list, count, to) => { let all = 0; for (let i = 0; i < count; i++) all += at().getUint32(list + i * 8 + 4, true); at().setUint32(to, all, true); return 0; },
      fd_close: () => 8, fd_fdstat_get: () => 8, fd_seek: () => 8, sched_yield: () => 0, proc_exit: status => { throw new Error(`it ended with ${status}`); },
    };
    x = (await WebAssembly.instantiate(module, {wasi_snapshot_preview1: wasi})).exports;
    x._initialize();
    const put = array => {
      const to = x.room(array.byteLength);
      if (!to) throw new Error('no memory is left');
      new Uint8Array(x.memory.buffer).set(new Uint8Array(array.buffer, array.byteOffset, array.byteLength), to);
      return to;
    };
    if (!x.load(put(await load(model, cache, count => say({part: (engine.size + count) / all}))), model.size)) throw new Error('its model does not load');
    const words = x.hear(put(pcm), pcm.length);
    if (!words) throw new Error('it failed at this sound');
    const held = new Uint8Array(x.memory.buffer);
    say({words: new TextDecoder().decode(held.subarray(words, held.indexOf(0, words))).trim()});
  } catch (error) { say({error: `The engine that hears did not run: ${error.message}`}); }
};
