// The store of the tab, a folder of the browser's private files, and the worker of cosmic that has it open (worker.js).
import {from64, to64} from './kernel.js';
import {COSMIC, beside} from './parts.js';
import * as Measure from './measure.js';

/** The first store, and any later one: see `stores`. */
const BASE = 'tab-os', STORE = /^tab-os(?:-(\d+))?$/;
/** Whether this is the loopback, where a test drives the page. */
export const LOCAL = /^(127\.0\.0\.1|localhost)$/.test(location.hostname);
export const ELSEWHERE = 'This page is open in another tab. Close that tab, then load this one again.';
let held;
/** Takes the store for this tab, until it closes: false where another tab has it. */
export function hold() {
  return held ??= new Promise(done => navigator.locks.request(BASE, {ifAvailable: true}, lock => {
    done(!!lock);
    if (!lock) held = null;
    return lock && new Promise(() => {});
  }));
}
/** The stores there are, the one to use first: the newest whole one. */
export async function stores() {
  const root = await navigator.storage.getDirectory(), all = [];
  // One that is there and cannot be read is no reason to take the store for less than it is.
  const text = (at, name) => at.getFileHandle(name).then(file => file.getFile()).then(file => file.text(), error => { if (error.name === 'NotFoundError') return ''; throw error; });
  // One half written is none: the other is there then.
  const locked = async at => { try { return JSON.parse(await text(at, 'lock')); } catch (error) { if (error instanceof SyntaxError) return null; throw error; } };
  for await (const [name, at] of root.entries()) {
    const [, made] = STORE.exec(name) ?? [];
    if (at.kind === 'directory' && (made || name === BASE)) all.push({name, made: Number(made ?? 0), whole: !made || await text(at, 'whole') === 'yes', lock: await locked(at), key: await text(at, 'key')});
  }
  return all.sort((a, b) => b.whole - a.whole || b.made - a.made);
}
/** Removes the stores but `but`, each whole or not at all, and what another version of the page kept, where nothing holds it. */
export async function clear(but) {
  const root = await navigator.storage.getDirectory(), names = [];
  for await (const [name] of root.entries()) if (name !== but) names.push(name);
  for (const name of names) for (let left = 50; ; left--) {
    try { await root.removeEntry(name, {recursive: true}); break; } catch (error) {
      if (error.name === 'NotFoundError' || !STORE.test(name)) break;
      if (left === 0) throw new Error('The files are in use and were not erased: ' + ELSEWHERE);
      await new Promise(done => setTimeout(done, 100));
    }
  }
}

/** The worker of cosmic. `hears` is told of what it says unasked, and `halts` when it ends. */
export function runner({hears, halts}) {
  let worker = null, count = 0, started, failed;
  const asked = new Map();
  /** The store in use: the directory `pool`, the key of its files, and that key sealed by a passkey, or null. */
  const keep = {pool: null, lock: null, key: undefined};
  /** Has `store`, one of `stores`, be the one in use, or, with none, one that is made now. */
  function uses(store) {
    if (!store) Object.assign(keep, {pool: `${BASE}-${Date.now()}`, lock: null, key: crypto.getRandomValues(new Uint8Array(32))});
    else Object.assign(keep, {pool: store.name, lock: store.lock, key: store.lock ? undefined : from64(store.key)});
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
      if (what && what !== 'measured') Measure.time('ask', what, performance.now() - began, !data.ok);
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
