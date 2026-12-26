// A terminal window: what was printed, then the line being typed. Programs print to it and read the line.
import {from64} from './bytes.js';
import {raster} from './drop.js';
import {classed as el} from './dom.js';
import {Colors} from './highlight.js';
import {Talk} from './prompt.js';
import {ends} from './sight.js';
const PRINTED_MOST = 400_000, PART = 3000, PICTURE_MOST = 32 << 20, PIXELS_MOST = 1 << 26, REPLY_MS = 500, encoder = new TextEncoder();

/** `text` with … for what looks like a key: what is kept for a reload is to hold none. */
const masked = text => text.replace(/(--[\w-]+-(?:key|token)[= ]+|--(?:token|secret|password)[= ]+|\b\w*(?:KEY|TOKEN|SECRET|PASSWORD)[ \t]*=[ \t]*)(?:'[^']*'?|"[^"]*"?|[^\s;&|]+)/g, '$1…')
  .replace(/\b(tskey-|sk-|gh[pousr]_|github_pat_|xox[a-z]-|AKIA)[\w-]{8,}/g, '$1…');

/** The one that turns while the page loads (index.html), for a smaller wait. */
const GALAXY = document.querySelector('.galaxy')?.cloneNode(true);

/** `text` with … for all that may be a key, though some of it is none: for what leaves the tab unasked. */
export const bare = text => masked(text.replace(/-----BEGIN [^-]*-----[^]*?(-----END [^-]*-----|$)/g, '…'))
  .replace(/(\b(?:bearer|basic)\s+)[\w.~+/=-]+/gi, '$1…').replace(/(:\/\/)\S+@/g, '$1…@').replace(/(\s(?:-u|--user)(?:[= ]\s*)?)(?=\S*:)\S+/g, '$1…').replace(/(\b(?:mysql|mariadb)\w*\s(?:.*\s)?-p)\S+/g, '$1…')
  .replace(/\b(glpat-|npm_|AIza|sk_live_|sk_test_|rk_live_|hf_|xai-|ya29\.|eyJ)[\w.-]{8,}/g, '$1…').replace(/\b(password|login|account)\s+(?!is\b|for\b|and\b|to\b)\S{6,}/gi, '$1 …')
  .replace(/([\w-]*(?:key|token|secret|pass|passw(?:or)?d|passwd|pwd|passphrase|auth|credential|cookie|signature)[\w-]*["']?(?:\s*[:=]|\s(?:\\\s)?)\s*)("[^"]*"?|'[^']*'?|[^\s,;&|]+)/gi, (all, name) => /[:=]\s*$/.test(name) && !/^(OLD)?PWD=/.test(name) || /^-/.test(name) ? name + '…' : all)
  .replace(/[\w+/=.-]{20,}/g, word => /\d/.test(word) && /[a-z]/i.test(word) && !word.split(/[/.-]/).every(part => /^([a-z]{0,20}|\d{1,4})$/i.test(part)) ? '…' : word);
/** The parts, [from, to], of each of `nodes`, the text of one block, that `bare` leaves out: also of a word that stands in several, as its colors change. */
export function barred(nodes) {
  const whole = nodes.map(node => node.data).join(''), safe = bare(whole), out = new Map(nodes.map(node => [node, []]));
  if (safe === whole) return out;
  const words = new Set(safe.split(/\s+/)), gone = [...whole.matchAll(/\S+/g)].filter(([word]) => !words.has(word)).map(({0: word, index}) => [index, index + word.length]);
  let at = 0, first = 0;
  for (const node of nodes) {
    const end = at + node.data.length;
    while (first < gone.length && gone[first][1] <= at) first++;
    for (let i = first; i < gone.length && gone[i][0] < end; i++) out.get(node).push([Math.max(gone[i][0], at) - at, Math.min(gone[i][1], end) - at]);
    at = end;
  }
  return out;
}

/** Whether `text`, which the person wrote, seems to hold a key or a password. */
const holds_key = text => {
  // A long word is no word, and slow to look for keys in. Those of a sentence follow these too: my account settings.
  const said = text.replace(/\b(password|login|account|basic|bearer|author)\b:?\s+(?=[a-z]+\b)/gi, '');
  return /\S{200,}/.test(text) || bare(said) !== said || /\b(password|passphrase|passcode|pass|secret|token|key)\b[^.?!]{0,20}?\s(?=[^\s/.]*\d)(?=[^\s/.]*[a-z])[^\s/.]{6,}/i.test(text);
};

const lines_in = node => node.textContent.split('\n').length - 1;
/** Says how high `part`, which has `more` lines now, is until it was in sight once. */
const sized = (part, more) => { part.lines += more; part.style.containIntrinsicBlockSize = `auto ${part.lines * 1.4}em`; };
const words_of = node => node.classList.contains('talk') ? Talk.words(node) : node.textContent;

export class Terminal {
  constructor(body) {
    Object.assign(this, {past: [], entered: [], advised: '', at: 0, size: 0, tail: '', decoders: {}, held: {}, drawing: null, queue: [], colors: [], program: null, asking: null, quiet: false, rests: [], readies: [], asks: [], talk: null, aimed: {line: null, agent: false}, to: null, holds: false, goes_on: false, breaks: 0, later: []});
    this.node = el('div', 'term'); this.out = el('span'); this.live = el('span', 'live'); this.prompt = el('span');
    // What is hidden has a field of its own, and only one of the two is in the page: a Mac guards its keyboard for as long
    // as a password field has the focus, and a field that turns back into text keeps that guard.
    // The one for a line is a textarea of one row: over an `input`, iOS offers the passwords of this site, whatever `autocomplete` says.
    const field = (tag, more) => { const one = Object.assign(el(tag, 'entry'), {ariaLabel: 'Command line', autocapitalize: 'off', autocomplete: 'off', spellcheck: false, placeholder: ' ', ...more}); one.setAttribute('autocorrect', 'off'); return one; };
    this.input = this.open = field('textarea', {rows: 1}); this.secret = field('input', {type: 'password'});
    const line = el('span', 'line'), back = el('span', 'colors');
    line.append(back, this.input); this.hues = new Colors(this.input, back, null);
    this.go = Object.assign(el('button', 'enter'), {type: 'button', textContent: '↵', ariaLabel: 'Enter this line', hidden: true, onclick: event => { event.stopPropagation(); this.send(); this.input.focus({preventScroll: true}); }});
    this.live.append(this.prompt, line, this.go); this.live.addEventListener('input', () => { this.go.hidden = true; this.aim(); });
    this.prompt.onclick = event => { if (!this.live.classList.contains('aims')) return; event.stopPropagation(); this.to = this.live.classList.contains('agents') ? 'shell' : 'agent'; this.mark(); this.input.focus({preventScroll: true}); }; this.node.append(this.out, this.live); body.append(this.node);
    this.out.setAttribute('role', 'log');
    this.end = ends(this.node); this.end.watch(this.out);
    this.node.onclick = event => {
      if (event.target.closest('.talk')) return;
      const line = event.target.closest('.types')?.textContent;
      if (line === undefined || !this.writes() || this.asking || this.quiet || !getSelection().isCollapsed) return;
      // What is being typed stays.
      if (this.input.value && this.input.value !== this.offered) return;
      this.input.value = this.offered = line; this.hues.draw(); this.aim(); this.go.hidden = false; this.input.focus({preventScroll: true}); this.down();
    };
    this.node.onmouseup = event => { if (!event.target.closest('.talk') && getSelection().isCollapsed) this.input.focus({preventScroll: true}); };
    this.open.onkeydown = this.secret.onkeydown = event => { const was = this.input.value; this.key(event); if (this.input.value !== was) { this.hues.draw(); this.aim(); } };
    // Some keyboards enter a line with no key that says so.
    this.open.onbeforeinput = event => { if (/^insert(LineBreak|Paragraph)$/.test(event.inputType)) { event.preventDefault(); if (!this.pasting) this.send(); } };
    // A textarea takes a line's end, which nobody would see: lines that come in another way than a paste are one line, which the person enters.
    const joins = event => { if (/[\r\n]/.test(this.open.value) && !event.isComposing) { const at = this.open.selectionEnd; this.open.value = this.open.value.replace(/[\r\n]/g, ' '); this.open.setSelectionRange(at, at); } };
    this.open.addEventListener('input', joins, true); this.open.addEventListener('compositionend', joins, true);
    this.open.onpaste = this.secret.onpaste = event => {
      const text = event.clipboardData.getData('text');
      if (!text.includes('\n')) return;
      event.preventDefault();
      const lines = (this.input.value.slice(0, this.input.selectionStart) + text).replace(/\r/g, '').split('\n');
      if (this.asking?.joins || (this.talk && this.holds && this.input === this.open)) { this.input.value = `${lines.join(' ')}${this.input.value.slice(this.input.selectionEnd)}`; return this.hues.draw(); }
      if (this.input === this.open && this.open_to_words()) return void this.pastes(lines);
      this.input.value = lines.pop(); this.hues.draw();
      this.queue.push(...lines); this.next();
    };
  }

  /** Whether a tapped line may stand at the prompt: that of the shell, also before its first one, or that of `cosmic repl`. */
  writes() { return this.idle || !!this.program && (!this.began || /^\s*(cosmic )?repl\b/.test(this.ran_line ?? '')); }

  /** Shows `text` beside a small galaxy that turns, until what this answers is removed. */
  wait(text) {
    const node = el('span', 'wait'), galaxy = GALAXY?.cloneNode(true);
    if (galaxy) node.append(galaxy);
    node.append(text); this.out.after(node); this.down();
    return node;
  }
  /** Shows `bytes`, or text, in the color `kind` says. */
  print(data, kind = '') {
    const decoder = this.decoders[kind] ??= new TextDecoder();
    const all = (this.held[kind] ?? '') + (typeof data === 'string' ? data : decoder.decode(data, {stream: true}));
    // A picture's escape may come in parts: what has begun waits for its end.
    const begun = /\x1b(_[^\x1b]*\x1b?|\]\d{0,3}(;[^\x07\n]{0,8})?)?$/.exec(all)?.index ?? all.length;
    this.held[kind] = all.length - begun > 65536 ? '' : all.slice(begun);
    for (const [i, part] of all.slice(0, begun).split(/\x1b_([^\x1b]*)\x1b\\/).entries()) if (i % 2) this.picture(part, kind); else this.plain(part, kind);
    this.down();
  }
  plain(text, kind) {
    // The marks of a prompt say nothing here, as any program may print them: `prompt:` of shell.js tells of one.
    text = text.replace(/\x1b\]133;[^\x07\x1b]*\x07/g, '');
    for (let mark; (mark = /\x1b\[H\x1b\[2J/.exec(text));) {
      this.show_text(text.slice(0, mark.index), kind);
      text = text.slice(mark.index + mark[0].length);
      this.clear();
    }
    this.show_text(text, kind);
  }
  show_text(part, kind) {
    const text = part.replace(/\x1b\[[0-9;?]*[A-Za-ln-z]/g, '').replace(/\r(?!\n)/g, '\n');
    if (!text) return;
    this.tap?.(text.replace(/\x1b\[[\d;]*m/g, ''));
    // A line with no end is the prompt of what comes next.
    const cut = text.lastIndexOf('\n') + 1;
    if (cut) { this.put(this.tail + text.slice(0, cut), kind); this.tail = text.slice(cut); } else this.tail += text;
    this.prompt.textContent = this.tail.replace(/\x1b\[[\d;]*m/g, ''); this.prompt.className = kind; if (this.talk) this.mark();
  }
  /** Takes one escape of the kitty graphics protocol: a PNG in base64, in parts, to be shown `c` columns wide or `r` rows
   *  high. That is what `cosmic image` prints; nothing else of the protocol is known here. */
  picture(part, kind) {
    // The protocol's own limit is 4096. A search with two ways to read a long part would take the square of its length.
    if (part[0] !== 'G' || part.length > 65536) return;
    const cut = part.indexOf(';'), list = part.slice(1, cut < 0 ? undefined : cut), data = cut < 0 ? '' : part.slice(cut + 1);
    if (!/^[A-Za-z0-9+/]*={0,2}$/.test(data)) return;
    const keys = Object.fromEntries(list.split(',').map(one => one.split('=')));
    if (keys.a === 'T') this.drawing = keys.f === '100' && (keys.t ?? 'd') === 'd' ? {keys, data: [], size: 0} : null;
    const {drawing} = this;
    if (!drawing) return;
    drawing.data.push(data); drawing.size += data.length;
    if (drawing.size > PICTURE_MOST) { this.drawing = null; return; }
    if (keys.m === '1') return;
    this.drawing = null;
    const text = drawing.data.join('');
    let head;
    try { head = from64(text.slice(0, 32)); } catch { return; }
    if (raster(head) !== 'image/png' || head.length < 24) return;
    const view = new DataView(head.buffer, head.byteOffset), width = view.getUint32(16), height = view.getUint32(20), {c, r} = drawing.keys;
    if (width * height > PIXELS_MOST) return;
    const image = Object.assign(el('img'), {width, height, alt: 'a picture', src: 'data:image/png;base64,' + text});
    if (/^\d{1,4}$/.test(c)) image.style.width = c + 'ch'; else if (/^\d{1,4}$/.test(r)) { image.style.height = r * 1.4 + 'em'; image.style.width = 'auto'; }
    if (this.tail) this.put(this.tail, kind);
    this.tail = ''; this.prompt.textContent = '';
    this.add(image, 100 + text.length / 100 + width * height / 1000);
  }
  /** Adds `node` to what was printed, and drops the oldest where that is too much: `cost` is in characters, or what a picture weighs as them.
   *  The lines stand in parts, of which the browser lays out those in sight alone (style.css): a line in a full terminal then costs nothing. */
  add(node, cost) {
    const {out, talk} = this, is_part = one => !!one?.classList.contains('part');
    let part = out.lastChild;
    node.cost = cost;
    if (node.classList.contains('talk')) out.append(node); else {
      if (!is_part(part) || (part.holds >= PART && part.lastChild.textContent.endsWith('\n'))) { part = Object.assign(el('span', 'part'), {holds: 0, lines: 0}); out.append(part); }
      part.append(node); part.holds += cost; sized(part, lines_in(node));
    }
    for (this.size += cost; this.size > PRINTED_MOST;) {
      const first = talk?.holds() && out.firstChild === talk.log ? out.childNodes[1] : out.firstChild, oldest = is_part(first) ? first.firstChild : first;
      if (!oldest || oldest === node) break;
      this.size -= oldest.cost ?? 0; oldest.remove();
      if (is_part(first)) if (first.firstChild) sized(first, -lines_in(oldest)); else first.remove();
    }
  }
  /** Puts `text` before the line being typed, in the colors its own escapes ask for. */
  put(text, kind) {
    // A link to `type:` is a line that a click writes at the prompt, as it is read here. To enter it is up to who reads it.
    const parts = text.split(/\x1b\]8;;type:\x07([^\x1b\n]*)\x1b\]8;;\x07/);
    if (parts.length > 1) {
      for (const [i, part] of parts.entries()) if (i % 2 && part.length < 300 && !/[\p{Cc}\p{Cf}]|\s{3}/u.test(part)) this.add(Object.assign(el('span', `types ${kind}`.trim()), {textContent: part}), part.length); else if (part) this.put(part, kind);
      return;
    }
    for (const [i, part] of text.split(/\x1b\[([\d;]*)m/).entries()) {
      if (i % 2) { this.colored(part); continue; }
      if (!part) continue;
      const name = [kind, ...this.colors].join(' ') + (/[█▀▄]{4}/.test(part) ? ' dense' : '');
      for (let at = 0, end; at < part.length; at = end) {
        end = part.indexOf('\n', at + PART) + 1 || part.length;
        const text = part.slice(at, end);
        this.add(Object.assign(el('span', name), {textContent: text}), text.length);
      }
    }
  }
  /** Prints what the tab has to say while a line is being typed. */
  say(text, kind) { const tail = this.idle ? this.tail : ''; if (this.idle) this.tail = ''; this.print(text, kind); if (tail) this.print(tail); if (kind === 'hint') this.advises(text); }
  /** Keeps the line that `text` sets apart to be clicked, or none. cosmic itself says it, and no program: a phone has a button for it (taps.js) until it is entered. */
  advises(text) {
    this.advised = /^ +\x1b\]8;;type:\x07([^\x1b\n]+)\x1b\]8;;\x07$/m.exec(text)?.[1] ?? '';
    this.node.dispatchEvent(new Event('advised', {bubbles: true}));
  }
  /** Takes the numbers of one escape: bold, dim, and the sixteen colors. */
  colored(codes) {
    const colors = new Set(this.colors), color = number => { for (const name of colors) if (/^c\d$/.test(name)) colors.delete(name); if (number != null) colors.add('c' + number); };
    const all = codes.split(';').map(Number);
    for (let i = 0; i < all.length; i++) {
      const code = all[i];
      if (code === 0) colors.clear(); else if (code === 1) colors.add('strong'); else if (code === 2) colors.add('dim');
      else if (code === 22) { colors.delete('strong'); colors.delete('dim'); } else if (code === 39) color();
      else if (code >= 30 && code <= 37) color(code - 30); else if (code >= 90 && code <= 97) color(code - 90);
      else if (code === 38 || code === 48) i += all[i + 1] === 5 ? 2 : 4;
    }
    this.colors = [...colors];
  }
  /** What was printed, the last first: the pieces of text, and the talks. */
  *printed() {
    for (let one = this.out.lastChild; one; one = one.previousSibling)
      if (one.classList.contains('talk')) yield one; else for (let node = one.lastChild; node; node = node.previousSibling) yield node;
  }
  /** What it shows, for `back`, but for a key that a line held: the last of the text with its colors, and of the lines typed. */
  kept(most = 40_000) {
    const all = [], text = [];
    let left = most;
    for (const node of this.printed()) { if (left <= 0) break; const part = words_of(node).slice(-left); left -= part.length; all.push([node.classList.contains('talk') ? 'said' : node.className, part]); }
    // A key and its name may be in two colors, so a line is masked as a whole, and one that holds a key loses its colors.
    const put = (name, part) => { if (text.at(-1)?.[0] === name) text.at(-1)[1] += part; else if (part) text.push([name, part]); };
    let line = [];
    const end = () => { const whole = line.map(([, part]) => part).join(''), said = masked(whole); if (said !== whole) put(line[0][0], said); else for (const [name, part] of line) put(name, part); line = []; };
    for (const [name, part] of all.reverse()) for (const piece of part.split(/(?<=\n)/)) { line.push([name, piece]); if (piece.endsWith('\n')) end(); }
    end();
    return {text, past: this.past.slice(-200).map(masked), entered: this.entered.slice(-20).filter(line => masked(line) === line), advised: this.advised};
  }
  back({text, past, entered = [], advised = ''}) {
    for (const [name, part] of text) { if (part) this.add(Object.assign(el('span', String(name)), {textContent: part}), part.length); }
    this.past = past.map(String); this.entered = entered.map(String); this.advised = String(advised); this.at = this.past.length; this.down();
  }
  /** The shell is to prompt, after a line that ended with `status`, or for the rest of one in which `quote` is open. */
  rest(status, quote) {
    // `quote` is there, though it may be empty, where the line goes on.
    this.goes_on = quote !== undefined;
    this.shown = false;
    this.colors = []; this.drawing = null; this.named?.('');
    this.status = status; this.tap = null;
    for (const done of this.rests.splice(0)) done();
    if (this.tail) this.show_text('\n', '');
    // What ran is what the shell says, which may be more than one line, or none of what was typed.
    const line = this.ran_line, {whole} = this;
    this.ran_line = this.whole = null;
    if (line != null) this.ended?.(line, status);
    if (whole != null) this.ran?.(whole, status, this)?.catch?.(() => {});
    if (quote && this.ran && !this.warned) this.print(`\nA quote in that line is open, so the shell waits for its end. Type \x1b]8;;type:\x07${quote}\x1b]8;;\x07 and Enter to close it. Text with a ' in it goes between two ".\n\n`, 'hint');
    this.warned = !!quote;
  }
  /** The shell waits for a line. */
  ready() { this.idle = this.began = true; if (!this.shell.agent) this.shell.program?.hand?.forgive(); this.shell.prompted = true; for (const done of this.readies.splice(0)) done(); this.next(); this.prompted?.(); this.aim(); this.turns(); }
  /** Tells whoever asks that a line runs now, or that one has ended. */
  turns() { this.node.dispatchEvent(new Event('turn', {bubbles: true})); }
  /** Whether `words` stand in the line that the person had this terminal run, so that no script says them. */
  by_hand(words) { const plain = text => text.replace(/["'\\]/g, '').replace(/\s+/g, ' ').trim(); return ` ${plain(this.whole ?? this.ran_line ?? '')} `.includes(` ${plain(words.join(' '))} `); }
  /** Whether `words` are a whole command of that line, and not only what it gives to another. */
  whole_line(words) {
    const plain = text => text.replace(/["'\\]/g, '').replace(/\s+/g, ' ').trim(), parts = (this.whole ?? this.ran_line ?? '').match(/(?:\\[^]|'[^']*'|"(?:\\[^]|[^"\\])*"|[^;&|\n])+/g) ?? [];
    return parts.some(part => plain(part) === plain(words.join(' ')));
  }
  /** The shell runs `whole`, which stands at the prompt, also where it was typed while something else ran. */
  runs(whole) {
    if (!this.shown) this.put(`${this.tail}${whole}\n`, 'typed'), this.tail = this.prompt.textContent = '', this.ran_line = whole;
    this.idle = false; this.whole = whole; this.turns();
  }
  /** How wide a character is, in pixels. */
  wide() { const probe = el('span', ''); probe.textContent = '0'.repeat(50); this.out.append(probe); const wide = probe.getBoundingClientRect().width / 50; probe.remove(); return wide || 8; }
  link(url) {
    if (!/^https?:\/\//.test(url)) return;
    this.put(this.tail, ''); this.tail = ''; this.prompt.textContent = '';
    this.add(Object.assign(el('a'), {href: url, textContent: url, target: '_blank', rel: 'noopener noreferrer'}), url.length);
    this.down();
  }
  /** Puts the names of `files` in the line being typed, written as a shell reads them. */
  name(files) {
    const {input} = this, at = input.selectionStart ?? input.value.length, before = input.value.slice(0, at);
    const text = (/\S$/.test(before) ? ' ' : '') + files.map(file => file.replace(/^-/, './-').replace(/[^\w.\/@%+=:,\u0080-\uffff-]|\s/g, '\\$&')).join(' ') + ' ';
    input.setRangeText(text, at, input.selectionEnd ?? at, 'end'); input.focus(); this.aim();
  }
  /** How many columns and rows show: a letter of the font is 0.6 of its size wide. */
  cells() {
    const {clientWidth, clientHeight} = this.node, size = parseFloat(getComputedStyle(this.node).fontSize);
    return {columns: Math.max(1, Math.floor((clientWidth - 32) / (size * .6))), rows: Math.max(1, Math.floor((clientHeight - 29) / (size * 1.4)))};
  }
  /** What it shows, but for a line being typed. */
  text() { return [...this.printed()].reverse().map(words_of).join('') + this.tail.replace(/\x1b\[[\d;]*m/g, ''); }
  /** Enters `line`, for the program that runs or for the shell, and waits `ms` for the prompt: what was printed, and the status. */
  async watched(line, ms, signal) {
    this.watching = true;
    try { return await this.watches(line, ms, signal); } finally { this.watching = false; }
  }
  async watches(line, ms, signal) {
    let output = '', stop;
    const over = new Promise(done => { const timer = setTimeout(done, ms); stop = () => { clearTimeout(timer); done(); }; signal?.addEventListener('abort', stop, {once: true}); });
    const wait = (list, then) => Promise.race([new Promise(done => list.push(done)).then(() => then), over.then(() => false)]);
    // A shell that is starting has not asked for its first line.
    if (!this.began && !await wait(this.readies, true)) return {output, ended: false};
    if (signal?.aborted) return {output, ended: false};
    this.tap = text => { output = (output + text).slice(-1 << 16); };
    // A question is there to be answered by the next line.
    const replies = !!this.asking && this.idle, rest = Promise.race([wait(this.rests, true), wait(this.asks, false), ...(replies ? [new Promise(done => setTimeout(done, REPLY_MS, false))] : [])]);
    this.enter(line);
    const ended = await rest;
    if (!ended) this.tap = null;
    // The next line waits for the prompt.
    if (ended && !this.idle) await wait(this.readies, true);
    stop();
    return {output, ended, status: this.status};
  }
  down() { this.end.down(); }
  clear() { this.out.replaceChildren(); this.size = 0; this.tail = ''; this.prompt.textContent = ''; if (this.talk?.holds()) this.add(this.talk.log, this.talk.log.cost); }

  /** Reads one line, asked for by `question`; `hidden` shows none of it, and `joins` has lines that are pasted be one. */
  ask(question, hidden = false, joins = false) {
    this.held = {};
    this.print(question);
    return new Promise(done => { this.asking = {done, hidden, joins}; this.field(); this.input.focus(); this.next(); if (!hidden && this.asking) for (const heard of this.asks.splice(0)) heard(); });
  }
  /** Whether what is typed next is a key, or is hidden as one. */
  secret_due() { return this.quiet || !!this.asking?.hidden; }
  /** From here a key is about to be asked for: what is typed is hidden, and waits for a question. */
  hush(quiet) { this.quiet = quiet; this.field(); this.next(); }
  /** Puts the field in the page that belongs there now. The focus goes over first, so that a phone keeps its keyboard. */
  field() {
    const was = this.input, now = this.quiet || this.asking?.hidden ? this.secret : this.open;
    if (was === now) return;
    now.value = now === this.secret ? was.value : ''; was.value = '';
    this.input = now; was.after(now);
    if (document.activeElement === was) now.focus({preventScroll: true});
    was.remove(); this.hues.draw();
  }
  /** Gives the lines typed to `program` until it is null. */
  attach(program) { this.breaks++; this.later = []; this.program = program; this.next(); }

  next() { while (this.queue.length && !this.holds && (this.asking || (!this.quiet && (this.program || this.idle)))) this.enter(this.queue.shift()); }
  enter(line) {
    const hidden = this.asking?.hidden;
    // A line that holds a key is one text, which `kept` can mask.
    const parts = !hidden && this.typed?.line === line && masked(line) === line ? this.typed.parts : null;
    this.typed = null;
    if (parts) { this.put(this.tail, 'typed'); for (const [part, kind] of parts) this.add(Object.assign(el('span', kind ? 'h-' + kind : 'typed'), {textContent: part}), part.length); this.put('\n', ''); }
    else this.put(`${this.tail}${hidden ? '' : line}\n`, 'typed');
    if (this.idle && !this.goes_on) this.stood = this.prompt.textContent;
    this.tail = ''; this.prompt.textContent = ''; this.down();
    if (this.asking) { const {done} = this.asking; this.asking = null; this.field(); return done(line); }
    if (line.trim() && line !== this.past.at(-1)) this.past.push(line);
    if (this.idle && !this.goes_on) this.enters(line);
    this.at = this.past.length;
    this.shown = true;
    if (this.idle) { this.idle = false; this.ran_line = line; }
    this.program?.input(encoder.encode(line + '\n'));
  }
  /** Keeps `line`, which the person entered at the prompt of the shell, or with a star, said to the agent. `past` also has what a program read. */
  enters(line) { line = line.trimEnd(); if (line === this.advised) this.advised = ''; if (line && !line.endsWith('\\')) this.entered.push(line); }
  /** Whether a line typed now may be the agent's: at the prompt of the shell, and nowhere else. */
  open_to_words() { return !!this.talk?.on && this.idle && !this.goes_on && !this.asking && !this.quiet && !this.queue.length && !this.holds; }
  /** Finds out whose the line at the prompt is, and shows it before it is entered. */
  aim() {
    if (!this.talk) return;
    const line = this.input.value;
    if (!line.trim()) this.to = null;
    if (!this.open_to_words() || !line.trim() || line === this.offered) this.aimed = {line: null, agent: false};
    else if (this.aimed.line !== line) this.whose(line).then(() => { if (this.input.value === line) this.mark(); });
    this.mark();
  }
  /** Whether `line` is the agent's, or null where the shell does not say. */
  async whose(line) {
    if (this.aimed.line === line) return this.aimed.agent;
    const agent = await Promise.race([this.shell.words_in(line, this.talk.spoke()), new Promise(done => setTimeout(done, 1500, null))]).catch(() => null);
    if (agent !== null && (this.input.value === line || this.holds)) this.aimed = {line, agent};
    return agent;
  }
  /** Shows where the line goes: the shell's own sign, or a star for the agent. */
  mark() {
    const {value} = this.input, may = this.open_to_words() && !!value.trim() && value !== this.offered, agent = may && (this.to ? this.to === 'agent' : this.aimed.agent), text = this.tail.replace(/\x1b\[[\d;]*m/g, '');
    this.live.classList.toggle('aims', may); this.live.classList.toggle('agents', agent);
    this.open.ariaLabel = agent ? 'Message to the agent' : 'Command line';
    this.prompt.title = may ? `This goes to the ${agent ? 'agent' : 'shell'}. Shift-Enter, or a click here, sends it to the ${agent ? 'shell' : 'agent'}.` : '';
    if (!agent) this.prompt.textContent = text; else this.prompt.replaceChildren(this.signed().slice(0, -2), Object.assign(el('span', 'star'), {textContent: '✦'}), ' ');
  }
  /** Sends `line` to `to`, the shell or the agent, or to whom it is for where that is null; with `other`, to the other one. What is
   *  entered meanwhile waits for that, in `later`. */
  async sends(line, to, other) {
    const {talk, breaks} = this;
    this.holds = true;
    let agent = null;
    try { agent = await this.whose(line); } finally { this.holds = false; }
    this.aimed = {line: null, agent: false};
    // Ctrl-C came first, or the shell is another.
    if (this.breaks === breaks) {
      // Shift-Enter for a line that waited is the same Enter again.
      const again = this.warned_of === line, way = to && other && !again ? (to === 'agent' ? 'shell' : 'agent') : to;
      const words = agent !== null && (way ? way === 'agent' : agent !== other), secret = words && !again && holds_key(line);
      if (secret) { this.warned_of = line; this.say('\nThis may hold a key or a password, which the agent would see. Enter again sends it as it is.\n\n', 'hint'); }
      // With no answer, or where the agent cannot take it now, the line stays: the shell never gets words that were meant for the agent.
      if (agent === null || secret || (words && (!this.open_to_words() || talk.stopped))) { this.input.value = [line, ...this.later.splice(0).map(([one]) => one), this.input.value].join(' ').trim(); this.to = words ? 'agent' : way; }
      else if (!words) this.queue.unshift(line);
      else {
        const since = this.since();
        // What is said while it works stands in its part, above.
        if (!talk.works()) this.put(this.signed() + line + '\n', 'typed');
        if (line !== this.past.at(-1)) this.past.push(line);
        this.enters('✦ ' + line);
        this.at = this.past.length; this.down();
        talk.takes(line, since).catch(error => talk.note(error.message));
      }
    }
    this.next();
    for (let more; !this.holds && (more = this.later.shift());) if (this.open_to_words()) this.sends(...more); else { this.queue.push(more[0]); this.next(); }
    this.hues.draw(); this.aim();
  }
  /** The end of what it showed since the agent last heard of it, with no key in it. */
  since(most = 3000) {
    let text = '';
    for (const node of this.printed()) { if (node === this.talk.log || node === this.told || text.length >= 2 * most) break; text = words_of(node).slice(-2 * most) + text; }
    this.told = this.printed().next().value;
    // A line that is cut may be the end of a key. A long word is no word, and slow to look for keys in.
    if (text.length > most) text = text.slice(-most).replace(/^[^\n]*\n?/, '');
    return bare(text.replace(/\S{200,}/g, '…')).replace(/((?:authorization|passw(?:or)?d|secret|token|api[-_ ]?key)["']?\s*[:=]).*/gi, '$1 …').replace(/\b(sshpass|redis-cli|mysql|psql)\b.*/g, '$1 …').trim();
  }
  /** The prompt with the star of the agent in place of the shell's sign. */
  signed() { return this.tail.replace(/\x1b\[[\d;]*m/g, '').replace(/[$%#>] ?$/, '') + '✦ '; }
  /** Takes lines that were pasted: words for the agent stand at the prompt as one, until they are entered. */
  async pastes(lines) {
    const all = lines.join(' ').replace(/\s+/g, ' ').trim(), {breaks} = this;
    this.input.value = all; this.holds = this.pasting = true;
    let agent = null;
    try { agent = await this.whose(lines.find(line => line.trim()) ?? ''); } finally { this.holds = this.pasting = false; }
    this.aimed = {line: null, agent: false};
    // What was typed meanwhile, or a Ctrl-C, leaves it as it is.
    if (this.breaks === breaks && this.input.value === all) {
      if (agent === false) { this.input.value = lines.pop(); this.queue.push(...lines); } else if (agent) this.aimed = {line: all, agent};
    }
    this.hues.draw(); this.next(); this.aim();
  }
  /** Gives `words` to the agent, whatever the shell makes of them. What is typed and not entered stays. */
  tells(words) { const {input} = this, draft = input.value; input.value = words; this.to = 'agent'; this.send(); input.value = draft; this.hues.draw(); this.aim(); }
  /** Enters the line that stands at the prompt; with `other`, for the one that it is not shown for. */
  send(other = false) {
    const {input} = this, line = input.value; input.value = ''; this.go.hidden = true;
    if (input === this.open && line.trim() && line !== this.offered && (this.open_to_words() || this.holds)) {
      const {to} = this; this.to = null; this.hues.draw();
      if (this.holds) this.later.push([line, to, other]); else this.sends(line, to, other);
      return;
    }
    this.offered = null;
    this.typed = input === this.secret ? null : {line, parts: this.hues.parts(line)}; this.hues.draw();
    this.queue.push(line); this.next();
    if (this.queue.length) this.down();
  }
  key(event) {
    if (event.key !== 'Shift') this.go.hidden = true;
    const {input} = this, take = () => event.preventDefault();
    if (event.key === 'Enter' && !event.isComposing) {
      take(); if (!this.pasting) this.send(event.shiftKey);
    } else if (event.ctrlKey && event.key === 'c' && getSelection().isCollapsed && input.selectionStart === input.selectionEnd) {
      take();
      this.breaks++; this.later = [];
      if (this.talk?.works() && this.idle && !input.value && !this.holds) return this.talk.stop();
      this.breaks_off();
    } else if (event.ctrlKey && event.key === 'd' && !input.value) { take(); this.program?.mark(); }
    else if (event.ctrlKey && event.key === 'l') { take(); const tail = this.tail; this.clear(); this.print(tail); }
    else if (event.ctrlKey && event.key === 'u') { take(); input.value = input.value.slice(input.selectionStart); input.setSelectionRange(0, 0); }
    else if (event.key === 'ArrowUp') { take(); if (this.at > 0) this.show(--this.at); }
    else if (event.key === 'ArrowDown') { take(); if (this.at < this.past.length) this.show(++this.at); }
    else if (event.key === 'Tab' && this.idle && input.value) { take(); this.complete(); }
  }
  /** Gives up what is typed, what is asked and the line that runs. */
  breaks_off() {
    const {input} = this;
    this.put(`${this.tail}${input === this.secret ? '' : input.value}^C\n`, 'typed'); this.tail = ''; this.prompt.textContent = ''; input.value = ''; this.queue = [];
    this.asking = null; this.quiet = false; this.field();
    this.idle = false; this.shell.interrupt();
  }
  show(at) { this.to = null; this.input.value = this.past[at] ?? ''; this.input.setSelectionRange(this.input.value.length, this.input.value.length); }
  /** Finishes the word before the end of the line: a command, or a file. */
  async complete() {
    const line = this.input.value, got = await this.shell.complete(line);
    if (!got || this.input.value !== line) return;
    // One line shows no name that has a line's end in it.
    const {from} = got, all = got.words.filter(one => !/[\r\n]/.test(one)), word = line.slice(from);
    if (!all.length) return;
    let same = all[0];
    for (const one of all) while (!one.startsWith(same)) same = same.slice(0, -1);
    if (same.length > word.length) this.input.value = line.slice(0, from) + same + (all.length === 1 && !/[/ ]$/.test(same) ? ' ' : '');
    else if (all.length > 1) { this.put(`${this.tail}${line}\n${all.join('  ')}\n`, ''); this.down(); }
    this.aim();
  }
}
