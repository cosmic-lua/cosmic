// A terminal window: what was printed, then the line being typed. Programs print to it and read the line.
const PRINTED_MOST = 400_000, encoder = new TextEncoder();
const el = (name, className) => Object.assign(document.createElement(name), {className});

export class Terminal {
  constructor(body, {close}) {
    Object.assign(this, {close, past: [], at: 0, size: 0, tail: '', decoders: {}, queue: [], colors: [], program: null, asking: null});
    this.node = el('div', 'term'); this.out = el('span'); this.live = el('span', 'live'); this.prompt = el('span');
    this.input = Object.assign(el('input'), {ariaLabel: 'Command line', autocapitalize: 'off', autocomplete: 'off', spellcheck: false});
    this.input.setAttribute('autocorrect', 'off');
    this.live.append(this.prompt, this.input); this.node.append(this.out, this.live); body.append(this.node);
    this.out.setAttribute('role', 'log');
    this.node.onmouseup = () => { if (getSelection().isCollapsed) this.input.focus({preventScroll: true}); };
    this.input.onkeydown = event => this.key(event);
    this.input.onpaste = event => {
      const text = event.clipboardData.getData('text');
      if (!text.includes('\n')) return;
      event.preventDefault();
      const lines = (this.input.value.slice(0, this.input.selectionStart) + text).replace(/\r/g, '').split('\n');
      this.input.value = lines.pop();
      this.queue.push(...lines); this.next();
    };
  }

  /** Shows `bytes`, or text, in the color `kind` says. */
  print(data, kind = '') {
    const decoder = this.decoders[kind] ??= new TextDecoder();
    let text = typeof data === 'string' ? data : decoder.decode(data, {stream: true});
    // The shell marks its prompt: `A` before it with the status of the last line, `B` after it.
    for (let mark; (mark = /\x1b\]133;([AB]);?(\d*)\x07|\x1b\[H\x1b\[2J/.exec(text));) {
      this.show_text(text.slice(0, mark.index), kind);
      text = text.slice(mark.index + mark[0].length);
      if (!mark[1]) this.clear(); else if (mark[1] === 'A') this.rest(Number(mark[2])); else this.ready();
    }
    this.show_text(text, kind);
  }
  show_text(raw, kind) {
    const text = raw.replace(/\x1b\[[0-9;?]*[A-Za-ln-z]/g, '').replace(/\r(?!\n)/g, '\n');
    if (!text) return;
    // A line with no end is the prompt of what comes next.
    const cut = text.lastIndexOf('\n') + 1;
    if (cut) { this.put(this.tail + text.slice(0, cut), kind); this.tail = text.slice(cut); } else this.tail += text;
    this.prompt.textContent = this.tail.replace(/\x1b\[[\d;]*m/g, ''); this.prompt.className = kind;
    this.down();
  }
  /** Puts `text` before the line being typed, in the colors its own escapes ask for. */
  put(text, kind) {
    for (const [i, part] of text.split(/\x1b\[([\d;]*)m/).entries()) {
      if (i % 2) { this.colored(part); continue; }
      if (!part) continue;
      const node = el('span', [kind, ...this.colors].join(' ') + (/[█▀▄]{4}/.test(part) ? ' dense' : ''));
      node.textContent = part; this.out.append(node);
    }
    for (this.size += text.length; this.size > PRINTED_MOST && this.out.childNodes.length > 1;) { this.size -= this.out.firstChild.textContent.length; this.out.firstChild.remove(); }
  }
  /** Prints what the tab has to say while a line is being typed. */
  say(text, kind) { const tail = this.idle ? this.tail : ''; if (this.idle) this.tail = ''; this.print(text, kind); if (tail) this.print(tail); }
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
  /** What it shows, for `back`, but for a key that a line held: the last of the text with its colors, and of the lines typed. */
  kept(most = 40_000) {
    const text = [];
    for (let node = this.out.lastChild, left = most; node && left > 0; node = node.previousSibling) { const part = node.textContent.slice(-left).replace(/(--auth-key[= ]+)\S+/g, '$1…'); left -= part.length; text.unshift([node.className, part]); }
    return {text, past: this.past.slice(-200).map(line => line.replace(/(--auth-key[= ]+)\S+/g, '$1…'))};
  }
  back({text, past}) {
    for (const [name, part] of text) { this.out.append(Object.assign(el('span', String(name)), {textContent: part})); this.size += part.length; }
    this.past = past.map(String); this.at = this.past.length; this.down();
  }
  /** The shell is to prompt, after a line that ended with `status`. */
  rest(status) {
    this.colors = []; this.named?.('');
    if (this.tail) this.show_text('\n', '');
    const line = this.ran_line;
    this.ran_line = null;
    if (line != null && status === 0) this.ran?.(line, this)?.catch?.(() => {});
  }
  /** The shell waits for a line. */
  ready() { this.idle = true; this.shell.prompted = true; this.next(); }
  /** How wide a character is, in pixels. */
  wide() { const probe = el('span', ''); probe.textContent = '0'.repeat(50); this.out.append(probe); const wide = probe.getBoundingClientRect().width / 50; probe.remove(); return wide || 8; }
  link(url) {
    if (!/^https?:\/\//.test(url)) return;
    this.put(this.tail, ''); this.tail = ''; this.prompt.textContent = '';
    this.out.append(Object.assign(el('a'), {href: url, textContent: url, target: '_blank', rel: 'noopener noreferrer'}));
    this.down();
  }
  down() { this.node.scrollTop = this.node.scrollHeight; }
  clear() { this.out.replaceChildren(); this.size = 0; this.tail = ''; this.prompt.textContent = ''; }

  /** Reads one line, asked for by `question`; `hidden` shows none of it. */
  ask(question, hidden = false) {
    this.print(question);
    return new Promise(done => { this.asking = {done, hidden}; this.input.type = hidden ? 'password' : 'text'; this.input.focus(); this.next(); });
  }
  /** Gives the lines typed to `program` until it is null. */
  attach(program) { this.program = program; this.next(); }

  next() { while (this.queue.length && (this.asking || this.program || this.idle)) this.enter(this.queue.shift()); }
  enter(line) {
    const hidden = this.asking?.hidden;
    this.put(`${this.tail}${hidden ? '' : line}\n`, 'typed'); this.tail = ''; this.prompt.textContent = ''; this.down();
    if (this.asking) { const {done} = this.asking; this.asking = null; this.input.type = 'text'; return done(line); }
    if (line.trim() && line !== this.past.at(-1)) this.past.push(line);
    this.at = this.past.length;
    if (this.idle) { this.idle = false; this.ran_line = line; }
    this.program?.input(encoder.encode(line + '\n'));
  }
  key(event) {
    const {input} = this, take = () => event.preventDefault();
    if (event.key === 'Enter' && !event.isComposing) {
      take();
      const line = input.value; input.value = '';
      this.queue.push(line); this.next();
      if (this.queue.length) this.down();
    } else if (event.ctrlKey && event.key === 'c' && getSelection().isCollapsed && input.selectionStart === input.selectionEnd) {
      take();
      this.put(`${this.tail}${input.type === 'password' ? '' : input.value}^C\n`, 'typed'); this.tail = ''; this.prompt.textContent = ''; input.value = ''; this.queue = [];
      if (this.asking) { this.asking = null; input.type = 'text'; }
      this.idle = false; this.ran_line = null; this.shell.interrupt();
    } else if (event.ctrlKey && event.key === 'd' && !input.value) { take(); if (this.program) this.program.end(); else if (this.idle) { this.close(); if (this.idle && this.node.isConnected) this.print('$ '); } }
    else if (event.ctrlKey && event.key === 'l') { take(); const tail = this.tail; this.clear(); this.print(tail); }
    else if (event.ctrlKey && event.key === 'u') { take(); input.value = input.value.slice(input.selectionStart); input.setSelectionRange(0, 0); }
    else if (event.key === 'ArrowUp') { take(); if (this.at > 0) this.show(--this.at); }
    else if (event.key === 'ArrowDown') { take(); if (this.at < this.past.length) this.show(++this.at); }
    else if (event.key === 'Tab' && this.idle && input.value) { take(); this.complete(); }
  }
  show(at) { this.input.value = this.past[at] ?? ''; this.input.setSelectionRange(this.input.value.length, this.input.value.length); }
  /** Finishes the word before the end of the line: a command, or a file. */
  async complete() {
    const line = this.input.value, got = await this.shell.complete(line);
    if (!got?.words.length || this.input.value !== line) return;
    const {from, words: all} = got, word = line.slice(from);
    let same = all[0];
    for (const one of all) while (!one.startsWith(same)) same = same.slice(0, -1);
    if (same.length > word.length) this.input.value = line.slice(0, from) + same + (all.length === 1 && !same.endsWith('/') ? ' ' : '');
    else if (all.length > 1) { this.put(`${this.tail}${line}\n${all.join('  ')}\n`, ''); this.down(); }
  }
}
