// The colors of what is typed. The browser's own field takes the keys and shows the caret, and behind it lies the same
// text in color. A key is shown at once, in the color of what it was typed in; then cosmic (cosmic/highlight.tl) reads the
// text, and only the lines that it colors otherwise are written again.
import {finder} from './find.js';
const PLAIN_FROM = 400_000, SHOWN_PLAIN_FROM = 100_000, encoder = new TextEncoder();
/** A new node of the class `className`. */
export const el = (name, className) => Object.assign(document.createElement(name), {className});

/** The lines of `text`, each as [[part, kind], …], from cosmic's `spans`: [offset, length, kind, …], in bytes, from 1. */
function lines(text, spans) {
  let at = i => i;
  const size = encoder.encode(text).length;
  if (size !== text.length) {
    const units = new Uint32Array(size + 1);
    for (let i = 0, byte = 0; i < text.length;) {
      const code = text.codePointAt(i), wide = code > 65535 ? 2 : 1;
      for (let end = byte + (code < 128 ? 1 : code < 2048 ? 2 : code < 65536 ? 3 : 4); byte < end;) units[byte++] = i;
      i += wide;
    }
    units[size] = text.length; at = i => units[i];
  }
  const all = [[]];
  const put = (from, to, kind) => {
    for (let cut; from < to; from = cut + 1) {
      cut = text.indexOf('\n', from);
      if (cut < 0 || cut >= to) { all.at(-1).push([text.slice(from, to), kind]); return; }
      if (cut > from) all.at(-1).push([text.slice(from, cut), kind]);
      all.push([]);
    }
  };
  let done = 0;
  for (let i = 0; i < spans.length; i += 3) {
    const from = at(spans[i] - 1), to = at(spans[i] - 1 + spans[i + 1]);
    put(done, from, ''); put(from, to, spans[i + 2]); done = to;
  }
  put(done, text.length, '');
  return all;
}
const words = line => line.map(([part]) => part).join('');

/** `line` once its text is `text`: what was typed takes the kind of what it was typed in. */
function typed(line, text) {
  const was = words(line);
  let head = 0, tail = 0;
  while (head < was.length && head < text.length && was[head] === text[head]) head++;
  while (tail < was.length - head && tail < text.length - head && was.at(-1 - tail) === text.at(-1 - tail)) tail++;
  const now = [], end = was.length - tail;
  let at = 0, fresh = text.slice(head, text.length - tail);
  for (const [part, kind] of line) {
    const stop = at + part.length, left = part.slice(0, Math.max(0, head - at)), right = part.slice(Math.min(part.length, Math.max(0, end - at)));
    const mine = head <= stop ? fresh : '';
    if (mine) fresh = '';
    if (left + mine + right) now.push([left + mine + right, kind]);
    at = stop;
  }
  if (fresh) now.push([fresh, '']);
  return now;
}

/** Writes the parts of `line` in `node`. */
export function write(node, line) {
  // One by one: a file has more parts than a call takes arguments.
  const all = document.createDocumentFragment();
  for (const [part, kind] of line) all.append(kind ? Object.assign(el('span', 'h-' + kind), {textContent: part}) : part);
  node.replaceChildren(all);
}

/** Shows `text`, a file that nobody types in, in `node`, in the colors that `read` asks cosmic for. It is there at once, plain,
 *  and stays so where it is long, or where a part of it was selected meanwhile. */
export async function colored(node, text, read) {
  const was = node.textContent;
  if (was && text.startsWith(was)) node.append(text.slice(was.length)); else node.textContent = text;
  if (text.length > SHOWN_PLAIN_FROM) return;
  const spans = await read(text);
  const selected = getSelection();
  if (spans && node.textContent === text && (selected.isCollapsed || !selected.containsNode(node, true))) write(node, lines(text, spans).flatMap((line, i) => i ? [['\n', ''], ...line] : line));
}

/** Keeps the colored text of `field`, a textarea or an input, in `back`. `read(text)` asks cosmic for the spans, null where
 *  it does not read this language: the field then shows its own text. */
export class Colors {
  constructor(field, back, read) {
    Object.assign(this, {field, back, read, off: !read, shown: [], nodes: [], asking: false});
    back.setAttribute('aria-hidden', 'true');
    field.addEventListener('input', () => this.draw());
    // A program's own change gives no event.
    const change = field.setRangeText;
    field.setRangeText = (...how) => { change.apply(field, how); this.draw(); };
    for (const what of ['scroll', 'keyup', 'select']) field.addEventListener(what, () => this.follow());
  }
  follow() { this.back.scrollTop = this.field.scrollTop; this.back.scrollLeft = this.field.scrollLeft; }
  /** Shows the field's text, which changed. */
  draw() {
    const text = this.field.value;
    if (!this.finds && (this.off || text.length > PLAIN_FROM)) return this.plain();
    const now = text.split('\n'), {shown} = this;
    let head = 0, tail = 0;
    while (head < shown.length && head < now.length && words(shown[head]) === now[head]) head++;
    while (tail < shown.length - head && tail < now.length - head && words(shown.at(-1 - tail)) === now.at(-1 - tail)) tail++;
    this.set([...shown.slice(0, head), ...now.slice(head, now.length - tail).map((line, i) => typed(head + i < shown.length - tail ? shown[head + i] : [], line)), ...shown.slice(shown.length - tail)], head, tail);
    if (this.finds) this.field.classList.add('colored');
    this.follow(); if (!this.off && text.length <= PLAIN_FROM) this.ask();
  }
  /** Takes `all` for the lines: the first `head` and the last `tail` are as they were. */
  set(all, head, tail) {
    const {nodes} = this, stop = nodes.length - tail, fresh = [];
    for (let i = head; i < all.length - tail; i++) {
      const node = i < stop ? nodes[i] : el('div', '');
      write(node, all[i].length ? all[i] : [['\n', '']]);
      fresh.push(node);
    }
    for (const node of nodes.slice(head + fresh.length, stop)) node.remove();
    const added = fresh.slice(Math.max(0, stop - head));
    if (added.length) { const part = document.createDocumentFragment(); part.append(...added); this.back.insertBefore(part, tail ? nodes[stop] : null); }
    this.nodes = [...nodes.slice(0, head), ...fresh, ...nodes.slice(nodes.length - tail)]; this.shown = all;
  }
  /** Asks cosmic for the colors, of the newest text alone. */
  async ask() {
    if (this.asking) return;
    this.asking = true;
    try {
      for (let text; text !== this.field.value;) {
        text = this.field.value;
        const spans = await this.read(text);
        if (this.off) return;
        if (!spans) { this.off = true; return this.finds ? undefined : this.plain(); }
        if (text === this.field.value) this.color(text, spans);
      }
    } catch { if (!this.finds) this.plain(); } finally { this.asking = false; }
  }
  color(text, spans) {
    if (text.length > PLAIN_FROM) return this.plain();
    const all = lines(text, spans), {shown, nodes} = this;
    if (all.length !== nodes.length) return;
    all.forEach((line, i) => {
      const was = shown[i];
      if (line.length === was.length && line.every(([part, kind], n) => part === was[n][0] && kind === was[n][1])) return;
      shown[i] = line; write(nodes[i], line.length ? line : [['\n', '']]);
    });
    this.field.classList.add('colored'); this.follow(); this.colored?.();
  }
  /** The colors of `line`, all of the field's text, or null where it has none. */
  parts(line) { const {shown} = this; return !this.off && shown.length === 1 && words(shown[0]) === line ? shown[0] : null; }
  /** Reads the text by `read` from now on, or shows the field's own where it is null. */
  by(read) { this.read = read; this.off = !read; this.draw(); }
  /** Has the text lie behind the field, where `on`, also where it has no colors: there it can be marked. */
  found(on) { this.finds = on; this.draw(); }
  /** Where in the text the place `offset` of `node` is, which lies in a line behind the field. */
  place(node, offset) {
    const line = this.nodes.findIndex(one => one.contains(node)), before = document.createRange();
    before.setStart(this.nodes[line], 0); before.setEnd(node, offset);
    return this.shown.slice(0, line).reduce((all, line) => all + words(line).length + 1, 0) + before.toString().length;
  }
  /** Lets the field show its own text. */
  plain() { this.field.classList.remove('colored'); this.back.replaceChildren(); this.nodes = []; this.shown = []; }
}

/** A textarea that holds `value`, with its colors behind it: `{node, text, colors}`. */
export function editor(value, read) {
  const node = el('div', 'editor'), back = el('div', 'colors'), text = Object.assign(el('textarea', ''), {value, spellcheck: false});
  node.append(back, text);
  const colors = new Colors(text, back, read);
  /** Shows the line that the caret is in, also where a keyboard has just taken half of the room. */
  const reveal = () => {
    const line = text.value.slice(0, text.selectionStart).split('\n').length - 1, at = colors.nodes[line]?.offsetTop ?? text.scrollHeight * line / text.value.split('\n').length;
    if (at < text.scrollTop || at > text.scrollTop + text.clientHeight - 60) text.scrollTop = Math.max(0, at - text.clientHeight / 3);
  };
  /** Looks for words in the text, as `finder` of find.js does, which lies behind the field. The last one shown is chosen in it, unless
   *  the person went on in the text meanwhile. */
  const finds = says => {
    colors.found(true);
    let went = false;
    const goes = () => { went = true; }, steps = ['focus', 'input', 'keydown', 'pointerdown'], looks = finder(back, says, () => { text.scrollTop = back.scrollTop; });
    for (const step of steps) text.addEventListener(step, goes);
    return {look(words) { went = false; looks.look(words); }, go(step) { went = false; looks.go(step); }, drop(had) {
      const mark = looks.drop();
      for (const step of steps) text.removeEventListener(step, goes);
      if (had && !went && mark?.startContainer.isConnected) text.setSelectionRange(colors.place(mark.startContainer, mark.startOffset), colors.place(mark.endContainer, mark.endOffset));
      colors.found(false);
    }};
  };
  return {node, text, colors, reveal, finds, draw: () => colors.draw()};
}
