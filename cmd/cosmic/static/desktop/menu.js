// The menu of the desktop: a press beside the windows shows, at that place, what can be opened. cmd/cosmic/tabos/menu.tl says what is in it.
import {$, el} from './dom.js';

/** A press that moves further than this, in pixels, is a drag. */
const STILL = 5;

/** Opens the menu of `desk`: `items()` is what it holds, each with a `text`, `does(item)` does one, and `ready()` says whether the desktop takes a press. */
export function menu(desk, {items, does, ready}) {
  const node = el('div', null, {id: 'menu', popover: 'auto', role: 'menu', ariaLabel: 'Open an app'});
  let down = null, was = false;
  const bare = ({target}) => target === desk || target === $('sky');
  async function opens(x, y) {
    const rows = (await items()).map(item => el('button', item.text, {role: 'menuitem', onclick: () => { node.hidePopover(); does(item); }}));
    if (!ready()) return;
    node.replaceChildren(...rows); node.showPopover();
    // Whole on the screen, wherever the press was.
    node.style.left = Math.max(8, Math.min(x, innerWidth - node.offsetWidth - 8)) + 'px'; node.style.top = Math.max(8, Math.min(y, innerHeight - node.offsetHeight - 8)) + 'px';
    rows[0]?.focus({focusVisible: false});
  }
  // Before the browser closes the menu for a press beside it, which is all that this press does. A tap that ends a look at the sky does nothing else either.
  addEventListener('pointerdown', event => { was = node.matches(':popover-open') || document.body.matches('.gazing, .back'); down = bare(event) ? event : null; }, true);
  const pressed = event => {
    const it = down; down = null;
    if (!it || was || !bare(event) || !ready() || Math.hypot(event.clientX - it.clientX, event.clientY - it.clientY) > STILL) return;
    event.preventDefault(); opens(event.clientX, event.clientY);
  };
  desk.addEventListener('click', pressed); desk.addEventListener('contextmenu', pressed);
  $('begin').onclick = () => { if (was) return; const {left, bottom} = $('begin').getBoundingClientRect(); opens(left, bottom + 6); };
  node.addEventListener('keydown', event => {
    const rows = [...node.children], at = rows.indexOf(document.activeElement), to = {ArrowDown: at + 1, ArrowUp: at - 1, Home: 0, End: -1}[event.key];
    if (to === undefined) return;
    event.preventDefault(); rows.at(to % rows.length).focus();
  });
  desk.after(node);
}
