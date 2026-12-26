// What the person is asked in a window of the desktop's own: whether to join a tailnet, whether to keep the desktop in the store, and words for the
// owner of the store.
import {el} from './dom.js';
import {invitation, stores as invited_to_store} from './invite.js';
import {covered} from './look.js';
import {bare} from './terminal.js';

const decoder = new TextDecoder(), encoder = new TextEncoder();
/** The most bytes of one part of a report, which the store takes three of. */
const REPORT_MOST = 30000;

/** The questions of a desktop. `show` and `windows` are its frames.js, `opens(name)` opens an app of its own, and `joining` says whether the tab joins
 *  a tailnet. A link that names no control server means `TAILSCALE`. */
export function questions({cosmic, tab, note, show, windows, opens, joining, TAILSCALE}) {
  /** Whether a link's question waits for its answer, or for the tailnet. */
  let asking = false;
  /** Asks whether to join the tailnet that a link brought a key for: whoever made the link may be anyone. */
  async function invite() {
    // Whoever opened this page may change its address: the question on the screen stays the one that is answered.
    if (asking) { try { invitation(); } catch { /* It is dropped all the same. */ } return note('A second link was not used: one is being answered.'); }
    if (invited_to_store()) return keep_here();
    const was = await cosmic('hello'), w = show('invitation', 'Join a tailnet?', 520, 360);
    const say = (...words) => { w.body.replaceChildren(...words.map(one => el('p', one, {className: 'empty'}))); };
    let link;
    try { link = invitation(); } catch (error) { return say(`The link that opened this page cannot be used: ${error.message}.`); }
    if (!link) return;
    if (joining() && !was.control) return say('This tab is joining a tailnet already. The link that opened this page was not used.');
    if (was.control) return say(`This tab is a machine of ${new URL(was.control).host} already. The link that opened this page was not used.`, 'To use it, type `cosmic tailscale logout`, then open the link again.');
    const host = new URL(link.server ?? TAILSCALE).host;
    say(`The link that opened this page wants to add this tab to the tailnet, a private network, that ${host} controls.`,
      ...(link.server && link.server !== TAILSCALE ? [] : ['That is Tailscale itself. The link does not say whose tailnet it is.']),
      'Its owner and its machines will see this tab as a machine named "cosmic", and the names you open there lead where its owner says. They do not see your files unless you serve them.',
      'Join only if you know who gave you the link.', ...(tab.unsealed() ? ['A passkey seals what this tab keeps, the key of its machine first. A lost passkey means lost files.'] : []));
    const no = el('button', 'Do not join', {className: 'main', onclick: () => { w.node.querySelector('.close').click(); }});
    // Not at once: a click that was on its way when the page came to the front is no answer.
    const bare = !tab.unsealed(), yes = el('button', bare ? `Join ${host}` : 'Join, sealed by a passkey', {disabled: true}), without = bare ? [] : [el('button', 'Join without one', {disabled: true})], tools = el('div', null, {className: 'answers'});
    const over = new AbortController(), {signal} = over;
    let timer;
    const settle = () => { clearTimeout(timer); const both = [yes, ...without], set = off => { for (const one of both) one.disabled = off; }; set(true); if (!document.hidden && document.hasFocus()) timer = setTimeout(set, 1000, false); };
    addEventListener('focus', settle, {signal}); addEventListener('blur', settle, {signal}); document.addEventListener('visibilitychange', settle, {signal});
    asking = true; covered('invite', true); settle();
    const go = async seal => {
      // Without the passkey that was asked for, nobody joins.
      if (seal && !tab.locked()) {
        say('Your browser asks twice: to make a passkey, then to use it.');
        try { await tab.lock(); } catch (error) {
          if (link) { say(`This tab is not sealed, and has not joined: ${error.message}`); yes.textContent = 'Try the passkey again'; w.body.append(tools); settle(); }
          return;
        }
      } else if (!bare && !seal) await tab.leave_open();
      if (!link) return;
      const {key, server = TAILSCALE, control} = link; link = null;
      const clean = error => String(error.message).replaceAll(key, 'the key');
      over.abort(); clearTimeout(timer);
      let gone = false;
      const close = 'To close this window gives it up.';
      w.gone = () => { gone = true; asking = false; covered('invite', false); tab.down().catch(() => {}); };
      say(`Joining ${host}… ${close}`);
      try {
        const me = await tab.up({control: server, key: server === TAILSCALE ? undefined : control, auth: key, let: true, login: url => { say(`${host} wants more than the key: sign in and approve this tab. ${close}`); w.body.append(el('a', url, {href: url, target: '_blank', rel: 'noopener noreferrer', className: 'empty'})); }});
        say(`This tab is ${me.dns.replace(/\.$/, '') || me.name}, ${me.address}.`, '`cosmic tailscale logout` takes it off again.'); if (windows.get('invitation') === w) opens('machines');
      } catch (error) { say(`The tab did not join: ${clean(error)}`); }
      if (!gone) { asking = false; covered('invite', false); w.gone = undefined; }
    };
    w.gone = () => { link = null; asking = false; covered('invite', false); over.abort(); clearTimeout(timer); if (!bare) tab.unask(); };
    yes.onclick = () => go(!bare); for (const one of without) one.onclick = () => go(false);
    tools.append(no, yes, ...without); w.body.append(tools); no.focus();
  }
  /** `cosmic desktop store ask` in a window: words for the owner of the store, who alone can read them. */
  async function ask_here() {
    const w = show('ask', 'Ask for an invite', 520, 460), over = new AbortController(), {signal} = over, say = (...parts) => w.body.replaceChildren(...parts.map(one => typeof one === 'string' ? el('p', one, {className: 'empty'}) : one));
    const words = el('textarea', null, {className: 'words', rows: 5, maxLength: 4000}), wrong = el('p', '', {className: 'empty'}), send = el('button', 'Send, sealed', {className: 'main'}), tools = el('div', null, {className: 'answers'});
    const written = () => new Promise(done => { send.disabled = false; send.onclick = () => { send.disabled = true; done(words.value); }; });
    tools.append(send); w.gone = () => over.abort();
    for (let typed = null; !signal.aborted;) {
      let asked = false;
      const ask = async ({question}) => {
        // The window has said already what is sent, and to whom.
        if (asked) return {typed: 'yes'};
        asked = true;
        if (typed === null) {
          words.placeholder = question.trim();
          say('Your desktop can be kept for your other devices, sealed so that nobody else reads it. There is little room yet, so it takes an invite.', words,
            'Only the owner of the store can read it. The server notes your network address for a day, to limit how often one asks. This desktop tells you once you are invited.', wrong, tools);
          words.focus(); typed = await written();
        }
        return {typed};
      };
      try { return say(await tab.command(['desktop', 'store', 'ask'], {say() {}, ask}, {signal})); } catch (error) {
        if (typed === null) return say(`You cannot ask now: ${error.message}`);
        wrong.textContent = `That did not work: ${error.message}`; typed = await written();
      }
    }
  }
  /** Whether a report that is open has words of the person's that are not sent. */
  let reporting = null;
  /** Has the person tell the owner of the store that auto mode was wrong, over all windows, where no agent reads, moves or styles it. All that goes
   *  stands in its field, where the person writes, and cuts what they keep to themselves: what it said of `does`, and, where they add them, their
   *  `request` and the agent's `code`. */
  function report_judge({does, answer, why, request, code}) {
    const short = text => { const bytes = encoder.encode(text); return bytes.length > REPORT_MOST ? decoder.decode(bytes.slice(0, REPORT_MOST)).replace(/\uFFFD+$/, '') + '\n…' : text; };
    // The host is what it is about, and stays though it may look like a key.
    const host = /(?:connect to |:\/\/(?:[^/\s@]*@)?)(\[[^\]\s]*\]|[^/\s:]+)/.exec(does)?.[1], safe = text => host ? text.split(host).map(bare).join(host) : bare(text);
    const begins = 'What should it have done?\n', first = short(`${begins}\n\nAuto mode ${{yes: 'let the agent', no: 'refused to let the agent'}[answer] ?? 'asked before the agent could'} ${safe(does)}.\nIts reason: ${safe(why)}`);
    const box = el('dialog', undefined, {id: 'carry'}), words = el('textarea', first, {className: 'words', rows: 10, maxLength: REPORT_MOST}), said = el('p', undefined, {role: 'status'}), tools = el('div', undefined, {className: 'answers'});
    const send = el('button', 'Send, sealed', {className: 'main', disabled: true}), shut = el('button', 'Close', {onclick: () => leaves() && box.close()});
    const more = [['Add what I asked for', 'I asked for', request], ["Add the agent's code", "The agent's code", code]].filter(([, , text]) => text).map(([says, head, text]) => {
      const button = el('button', says, {onclick: () => { button.hidden = true; sure = false; words.value += `\n\n${head}:\n${safe(short(text))}`; words.scrollTop = words.scrollHeight; }});
      return button;
    });
    let sure = false, sends = false, warned;
    /** Whether it may close: words of theirs go at the second try alone. */
    const leaves = () => {
      if (sends) return false;
      if (sure || !reporting?.()) return true;
      sure = true; said.textContent = 'This is not sent. Close it again to drop it.';
      return false;
    };
    const wait = is => { sends = is; sure = false; words.readOnly = is; for (const one of [send, shut, ...more]) one.disabled = is; };
    send.onclick = async event => {
      const held = words.value;
      if (!event.isTrusted || event.detail > 1 || !held.trim()) return;
      if (safe(held) !== held && warned !== held) { warned = held; said.textContent = 'This may hold a key or a password. It is not sent yet. If it holds none, press again.'; return; }
      wait(true); said.textContent = 'One moment.';
      let text;
      try {
        text = await tab.command(['desktop', 'feedback'], {say() {}}, {written: held});
        words.remove(); send.remove(); for (const one of more) one.remove();
      } catch (error) { text = `That did not work: ${error.message}`; }
      wait(false); said.textContent = text;
      // The browser may have closed it meanwhile.
      if (!box.isConnected && box.contains(words)) shows();
    };
    words.oninput = () => { sure = false; };
    box.addEventListener('cancel', event => { if (!leaves()) event.preventDefault(); });
    const shows = () => { covered('report', true); reporting = () => box.contains(words) && words.value !== first; document.body.append(box); box.showModal(); };
    box.addEventListener('close', () => { box.remove(); covered('report', false); reporting = null; });
    tools.append(...more, shut, send);
    box.append(el('h1', 'Was auto mode wrong?'), el('p', 'This goes to the owner of the store, and only they can read it. The server sees your invite, the time and the size. Change the text, or cut what you do not want to send.'), words, tools, said);
    shows(); words.focus(); words.setSelectionRange(begins.length, begins.length); words.scrollTop = 0;
    // A press that was on its way when it came up sends nothing.
    setTimeout(() => { if (!sends) send.disabled = false; }, 1000);
  }
  /** Offers to store the desktop, with the invite that a link brought: `cosmic desktop store on` with its code. */
  async function keep_here() {
    asking = true;
    const w = show('invitation', 'Keep your desktop?', 520, 340), say = (...words) => w.body.replaceChildren(...words.map(one => el('p', one, {className: 'empty'}))), over = new AbortController(), {signal} = over;
    let gone = false, passed = false, link;
    const ends = () => { asking = false; w.gone = undefined; };
    // What is closed before a passkey came goes no further, and what ends after that is told all the same.
    w.gone = () => { gone = true; asking = false; if (!passed) over.abort(); };
    try { link = invitation(); } catch (error) { ends(); return say(`The link that opened this page cannot be used: ${error.message}.`); }
    if ((await cosmic('store', {what: 'stands'})).on) { ends(); return say('This desktop is stored already. The link that opened this page was not used.'); }
    if (gone) return;
    const place = {say: ({text}) => say(text), passed() { passed = true; }};
    const no = el('button', 'Not now', {onclick: () => { w.node.querySelector('.close').click(); }}), yes = el('button', 'Keep it, with a passkey', {className: 'main', disabled: true}), tools = el('div', null, {className: 'answers'});
    yes.onclick = async () => {
      say('One moment…'); passed = false;
      try {
        const text = await tab.command(['desktop', 'store', 'on'], place, {signal, written: link.code});
        if (gone) return note(text);
        say(text); ends();
      } catch (error) {
        if (gone) return passed ? note(`Your desktop may not open elsewhere yet: ${error.message}. \`cosmic desktop store\` says how it stands.`) : undefined;
        yes.textContent = 'Try again'; say(`That did not work: ${error.message}`); w.body.append(tools);
      }
    };
    say('You are invited to keep this desktop: its files, keys and windows are saved as you work, and your passkey opens it on your other devices.',
      'It is sealed on this device, so nobody else can read it, not even the server. A lost passkey means lost files.',
      'If you have a stored desktop on another device already, `cosmic desktop store open` in the terminal says how to open it here.');
    // Not at once, as an answer that was on its way is none.
    tools.append(no, yes); w.body.append(tools); no.focus(); setTimeout(() => { yes.disabled = false; }, 1000);
  }
  return {invite, ask_here, report_judge, reporting: () => !!reporting?.()};
}
