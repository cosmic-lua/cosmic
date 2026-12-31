// Checks the kernel (kernel.h) with programs in worker threads of Node, which are stopped at random moments:
//
//   node core/kernel/kernel_check.mjs KERNEL
//
// KERNEL is kernel.wasm as `bin/zig build kernel` leaves it.

import {readFileSync} from 'node:fs';
import {Worker} from 'node:worker_threads';
import {trial} from './kernel_trial.mjs';

const start = () => {
  const own = new Worker(new URL('kernel_work.mjs', import.meta.url));
  return {
    tell: told => own.postMessage(told),
    hear: does => { own.on('message', does); own.on('error', error => does({error: String(error)})); },
    stop: () => own.terminate(),
  };
};
const {stops, records, there_and_back_us} = await trial(await WebAssembly.compile(readFileSync(process.argv[2])), start);
console.log(`kernel_check: PASS (${stops} stops, ${records} records whole, a byte there and back in ${there_and_back_us.toFixed(1)} us)`);
