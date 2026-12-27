// What a reload brings back: the windows as they stood, with what was typed in them, and those that were closed, which open again by their ids.
import {$} from './dom.js';
import {PLAIN} from './look.js';
import {PHONE} from './phone.js';
import {bare} from './terminal.js';

const decoder = new TextDecoder(), encoder = new TextEncoder();
/** The file of the settings of a window, which an editor shows as it does any other. */
export const DEVICE = /^\/dev\/windows\/(\w+)\/settings$/;
/** Where the window `id` keeps what is its own: the sessions of its agent, the question that one waits with, and, once it is closed, what it showed. */
export const home_of = id => `.local/share/windows/${id}/`;
/** Where a program finds the sessions of the agent of the window `id`. */
export const sessions_of = id => `/home/tab/.local/share/windows/${id}`;
const shut_file = id => home_of(id) + 'closed.json';
const DRAFT_MOST = 1 << 20;
/** Whether the text of `w` that is not saved is not kept with the window either: it is of no file, or has more letters than `DRAFT_MOST`. */
export const too_long = w => w.unkept?.()?.length > (w.path === undefined ? 0 : DRAFT_MOST);
/** The kinds of windows that are kept as they close, and the keys of each. */
const KEPT = {chat: /^chat/, terminal: /^terminal /, editor: /^edit ./};
/** Whether `w` loses a change as it closes. */
export const loses = w => !!w.unsaved && (w.kind() !== 'editor' || w.unkept?.() === undefined || too_long(w));
const row_of = ({text, past, entered, draft, body, ...row}) => row;
/** What the file of the closed window `id` says. Any program may have written it, so it opens no site and no app, and takes no other window's id. */
function read_closed(id, bytes) {
  const one = JSON.parse(decoder.decode(bytes)), words = all => Array.isArray(all) && all.every(part => typeof part === 'string');
  const good = KEPT[one?.kind]?.test(one.key) && words(one.at) && one.at.length === 4 && typeof one.title === 'string' && typeof one.closed === 'string' &&
    (one.kind !== 'terminal' || (words(one.past) && Array.isArray(one.text) && one.text.every(words)));
  if (!good) throw new Error('it is no closed window');
  const {app, page, notes, ...rest} = one;
  return {...rest, id};
}

/** Keeps the windows of `frames` (frames.js) in the secrets of the desktop, which the address called `name`. `opens` has what opens each kind of window,
 *  `tagged` shows the row of commands of one, `shows` tells of another list of them, `over` says whether the page goes, or has no store, and
 *  `layout` (layout.js) has the column of each. */
export function shapes({cosmic, kernel, tab, note, name, frames: {windows, placed_by, stack, in_front, front, behind, used, expected}, opens, tagged, shows, over, layout}) {
  /** The windows as they stand, from the back to the front, with what their terminals show. */
  function shape() {
    // What an agent opened ends with it, or was its drawing: neither comes back as the person's.
    const all = stack().reverse().filter(w => !w.agent || w.app).map(record);
    return JSON.stringify({name, all: [...later, ...skipped.filter(one => !all.some(({key, app, page}) => one.app ? app === one.app : one.page ? page?.url === one.page.url : key === one.key)), ...all, ...devices.filter(({key}) => !windows.has(key)), ...[...closed.values()].flatMap(({writing, whole}) => writing ? [whole] : [])]});
  }
  /** What brings `w` back, but for the text of an editor that was saved. */
  function record(w) {
    const {left, top, width, height} = w.node.style, one = {key: w.key, id: w.id, at: [left, top, width, height], wide: w.node.classList.contains('wide'), across: layout.across(w)};
    if (w.terminal) Object.assign(one, w.terminal.kept(), {ran: !w.terminal.idle});
    if (w.app) one.app = w.file; else if (w.past?.length) one.page = w.past.at(-1);
    if (w.chat && !w.terminal) one.name = w.name;
    if (w.chat && !w.terminal && w.chat.unsent(false)) one.draft = w.chat.unsent(false);
    if (w.chat?.notes.length) one.notes = w.chat.notes.map(({range, ...note}) => note);
    if (w.label) one.label = w.label;
    // What a chat was set to is its session's once it has answered.
    const chosen = {...(w.chat && !w.terminal ? {...(w.chosen?.tag === undefined ? {} : {tag: w.chosen.tag}), ...(w.chat.picked ? {model: w.chat.picked} : {})} : w.chosen)}; if (Object.keys(chosen).length) one.chosen = chosen;
    // A part of one would be saved over the whole.
    const draft = w.unkept?.(); if (draft !== undefined && !too_long(w)) one.draft = draft;
    return one;
  }
  /** The windows that were closed and held something of their own, by their ids: what `record` has of each but its texts, with its kind, its title and
   *  when it was `closed`. Its file has the texts too. `closed_read` ends once those of earlier starts are here. */
  const closed = new Map();
  let closed_read = Promise.resolve();
  const files_of = async id => (await cosmic('files')).files.map(({path}) => path).filter(path => path.startsWith(home_of(id)));
  /** Finds the closed windows, but for those that are `open` again. */
  async function reads_closed(open) {
    for (const {path} of (await cosmic('files')).files) {
      const id = /^\.local\/share\/windows\/(\w+)\/closed\.json$/.exec(path)?.[1];
      if (!id) continue;
      used.add(id);
      try {
        if (open.has(id)) { if (!closed.has(id)) await kernel.remove(path); continue; }
        const one = read_closed(id, await kernel.bytes(path));
        if (one && !closed.has(id)) closed.set(id, row_of(one));
      } catch (error) { note(`${path}: ${error.message}`); }
    }
    shows();
  }
  /** Keeps what `w`, which closes, holds of its own: a talk, what was done in a terminal, or a text that is not saved. */
  function puts_by(w) {
    if (w.lost || !KEPT[w.kind()]) return;
    // Of a talk whose program did not start yet, only its files say whether there is one.
    const talked = w.chat?.id > 0 || (w.chat?.id === 0 && !w.terminal && (w.chat.busy || w.chat.sent.length > 0)), unsure = !!w.chat && w.chat.id === null, one = record(w), {id} = w;
    // Any program may write the file of a closed chat, so its notes, which are the person's word, stand in the message field, where all of them is seen.
    if (one.notes) { one.draft = w.chat.unsent(); delete one.notes; }
    // One that an agent opened is kept for what was not saved or sent in it alone.
    if ((w.agent && one.draft === undefined) || !(talked || unsure || one.draft !== undefined || w.terminal?.past.length)) return;
    const title = w.name ?? w.heading(), said = w.says(), whole = {...one, kind: w.kind(), title, closed: new Date().toISOString()};
    const keep = async () => {
      await kernel.saving;
      if (unsure && one.draft === undefined && !(await files_of(id)).length) { closed.delete(id); return shows(); }
      const {text: words} = await said;
      await kernel.write(shut_file(id), encoder.encode(JSON.stringify({...whole, body: bare(words)})));
      Object.assign(row, {writing: undefined, whole: undefined});
      note(`“${title}” is kept: open ${id}`);
    };
    // Until it is written, the desktop is kept as if the window were open. It is there again where that fails.
    const row = Object.assign(row_of(whole), {whole});
    closed.set(id, row);
    row.writing = keep().catch(error => { note(`“${title}” could not be kept: ${error.message}`); if (closed.delete(id)) return comes_back(whole); });
    // Once it is no longer among the open ones.
    Promise.resolve().then(keep_shape).catch(error => note(error.message));
  }
  /** What the closed window `id` held, or null where its file was removed meanwhile. */
  async function contents(id) {
    await closed.get(id)?.writing;
    const bytes = await kernel.bytes(shut_file(id));
    if (bytes) return read_closed(id, bytes);
    if (closed.delete(id)) shows();
    return null;
  }
  /** Opens the window of `one`, which was closed, with its id. */
  async function comes_back(one) {
    const {id} = one, key = one.kind === 'chat' ? opens.chat_key() : one.key;
    if (one.kind !== 'terminal') expected.set(key, id);
    if (one.kind !== 'editor') return void again({...one, key});
    // Its settings are there before its program asks for them.
    const done = opens.edit(key.slice('edit '.length), one.draft), w = windows.get(key); if (w) placed_as(w, one);
    await done;
  }
  /** The window `id`, in front: one that is closed opens again. Null where there is none. */
  async function reopened(id) {
    await closed_read;
    const row = closed.get(id);
    if (row) {
      const one = await contents(id), other = one?.kind === 'editor' && windows.get(one.key);
      if (other) throw new Error(`window ${other.id} holds ${one.title} too: close it first`);
      // Another may have opened it meanwhile.
      if (one && closed.get(id) === row) {
        closed.delete(id);
        try { await comes_back(one); } catch (error) { const w = [...windows.values()].find(w => w.id === id); if (w) { w.lost = w.sure = true; w.shut(); } closed.set(id, row); shows(); throw error; }
        keep_shape().then(() => over() || closed.has(id) || kernel.remove(shut_file(id))).catch(error => note(error.message));
      }
    }
    const w = [...windows.values()].find(w => w.id === id);
    if (w) front(w);
    return w ?? null;
  }
  /** Removes for good what the window `id`, which is closed, held. */
  async function removes(id) {
    await closed_read;
    const row = closed.get(id);
    await row?.writing;
    closed.delete(id);
    try { await kernel.saving; const all = await files_of(id); if (all.length) await kernel.change([], all); } catch (error) { if (row) closed.set(id, row); throw error; } finally { shows(); }
    await keep_shape();
  }
  let shaped = '';
  /** The sites of a tailnet that were open, until it is there. */
  const later = [];
  /** What this start leaves out, and the next one has again. */
  const skipped = [];
  async function keep_shape() {
    const now = shape();
    if (now === shaped || over()) return;
    // Beside the keys, which a lock encrypts as well.
    await tab.secret('desk', now);
    shaped = now;
  }
  function placed_as(w, {at, across, wide, label, chosen}) {
    const desk = $('desk').getBoundingClientRect(), [left, top] = at.map(parseFloat);
    Object.assign(w.node.style, {left: Math.max(8, Math.min(left, desk.width - 120)) + 'px', top: Math.max(0, Math.min(top, desk.height - 60)) + 'px', width: at[2], height: at[3]});
    w.node.classList.toggle('wide', wide); placed_by(w, 'layout'); layout.came(w, across);
    if (label) w.labels(label);
    if (chosen) { w.chosen = {...chosen}; w.sets?.(); if (chosen.tag !== undefined) tagged(w); }
    return w;
  }
  /** Opens one window as it was. */
  function again(one) {
    placing = true;
    try { return anew(one); } finally { placing = false; }
  }
  /** Whether windows come back to where they were, for which none makes room. */
  let placing = false;
  /** The editors of settings that were open, until the windows are there whose settings they show. */
  const devices = [];
  async function show_devices() {
    await Promise.all(devices.map(async one => {
      const path = one.key.slice('edit '.length), [, id] = DEVICE.exec(path);
      for (let left = 50; left && ![...windows.values()].some(w => w.id === id); left--) await new Promise(done => setTimeout(done, 200));
      const top = stack()[0];
      try {
        placing = true; let done; try { done = opens.edit(path, one.draft); } finally { placing = false; }
        const w = windows.get(one.key); if (w) placed_as(w, one);
        // One that the person opened again meanwhile stays in front.
        if (w && w !== top) behind(w);
        await done;
      } catch (error) { note(`${path}: ${error.message}`); }
      devices.splice(devices.indexOf(one), 1);
    }));
  }
  function anew(one) {
    if (one.app) { opens.app(one.app).then(w => placed_as(w, one)).catch(error => note(error.message)); return null; }
    if (one.page) return placed_as(opens.site(one.page.url, one.page.from, {id: one.id}), one);
    if (one.key.startsWith('terminal ')) return placed_as(opens.terminal(one), one);
    if (one.key.startsWith('view ')) { opens.view(one.key.slice(5)).then(() => { const w = windows.get(one.key); if (w) behind(placed_as(w, one)); }).catch(error => note(error.message)); return null; }
    if (one.key.startsWith('edit ') && DEVICE.test(one.key.slice(5))) { devices.push(one); return null; }
    if (one.key.startsWith('edit ')) { opens.edit(one.key.slice(5), one.draft).catch(error => note(error.message)); }
    else if (['machines', 'files', 'search', 'log', 'guide'].includes(one.key)) opens.own(one.key);
    else if (/^chat( \d+)?$/.test(one.key)) { const talk = opens.chat(Number(one.key.slice(5) || 1), one.name).chat, {text} = talk; for (const note of one.notes ?? []) talk.adds(note); if (one.draft) { text.value = one.draft; text.dispatchEvent(new Event('input')); } } else return null;
    return placed_as(windows.get(one.key), one);
  }
  /** Whether the tab is on no tailnet that a window of a site would wait for. */
  const free = async () => { const {control, down} = await cosmic('hello'); return !control || down; };
  /** Opens the windows that waited for a network, behind what is in use. */
  function reopen() {
    const top = in_front(), at = document.activeElement;
    if (later.length) trying().catch(() => {});
    for (const one of later.splice(0)) again(one).node.style.zIndex = 0;
    if (top) front(top);
    if (PHONE.matches && at !== document.activeElement && top?.node.contains(at)) at.focus({preventScroll: true});
  }
  /** Closes the windows of sites: the next network may be another's, and hears nothing of the sites of this one. */
  function leave_sites() {
    later.length = 0;
    skipped.splice(0, skipped.length, ...skipped.filter(one => !one.page || one.page.url.startsWith('tab:')));
    for (const w of [...windows.values()]) if (w.key.startsWith('site ') && (!w.past.length || !w.past.every(({url}) => url.startsWith('tab:')))) w.node.querySelector('.close').click();
    return keep_shape();
  }
  let tries = 0;
  async function trying() {
    clearTimeout(trying.timer);
    trying.timer = setTimeout(() => tab.secret('trying', '').catch(() => {}), 6000);
    tries ||= 1 + Number((await tab.secret('trying')).value);
    await tab.secret('trying', String(tries));
  }
  /** Opens the windows as they were, also where there was none. A desktop that is new, or of which something is left out now, has a terminal. Gives the
   *  one that was on top, if any, and whether the desktop was open by another name before. */
  async function comes() {
    let was = {all: []}, top, count = -1;
    const skip = which => { skipped.push(...was.all.filter(which)); was.all = was.all.filter(one => !which(one)); };
    try {
      const {value} = await tab.secret('desk');
      if (value) { was = JSON.parse(value); count = was.all.length; }
      was.all = was.all.filter(one => typeof one?.key === 'string' && Array.isArray(one.at) && one.at.length === 4);
      for (const {key, app, page, id} of was.all) if (id) { used.add(id); if (app) expected.set('app ' + app, id); else if (!/^(terminal|site) /.test(key)) expected.set(key, id); }
      // A page or a picture that stops the tab would do so at every start: where the last two did not end their first
      // seconds, only terminals and what was not saved come back.
      if (Number((await tab.secret('trying')).value) >= 2) skip(one => !one.text && !one.draft && !/^chat/.test(one.key));
      await trying().catch(error => note(error.message));
    } catch (error) { note(error.message); was = {all: []}; count = -1; }
    closed_read = reads_closed(new Set(was.all.concat(skipped).map(one => one.id))).catch(error => note(error.message));
    was.all = was.all.filter(one => !one.key.startsWith('terminal ') || (Array.isArray(one.past) && Array.isArray(one.text) && one.text.every(Array.isArray)));
    if (PLAIN) skip(one => one.app);
    const main = was.all.find(({key}) => key === 'terminal 1') ?? was.all.find(({key}) => key.startsWith('terminal ')), {control, tunnel} = await cosmic('hello');
    const first = main ? again(main) : null;
    if (!main && was.all.length !== count) opens.own('terminal');
    for (const one of was.all) if (one === main) top = first; else try { if (one.page && !one.page.url.startsWith('tab:')) { if (control || tunnel.wanted) later.push(one); } else top = again(one) ?? top; } catch (error) { note(error.message); }
    show_devices();
    // The tunnel may have come up meanwhile, and told so before there was a window that waits.
    if (later.length && (await cosmic('hello')).tunnel.up && await free()) reopen();
    return {top: top ?? stack()[0], renamed: count >= 0 && was.name !== name};
  }
  return {closed, closed_read: () => closed_read, contents, reopened, removes, puts_by, keep_shape, reopen, leave_sites, free, comes, trying, placing: () => placing, tries: () => tries};
}
