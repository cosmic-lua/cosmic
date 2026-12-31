// What a worker of kernel_trial.mjs does: a program of the kernel for each job it is told.
// Under Node this is a worker thread, and in a page a module worker.

import {ENDED, Program, kernelIn} from './kernel.mjs';

const port = globalThis.postMessage && globalThis.addEventListener ? globalThis : (await import('node:worker_threads')).parentPort;
const listen = does => port === globalThis ? port.addEventListener('message', ({data}) => does(data)) : port.on('message', does);

let kernel, memory;
const jobs = {
  /** Gives back each byte until there is no more. */
  echo(program, {from, to}) {
    const bytes = new Uint8Array(1);
    while (program.copies(from, bytes) > 0) program.copies(to, bytes);
  },
  ping(program, {from, to, times}) {
    const bytes = new Uint8Array(1), began = performance.now();
    for (let i = 0; i < times; i++) {
      bytes[0] = i;
      program.copies(to, bytes);
      program.copies(from, bytes);
      if (bytes[0] !== i % 256) throw new Error('another byte came back');
    }
    return (performance.now() - began) / times * 1000;
  },
  /** Writes whole records of `mark` until the program is ended: it is not told, and goes on for as long as the kernel lets it in. */
  marks(program, {to, mark, size}) {
    const record = new Uint8Array(size).fill(mark);
    let n;
    while ((n = program.copies(to, record)) === size);
    // An ended one tries on, as a worker does that the browser did not stop yet.
    for (let i = 0; i < 20000; i++) if (program.copy(to, record) !== ENDED) throw new Error('an ended program got in');
    return n;
  },
  /** Waits for what never comes. */
  waits(program, {from}) { return program.wait([from]); },
  limit(program, {from, ms}) {
    const began = performance.now(), found = program.wait([from], ms);
    return {found, ms: performance.now() - began};
  },
};
listen(async told => {
  try {
    if (told.module) {
      memory = told.memory;
      kernel = await kernelIn(told.module, memory);
      return port.postMessage({done: true});
    }
    port.postMessage({done: jobs[told.job](new Program(kernel, memory, told.program), told)});
  } catch (error) { port.postMessage({error: String(error?.stack ?? error)}); }
});
