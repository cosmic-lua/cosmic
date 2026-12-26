// The desktops that this browser keeps, side by side: each is a directory of its own, with its files, its keys and its lock, and one tab
// at a time has it open. Its id (cmd/cosmic/tabos/carry.tl) stands beside it in the open, so the address /#ID leads to it.

const BASE = 'tab-os', STORE = /^tab-os(?:-(\d+))?$/;
/** What the address names: an id, `new` for another desktop, or `open` for one of the store; '' for none. */
export const named = () => /^#([a-hjkmnp-z02-9]{4}|new|open)$/.exec(location.hash)?.[1] ?? '';
/** Has the address name `id`, or nothing. */
export const names = id => history.replaceState(history.state, '', location.pathname + location.search + (id && '#' + id));

/** The name of a desktop that is yet to be made. */
export const fresh = () => `${BASE}-${Date.now()}`;

/** The lock that whoever has the desktop in the directory `name` holds. */
const lock_of = name => 'desk ' + name;
/** Whether a lock was given, which is held until its `release`, or as long as the page is there. */
const locked = (name, mode, release = () => {}) => new Promise((done, fail) => navigator.locks.request(name, {mode, ifAvailable: true}, lock => {
  done(!!lock);
  return lock && new Promise(release);
}).catch(fail));

let alone = null, mine = null, release = null;
/** Has this tab alone use the desktop in the directory `name`, and no other any more: whether it can. */
export async function hold(name) {
  // A page from before a browser could have several takes this lock for itself, and erases every desktop but its own: never beside one.
  if (!await (alone ??= locked(BASE, 'shared'))) { alone = null; return false; }
  if (mine === name) return true;
  leave();
  if (!await locked(lock_of(name), 'exclusive', over => { release = over; })) return false;
  mine = name;
  return true;
}
/** Lets go of the desktop that this tab has. */
export function leave() { release?.(); mine = release = null; }
/** The directories of the desktops that tabs have now, this one's too. */
const used = async () => new Set((await navigator.locks.query()).held.map(({name}) => name).filter(name => name.startsWith(lock_of(''))).map(name => name.slice(lock_of('').length)));
/** Holds a desktop that is yet to be made, where there is none and no other tab makes one: its name, or null. */
export const first = () => navigator.locks.request('desks', async () => {
  if ((await used()).size || (await desks()).some(one => one.whole)) return null;
  const name = fresh();
  return await hold(name) ? name : null;
});

/** The desktops there are, those that were used last first. Each says whether it is `whole`, and `open` in another tab; `key` and `lock` open it.
 *  One that cannot be read says why in `broken`. */
export async function desks() {
  const root = await navigator.storage.getDirectory(), all = [], others = await used();
  others.delete(mine);
  const file = (at, name) => at.getFileHandle(name).then(file => file.getFile()).catch(error => { if (error.name === 'NotFoundError') return null; throw error; });
  const text = async (at, name) => await (await file(at, name))?.text() ?? '';
  // One half written is none: the other is there then.
  const sealed = async at => { try { return JSON.parse(await text(at, 'lock')); } catch (error) { if (error instanceof SyntaxError) return null; throw error; } };
  for await (const [name, at] of root.entries()) {
    const [, made] = STORE.exec(name) ?? [];
    if (at.kind !== 'directory' || !(made || name === BASE)) continue;
    const one = {name, id: '', at: Number(made ?? 0), whole: true, open: others.has(name), lock: null, key: ''};
    all.push(one);
    try {
      const called = await file(at, 'id'), lock = await sealed(at);
      // One that was not opened since desktops have an address says its id in its passkey's name, where that is not older still.
      Object.assign(one, {id: await called?.text() || /^cosmic (\w{4}),/.exec(lock?.title)?.[1] || '', at: called?.lastModified ?? one.at, whole: !made || await text(at, 'whole') === 'yes', lock, key: await text(at, 'key')});
    } catch (error) { one.broken = `It cannot be read now: ${error.message}`; }
  }
  return all.sort((a, b) => b.at - a.at);
}

/** Removes the directory `name`, whole or not at all, once nothing holds its files. */
export async function remove(name) {
  const root = await navigator.storage.getDirectory();
  for (let left = 50; ; left--) {
    try { return await root.removeEntry(name, {recursive: true}); } catch (error) {
      if (error.name === 'NotFoundError') return;
      if (left === 0) throw new Error('The files are in use and were not erased. This page is open in another tab: close that tab, then load this one again.');
      await new Promise(done => setTimeout(done, 100));
    }
  }
}
/** Removes what was left where a desktop was made, or erased, and that was cut off, and what another version of the page kept. */
export async function tidy(all) {
  const root = await navigator.storage.getDirectory(), whole = new Set(all.filter(one => one.whole).map(one => one.name)), names = [];
  for await (const [name] of root.entries()) if (!whole.has(name)) names.push(name);
  // One that another tab makes just now is held by it, or was whole meanwhile.
  for (const name of names) await navigator.locks.request(lock_of(name), {ifAvailable: true}, async lock => {
    if (!lock) return;
    if (STORE.test(name)) { if (!(await desks()).find(one => one.name === name)?.whole) await remove(name); } else await root.removeEntry(name, {recursive: true}).catch(() => {});
  });
}

/** What a desktop is, in words. */
export const about = ({at, lock, open, broken}) => broken ?? [open ? 'open in another tab' : `used ${new Date(at).toLocaleString([], {dateStyle: 'medium', timeStyle: 'short'})}`, ...(lock ? ['locked'] : [])].join(', ');
