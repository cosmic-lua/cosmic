// What stands under a terminal on a phone while its keyboard is closed: what the last hint offers and the lines that were entered last, as buttons. A tap on a name, or on a line
// that was entered, has the row offer what can be done with it (cmd/cosmic/tabos/tap.tl). A button shows the whole line that it enters, and
// what a program printed is never offered as a line, however much it looks like one.
import {IOS, PHONE} from './phone.js';
import {bare} from './terminal.js';

const LINES_MOST = 5, LONG = 60, LONGEST = 200, NEAR = 8, FIRST = ['ls', 'hint'];
/** A word that may name a file or a site. Any other has a tap open the keyboard, which the browser lets no answer from elsewhere do. */
const NAMES = /[\w)][./][\w(]|\/$|^~\/./, SIGNS = /[\d#:@=]/, ENTERED = /^~(?:\/.*?)? \$ (.*\S)\s*$/;
/** A line of the prompt, which names the directory that what follows was printed in. */
const RAN = /^(~(?:\/[^\n]*?)?) [$✦] /gm, BLOCKS = '.part, pre, p, li, td, th, h1, h2, h3, h4, .mine, .theirs, .window > .body', LINE = 1000, HOLD_MS = 450;
/** Whether a button can show all of `line`: no sign in it that is not seen, and no gap that has its end look like another line. */
const whole = (line, most) => line.length <= most && !/[\p{Cc}\p{Cf}]|\s{3}/u.test(line);
/** The same for one that was entered, which may hold a key. */
const shown = (line, most) => whole(line, most) && bare(line) === line;

/** The directory where a terminal ran the line that printed what stands at `node`, `offset`, as `~/sub`; undefined where that is in no terminal. */
export function ran_in(node, offset) {
  const term = (node.nodeType === 1 ? node : node.parentElement)?.closest('.term'), all = document.createRange();
  if (!term) return undefined;
  all.setStart(term, 0); all.setEnd(node, offset);
  return [...all.toString().matchAll(RAN)].at(-1)?.[1];
}

/** The text around the place of `event`, in what a terminal printed or a window shows: {before, after, at, mark(left, right)}, or null where there
 *  is none. `at` is the directory where a terminal ran the line that printed it, and `mark` the range of what was met. */
function spot_at({clientX: x, clientY: y, target}) {
  if (target.matches?.('textarea:not(.entry)')) {
    const {value, selectionStart: here} = target;
    return {before: value.slice(value.lastIndexOf('\n', here - 1) + 1, here), after: value.slice(here).split('\n', 1)[0], mark: () => null};
  }
  const at = document.caretPositionFromPoint?.(x, y), old = at ? null : document.caretRangeFromPoint?.(x, y);
  const node = at?.offsetNode ?? old?.startContainer, offset = at?.offset ?? old?.startOffset, part = node?.nodeType === 3 && node.parentElement.closest(BLOCKS);
  if (!part) return null;
  const until = from => { const all = document.createRange(); all.setStart(from, 0); all.setEnd(node, offset); return all.toString(); };
  const start = until(part), text = part.textContent, {data} = node;
  return {
    before: start.slice(start.lastIndexOf('\n') + 1), after: text.slice(start.length).split('\n', 1)[0],
    at: ran_in(node, offset),
    // The mark stays in the piece that was met: a word is seldom in two colors.
    mark: (left, right) => {
      const range = document.createRange();
      range.setStart(node, Math.max(0, offset - left)); range.setEnd(node, Math.min(data.length, offset + right));
      // Beside a line, the browser names its nearest letter.
      return [...range.getClientRects()].some(one => x > one.left - NEAR && x < one.right + NEAR && y > one.top - NEAR && y < one.bottom + NEAR) ? range : null;
    },
  };
}
/** The same around a word: {word, line} too, or null where no word is. */
function word_at(event) {
  const spot = spot_at(event), left = spot?.before.match(/\S*$/)[0], right = spot?.after.match(/^\S*/)[0];
  return spot && left + right && spot.mark(left.length, right.length) ? {...spot, left: left.length, right: right.length, word: left + right, line: spot.before + spot.after} : null;
}

/** Has a click with Cmd, or with Ctrl where that is no Mac, do `go(node, spot)`: the name there is opened. */
export function follow(desk, go) {
  desk.addEventListener('click', event => {
    if (!(event.metaKey || event.ctrlKey) || event.target.closest('a, button, input, .entry')) return;
    const spot = word_at(event) ?? (event.target.matches('textarea:not(.entry)') ? spot_at(event) : null);
    if (spot) go(event.target, {before: spot.before.slice(-LINE), after: spot.after.slice(0, LINE), at: spot.at});
  });
}

/** Whether iOS runs this page. An iPad says that it is a Mac, and no Mac has a screen to touch. */
const TOUCHED = IOS || (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1);
/** Lets text of a terminal be selected on an iPhone while its prompt has the focus. iOS takes a long press beside a field that is typed in for a tap,
 *  and shows no selection there: so the word is selected here, and the field gives up the focus, and with it the keyboard. */
function selects(desk) {
  const typed_in = () => (PHONE.matches || TOUCHED) && document.activeElement?.closest('.live') ? document.activeElement : null, beside = node => node?.closest?.('.term') && !node.closest('.live, a, button, .types');
  let waits, from = null, chose = false;
  const ends = () => { clearTimeout(waits); from = null; };
  desk.addEventListener('touchstart', event => {
    ends();
    if (event.touches.length > 1) return;
    chose = false;
    if (!TOUCHED || !typed_in() || !beside(event.target)) return;
    const {clientX, clientY} = event.touches[0], {target} = event; from = {clientX, clientY};
    waits = setTimeout(() => {
      const spot = word_at({clientX, clientY, target}), range = spot?.mark(spot.left, spot.right);
      if (!range || !typed_in()) return;
      chose = true; typed_in().blur(); getSelection().removeAllRanges(); getSelection().addRange(range);
    }, HOLD_MS);
  }, {passive: true});
  desk.addEventListener('touchmove', event => { const [{clientX, clientY}] = event.touches; if (from && Math.hypot(clientX - from.clientX, clientY - from.clientY) > 8) ends(); }, {passive: true});
  // The tap that would come now drops the selection, and opens the keyboard again.
  desk.addEventListener('touchend', event => { ends(); if (chose && event.cancelable) event.preventDefault(); });
  desk.addEventListener('touchcancel', ends);
  // The keyboard can be put away with the focus left where it was. It then comes back over what iOS selects.
  document.addEventListener('selectionchange', () => { const {isCollapsed, anchorNode} = getSelection(); if (!isCollapsed && beside(anchorNode?.parentElement)) typed_in()?.blur(); });
}

/** Keeps the row in the terminal in front: `front()` is its window, `ruled()` whether the person has rules, which a word with a digit or a sign may be for, and `offer({before, after, at, line, now})` what a word gives, {word, lines, left, right}. `remark(w)` is what takes a remark on a line in `w`, where a talk can. */
export function taps(desk, {front, offer, ruled, remark}) {
  selects(desk);
  const row = Object.assign(document.createElement('div'), {id: 'words'});
  let offered = null, count = 0;
  const mark = range => { if (!self.CSS?.highlights) return; if (range) CSS.highlights.set('tapped', new Highlight(range)); else CSS.highlights.delete('tapped'); };
  const button = (text, onclick, more) => Object.assign(document.createElement('button'), {textContent: text, onclick, ...more});
  /** Enters `line`, or says it to the agent where it begins with a star. What is typed and not entered stays. */
  const enters = (terminal, line) => {
    if (!terminal.idle || terminal.holds) return;
    if (!line.startsWith('✦ ')) { terminal.queue.push(line); terminal.next(); } else if (terminal.open_to_words()) terminal.tells(line.slice(2));
  };
  const puts = ({input}, word) => {
    const {selectionStart: at, selectionEnd: end, value} = input;
    input.setRangeText((/\S$/.test(value.slice(0, at)) ? ' ' : '') + word + ' ', at, end, 'end');
    input.dispatchEvent(new Event('input', {bubbles: true})); input.focus({preventScroll: true});
  };
  const draw = () => {
    const w = front(), terminal = w?.terminal;
    if (!PHONE.matches || !terminal || w.agent) return row.remove();
    if (offered?.terminal !== terminal) { offered = null; mark(); }
    const last = [...new Set([...(terminal.advised && whole(terminal.advised, LONGEST) ? [terminal.advised] : []), ...[...terminal.entered].reverse().filter(line => shown(line, LONG))])].slice(0, LINES_MOST);
    row.replaceChildren(...(offered
      ? [...offered.lines.map(line => button(line, () => enters(terminal, line))), ...(offered.word ? [button(`${offered.word} …`, () => puts(terminal, offered.word), {ariaLabel: `Put ${offered.word} at the prompt`})] : []), ...(remark(w) ? [button('Comment', () => remark(w)(offered.met))] : [])]
      : [...new Set([...last, ...FIRST])].map(line => button(line, () => enters(terminal, line)))));
    row.classList.toggle('waits', !terminal.idle); row.scrollLeft = 0;
    if (row.parentNode !== w.body) w.body.append(row);
  };
  // A line runs, or has ended, or another window is in front.
  desk.addEventListener('turn', event => { if (!event.target.closest('.window.front')) return; offered = null; mark(); draw(); });
  // What a tap brought stays.
  desk.addEventListener('advised', event => { if (event.target.closest('.window.front') && !offered) draw(); });
  PHONE.addEventListener('change', draw);
  desk.addEventListener('mouseup', event => {
    const w = front(), terminal = w?.terminal, mine = ++count;
    if (!PHONE.matches || !terminal || w.agent || event.target.closest('.types, .talk, a, button') || !getSelection().isCollapsed) return;
    const met = terminal.idle ? word_at(event) : null, typing = document.body.classList.contains('typing');
    const again = met?.line.match(ENTERED)?.[1], line = shown(again ?? '', LONGEST) && terminal.entered.includes(again) ? again : '';
    if (!met || !(NAMES.test(met.word) || (ruled() && SIGNS.test(met.word)) || (!typing && line))) { if (offered) { offered = null; mark(); draw(); } return; }
    // The terminal would open the keyboard. Where it is open, it stays.
    event.stopPropagation(); if (typing) terminal.input.focus({preventScroll: true});
    const now = terminal.prompt.textContent.replace(/\s*\S\s*$/, '');
    offer({before: met.before.slice(-LINE), after: met.after.slice(0, LINE), at: met.at ?? now, line, now}).then(got => {
      if (mine !== count || !terminal.idle) return;
      if (typing) { if (got.word) puts(terminal, got.word); return; }
      got.lines = got.lines.filter(one => whole(one, LONGEST));
      offered = got.lines.length ? {...got, terminal, met: met.line} : null; mark(offered && met.mark(got.left.length, got.right.length)); draw();
    }).catch(() => {});
  }, true);
}
