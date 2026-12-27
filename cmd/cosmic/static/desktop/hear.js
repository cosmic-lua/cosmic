// The microphone of a talk: one press begins, the next ends, and the words come into the message while they are said, where the person
// reads them before they send it. On an iPhone the browser itself hears, as Apple does for every app. A computer hears by its
// graphics chip (voice.js), and its sound goes to nobody. Anything else has no microphone here. The sound is kept nowhere.
import {IOS} from './phone.js';

/** What hears, with the parts of a browser's SpeechRecognition, or null. */
let hears = IOS ? self.SpeechRecognition ?? self.webkitSpeechRecognition ?? null : null;
/** All microphones of the page. */
const ears = new Set();
const MOST_MS = 120_000, LAST_MS = 1500;
const SHAPE = 'M9 1.5a2.5 2.5 0 0 1 2.5 2.5v5a2.5 2.5 0 0 1-5 0V4A2.5 2.5 0 0 1 9 1.5zM3.5 9a5.5 5.5 0 0 0 11 0M9 14.5V19M6 19h6';
/** Why there are no words, by the names that a recognition has for it. */
const FAULTS = {
  'not-allowed': IOS ? 'This page may not hear you: allow the microphone and speech recognition for it in Settings.' : 'The browser does not let this page hear you: allow the microphone for it, beside its address.',
  // An installed page of an older iOS.
  'service-not-allowed': 'This iOS does not write down speech for an installed page. Use the microphone of its keyboard, or open the page in Safari.',
};

/** From now on all microphones hear by `one`, whose `by` says who it is. */
export function takes(one) { hears = one; for (const ear of ears) ear.shows(ear.state); }

export class Ear {
  /** For the field `text`: `told(why)` says why there are no words, and `loads(size)` offers to load the bytes that are missing before any come. */
  constructor(text, told, loads) {
    Object.assign(this, {text, told, loads, live: null, over: null, state: 'rests', node: document.createElement('button')});
    Object.assign(this.node, {type: 'button', className: 'ear', onclick: () => { if (this.state === 'rests') this.begin(); else if (this.state === 'hears') this.ends(); }});
    ears.add(this); this.shows('rests');
  }
  /** Who writes it down, or null where nobody does. */
  get by() { return hears && (hears.by ?? 'Apple'); }
  shows(state) {
    const {node} = this, svg = (name, all) => { const one = document.createElementNS('http://www.w3.org/2000/svg', name); for (const key in all) one.setAttribute(key, all[key]); return one; };
    this.state = state; clearInterval(this.clock);
    node.hidden = !hears; node.classList.toggle('on', state === 'hears'); node.disabled = state === 'asks' || state === 'writes';
    node.ariaLabel = node.title = state === 'hears' ? 'Stop, and write down what was said' : `Speak: ${this.by} writes it down`;
    if (state === 'rests' || state === 'asks') { const image = svg('svg', {viewBox: '0 0 18 21', 'aria-hidden': 'true'}); image.append(svg('path', {d: SHAPE})); node.replaceChildren(image); }
    else if (state === 'writes') node.textContent = '…';
    else { const from = Date.now(), tick = () => { const s = Math.floor((Date.now() - from) / 1000); node.textContent = `■ ${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`; }; tick(); this.clock = setInterval(tick, 250); }
    node.dispatchEvent(new Event('state'));
  }
  /** Ends what is being said, and waits until its words stand in the field: false where some did not come. */
  async ends() {
    const {live, over} = this;
    this.failed = false;
    if (!live) { if (this.state !== 'rests') this.quits(); return true; }
    live.stop();
    if (hears.last) this.shows('writes');
    // Safari does not always tell of the end.
    let late;
    await Promise.race([over, new Promise(done => { late = setTimeout(done, hears.last ?? LAST_MS); })]);
    clearTimeout(late);
    if (this.live === live) {
      this.quits();
      if (hears.last && !this.gone) { hears.resets(); this.failed = true; this.told(`${this.by} did not write down the last words in time.`); }
    }
    return !this.failed && !this.gone;
  }
  /** Lets go of what is being said: no words of it come any more. */
  quits() { const {live} = this; this.live = null; live?.abort(); this.done?.(); if (this.state !== 'rests') this.shows('rests'); }
  async begin() {
    // Apple must be asked to hear in the press itself.
    if (!hears.missing) return this.listens();
    this.shows('asks');
    const size = await hears.missing().catch(() => 0);
    if (this.gone || this.state !== 'asks') return;
    this.shows('rests');
    if (size) this.loads?.(size); else this.listens();
  }
  listens() {
    const {text} = this, live = this.live = new hears(), before = text.value.slice(0, text.selectionStart), after = text.value.slice(text.selectionEnd), from = before && !/\s$/.test(before) ? before + ' ' : before;
    let last = text.value;
    this.over = new Promise(done => { this.done = done; });
    const {done} = this;
    Object.assign(live, {lang: navigator.language, interimResults: true, continuous: true});
    live.onresult = ({results}) => {
      // Who types, or has sent it, goes on alone.
      if (this.live !== live) return;
      if (text.value !== last) return void this.quits();
      const words = [...results].map(one => one[0].transcript.trim()).filter(Boolean).join(' ');
      const now = words ? from + words : before;
      text.value = last = now + after; text.setSelectionRange(now.length, now.length);
      text.dispatchEvent(new Event('input'));
    };
    const fails = error => { clearTimeout(late); this.live = null; this.failed = true; this.shows('rests'); done(); this.told(FAULTS[error] ?? `${this.by} did not write it down: ${error}`); };
    live.onerror = ({error}) => { if (this.live === live && !/^(no-speech|aborted)$/.test(error)) fails(error); };
    live.onend = () => { clearTimeout(late); if (this.live === live) { this.live = null; this.shows('rests'); } done(); };
    const late = setTimeout(() => { if (this.live === live) this.ends(); }, MOST_MS);
    this.shows('hears');
    try { live.start(); } catch (error) { fails(error.message); }
  }
  drop() { this.gone = true; ears.delete(this); clearInterval(this.clock); this.live?.abort(); this.done?.(); }
}

/** Puts a microphone for the field `text` in `node`, which has it. What it has to say stands there too: why there are no words, or an offer to load what this
 *  computer hears by, which `load(told)` does (voice.js). */
export function heard_in(node, text, load) {
  const el = (name, className, textContent = '') => Object.assign(document.createElement(name), {className, textContent});
  let said = null;
  const says = (...kids) => { said?.remove(); said = el('div', 'hearer'); said.append(...kids); node.append(said); };
  const ear = new Ear(text, why => says(el('p', '', why)), size => {
    // An offer that stands stays, also while it loads.
    if (said?.querySelector('button')) return;
    const label = `Load ${Math.ceil(size / 1e6)} MB`, starts = el('button', 'main', label), off = el('button', '', 'Not now');
    starts.type = off.type = 'button'; off.onclick = () => { said.remove(); said = null; };
    starts.onclick = async () => {
      starts.disabled = true; off.hidden = true;
      try { await load(part => { starts.textContent = `${Math.floor(part * 100)}%`; }); says(el('p', '', 'The model is here: press the microphone, and speak.')); }
      catch (error) { starts.disabled = off.hidden = false; starts.textContent = label; says(el('p', '', `It did not load: ${error.message}`), starts, off); }
    };
    says(el('p', '', 'This computer can write down what you say, while you say it, and the sound goes to nobody. For that it needs a model of Cohere, which comes from Hugging Face once and is kept in this browser. It takes about 1 GB of memory while you speak.'), starts, off);
  });
  // What was said of it is over once the person goes on. An offer stays. A press says it is over before it begins anew, as that may fail at once.
  for (const [on, what] of [[ear.node, 'click'], [text, 'input']]) on.addEventListener(what, event => { if (event.isTrusted && said && !said.querySelector('button')) { said.remove(); said = null; } }, true);
  node.append(ear.node);
  return ear;
}
