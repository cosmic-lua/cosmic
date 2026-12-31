// Runs programs of the kernel in workers, and stops them at random moments. `kernel_check.mjs` runs it under Node, and a page can.

import {AGAIN, ENDED, Program, end, kernelIn, memoryOf, reads, writes} from './kernel.mjs';

const RECORD = 100;

/** `start()` makes a worker of kernel_work.mjs: `{tell(message), hear(does), stop()}`. Returns what it measured, and throws at a fault. */
export async function trial(module, start, {stops = 300, killed = 30, times = 5000} = {}) {
  const memory = memoryOf(module), kernel = await kernelIn(module, memory);
  const expect = (holds, what) => { if (!holds) throw new Error(what); };
  const worker = async () => {
    const own = start();
    let heard;
    own.hear(({done, error}) => error ? heard.no(new Error(error)) : heard.yes(done));
    const does = told => new Promise((yes, no) => { heard = {yes, no}; own.tell(told); });
    await does({module, memory});
    return {does, stop: () => own.stop()};
  };
  const wait = ms => new Promise(done => setTimeout(done, ms));
  const program = () => new Program(kernel, memory, kernel.kernel_start());
  const pipe = (reader, writer) => {
    const made = kernel.kernel_pipe();
    expect(made >= 0 && kernel.kernel_hold(reader.number, reads(made)) === 0 && kernel.kernel_hold(writer.number, writes(made)) === 0, 'no pipe');
    return made;
  };
  const out = {};
  const [one, two] = await Promise.all([worker(), worker()]);
  // A byte there and back, and the end of a pipe.
  {
    const a = program(), b = program(), there = pipe(b, a), back = pipe(a, b);
    const echo = two.does({job: 'echo', program: b.number, from: reads(there), to: writes(back)});
    out.there_and_back_us = await one.does({job: 'ping', program: a.number, from: reads(back), to: writes(there), times});
    end(kernel, a.number);
    await echo;
    end(kernel, b.number);
  }
  // A limit holds, and one that waits is woken as it is ended.
  {
    const a = program(), b = program(), quiet = reads(pipe(a, b));
    const {found, ms} = await one.does({job: 'limit', program: a.number, from: quiet, ms: 30});
    expect(found === AGAIN && ms >= 29, `a wait of 30 ms ended after ${ms} with ${found}`);
    const waits = one.does({job: 'waits', program: a.number, from: quiet});
    await wait(5);
    end(kernel, a.number);
    expect(await waits === ENDED, 'one that waited was not told of its end');
    end(kernel, b.number);
  }
  // Reads what is in a pipe, at most `times` parts of it, all of it records of `mark`. Returns whether the end came.
  const bytes = new Uint8Array(65536);
  let records = 0;
  const drain = (reader, from, mark, times = Infinity) => {
    for (let n; times-- > 0 && (n = reader.copy(from, bytes)) !== AGAIN;) {
      if (n === 0) return true;
      expect(n > 0 && n % RECORD === 0 && bytes.subarray(0, n).every(byte => byte === mark), `a stopped program left ${n} bytes that are not whole records of ${mark}`);
      records += n / RECORD;
    }
    return false;
  };
  // A writer is ended at any moment, and the next one, in the other worker, gets its place and its pipe while the first still runs.
  const workers = [{own: one}, {own: two}];
  const ended = async slot => expect(await (slot.wrote ?? ENDED) === ENDED, 'a writer ended by itself');
  for (let i = 0; i < stops + killed; i++) {
    const slot = workers[i % 2], mark = 1 + i % 250;
    await ended(slot);
    const reader = program(), writer = program(), made = pipe(reader, writer);
    slot.wrote = slot.own.does({job: 'marks', program: writer.number, to: writes(made), mark, size: RECORD});
    slot.wrote.catch(() => {});
    if (i % 3 === 0) await wait(Math.random() * 3);
    for (const until = performance.now() + Math.random() * 3; performance.now() < until;) drain(reader, reads(made), mark, 1);
    end(kernel, writer.number);
    expect(drain(reader, reads(made), mark), 'the end did not come after the writer was ended');
    end(kernel, reader.number);
    if (i >= stops) {
      slot.own.stop();
      Object.assign(slot, {own: await worker(), wrote: null});
    }
  }
  for (const slot of workers) await ended(slot);
  Object.assign(out, {stops: stops + killed, records});
  // Nothing is held any more.
  let free = 0;
  while (kernel.kernel_pipe() !== AGAIN) free++;
  expect(free === 256, `${free} pipes came back`);
  for (const {own} of workers) own.stop();
  return out;
}
