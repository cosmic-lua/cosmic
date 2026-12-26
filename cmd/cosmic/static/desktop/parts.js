// The program of the page: cosmic, as its core and its database, which comes in parts. What a start reads comes
// first and the rest behind it. A program that reads a part before it has come fetches it itself (host.mjs).
const AT_ONCE = 3, PART_MOST_MS = 60_000, CORE_MOST_MS = 240_000, AGAIN_MS = 5000, AGAIN_MOST_MS = 60_000;
/** The version of this page, which names its folder where the page is published, or "". */
export const VERSION = /\/([0-9a-f]{10})\/\w+\.js$/.exec(import.meta.url)?.[1] ?? '';
/** The address of a file of this version of the page, which lies beside this one: a cache then never mixes two versions. */
export const beside = name => new URL(name, import.meta.url).href;
const wait = ms => new Promise(done => setTimeout(done, ms));
/** The network failed, and nothing else did. */
export class Unloaded extends Error {}
/** The answer for the file `name`, whose bytes have `most` ms to come. */
async function got(name, more, most = PART_MOST_MS) {
  const answer = await fetch(beside(name), {signal: AbortSignal.timeout(most), ...more});
  if (!answer.ok) throw new Error(`${name} did not load (${answer.status})`);
  return answer;
}

/** Does `work`, and once more past the browser's cache where it fails, since the cache may hold what came broken. */
const twice = work => work({}).catch(() => work({cache: 'reload'})).catch(error => { throw new Unloaded(error.name === 'TimeoutError' ? 'the network gave no answer in time' : error.message); });

let core;
/** The core, compiled once: each program is an instance of it. */
const compiled = () => core ??= twice(async more => {
  const answer = await got('core.wasm', more, CORE_MOST_MS);
  return WebAssembly.compileStreaming(answer).catch(error => { throw new Error(`core.wasm did not compile: ${error.message}`); });
}).catch(error => { core = null; throw error; });

class Program {
  /** The database in the folder `name`. */
  constructor(name) { Object.assign(this, {name, parts: [], workers: new Set()}); }
  /** Resolves once a program can start: `index` is known, and the parts that every start reads have come. */
  ready() {
    return this.starting ??= (async () => {
      this.index = {...await twice(async more => (await got(`${this.name}/index.json`, more)).json()), url: beside(this.name)};
      this.count = Math.ceil(this.index.size / this.index.page / this.index.per);
      await this.load(this.index.start, true);
    })().catch(error => { this.starting = null; throw error; });
  }
  /** Loads the parts before `to` that are not here, some at once. `waited` is that a start waits for them. */
  async load(to, waited) {
    const size = this.index.page * this.index.per;
    let next = 0;
    const some = async () => {
      while (next < to) {
        const number = next++;
        if (this.parts[number]) continue;
        const name = `${this.name}/${number}.wasm`;
        const blob = await twice(async more => {
          const blob = await (await got(name, {priority: waited ? 'high' : 'low', ...more})).blob();
          if (blob.size !== Math.min(size, this.index.size - number * size)) throw new Error(`${name} did not load whole`);
          return blob;
        });
        this.parts[number] = blob;
        for (const worker of this.workers) worker.postMessage({part: number, blob});
      }
    };
    await Promise.all(Array.from({length: AT_ONCE}, some));
  }
  /** Starts the program in `worker`, which gets `message` with what it runs, and each part that comes later. */
  async start(worker, message) {
    const [module] = await Promise.all([compiled(), this.ready()]);
    worker.postMessage({...message, module, database: {index: this.index, parts: this.parts}});
    this.workers.add(worker);
  }
  stop(worker) { this.workers.delete(worker); }
}
/** The tab's own node and all that a terminal runs are cosmic, each start an instance of it. */
export const COSMIC = new Program('cosmic');

/** Begins to load what the first prompt waits for. Who waits for it is told what fails. */
export function early() { for (const one of [compiled(), COSMIC.ready()]) one.catch(() => {}); }
/** Loads what is not here yet, while nothing waits for it: what programs read first, then all the rest. */
export async function rest() {
  for (let pause = AGAIN_MS; ; pause = Math.min(2 * pause, AGAIN_MOST_MS)) {
    try {
      await COSMIC.ready();
      const {first, per} = COSMIC.index;
      await COSMIC.load(Math.ceil(first.length / per));
      await COSMIC.load(COSMIC.count);
      return;
    } catch (error) {
      if (!(error instanceof Unloaded)) throw error;
      // The network may be back sooner than that.
      await Promise.race([wait(pause), new Promise(back => addEventListener('online', back, {once: true}))]);
    }
  }
}
