// Where the windows stand: where the person puts them, or, with the setting `desktop: layout columns`, in columns that share the desktop.
// cmd/cosmic/tabos/layout.tl says which window goes where.
import {$} from './dom.js';
import {PHONE} from './phone.js';

/** The setting, a line of the person's file of defaults. */
const LAYOUT = {name: 'layout', value: 'free', choices: ['free', 'columns']};
/** At the start the windows that were there come one after another, each with its column, so the first layout waits for them. */
const START_MS = 2000;

/** Lays out the windows of `stack`. `placed_by(w, by)` tells that one moved, `size()` is that of the desktop, `begins` reads settings, and `cosmic` asks the desktop's node. */
export function layouts({cosmic, note, stack, placed_by, size, begins}) {
  let layout = LAYOUT.value, late, pressed = true, waits = false;
  const columns = () => layout === 'columns';
  /** Reads the setting; at the `start`, windows that came back bring their columns. */
  async function reads(start = false) {
    const got = (await begins(['desktop'], [LAYOUT]).catch(error => { note(error.message); return []; }))[0]?.value ?? LAYOUT.value;
    if (start) setTimeout(lifted, START_MS);
    if (got === layout) return;
    layout = got; $('desk').classList.toggle('columns', columns());
    for (const w of stack()) if (!start || !w.at) stands_at(w); else lays();
  }
  /** Keeps where `w` stands, or where the person let go of it, as parts of the desktop, for the next layout. Its style says so also where it has the whole
   *  screen. */
  function stands_at(w, x, y) {
    const {width, height} = size(), [left, top, wide, tall] = ['left', 'top', 'width', 'height'].map(side => parseFloat(w.node.style[side]) || 0);
    w.at = {across: (x ?? left + wide / 2) / width, down: (y ?? top + tall / 2) / height}; lays();
  }
  /** Has the windows stand where the layout puts them, once what goes on now is done, and no pointer is down: what it presses or drags stays below it. */
  function lays() {
    if (!columns() || PHONE.matches) return;
    clearTimeout(late); late = setTimeout(async () => {
      if (pressed) { waits = true; return; }
      const mine = late, {width, height} = size(), all = stack();
      const {places} = await cosmic('layout', {width, height, spots: all.map(({id, at}) => ({id, ...at}))}).catch(error => { note(error.message); return {places: []}; });
      if (mine !== late) return;
      if (pressed) { waits = true; return; }
      for (const {id, x, y, width: wide, height: tall, moved} of places) {
        const w = all.find(w => w.id === id);
        Object.assign(w.node.style, {left: x + 'px', top: y + 'px', width: wide + 'px', height: tall + 'px'}); placed_by(w, 'layout');
        // It stays of the column that it was put in, also while there is room for fewer.
        w.at = {across: moved || !w.at ? (x + wide / 2) / width : w.at.across, down: (y + tall / 2) / height};
      }
    });
  }
  const lifted = () => { pressed = false; if (waits) { waits = false; lays(); } };
  addEventListener('pointerdown', () => { pressed = true; }, true); addEventListener('pointerup', lifted, true); addEventListener('pointercancel', lifted, true);
  // A mouse that is let go over a page in a frame tells only that page.
  addEventListener('pointermove', event => { if (pressed && !event.buttons) lifted(); }, true);
  addEventListener('resize', () => lays());
  return {
    reads, lays, stands_at,
    /** The person let go of the title line of `w`, which they dragged, at `event`, or a gesture of the browser's took the drag over. */
    dropped(w, event) { if (!event) return lays(); if (!columns()) return; const desk = $('desk').getBoundingClientRect(); stands_at(w, event.clientX - desk.left, event.clientY - desk.top); },
    /** The column of `w`, for the next start, and back. */
    across: w => columns() ? w.at?.across : undefined,
    came(w, across) { stands_at(w); if (typeof across === 'number') w.at.across = across; },
  };
}
