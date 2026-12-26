// What stands under a terminal on a phone while its keyboard is closed: what the last hint offers and the lines that were entered last, as buttons. A tap on a name, or on a line
// that was entered, has the row offer what can be done with it (cmd/cosmic/tabos/tap.tl). A button shows the whole line that it enters, and
// what a program printed is never offered as a line, however much it looks like one.
import {PHONE} from './phone.js';
import {bare} from './terminal.js';

const LINES_MOST = 5, LONG = 60, LONGEST = 200, NEAR = 8, FIRST = ['ls', 'hint'];
/** A word that may name a file or a site. Any other has a tap open the keyboard, which the browser lets no answer from elsewhere do. */
const NAMES = /[\w)][./][\w(]|\/$|^~\/./, ENTERED = /^~\S* \$ (.*\S)\s*$/;
/** Whether a button can show all of `line`: no sign in it that is not seen, and no gap that has its end look like another line. */
const whole = (line, most) => line.length <= most && !/[\p{Cc}\p{Cf}]|\s{3}/u.test(line);
/** The same for one that was entered, which may hold a key. */
const shown = (line, most) => whole(line, most) && bare(line) === line;

/** The word of `event` in what a terminal printed: {word, line, range}, or null where no word is. */
function word_at({clientX: x, clientY: y}) {
  const at = document.caretPositionFromPoint?.(x, y), old = at ? null : document.caretRangeFromPoint?.(x, y);
  const node = at?.offsetNode ?? old?.startContainer, offset = at?.offset ?? old?.startOffset, part = node?.nodeType === 3 && node.parentElement.closest('.term .part');
  if (!part) return null;
  const all = document.createRange(), range = document.createRange(), {data} = node;
  all.setStart(part, 0); all.setEnd(node, offset);
  const text = part.textContent, here = all.toString().length, back = (from, stop) => { while (from > 0 && !stop.test(text[from - 1])) from--; return from; }, on = (from, stop) => { while (from < text.length && !stop.test(text[from])) from++; return from; };
  const start = back(here, /\s/), end = on(here, /\s/);
  // The mark stays in the piece that was met: a word is seldom in two colors.
  range.setStart(node, Math.max(0, offset - (here - start))); range.setEnd(node, Math.min(data.length, offset + end - here));
  // Beside a line, the browser names its nearest letter.
  if (start === end || ![...range.getClientRects()].some(one => x > one.left - NEAR && x < one.right + NEAR && y > one.top - NEAR && y < one.bottom + NEAR)) return null;
  return {word: text.slice(start, end), line: text.slice(back(here, /\n/), on(here, /\n/)), range};
}

/** Keeps the row in the terminal in front: `front()` is its window, and `offer({word, line, at})` what a word gives, {word, lines}. */
export function taps(desk, {front, offer}) {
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
    const advised = terminal.advised.filter(line => whole(line, LONGEST));
    const last = [...new Set([...advised, ...[...terminal.entered].reverse().filter(line => shown(line, LONG))])].slice(0, LINES_MOST);
    row.replaceChildren(...(offered
      ? [...offered.lines.map(line => button(line, () => enters(terminal, line))), ...(offered.word ? [button(`${offered.word} …`, () => puts(terminal, offered.word), {ariaLabel: `Put ${offered.word} at the prompt`})] : [])]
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
    if (!met || !(NAMES.test(met.word) || (!typing && line))) { if (offered) { offered = null; mark(); draw(); } return; }
    // The terminal would open the keyboard. Where it is open, it stays.
    event.stopPropagation(); if (typing) terminal.input.focus({preventScroll: true});
    offer({word: met.word, line, at: terminal.prompt.textContent.replace(/\s*\S\s*$/, '')}).then(got => {
      if (mine !== count || !terminal.idle) return;
      if (typing) { if (got.word) puts(terminal, got.word); return; }
      got.lines = got.lines.filter(one => whole(one, LONGEST));
      offered = got.lines.length ? {...got, terminal} : null; mark(offered && met.range); draw();
    }).catch(() => {});
  }, true);
}
