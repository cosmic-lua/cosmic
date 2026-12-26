// The worker of cosmic (worker.js), and the store that it has open: a folder of the browser's private files, which desks.js finds.
import {from64, to64} from './bytes.js';
import {COSMIC, beside} from './parts.js';
import * as Measure from './measure.js';

/** Whether this is the loopback, where a test drives the page. */
export const LOCAL = /^(127\.0\.0\.1|localhost)$/.test(location.hostname);
export const ELSEWHERE = 'This page is open in another tab. Close that tab, then load this one again.';

/** The worker of cosmic. `hears` is told of what it says unasked, and `halts` when it ends. */
export function runner({hears, halts}) {
  let worker = null, count = 0, started, failed;
  const asked = new Map();
  /** The store in use: the directory `pool`, the key of its files, and that key sealed by a passkey, or null. */
  const keep = {pool: null, lock: null, key: undefined};
  /** Has the store in the directory `pool` be the one in use: `store`, one of `desks`, or one that is yet to be made. */
  function uses(pool, store) {
    Object.assign(keep, {pool, lock: store?.lock ?? null, key: !store ? crypto.getRandomValues(new Uint8Array(32)) : store.lock ? undefined : from64(store.key)});
  }
  /** Erases the key that lies open beside the lock, before the store is opened. */
  const erase_key = () => new Promise((done, fail) => {
    const one = new Worker(beside('worker.js'), {type: 'module'}), ends = error => { one.terminate(); if (error) fail(new Error(error)); else done(); };
    one.onmessage = ({data}) => ends(data.error ?? data.value.left); one.onerror = event => ends(event.message || 'the worker did not start');
    one.postMessage({do: 'relock', pool: keep.pool, other: 'key'});
  });
  /** Asks cosmic to do `what`. */
  function cosmic(what, more = {}) {
    return new Promise((done, fail) => {
      if (!worker) return fail(new Error('the tab is starting'));
      asked.set(++count, [done, fail, what, performance.now()]);
      worker.postMessage({...more, id: count, do: what});
    });
  }
  /** Ends the tab's own program, and what waits for it. */
  function halt() {
    worker?.terminate(); COSMIC.stop(worker); worker = null; halts();
    for (const [, fail] of asked.values()) fail(new Error('the tab started again'));
    asked.clear();
  }
  /** Tells of what cosmic said, which may end the `start` that waits. */
  function happens(data) {
    hears(data);
    if (data.event === 'ready') started();
    if (data.event === 'broken') failed?.(new Error(data.why));
  }
  /** Opens the store in use, and resolves once cosmic runs. `make` has it made first. */
  function start(make) {
    const mine = worker = new Worker(beside('worker.js'), {type: 'module'});
    mine.onmessage = ({data}) => {
      if (mine !== worker) return;
      if (data.event) return happens(data);
      const [done, fail, what, began] = asked.get(data.id) ?? [];
      asked.delete(data.id);
      if (what && what !== 'measured' && what !== 'command') Measure.time('ask', what, performance.now() - began, !data.ok);
      if (data.ok) done?.(data.value); else fail?.(new Error(data.error));
    };
    mine.onerror = event => { if (mine === worker) happens({event: 'broken', why: event.message || 'the worker did not start'}); };
    return new Promise((done, fail) => {
      started = done; failed = fail;
      COSMIC.start(mine, {pool: keep.pool, key: keep.key, make, ca: LOCAL ? localStorage['tab-os.test-ca'] : undefined, store: LOCAL ? localStorage['tab-os.test-store'] : undefined}).then(() => {
        if (mine !== worker) COSMIC.stop(mine);
      }, error => { if (mine === worker) halt(); fail(error); });
    }).finally(() => { started = () => {}; failed = null; });
  }
  let turning = Promise.resolve();
  /** Has `lock` hold the store's key from now on, or null, for the key as it is. One change at a time. */
  const relock = lock => turning = turning.catch(() => {}).then(async () => {
    if (!lock === !keep.lock) throw new Error('another terminal changed the lock');
    const {left} = await cosmic('relock', {pool: keep.pool, ...(lock ? {name: 'lock', text: JSON.stringify(lock), other: 'key'} : {name: 'key', text: to64(keep.key), other: 'lock'})});
    // What was asked for holds as soon as its file is written.
    keep.lock = lock;
    if (!lock && left) throw new Error(`the lock could not be erased (${left}): the next load of the page may still ask for your passkey`);
    if (left) throw new Error(`this tab is locked now, but the open key could not be erased (${left}): load the page again, which tries it once more`);
  });
  return {cosmic, start, halt, keep, uses, erase_key, relock, lives: () => !!worker};
}
