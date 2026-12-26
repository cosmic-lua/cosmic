// The desktops that this browser keeps, side by side: each is a directory of its own, with its files, its keys and its lock, and one tab
// at a time has it open. Its id (cmd/cosmic/tabos/carry.tl) stands beside it in the open, so the address /#ID leads to it.

const BASE = 'tab-os', STORE = /^tab-os(?:-(\d+))?$/;
/** What the address names: an id, `new` for another desktop, or `open` for one of the store; '' for none. */
export const named = () => /^#([a-hjkmnp-z02-9]{4}|new|open)$/.exec(location.hash)?.[1] ?? '';
/** Has the address name `id`, or nothing. */
export const names = id => history.replaceState(history.state, '', location.pathname + location.search + (id && '#' + id));

/** The name of a desktop that is yet to be made. */
export const fresh = () => `${BASE}-${Date.now()}`;

let mine = null, release = null;
/** Has this tab alone use the desktop in the directory `name`, and no other any more: whether it can. */
export function hold(name) {
  if (mine === name) return Promise.resolve(true);
  release?.(); mine = release = null;
  return new Promise((done, fail) => navigator.locks.request(name, {ifAvailable: true}, lock => {
    if (!lock) return void done(false);
    mine = name; done(true);
    return new Promise(over => { release = over; });
  }).catch(fail));
}

/** The desktops there are, those that were used last first. Each says whether it is `whole`, and `open` in another tab; `key` and `lock` open it. */
export async function desks() {
  const root = await navigator.storage.getDirectory(), all = [], used = new Set((await navigator.locks.query()).held.map(({name}) => name));
  // One that is there and cannot be read is no reason to take it for less than it is.
  const file = (at, name) => at.getFileHandle(name).then(file => file.getFile()).catch(error => { if (error.name === 'NotFoundError') return null; throw error; });
  const text = async (at, name) => await (await file(at, name))?.text() ?? '';
  // One half written is none: the other is there then.
  const locked = async at => { try { return JSON.parse(await text(at, 'lock')); } catch (error) { if (error instanceof SyntaxError) return null; throw error; } };
  for await (const [name, at] of root.entries()) {
    const [, made] = STORE.exec(name) ?? [];
    if (at.kind !== 'directory' || !(made || name === BASE)) continue;
    const called = await file(at, 'id');
    all.push({name, id: await called?.text() ?? '', at: called?.lastModified ?? Number(made ?? 0), whole: !made || await text(at, 'whole') === 'yes', open: used.has(name) && name !== mine, lock: await locked(at), key: await text(at, 'key')});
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
  for (const name of names) await navigator.locks.request(name, {ifAvailable: true}, async lock => {
    if (!lock) return;
    if (STORE.test(name)) { if (!(await desks()).find(one => one.name === name)?.whole) await remove(name); } else await root.removeEntry(name, {recursive: true}).catch(() => {});
  });
}

/** What a desktop is, in words. */
export const about = ({at, lock, open}) => [open ? 'open in another tab' : `used ${new Date(at).toLocaleString([], {dateStyle: 'medium', timeStyle: 'short'})}`, ...(lock ? ['locked'] : [])].join(', ');
