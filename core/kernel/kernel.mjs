// The kernel of a machine (kernel.h) for the workers of a page: one instance of kernel.wasm in each, all in one shared memory. The page is the owner.
// It uses nothing of a browser, so that Node runs it too.

export const AGAIN = -1, ENDED = -2, BAD_END = -3, NO_READER = -4;
/** How many times to look before a worker sleeps, as wait.c has it. */
const LOOKS = 1000;

/** The ends of a pipe. */
export const reads = pipe => pipe * 2, writes = pipe => pipe * 2 + 1;

/** The memory of a machine: hand it to each worker, with the compiled module. */
export const memoryOf = module => {
  const pages = 320;
  return new WebAssembly.Memory({initial: pages, maximum: pages, shared: true});
};

/** The calls of kernel.h, as `module` has them, in `memory`. */
export async function kernelIn(module, memory) {
  const words = new Int32Array(memory.buffer);
  const {exports} = await WebAssembly.instantiate(module, {env: {memory, kernel_host_wake: at => { Atomics.notify(words, at / 4); }}});
  return exports;
}

/** What a program does in its worker. Each call returns a number as kernel.h has it. */
export class Program {
  constructor(kernel, memory, number) {
    Object.assign(this, {kernel, number, words: new Int32Array(memory.buffer), bytes: new Uint8Array(memory.buffer)});
  }
  /** Copies at `end` into `bytes`, or from it at an end that is written. */
  copy(end, bytes) {
    const {kernel, number} = this, n = kernel.kernel_take(number, end, bytes.length);
    if (n <= 0) return n;
    let done = 0;
    try {
      const row = kernel.kernel_row(end, n), parts = [[kernel.kernel_place(end), 0, row], [kernel.kernel_first(end), row, n]];
      for (const [at, from, to] of parts) {
        const here = this.bytes.subarray(at, at + to - from), there = bytes.subarray(from, to);
        if (end % 2) here.set(there); else there.set(here);
      }
      done = n;
    } finally { kernel.kernel_done(number, end, done); }
    return n;
  }
  look(ends) {
    for (const [i, end] of ends.entries()) {
      const ready = this.kernel.kernel_ready(this.number, end);
      if (ready !== AGAIN) return ready === 0 ? i : ready;
    }
    return ends.length === 0 && this.kernel.kernel_ready(this.number, -1) === ENDED ? ENDED : AGAIN;
  }
  /** As kernel_wait() of kernel.h: the index of the first of `ends` that is ready, within `ms` milliseconds. */
  wait(ends, ms = Infinity) {
    const {kernel, number, words} = this, until = performance.now() + ms, stamp = kernel.kernel_stamp(number) / 4;
    let found = this.look(ends);
    for (let i = 1; i < LOOKS && ms > 0 && found === AGAIN; i++) found = this.look(ends);
    if (found !== AGAIN || ms <= 0) return found;
    kernel.kernel_rest(number, 1);
    for (;;) {
      const was = Atomics.load(words, stamp);
      found = this.look(ends);
      const left = until - performance.now();
      if (found !== AGAIN || left <= 0) break;
      Atomics.wait(words, stamp, was, left);
    }
    kernel.kernel_rest(number, 0);
    return found;
  }
  /** As `copy`, but waits until it can. */
  copies(end, bytes) {
    for (;;) {
      const n = this.copy(end, bytes);
      if (n !== AGAIN) return n;
      this.wait([end]);
    }
  }
}

/** Ends the program `number`, for the owner, who may stop its worker then: it is not in the kernel any more, and gets in no more. */
export function end(kernel, number) {
  // It is in there for as long as a copy of at most one pipe takes, and leaves by itself.
  while (kernel.kernel_end(number) === AGAIN);
}
