// A talk with the agent, as messages: a face of `cosmic agent rpc`, whose sessions are those of `cosmic agent chat`. What the
// agent does shows on the desktop; the talk has one quiet line for it, which opens to what was run.
const encoder = new TextEncoder(), decoder = () => new TextDecoder();
const el = (name, className, text) => { const node = document.createElement(name); if (className) node.className = className; if (text != null) node.textContent = text; return node; };
/** How long a turn that was told to stop may take to end by itself. */
const STOP_MS = 1200, OUTPUT_MOST = 4000, LINKS_MOST = 6;

/** The words of a message, as the model's API takes one. */
const words_of = content => typeof content === 'string' ? content : (Array.isArray(content) ? content : []).filter(block => block?.type === 'text').map(block => block.text).join('\n');
const blocks_of = (content, type) => Array.isArray(content) ? content.filter(block => block?.type === type) : [];

export class Chat {
  /** `page` is what the page does for it: `start(words, out)`, the agent and its program; `render(text)`, Markdown as nodes;
   *  `models()`; `key(name)`, which asks for one; `front(w)`; `title(text)`; `remember(id)`; `elsewhere()`, whether the
   *  same session may run in a terminal. */
  constructor(body, page, id) {
    Object.assign(this, {page, id, agent: null, program: null, busy: false, sent: [], calls: new Map(), live: null, turn: null, told: null});
    this.log = el('div', 'talk'); this.log.role = 'log';
    this.form = el('form', 'say'); this.text = el('textarea'); this.go = el('button', 'main', 'Send'); this.halt = el('button', '', 'Stop');
    Object.assign(this.text, {rows: 1, placeholder: 'Message', ariaLabel: 'Message to the agent'}); this.halt.type = 'button'; this.halt.hidden = true;
    this.text.dataset.path = 'chat.txt';
    this.form.append(this.text, this.halt, this.go); body.append(this.log, this.form);
    this.form.onsubmit = event => { event.preventDefault(); this.say(this.text.value); };
    this.text.oninput = () => this.fit();
    this.text.onkeydown = event => { if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) { event.preventDefault(); this.form.requestSubmit(); } };
    this.halt.onclick = () => this.stop();
  }
  fit() { this.text.style.height = 'auto'; this.text.style.height = this.text.scrollHeight + 'px'; }
  /** Adds `node`, and keeps the end in sight for whoever reads there. */
  add(node, before = null) {
    const {log} = this, end = log.scrollHeight - log.scrollTop - log.clientHeight < 60;
    log.insertBefore(node, before); if (end) this.down();
    return node;
  }
  down() { this.log.scrollTop = this.log.scrollHeight; }
  note(text) { return this.add(el('p', 'aside', text)); }

  /** Shows what was said, or asks for what is missing. */
  async open() {
    this.log.replaceChildren();
    if (!(await this.page.models()).length) return this.keyless();
    if (this.id !== 0) { this.begin(); await this.ready; }
    if (!this.log.childElementCount) this.note('Say what you want. It sees this desktop, and does things on it.');
  }
  keyless() {
    this.log.replaceChildren();
    this.note('The agent needs a key of one of these companies. A plan of Claude or ChatGPT is no key.');
    const row = this.add(el('p', 'links'));
    for (const [name, says] of [['anthropic', 'Anthropic'], ['openai', 'OpenAI'], ['openrouter', 'OpenRouter']]) { const button = el('button', '', says); button.onclick = () => this.page.key(name); row.append(button); }
  }
  /** Starts the session `id`: the newest where it is null, and a new one where it is 0. `ready` resolves once it takes messages. */
  begin() {
    const {id} = this, of = decoder(), complaints = [], errors = decoder();
    let text = '', settle;
    this.started = false;
    this.ready = new Promise(done => { settle = done; });
    const {agent, program} = this.page.start(['--keep-warm', '0', ...(id ? ['--session', String(id)] : id === 0 ? [] : ['--continue'])], (bytes, fd) => {
      if (this.program !== program) return;
      if (fd === 2) return void complaints.push(errors.decode(bytes, {stream: true}));
      text += of.decode(bytes, {stream: true});
      for (let cut; (cut = text.indexOf('\n')) >= 0; text = text.slice(cut + 1)) {
        let event;
        try { event = JSON.parse(text.slice(0, cut)); } catch { continue; }
        if (event.type === 'session') { this.started = true; this.id = event.id; this.page.remember(event.id); if (id !== 0) this.give({type: 'history'}); else settle(true); }
        else if (event.type === 'history') settle(true);
        else this.heard(event);
      }
    }, this);
    Object.assign(this, {agent, program});
    program.done.then(status => {
      agent.end();
      if (this.program !== program) return settle(false);
      this.program = this.agent = null;
      const why = complaints.join('').replace(/^cosmic: agent: (rpc: )?/gm, '').trim(), busy = this.busy;
      this.rest();
      // There may be none to go on with.
      if (!this.started && id !== 0 && status !== 130) { this.id = 0; return settle(true); }
      if (busy && status !== 130) this.bad(why || 'The agent ended.');
      settle(false);
    });
  }
  give(command) { this.program?.input(encoder.encode(JSON.stringify(command) + '\n')); }

  async say(text) {
    if (!text.trim() || this.saying) return;
    if (this.page.elsewhere()) return void this.note('This talk goes on in a terminal now. End it there with /exit, and write here again.');
    if (!(await this.page.models()).length) return this.keyless();
    this.saying = true;
    try {
      this.text.value = ''; this.fit();
      if (this.log.querySelector('.aside:only-child')) this.log.replaceChildren();
      const steers = this.busy;
      this.sent.push({text, node: this.add(el('div', 'mine', text))}); this.down();
      if (!steers) this.work();
      if (!this.program) { this.begin(); await this.ready; if (!this.program) this.begin(); await this.ready; }
      if (!this.program) return;
      this.agent.noes = 0;
      this.give({type: steers && this.busy ? 'steer' : 'prompt', text});
    } finally { this.saying = false; }
  }
  /** The turn begins: its line says what goes on. */
  work() {
    this.busy = true; this.halt.hidden = false; this.live = null; this.stopped = false;
    const line = el('details', 'did'), says = el('summary', '', 'Thinking…');
    line.append(says); this.turn = {line, says, did: [], windows: new Set(), ran: 0};
    this.add(line); this.page.working();
  }
  /** What the agent did on the desktop, with the window `w` where it is about one. */
  did(text, w) {
    if (!this.turn) return;
    const said = text[0].toUpperCase() + text.slice(1);
    if (this.turn.did.at(-1) !== said) this.turn.did.push(said);
    if (w) this.turn.windows.add(w);
    this.turn.says.textContent = said;
  }
  rest(late = false) {
    this.busy = false; this.halt.hidden = true; clearTimeout(this.stopping);
    this.live?.remove(); this.live = null; this.calls.clear();
    const {turn} = this;
    this.turn = null; this.page.working();
    if (!turn) return;
    const {line, says, did, windows} = turn, ran = turn.ran;
    if (!did.length && !ran) line.remove(); else says.textContent = did.length ? did.slice(-3).join(' · ') + (did.length > 3 ? ` · ${did.length - 3} more` : '') : ran === 1 ? 'Ran a program' : `Ran ${ran} programs`;
    // What was done stands above what the agent says of it.
    const last = line.previousElementSibling;
    if (line.isConnected && last?.classList.contains('theirs')) last.before(line);
    const open = [...windows].filter(w => w.node.isConnected).slice(-LINKS_MOST);
    if (open.length) {
      const row = el('p', 'links');
      for (const w of open) { const button = el('button', '', w.name ?? w.heading()); button.onclick = () => this.page.front(w); row.append(button); }
      this.add(row);
    }
    if (!late) for (const {node} of this.sent.splice(0)) node.classList.add('unsaid');
  }
  bad(text) { this.add(el('p', 'aside bad', text)); }
  /** Ends the turn: by itself, or with its program, whose session goes on with the next message. */
  stop() {
    if (!this.busy || this.stopped) return;
    this.stopped = true; this.give({type: 'abort'});
    if (this.turn) this.turn.says.textContent = 'Stopping…';
    const {program} = this;
    this.stopping = setTimeout(() => { if (this.busy && this.program === program) program?.kill(130); }, STOP_MS);
  }
  /** Lets go of the program, where no turn runs: another may take the session. */
  leave() { if (this.busy) return; const {program} = this; this.program = null; program?.kill(130); }
  /** Goes on with the newest session, as a terminal left it. */
  follow() { if (this.busy || this.saying) return; this.leave(); this.id = null; this.open(); }
  fresh() { this.stop(); const {program} = this; this.program = null; this.rest(); program?.kill(130); this.id = 0; this.page.remember(0); this.open(); this.text.focus(); }
  shut() { const {program} = this; this.program = null; this.busy = false; clearTimeout(this.stopping); program?.kill(130); }

  heard(event) {
    if (event.type === 'message') return this.message(event.message, event.past);
    if (event.type === 'delta') {
      if (typeof event.text !== 'string') return;
      this.live ??= this.add(el('div', 'theirs live'), this.turn?.line ?? null);
      this.live.textContent += event.text; this.end_in_sight();
    } else if (event.type === 'request') { if (event.request?.model) this.page.title(event.request.model); }
    else if (event.type === 'end') {
      const {stopped} = this, late = this.sent.length > 0 && !stopped && event.ok;
      this.rest(late);
      // What came too late for this turn is the next.
      if (late) this.work();
      if (!event.ok && !stopped) this.bad(event.error ?? 'It did not work.'); else if (stopped) this.note('Stopped.');
    } else if (event.type === 'error') this.bad(event.error);
  }
  end_in_sight() { const {log} = this; if (log.scrollHeight - log.scrollTop - log.clientHeight < 120) this.down(); }
  message({role, content}, past = false) {
    const text = words_of(content), {turn} = this;
    if (role === 'assistant') {
      this.live?.remove(); this.live = null;
      if (text.trim()) this.theirs(text, turn?.line ?? null);
      for (const {id, input} of blocks_of(content, 'tool_use')) {
        if (!turn) continue;
        const code = el('pre', '', typeof input?.code === 'string' ? input.code : JSON.stringify(input, null, 2));
        turn.line.append(code); turn.ran++; this.calls.set(id, code);
        if (!turn.did.length) turn.says.textContent = 'Working…';
      }
      return;
    }
    for (const {tool_use_id: id, content: result, is_error: failed} of blocks_of(content, 'tool_result')) {
      const out = words_of(result), node = el('pre', failed ? 'out bad' : 'out', out.length > OUTPUT_MOST ? out.slice(0, OUTPUT_MOST) + '\n…' : out);
      this.calls.get(id)?.after(node); this.calls.delete(id);
    }
    if (!text.trim()) return;
    const at = this.sent.findIndex(one => text.includes(one.text));
    if (at >= 0) this.sent.splice(0, at + 1); else if (past) this.add(el('div', 'mine', text));
  }
  /** What the agent said, laid out by cosmic: its place is kept while that is done. */
  theirs(text, before) {
    const node = this.add(el('div', 'theirs page', text), before);
    this.page.render(text, this.agent).then(nodes => { node.replaceChildren(...nodes); this.end_in_sight(); }, () => {});
  }
}
