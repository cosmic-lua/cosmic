// A talk with the agent: the program `cosmic agent rpc`, whose sessions are those of `cosmic agent chat`, and the field that the
// person writes in. What is said and done there goes, a line for each thing, to `session` (session.js), which the window's app
// apps/chat.tl draws. A talk at the prompt of a terminal draws it itself (prompt.js).
import {noted} from './comment.js';
import {classed as el} from './dom.js';
import {Ear} from './hear.js';
import * as Measure from './measure.js';
import {Session} from './session.js';

const encoder = new TextEncoder(), decoder = () => new TextDecoder();
/** How long a turn that was told to stop may take to end by itself. */
const STOP_MS = 1200, NOTES_MOST = 50, LINKS_MOST = 6, JUDGED_MOST = 12;

/** The words of a message, as the model's API takes one. */
export const words_of = content => typeof content === 'string' ? content : (Array.isArray(content) ? content : []).filter(block => block?.type === 'text').map(block => block.text).join('\n');
export const blocks_of = (content, type) => Array.isArray(content) ? content.filter(block => block?.type === type) : [];

/** What stands before the answer to a question of the agent's, whose buttons and fields it wrote: they are not the person's word
 *  for auto mode (`ANSWERED` in cmd/cosmic/agent_auto.tl). */
const ANSWERED = '(What was pressed and filled in, in your question. You wrote its buttons, and what stood in its fields.)\n';

export class Chat {
  /** `page` is what the page does for it: `start(words, out)`, the agent and its program;
   *  `models()`; `hearer`, what this computer may hear by (voice.js); `answers(model)`, which says who does; `asked(text)`, which keeps a question, and `question()`, the one that is kept; `dozes`, `held()`, whether a line of its agent still runs; `elsewhere()`, whether the
   *  same session may run in a terminal. */
  constructor(body, page) {
    Object.assign(this, {page, id: null, agent: null, program: null, busy: false, sent: [], wanted: [], verdicts: [], turn: null, spoken: false, mine: '', question: null, starting: null, epoch: 0, picked: null, session: new Session()});
    this.form = el('form', 'say'); this.text = el('textarea'); this.go = el('button', 'main', 'Send');
    Object.assign(this.text, {rows: 1, placeholder: 'Message', ariaLabel: 'Message to the agent'});
    this.text.dataset.path = 'chat.txt';
    this.notes = []; this.unsaid = []; this.quoting = el('div', 'quotes'); this.quoting.hidden = true;
    this.ear = new Ear(this.text, page.hear, why => { this.note(why); });
    this.ear.node?.addEventListener('state', () => { if (this.ear.state === 'asks') this.offers().catch(error => this.note(error.message)); });
    this.form.append(this.text, ...(this.ear.node ? [this.ear.node] : []), this.go); body.append(this.quoting, this.form);
    this.form.onsubmit = event => { event.preventDefault(); this.sends(); };
    this.text.oninput = () => this.fit();
    this.text.onkeydown = event => { if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) { event.preventDefault(); this.form.requestSubmit(); } };
  }
  /** Sends the message, once what is being said stands in it. */
  async sends() {
    if (this.sending) return;
    if (this.ear.node && this.ear.state !== 'rests') { this.sending = true; try { if (!await this.ear.ends()) return; } finally { this.sending = false; } }
    return this.say(this.text.value);
  }
  /** Offers to have what the person says written down on this computer, where it can and does not yet. */
  async offers() {
    const megabytes = Math.ceil(await this.page.hearer.missing() / 1e6);
    if (!megabytes || this.closed || this.log.querySelector('.hearer')) return;
    const label = `Load ${megabytes} MB`, node = this.add(el('div', 'aside hearer')), row = el('p', 'links'), button = el('button', '', label), says = el('p', '', 'This computer can write down what you say by itself, while you say it. Then the sound goes to no company. It takes a model of Cohere, which comes from Hugging Face once, and about 1 GB of memory while you use it.');
    button.type = 'button'; row.append(button); node.append(says, row); this.down();
    button.onclick = async () => {
      button.disabled = true;
      try { await this.page.hearer.load(part => { button.textContent = `${Math.floor(part * 100)}%`; }); says.textContent = 'From now on this computer writes down what you say.'; row.remove(); } catch (error) { button.disabled = false; button.textContent = label; this.note(`It did not load: ${error.message}`); }
    };
  }
  /** Keeps `text`, which cannot be sent now, in the field, after what stands there. */
  keeps(text) { const {value} = this.text; if (value !== text) { this.text.value = value ? `${value} ${text}` : text; this.fit(); } }
  fit() { this.text.style.height = 'auto'; this.text.style.height = this.text.scrollHeight + 'px'; }
  /** Keeps a note of the person's (comment.js), `{words, from, remark, range}`, for the next message. */
  adds(one) { if (this.notes.length >= NOTES_MOST) throw new Error(`${NOTES_MOST} notes wait already: send them first`); this.notes.push(one); this.shows(); }
  /** The notes that wait, as they will be sent. */
  draft() { return noted(this.notes); }
  shows() {
    this.quoting.hidden = !this.notes.length; this.page.notes?.();
    this.quoting.replaceChildren(...this.notes.map(one => {
      const row = el('p'), off = el('button', '', '×');
      off.type = 'button'; off.ariaLabel = 'Leave these words out'; off.onclick = () => { this.notes.splice(this.notes.indexOf(one), 1); this.shows(); this.text.focus(); };
      const said = el('span', '', one.words.replace(/\s+/g, ' ').trim().slice(0, 200)); if (one.remark) said.append(el('b', '', one.remark));
      row.append(said, off);
      return row;
    }));
    this.text.placeholder = this.notes.length ? 'Send, or write more' : 'Message';
  }
  /** Tells what happened to whoever shows this talk: an event of the agent's program, or one of these.
   *
   *    anew                           what comes is the talk from its start
   *    sent   text                    the person's words are on their way, and stand in a `message` once the agent has them: `heard` comes before that
   *    heard  count                   the agent has the first of those, so many
   *    turn   on, late, stopped       a turn begins; or it has ended, and what was `sent` meanwhile is lost, or, where it is `late`, begins the next
   *    did    text                    what the agent does on the desktop now
   *    stops                          the turn is told to end
   *    left   files, more, windows    what the turn changed of the person's, how many files besides, and the windows it opened last, each `{window, title}`
   *    judged which, text, refused      what auto mode said, which `reports(which)` tells the owner of the store was wrong
   *    undone path, to                a press of Undo on that file does `to` now: Undo, Redo, or nothing any more
   *    ask    text, choices, fields   a question whose answer is said as the person's; `asked` takes it away
   *    note   text, bad               words of the desktop's own
   *    keyless                        there is no key for a model */
  tells(event) { this.session.add(event); }
  /** Shows a question of the agent's, {text, choices, fields}. It is kept, as the page may go before they answer, and goes with the next thing that they say. */
  asks(question, kept = false) {
    if (this.question) this.tells({type: 'asked'});
    this.question = question; this.kept = true; this.tells({type: 'ask', ...question});
    if (!kept) this.keeps_question();
    this.page.working();
  }
  keeps_question() { if (this.question) this.page.asked(JSON.stringify({id: this.id, after: this.mine, question: this.question})); }
  /** The question is answered, also one that is kept and not shown yet. */
  unasks() { if (this.question) { this.question = null; this.tells({type: 'asked'}); } if (this.kept !== false) { this.kept = false; this.page.asked(''); } }
  note(text) { this.tells({type: 'note', text}); }
  bad(text) { this.spoken = true; this.tells({type: 'note', text, bad: true}); }

  /** Shows what was said, or asks for what is missing. */
  async open() {
    if (this.closed) return;
    const mine = ++this.epoch;
    this.question = null; this.spoken = false; this.mine = ''; this.session.anew(); this.tells({type: 'anew'});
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
    if (kept?.id === this.id && mine === this.epoch && this.kept !== false && !this.question && (this.sent.length || this.mine.includes(kept.after))) this.asks(kept.question, true);
  }
  keyless() { this.tells({type: 'keyless'}); }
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
    const takes = !alone && !answers, empty = () => !text.trim() && !(takes && this.notes.length);
    if (empty()) return;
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
    if (!page && !answers && text.trim() === '/clear') return this.clears();
    // Another message may have taken the notes meanwhile.
    if (empty()) return;
    if (!alone) this.unasks();
    if (takes && this.notes.length) { text = noted(this.notes.splice(0)) + (text.trim() ? '\n' + text : ''); this.shows(); }
    const steers = this.busy, own = !page && !answers; if (!alone) this.unsaid = [];
    // A program has the keys that there were when it began.
    if (this.picked && !steers && this.program && this.signed !== String(signed)) { this.drop(); mine = this.epoch; }
    if (!this.program) this.signed = String(signed);
    if (steers && own) this.wanted.push(text);
    this.spoken = true; this.mine = text; this.sent.push({text, steers, page, own, answers}); this.tells({type: 'sent', text});
    // What a page or another agent says answers no question of the person's.
    this.keeps_question();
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
  /** Has the agent begin anew, in this same session, once the turn that runs has ended. The words that wait for the next message stay. */
  async clears() {
    if (!this.spoken) return;
    this.unasks();
    if (await this.started()) this.give({type: 'clear'}); else this.note('The agent did not start, so nothing was cleared.');
  }
  /** The turn begins. */
  work() {
    // An answer to its question goes on with what they asked for before.
    const own = this.sent.filter(one => one.own).map(one => one.text);
    if (own.length || !this.sent.at(-1)?.answers) this.wanted = own;
    this.busy = true; this.stopped = false;
    this.turn = {last: '', windows: new Set(), files: new Set(), ran: 0, began: performance.now(), judged: new Set(), asked: this.wanted, code: ''};
    this.tells({type: 'turn', on: true}); this.page.working();
  }
  /** What the agent did on the desktop, with the window `w` where it is about one. */
  did(text, w) {
    if (!this.turn) return;
    const said = text[0].toUpperCase() + text.slice(1);
    if (w) this.turn.windows.add(w);
    if (this.turn.last !== said) this.tells({type: 'did', text: this.turn.last = said});
  }
  /** What auto mode said, {does, answer, why}. The person can tell the owner of the store that it was wrong (`reports`). */
  judged({does, answer, why}) {
    const {turn} = this, text = `Auto mode ${{yes: 'let it', no: 'refused to'}[answer] ?? 'asked you before it could'} ${does}: ${why}`, key = `${answer} ${text}`;
    // A program may try the same again and again, and what was let by takes no room from what was refused.
    if (!turn || turn.judged.has(key) || [...turn.judged].filter(one => one.startsWith(answer)).length >= JUDGED_MOST) return;
    turn.judged.add(key);
    const verdict = {does, answer, why, request: turn.asked.join('\n\n'), code: turn.code};
    this.page.reports().then(may => { if (may) this.tells({type: 'judged', which: this.verdicts.push(verdict), text, refused: answer === 'no'}); }, () => {});
  }
  /** Has the person report the verdict `which`, once they pressed its button. */
  reports(which) { const verdict = this.verdicts[which - 1]; if (verdict) this.page.report(verdict); }
  /** The files that were there before, which the agent changed. */
  changed(names) { if (this.turn) for (const name of names) this.turn.files.add(name); else this.left([...names]); }
  left(files, windows = []) { this.tells({type: 'left', files: files.slice(0, LINKS_MOST), more: Math.max(0, files.length - LINKS_MOST), windows: windows.slice(-LINKS_MOST)}); }
  /** Gives back what the person had in the file `path`, or, once more, what the agent wrote there. */
  async undo(path) { const agents = await this.page.undo(path); this.tells({type: 'undone', path, to: agents === null ? '' : agents ? 'Undo' : 'Redo'}); }
  rest(late = false, ok = false) {
    const {stopped, turn} = this;
    this.busy = this.stopped = false; clearTimeout(this.stopping); this.agent?.rests(); this.doze();
    this.turn = null; this.page.working();
    if (!turn) return;
    // Another model than these may have a name of the person's own.
    Measure.event('turn', ['opus', 'sonnet', 'haiku'].includes(this.model) ? this.model : 'other', performance.now() - turn.began, {first: turn.first, ran: turn.ran, stopped, ok: ok || stopped});
    if (!late) for (const {text, own} of this.sent.splice(0)) if (own) this.unsaid.push(text);
    this.tells({type: 'turn', on: false, late, stopped});
    const windows = [...turn.windows].filter(w => w.node.isConnected).map(w => ({window: w.id, title: w.name ?? w.heading()}));
    if (windows.length || turn.files.size) this.left([...turn.files], windows);
  }
  /** What the person wrote that the agent has not heard, with the words it is about. An answer that they pressed is none: the agent wrote it. */
  unsent(notes = true) { return [...this.sent.filter(one => one.own).map(one => one.text), ...this.unsaid, notes ? this.draft() : '', this.text.value].filter(Boolean).join('\n'); }
  /** Ends the turn: by itself, or with its program, whose session goes on with the next message. */
  stop() {
    if (!this.busy || this.stopped) return;
    this.stopped = true; this.epoch++; this.tells({type: 'stops'});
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
    const empty = !this.spoken;
    if (!same && !empty) return;
    this.drop(); if (empty) this.id = null; this.open();
  }
  shut() { this.closed = true; this.session.ends(); this.ear.drop(); this.drop(); this.busy = false; clearTimeout(this.stopping); clearTimeout(this.dozing); }

  heard(event) {
    if (event.type === 'model') { if (this.picked === this.asked) this.picked = null; return this.answers(event.model); }
    if (event.type === 'message') return this.message(event);
    if (event.type === 'clear') return this.tells(event);
    if (event.type === 'delta') {
      if (typeof event.text !== 'string') return;
      if (this.turn) this.turn.first ??= performance.now() - this.turn.began;
      this.tells(event);
    } else if (event.type === 'end') {
      const {stopped} = this, late = !stopped && this.sent.some(one => one.steers);
      if (!event.ok && !stopped) this.said = `It failed: ${event.error ?? 'it did not work'}`;
      this.rest(late, event.ok);
      // What came too late for this turn is the next.
      if (late) this.work();
      if (!event.ok && !stopped) this.bad(event.error ?? 'It did not work.'); else if (stopped) this.note('Stopped.');
    } else if (event.type === 'error') this.bad(event.error);
  }
  /** The agent has `text`: several that were sent while it worked are heard as one. */
  has(text) {
    let count = 0;
    for (let rest = text, at; (at = this.sent.findIndex(one => rest.includes(one.text))) >= 0; count += at + 1) { const {text: heard} = this.sent[at]; rest = rest.slice(rest.indexOf(heard) + heard.length); this.sent.splice(0, at + 1); }
    if (count) this.tells({type: 'heard', count});
  }
  message(event) {
    const {message: {role, content}, past} = event, text = words_of(content);
    if (text.trim()) this.spoken = true;
    if (role === 'assistant') {
      const uses = blocks_of(content, 'tool_use');
      if (text.trim()) this.said = text;
      if (this.turn && !past && uses.length) { this.turn.ran += uses.length; this.turn.code = uses.map(({input}) => typeof input?.code === 'string' ? input.code : JSON.stringify(input, null, 2)).join('\n\n'); }
    }
    else if (text.trim()) {
      if (past) { if (!this.sent.length) this.mine = text; } else this.has(text);
    }
    this.tells(event);
  }
}
