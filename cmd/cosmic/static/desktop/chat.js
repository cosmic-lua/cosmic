// A talk with the agent, as messages: a face of `cosmic agent rpc`, whose sessions are those of `cosmic agent chat`. What the
// agent does shows on the desktop; the talk has one quiet line for it, which opens to what was run.
import {quoted} from './comment.js';
import {Ear} from './hear.js';
import {ends} from './sight.js';
import * as Measure from './measure.js';
import {Session} from './session.js';
import {bare} from './terminal.js';

const encoder = new TextEncoder(), decoder = () => new TextDecoder();
const el = (name, className, text) => { const node = document.createElement(name); if (className) node.className = className; if (text != null) node.textContent = text; return node; };
/** How long a turn that was told to stop may take to end by itself. */
const STOP_MS = 1200, OUTPUT_MOST = 4000, LINKS_MOST = 6, TITLE_MOST = 80, QUOTES_MOST = 6, JUDGED_MOST = 12;

/** The words of a message, as the model's API takes one. */
const words_of = content => typeof content === 'string' ? content : (Array.isArray(content) ? content : []).filter(block => block?.type === 'text').map(block => block.text).join('\n');
const blocks_of = (content, type) => Array.isArray(content) ? content.filter(block => block?.type === type) : [];

/** What stands before the answer to a question of the agent's, whose buttons and fields it wrote: they are not the person's word
 *  for auto mode (`ANSWERED` in cmd/cosmic/agent_auto.tl). */
const ANSWERED = '(What was pressed and filled in, in your question. You wrote its buttons, and what stood in its fields.)\n';

export class Chat {
  /** `page` is what the page does for it: `start(words, out)`, the agent and its program; `render(text)`, Markdown as nodes;
   *  `models()`; `key(name)`, which asks for one; `front(w)`; `answers(model)`, which says who does; `asked(text)`, which keeps a question, and `question()`, the one that is kept; `dozes`, `held()`, whether a line of its agent still runs; `elsewhere()`, whether the
   *  same session may run in a terminal. */
  constructor(body, page) {
    Object.assign(this, {page, id: null, agent: null, program: null, busy: false, sent: [], wanted: [], calls: new Map(), live: null, turn: null, starting: null, epoch: 0, picked: null, session: new Session()});
    this.log = el('div', 'talk'); this.log.role = 'log'; this.end = ends(this.log);
    this.form = el('form', 'say'); this.text = el('textarea'); this.go = el('button', 'main', 'Send'); this.halt = el('button', 'stop', 'Stop');
    Object.assign(this.text, {rows: 1, placeholder: 'Message', ariaLabel: 'Message to the agent'}); this.halt.type = 'button'; this.halt.hidden = true;
    this.text.dataset.path = 'chat.txt';
    this.quotes = []; this.unsaid = []; this.quoting = el('div', 'quotes'); this.quoting.hidden = true;
    this.ear = new Ear(this.text, page.hear, why => { this.note(why); this.down(); });
    this.form.append(this.text, ...(this.ear.node ? [this.ear.node] : []), this.halt, this.go); body.append(this.log, this.quoting, this.form);
    this.form.onsubmit = event => { event.preventDefault(); this.sends(); };
    this.text.oninput = () => this.fit();
    this.text.onkeydown = event => { if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) { event.preventDefault(); this.form.requestSubmit(); } };
    this.halt.onclick = () => this.stop();
  }
  /** Sends the message, once what is being said stands in it. */
  async sends() {
    if (this.sending) return;
    if (this.ear.node && this.ear.state !== 'rests') { this.sending = true; try { if (!await this.ear.ends()) return; } finally { this.sending = false; } }
    return this.say(this.text.value);
  }
  /** Keeps `text`, which cannot be sent now, in the field, after what stands there. */
  keeps(text) { const {value} = this.text; if (value !== text) { this.text.value = value ? `${value} ${text}` : text; this.fit(); } }
  fit() { this.text.style.height = 'auto'; this.text.style.height = this.text.scrollHeight + 'px'; }
  /** Holds the words `quote`, from comment.js, for the message that the person writes next. */
  quote(quote) { this.quotes.push(quote); this.quotes.splice(0, this.quotes.length - QUOTES_MOST); this.shows(); this.text.focus(); }
  shows() {
    this.quoting.hidden = !this.quotes.length;
    this.quoting.replaceChildren(...this.quotes.map(one => {
      const row = el('p'), off = el('button', '', '×');
      off.type = 'button'; off.ariaLabel = 'Leave these words out'; off.onclick = () => { this.quotes.splice(this.quotes.indexOf(one), 1); this.shows(); this.text.focus(); };
      row.append(el('span', '', one.words.replace(/\s+/g, ' ').trim().slice(0, 200)), off);
      return row;
    }));
    this.text.placeholder = this.quotes.length ? 'Your remark' : 'Message';
  }
  /** Adds `node`, and keeps the end in sight for whoever reads there. */
  add(node, before = null) {
    const {log} = this, end = log.scrollHeight - log.scrollTop - log.clientHeight < 60;
    // What the person opens, as the line of a turn, moves nothing.
    if (node.localName !== 'details') this.end.watch(node);
    log.insertBefore(node, before); if (end) this.down();
    return node;
  }
  down() { this.end.down(); }
  /** Shows a question of the agent's, {text, choices, fields}, whose answer is said as the person's. It is kept, as the page may
   *  go before they answer, and goes with the next thing that they say. */
  asks(question, kept = false) {
    this.leaves();
    const card = el('form', 'theirs asks'), values = [], since = performance.now(), buttons = el('p', 'choices');
    card.append(el('p', '', question.text));
    for (const {name, kind = 'text', options, value = ''} of question.fields) {
      const row = el('label', kind === 'yes' && !options ? 'tick' : ''), field = el(options ? 'select' : kind === 'long' ? 'textarea' : 'input');
      if (options) for (const one of options) field.append(el('option', '', one));
      else if (kind === 'long') field.rows = 3;
      else field.type = {number: 'number', date: 'date', yes: 'checkbox'}[kind] ?? 'text';
      if (field.type === 'number') field.step = 'any';
      if (field.type === 'checkbox') field.checked = /^(yes|true)$/.test(value); else if (value || !options) field.value = value;
      row.append(el('span', '', name), field); card.append(row);
      values.push(() => `${name}: ${field.type === 'checkbox' ? (field.checked ? 'yes' : 'no') : field.value.trim()}`);
    }
    for (const choice of question.choices.length ? question.choices : ['Send']) { const button = el('button', question.choices.length ? '' : 'main', choice); button.value = choice; buttons.append(button); }
    card.append(buttons);
    // A script's click makes a submit event that counts as trusted, so it ends here. Enter in a field is a trusted click.
    buttons.onclick = event => { if (!event.isTrusted) event.preventDefault(); };
    card.onsubmit = event => {
      event.preventDefault();
      // It may have come up under a finger that meant something else.
      if (!event.isTrusted || performance.now() - since < 500 || card.sends) return;
      const said = values.map(value => value()).join('\n'), text = [...(question.choices.length ? [event.submitter?.value ?? question.choices[0]] : []), ...(said ? [said] : [])].join('\n');
      // The agent must see no key: what looks like one goes with a second press alone.
      if (question.fields.length && bare(said) !== said && card.warned !== said) { card.warned = said; if (!card.querySelector('.bad')) card.append(el('p', 'bad', 'This may be a key or a password, which the agent would see and send to its model. It is not sent yet. If it is none, press again.')); return; }
      card.sends = true;
      this.say(text, false, false, true).catch(error => this.note(error.message)).finally(() => { card.sends = false; });
    };
    // Enter in a field picks no choice.
    card.onkeydown = event => { if (event.key === 'Enter' && event.target.localName === 'input' && question.choices.length > 1) event.preventDefault(); };
    card.keeps = () => this.page.asked(JSON.stringify({id: this.id, after: this.last_mine(), question}));
    this.question = card; this.kept = true; this.add(card); this.down();
    if (!kept) card.keeps();
    this.page.working();
  }
  last_mine() { return [...this.log.querySelectorAll('.mine')].at(-1)?.textContent ?? ''; }
  /** The question goes: its words stay. */
  leaves() {
    const {question} = this;
    this.question = null; question?.replaceWith(el('div', 'theirs', question.firstChild.textContent));
  }
  /** The question is answered, also one that is kept and not shown yet. */
  unasks() { this.leaves(); if (this.kept !== false) { this.kept = false; this.page.asked(''); } }
  note(text) { return this.add(el('p', 'aside', text)); }

  /** Shows what was said, or asks for what is missing. */
  async open() {
    if (this.closed) return;
    const mine = ++this.epoch;
    this.log.replaceChildren(); this.question = null; this.session.anew();
    const signed = await this.page.models(), {length} = signed;
    if (mine !== this.epoch) return;
    if (!this.program) this.signed = String(signed);
    if (!length) return this.keyless();
    // A program in a terminal writes the session: it is shown once that ends.
    this.later = this.page.elsewhere();
    if (this.id !== 0 && !this.later) await this.started(true);
    this.doze();
    const kept = mine === this.epoch && this.id && this.kept !== false ? await this.page.question() : null;
    // A terminal may have gone on with the session since.
    if (kept?.id === this.id && mine === this.epoch && this.kept !== false && !this.question && (this.sent.length || this.last_mine().includes(kept.after))) this.asks(kept.question, true);
    if (mine === this.epoch && !this.log.childElementCount) this.note('Say what you want. It sees this desktop, and does things on it.');
  }
  keyless() {
    this.log.replaceChildren();
    const ask = names => { const row = this.add(el('p', 'links')); for (const [name, says, kind] of names) { const button = el('button', kind, says); button.onclick = () => this.page.key(name); row.append(button); } };
    this.note('The agent asks a model of a company, which you pay. OpenRouter has the models of all, and needs no key to copy.');
    ask([['openrouter', 'Sign in with OpenRouter', 'main']]);
    this.note('Or bring a key of your own. A plan of Claude or ChatGPT is no key.');
    ask([['anthropic', 'Anthropic'], ['openai', 'OpenAI']]);
  }
  /** Whether a program is there that takes messages: one is started where there is none. With `show`, what was said comes first. */
  started(show = false) {
    if (this.starting) return this.starting;
    const mine = this.starting = (async () => {
      const got = await this.begin(show);
      // There may be no session to go on with: the next message begins one.
      if (got !== 'none') return got;
      this.id = 0;
      return show ? false : await this.begin(false) === true;
    })().then(got => { if (!got && this.starting === mine) this.starting = null; return got; });
    return mine;
  }
  /** Starts the session `id`: the newest where it is null, and a new one where it is 0. */
  begin(show) {
    const {id} = this, to = this.picked ?? (id === 0 ? this.model : null), of = decoder(), complaints = [], errors = decoder();
    let text = '', settle, there = false;
    const ready = new Promise(done => { settle = done; });
    const {agent, program} = this.page.start(['--keep-warm', '0', ...(id ? ['--session', String(id)] : id === 0 ? [] : ['--continue']), ...(to ? ['--model', to] : [])], (bytes, fd) => {
      if (this.program !== program) return;
      if (fd === 2) return void complaints.push(errors.decode(bytes, {stream: true}));
      text += of.decode(bytes, {stream: true});
      for (let cut; (cut = text.indexOf('\n')) >= 0; text = text.slice(cut + 1)) {
        let event;
        try { event = JSON.parse(text.slice(0, cut)); } catch { continue; }
        if (event.type === 'session') { there = true; this.id = event.id; this.answers(event.model); if (show) this.give({type: 'history'}); else settle(true); }
        else if (event.type === 'history') settle(true);
        else this.heard(event);
      }
    });
    Object.assign(this, {agent, program});
    program.done.then(status => {
      agent.end();
      if (this.program !== program) return settle(false);
      this.program = this.agent = null;
      const why = complaints.join('').replace(/^cosmic: agent: (rpc: )?/gm, '').trim(), {busy} = this;
      if (!there && id !== 0 && /^no session /m.test(why)) return settle('none');
      this.starting = null;
      this.rest();
      // One that only shows the talk may find no key for its model: another model goes on with it.
      if (status !== 130) { if (busy) this.bad(why || 'The agent ended.'); else if (!there) this.note(why); }
      settle(false);
    });
    return ready;
  }
  /** Has the model `name` answer from the next message on that begins a turn. */
  picks(name) { this.picked = name; }
  /** The model that is to answer what begins after this. */
  get next() { return this.picked ?? this.model; }
  /** Takes note that `model` answers, by the name that its company has for it, and not the one that a reply gives itself. */
  answers(model) { this.model = /^claude-(opus|sonnet|haiku)/.exec(model)?.[1] ?? model; if (!this.picked) this.page.answers(model); }
  /** Lets go of the program, and of what waits for it. */
  drop() { this.epoch++; const {program} = this; this.program = this.agent = this.starting = null; program?.kill(130); }
  give(command) { this.program?.input(encoder.encode(JSON.stringify(command) + '\n')); }

  /** Sends `text`, of the person's, or of a page they clicked in, which takes back no No. `alone`: it goes without the words that
   *  wait for the next message, and answers no question. `answers`: a question's buttons and fields gave it. */
  async say(text, page = false, alone = page, answers = false) {
    if (this.closed) throw new Error('that chat is closed');
    if (!text.trim()) return;
    // What it cannot take now stays, to be sent later: words that were spoken stand nowhere else.
    const no = this.stopped || this.page.elsewhere();
    if (no && !page && !answers) this.keeps(text);
    if (this.stopped) return;
    if (no) return void this.note('This talk goes on in a terminal now. End it there, with /exit, and write here again.');
    if (this.text.value === text) { this.text.value = ''; this.fit(); }
    // One that comes back with the page learns its session first.
    if (this.closed) throw new Error('that chat is closed');
    let mine = this.epoch; clearTimeout(this.dozing);
    const signed = await this.page.models(), {length} = signed;
    if (mine !== this.epoch) { if (!page && !answers) this.keeps(text); return; }
    // The question stays, with what stands in its fields.
    if (!length && answers) return void this.note('There is no key for a model any more: cosmic key openrouter');
    if (!length) { if (!page || !this.text.value) this.keeps(text); return this.keyless(); }
    if (this.page.elsewhere()) return this.say(text, page, alone, answers);
    if (!this.log.querySelector('.mine, .theirs, .bad')) this.log.replaceChildren();
    if (!alone) this.unasks();
    if (!alone && this.quotes.length) { text = this.quotes.splice(0).map(quoted).join('\n') + '\n' + text; this.shows(); }
    const steers = this.busy, own = !page && !answers; if (!alone) this.unsaid = [];
    // A program has the keys that there were when it began.
    if (this.picked && !steers && this.program && this.signed !== String(signed)) { this.drop(); mine = this.epoch; }
    if (!this.program) this.signed = String(signed);
    if (steers && own) this.wanted.push(text);
    this.sent.push({text, steers, page, own, answers, node: this.add(el('div', 'mine', text))}); this.down();
    // What a page or another agent says answers no question of the person's.
    this.question?.keeps();
    if (!steers) this.work();
    // The first ask may only have found that there is no session yet.
    const there = await (async () => await this.started() || (mine === this.epoch && this.busy && await this.started()))().catch(error => { this.starting = null; this.note(error.message); return false; });
    if (mine !== this.epoch) return;
    if (!there) { if (this.busy) { this.rest(); this.bad('The agent did not start.'); } return; }
    if (!page) { this.agent.forgive(); this.page.by_person(); }
    text = (answers ? ANSWERED : '') + text;
    if (steers && this.busy) this.give({type: 'steer', text});
    else this.give({type: 'prompt', text, model: this.asked = this.picked ?? undefined});
  }
  /** The turn begins: its line says what goes on. */
  work() {
    // An answer to its question goes on with what they asked for before.
    const own = this.sent.filter(one => one.own).map(one => one.text);
    if (own.length || !this.sent.at(-1)?.answers) this.wanted = own;
    this.busy = true; this.halt.hidden = false; this.live = null; this.stopped = false;
    const line = el('details', 'did'), says = el('summary', '', 'Thinking…');
    line.append(says); this.turn = {line, says, did: [], titles: [], windows: new Set(), files: new Set(), ran: 0, began: performance.now(), judged: new Set(), asked: this.wanted, code: ''};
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
  /** What auto mode said, {does, answer, why}. The person can tell the owner of the store that it was wrong: a refusal has a button for
   *  that in sight, and the others have theirs in the turn's line. */
  judged({does, answer, why}) {
    const {turn} = this, said = `Auto mode ${{yes: 'let it', no: 'refused to'}[answer] ?? 'asked you before it could'} ${does}`, key = `${answer} ${does} ${why}`;
    // A program may try the same again and again, and what was let by takes no room from what was refused.
    if (!turn || turn.judged.has(key) || [...turn.judged].filter(one => one.startsWith(answer)).length >= JUDGED_MOST) return;
    turn.judged.add(key);
    const row = el('p', 'judged', `${said}: ${why} `), button = el('button', '', 'Was this wrong?'), parts = {request: turn.asked.join('\n\n'), code: turn.code};
    button.onclick = event => { if (event.isTrusted) this.page.report({does, answer, why, ...parts}); };
    row.append(button);
    this.page.reports().then(may => { if (!may) return; if (answer === 'no') this.add(row); else turn.line.append(row); }, () => {});
  }
  /** The files that were there before, which the agent changed. */
  changed(names) { if (this.turn) for (const name of names) this.turn.files.add(name); else { this.add(this.undos(names)); this.down(); } }
  /** A row with a button for each of the files `names`, which gives back what the person had. */
  undos(names) {
    const row = el('p', 'links'), more = names.length - LINKS_MOST;
    for (const path of names.slice(0, LINKS_MOST)) {
      const button = el('button', 'undo', `Undo ${path}`);
      button.dataset.path = path;
      button.onclick = () => {
        button.disabled = true;
        this.page.undo(path).then(agents => { for (const one of this.log.querySelectorAll('.undo')) if (one.dataset.path === path) { one.textContent = agents === null ? `${path} is back` : `${agents ? 'Undo' : 'Redo'} ${path}`; if (agents === null) { one.dataset.path = ''; one.disabled = true; } } }, error => this.bad(error.message)).finally(() => { button.disabled = !button.dataset.path; });
      };
      row.append(button);
    }
    if (more > 0) row.append(el('span', 'aside', `${more} more changed: what you had is in .old/`));
    return row;
  }
  rest(late = false, ok = false) {
    const was = this.stopped;
    this.busy = this.stopped = false; this.halt.hidden = true; clearTimeout(this.stopping); this.agent?.rests(); this.doze();
    this.live?.remove(); this.live = null; this.calls.clear();
    const {turn} = this;
    this.turn = null; this.page.working();
    if (!turn) return;
    // Another model than these may have a name of the person's own.
    Measure.event('turn', ['opus', 'sonnet', 'haiku'].includes(this.model) ? this.model : 'other', performance.now() - turn.began, {first: turn.first, ran: turn.ran, stopped: was, ok: ok || was});
    const {line, says, did, titles, windows, files} = turn, ran = turn.ran, told = did.length ? did : titles;
    if (!did.length && !ran) line.remove(); else says.textContent = told.length ? told.slice(-3).join(' · ') + (told.length > 3 ? ` · ${told.length - 3} more` : '') : ran === 1 ? 'Ran a program' : `Ran ${ran} programs`;
    // What was done stands above what the agent says of it.
    const last = line.previousElementSibling;
    if (line.isConnected && last?.classList.contains('theirs')) last.before(line);
    const open = [...windows].filter(w => w.node.isConnected).slice(-LINKS_MOST);
    if (open.length || files.size) {
      const row = this.undos([...files]);
      for (const w of open) { const button = el('button', '', w.name ?? w.heading()); button.onclick = () => this.page.front(w); row.append(button); }
      this.add(row);
    }
    if (!late) for (const {node, text, own} of this.sent.splice(0)) { node.classList.add('unsaid'); if (own) this.unsaid.push(text); }
  }
  /** What the person wrote that the agent has not heard, with the words it is about. An answer that they pressed is none: the agent wrote it. */
  unsent() { return [...this.sent.filter(one => one.own).map(one => one.text), ...this.unsaid, ...this.quotes.map(quoted), this.text.value].filter(Boolean).join('\n'); }
  bad(text) { this.add(el('p', 'aside bad', text)); }
  /** Ends the turn: by itself, or with its program, whose session goes on with the next message. */
  stop() {
    if (!this.busy || this.stopped) return;
    this.stopped = true; this.epoch++; this.turn.says.textContent = 'Stopping…';
    const {turn} = this, end = () => { if (this.busy && this.turn === turn) { this.drop(); this.rest(); this.note('Stopped.'); } };
    this.give({type: 'abort'});
    this.stopping = setTimeout(end, STOP_MS);
  }
  /** Lets go of the program, where no turn runs: another may take the session. */
  leave() { if (!this.busy) this.drop(); }
  /** Lets its program go once nothing is said for a while, where `page.dozes` says how long: the next message starts it. */
  doze() { clearTimeout(this.dozing); if (this.page.dozes) this.dozing = setTimeout(() => this.page.held() ? this.doze() : this.leave(), this.page.dozes); }
  /** Shows the session as a terminal left it: this one, or, where nothing was said here, the newest. */
  follow(same) {
    if (this.busy) return;
    if (this.later && this.id) return void this.open();
    const empty = !this.log.querySelector('.mine, .theirs');
    if (!same && !empty) return;
    this.drop(); if (empty) this.id = null; this.open();
  }
  shut() { this.closed = true; this.session.ends(); this.ear.drop(); this.drop(); this.busy = false; clearTimeout(this.stopping); clearTimeout(this.dozing); }

  heard(event) {
    if (event.type === 'model') { if (this.picked === this.asked) this.picked = null; return this.answers(event.model); }
    if (event.type === 'message' || event.type === 'clear') this.session.add(event);
    if (event.type === 'message') return this.message(event.message, event.past);
    if (event.type === 'delta') {
      if (typeof event.text !== 'string') return;
      if (this.turn) this.turn.first ??= performance.now() - this.turn.began;
      this.live ??= this.add(el('div', 'theirs live'), this.turn?.line ?? null);
      this.live.textContent += event.text; this.end_in_sight();
    } else if (event.type === 'end') {
      const {stopped} = this, late = !stopped && this.sent.some(one => one.steers);
      if (!event.ok && !stopped) this.said = `It failed: ${event.error ?? 'it did not work'}`;
      this.rest(late, event.ok);
      // What came too late for this turn is the next.
      if (late) this.work();
      if (!event.ok && !stopped) this.bad(event.error ?? 'It did not work.'); else if (stopped) this.note('Stopped.');
    } else if (event.type === 'error') this.bad(event.error);
  }
  end_in_sight() { const {log} = this; if (log.scrollHeight - log.scrollTop - log.clientHeight < 120) this.down(); }
  message({role, content}, past = false) {
    // What was said before stands above what the person has written since.
    const text = words_of(content), {turn} = this, at_end = past ? this.sent[0]?.node ?? null : null;
    if (role === 'assistant') {
      this.live?.remove(); this.live = null;
      if (text.trim()) this.said = text;
      if (text.trim()) this.theirs(text, past ? at_end : turn?.line ?? null);
      const uses = blocks_of(content, 'tool_use'), code_of = input => typeof input?.code === 'string' ? input.code : JSON.stringify(input, null, 2);
      if (turn && !past && uses.length) turn.code = uses.map(({input}) => code_of(input)).join('\n\n');
      for (const {id, input} of uses) {
        if (!turn || past) continue;
        const code = el('pre', '', code_of(input));
        const title = typeof input?.title === 'string' ? input.title.replace(/\s+/g, ' ').trim().slice(0, TITLE_MOST) : '';
        // Each run stands under what the agent says it is for.
        if (title) { const run = el('details', 'run'); run.append(el('summary', '', title), code); turn.line.append(run); turn.titles.push(title); } else turn.line.append(code);
        turn.ran++; this.calls.set(id, code);
        if (title || !turn.did.length) turn.says.textContent = title ? title + '…' : 'Working…';
      }
      return;
    }
    for (const {tool_use_id: id, content: result, is_error: failed} of blocks_of(content, 'tool_result')) {
      const out = words_of(result), node = el('pre', failed ? 'out bad' : 'out', out.length > OUTPUT_MOST ? out.slice(0, OUTPUT_MOST) + '\n…' : out);
      this.calls.get(id)?.after(node); this.calls.delete(id);
    }
    if (!text.trim()) return;
    if (past) return void this.add(el('div', 'mine', text.replace(ANSWERED, '')), at_end);
    // Several that were sent while it worked are heard as one text.
    for (let rest = text; ;) {
      const at = this.sent.findIndex(one => rest.includes(one.text));
      if (at < 0) return;
      const {text: heard} = this.sent[at];
      rest = rest.slice(rest.indexOf(heard) + heard.length);
      this.sent.splice(0, at + 1);
    }
  }
  /** What the agent said, laid out by cosmic: its place is kept while that is done. */
  theirs(text, before) {
    const node = this.add(el('div', 'theirs page', text), before);
    this.page.render(text, this.agent).then(nodes => { node.replaceChildren(...nodes); this.end_in_sight(); }, () => {});
  }
}
