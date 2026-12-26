// What `cosmic lsp` knows of the names in an editor: those that fit where the person types, and the help of the one under the pointer.
import {classed as el} from './dom.js';
const REST_MS = 400, SHOWN_MOST = 200, MOST_PX = 280, WORD = /[A-Za-z_]\w*/g;

/** Where the character `character` of `line`, a line of the colors, is. */
export function place(line, character) {
  const walk = document.createTreeWalker(line, NodeFilter.SHOW_TEXT);
  for (let node, at = character; (node = walk.nextNode()); at -= node.length) if (at <= node.length) return [node, at];
  return null;
}
/** The part of `line` from the character `from` to `to`, or null. */
export function part(line, from, to) {
  const start = line && place(line, from), end = line && place(line, to);
  if (!start || !end) return null;
  const all = new Range();
  all.setStart(...start); all.setEnd(...end);
  return all;
}

/** The hints of one editor. `ask(method, position)` asks the server about the text as it is now, and `page(markdown)` gives the nodes that show
 *  a help text. */
export class Hints {
  constructor({node, text, colors}, ask, page) {
    Object.assign(this, {node, text, colors, ask, all: [], shown: []});
    // The links between the pages of the library lead nowhere here.
    this.page = help => page(help.replace(/\[(`[^`\]]+`)\]/g, '$1'));
    text.addEventListener('keydown', event => this.key(event), true);
    text.addEventListener('blur', () => this.close());
    text.addEventListener('scroll', () => { if (this.shown.length) this.puts(); else this.close(); });
    text.addEventListener('pointerdown', () => this.close());
    text.addEventListener('pointerleave', event => this.leaves(event));
  }
  close() { clearTimeout(this.rests); this.box?.remove(); this.box = this.start = undefined; this.all = this.shown = []; this.over = ''; }
  /** The pointer went elsewhere, which ends the help of a name, unless it went into it. */
  leaves({relatedTarget: to}) { clearTimeout(this.rests); if (this.shown.length || to === this.text || this.box?.contains(to)) return; this.over = ''; this.box?.remove(); this.box = undefined; }
  /** The word before the caret: the character of the text that it starts at, and its line and character there. */
  word() {
    const {value, selectionStart: caret, selectionEnd} = this.text;
    if (caret !== selectionEnd) return null;
    const head = value.slice(value.lastIndexOf('\n', caret - 1) + 1, caret), typed = /\w*$/.exec(head)[0];
    return {typed, start: caret - typed.length, line: value.slice(0, caret).split('\n').length - 1, character: head.length - typed.length, after: head.at(-1 - typed.length)};
  }
  /** Something was typed. The server is asked once for each word, and what it gave is chosen from as the word grows. */
  async typed({inputType}) {
    const at = this.word();
    if (this.takes) return;
    const names = at && (/^[A-Za-z_]/.test(at.typed) || (!at.typed && /[.:]/.test(at.after ?? '')));
    if (names && at.start === this.start && this.all.length) return this.show(at);
    if (!names || this.start !== at.start || inputType !== 'insertText') this.close();
    if (!names || inputType !== 'insertText' || at.start === this.start) return;
    this.start = at.start;
    const got = await this.ask('completion', {line: at.line, character: at.character + at.typed.length}), now = this.word();
    if (this.start !== at.start) return;
    if (!got?.items.length || now?.start !== at.start || document.activeElement !== this.text) return this.close();
    this.all = got.items.sort((a, b) => (a.sortText ?? a.label) < (b.sortText ?? b.label) ? -1 : 1);
    // The name of a module is of several words: the server says where what it completes starts.
    this.from = at.start - at.character + (got.items[0].textEdit?.range.start.character ?? at.character);
    this.show(now);
  }
  show(at) {
    const {from} = this, typed = this.text.value.slice(from, at.start) + at.typed, low = typed.toLowerCase();
    this.shown = this.all.filter(({label}) => label.toLowerCase().startsWith(low)).slice(0, SHOWN_MOST); this.steps = false;
    // A word that is whole needs no help.
    if (!this.shown.length || (this.shown.length === 1 && this.shown[0].label === typed)) { this.box?.remove(); this.box = undefined; this.shown = []; return; }
    const list = el('div', 'names');
    list.append(...this.shown.map(({label}, n) => { const one = el('button', ''); one.textContent = label; one.tabIndex = -1; one.onclick = () => { this.pick(n); this.take(); }; return one; }));
    this.opens(at.line, at.character - at.start + from, at.character + at.typed.length, list, el('div', 'about'));
    if (this.box) this.pick(0);
  }
  /** Opens the box of `parts` at what is from `from` to `to` in `line`. */
  opens(line, from, to, ...parts) {
    this.box?.remove(); this.box = el('div', 'hints'); this.box.append(...parts);
    // A press here leaves the caret where it is.
    this.box.onmousedown = event => event.preventDefault(); this.box.onpointerleave = event => this.leaves(event); this.node.append(this.box);
    this.of = [line, from, to]; this.puts();
  }
  /** Puts the box, whose parts changed, below its words, or above them where it has no room there and more above. */
  puts() {
    const {box, node, of: [line, from, to]} = this, at = part(this.colors.nodes[line], from, to)?.getBoundingClientRect(), all = node.getBoundingClientRect();
    if (!at || at.bottom < all.top || at.top > all.bottom) return this.close();
    box.style.maxHeight = '';
    const above = at.top - all.top, below = all.bottom - at.bottom, up = below < Math.min(MOST_PX, box.offsetHeight) && above > below;
    box.style.maxHeight = Math.min(MOST_PX, up ? above : below) + 'px'; box.style.left = Math.max(0, Math.min(at.left - all.left, all.width - box.offsetWidth)) + 'px';
    box.style.top = up ? 'auto' : at.bottom - all.top + 'px'; box.style.bottom = up ? all.bottom - at.top + 'px' : 'auto';
  }
  pick(n) {
    const [list, about] = this.box.children, one = this.shown[n];
    list.children[this.n]?.removeAttribute('aria-current'); this.n = n; list.children[n].setAttribute('aria-current', 'true'); list.children[n].scrollIntoView({block: 'nearest'});
    about.textContent = one.detail ?? '';
    if (one.documentation) this.page(one.documentation.value).then(nodes => { if (this.shown[this.n] === one && about.isConnected) { about.append(...nodes); this.puts(); } }, () => {});
    this.puts();
  }
  take() {
    const {text} = this, one = this.shown[this.n], caret = text.selectionStart, {from} = this;
    this.close(); text.focus(); text.setSelectionRange(from, caret);
    // It is one step to undo, which no other way of a change to a field is.
    this.takes = true; document.execCommand('insertText', false, one.textEdit?.newText ?? one.label); this.takes = false;
  }
  key(event) {
    if (!this.box || event.isComposing) return;
    const {key, metaKey, ctrlKey, altKey, shiftKey} = event, plain = !metaKey && !ctrlKey && !altKey && !shiftKey, step = {ArrowDown: 1, ArrowUp: -1}[key];
    // Enter ends the line, unless the person chose a name with the arrows.
    if (this.shown.length && plain && step) { this.steps = true; this.pick((this.n + step + this.shown.length) % this.shown.length); }
    else if (this.shown.length && plain && (key === 'Tab' || (key === 'Enter' && this.steps))) this.take();
    else if (key === 'Escape') { const {start} = this; this.close(); this.start = start; }
    else { if (!this.shown.length || /^(Arrow|Home|End|Page|Enter)/.test(key)) this.close(); return; }
    event.preventDefault(); event.stopImmediatePropagation();
  }
  /** The pointer is at `clientX`, `clientY`: where it rests on a name, its help is shown. */
  points({clientX: x, clientY: y, pointerType, buttons}) {
    if (pointerType !== 'mouse' || buttons || this.shown.length) return;
    clearTimeout(this.rests);
    this.rests = setTimeout(async () => {
      const line = this.colors.nodes.findIndex(one => { const {top, bottom} = one.getBoundingClientRect(); return top <= y && y < bottom; }), node = this.colors.nodes[line];
      const word = node && [...node.textContent.matchAll(WORD)].find(({0: name, index}) => [...(part(node, index, index + name.length)?.getClientRects() ?? [])].some(({left, right, top, bottom}) => left <= x && x < right && top <= y && y < bottom));
      const over = word ? `${line}:${word.index}:${word[0]}` : '';
      if (over === this.over) return;
      this.close(); this.over = over;
      if (!word) return;
      const got = await this.ask('hover', {line, character: word.index}), nodes = got && await this.page(got.contents.value).catch(() => null);
      if (!nodes || this.over !== over || this.shown.length || this.colors.nodes[line] !== node) return;
      const about = el('div', 'about'); about.append(...nodes);
      this.opens(line, word.index, word.index + word[0].length, about);
    }, REST_MS);
  }
}
