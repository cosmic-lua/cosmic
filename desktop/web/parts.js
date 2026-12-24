// The programs of the page: one core for all, and the database of each, which comes in parts. What a start reads comes
// first and the rest behind it. A program that reads a part before it has come fetches it itself (host.mjs).
const AT_ONCE = 3, TRIES = 5;
const beside = name => new URL(name, import.meta.url).href;
const wait = ms => new Promise(done => setTimeout(done, ms));
async function got(name, more) {
  const answer = await fetch(beside(name), more);
  if (!answer.ok) throw new Error(`${name} did not load (${answer.status})`);
  return answer;
}

/** Does `work`, and once more past the browser's cache where it fails, since the cache may hold what came broken. */
const twice = work => work({}).catch(() => work({cache: 'reload'}));

let core;
/** The core, compiled once: each program is an instance of it. */
export const compiled = () => core ??= twice(async more => {
  const answer = await got('core.wasm', more);
  return WebAssembly.compileStreaming(answer).catch(error => { throw new Error(`core.wasm did not compile: ${error.message}`); });
}).catch(error => { core = null; throw error; });

export class Program {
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
export const TAB = new Program('tabos'), COSMIC = new Program('cosmic');

/** Begins to load what the first prompt waits for. Who waits for it is told what fails. */
export function early() { for (const one of [compiled(), TAB.ready(), COSMIC.ready()]) one.catch(() => {}); }
/** Loads what is not here yet, while nothing waits for it: what programs read first, then all the rest. */
export async function rest() {
  const programs = [TAB, COSMIC], led = ({index}) => Math.ceil(index.first.length / index.per);
  for (let left = TRIES; left > 0; left--) {
    try {
      for (const program of programs) await program.ready();
      for (const program of programs) await program.load(led(program));
      for (const program of programs) await program.load(program.count);
      return;
    } catch (error) {
      if (left === 1) throw error;
      await wait(5000 * (TRIES - left + 1));
    }
  }
}
