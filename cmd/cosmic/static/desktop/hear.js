// The microphone of a talk: one press begins, the next ends, and the words go into the message, where the person reads them
// before they send it. On an iPhone the browser itself hears, as Apple does for every app, and the words come while they are said. Elsewhere,
// or on an iPhone that does not let this page have that, the sound goes to the company that writes it down (cmd/cosmic/tabos/hear.tl). A computer
// whose person loaded a model for it hears by itself (voice.js), as an iPhone does. The sound is kept nowhere.
import {IOS, PHONE} from './phone.js';

/** What of the browser hears, or null. An installed page of an older iOS has one that refuses: from then on it is null too. */
let hears = IOS ? self.SpeechRecognition ?? self.webkitSpeechRecognition ?? null : null;
/** All microphones of the page. */
const ears = new Set();
const MOST_MS = 120_000, LEAST_MS = 300, LAST_MS = 1500, TYPES = ['audio/webm;codecs=opus', 'audio/mp4', 'audio/ogg;codecs=opus'];
const DENIED = 'The browser does not let this page hear you: allow the microphone for it, beside its address.';
const SHAPE = 'M9 1.5a2.5 2.5 0 0 1 2.5 2.5v5a2.5 2.5 0 0 1-5 0V4A2.5 2.5 0 0 1 9 1.5zM3.5 9a5.5 5.5 0 0 0 11 0M9 14.5V19M6 19h6';

/** From now on all microphones hear by `one`, which has the parts of a browser's recognition, and says who it is. */
export function takes(one) { hears = one; for (const ear of ears) if (ear.state === 'rests') ear.shows('rests'); }

export class Ear {
  /** For the field `text`: `hear(bytes, type)` gives the words, and `told(why)` says why there are none. */
  constructor(text, hear, told) {
    Object.assign(this, {text, hear, told, recorder: null, live: null, over: null, state: 'rests'});
    this.type = self.MediaRecorder && navigator.mediaDevices ? TYPES.find(type => MediaRecorder.isTypeSupported(type)) : null;
    if (!this.type && !hears) return;
    this.node = document.createElement('button');
    Object.assign(this.node, {type: 'button', className: 'ear', onclick: () => { if (this.state === 'rests') this.begin(); else if (this.state === 'hears') this.ends(); }});
    ears.add(this); this.shows('rests');
  }
  /** Who writes it down. */
  get by() { return hears ? hears.by ?? 'Apple' : 'OpenRouter or OpenAI, whose key is here,'; }
  shows(state) {
    const {node} = this, svg = (name, all) => { const one = document.createElementNS('http://www.w3.org/2000/svg', name); for (const key in all) one.setAttribute(key, all[key]); return one; };
    this.state = state; clearInterval(this.clock);
    node.classList.toggle('on', state === 'hears'); node.disabled = state === 'asks' || state === 'writes';
    node.ariaLabel = node.title = state === 'hears' ? 'Stop, and write down what was said' : `Speak: ${this.by} writes it down`;
    if (state === 'rests' || state === 'asks') { const image = svg('svg', {viewBox: '0 0 18 21', 'aria-hidden': 'true'}); image.append(svg('path', {d: SHAPE})); node.replaceChildren(image); }
    else if (state === 'writes') node.textContent = '…';
    else { const from = Date.now(), tick = () => { const s = Math.floor((Date.now() - from) / 1000); node.textContent = `■ ${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`; }; tick(); this.clock = setInterval(tick, 250); }
    node.dispatchEvent(new Event('state'));
  }
  /** Ends what is being said, and waits until its words stand in the field: false where some did not come. */
  async ends() {
    const {live, over} = this;
    this.failed = false; this.ending = true;
    // Nothing was said before the browser gave the microphone.
    if (this.state === 'asks') this.quits();
    if (this.state === 'rests') return true;
    if (!live) { this.recorder?.stop(); await over; return !this.failed && !this.gone; }
    live.stop();
    if (hears?.last) this.shows('writes');
    // Safari does not always tell of the end.
    await Promise.race([over, new Promise(done => setTimeout(done, hears?.last ?? LAST_MS))]);
    if (this.live === live) this.quits();
    return !this.failed && !this.gone;
  }
  /** Lets go of what is being said: no words of it come any more. */
  quits() { const {live, recorder} = this; this.live = this.recorder = this.turn = null; live?.abort(); if (recorder?.state === 'recording') recorder.stop(); if (this.state !== 'rests') this.shows('rests'); }
  begin() { this.ending = false; return hears ? this.listens() : this.records(); }
  /** Has the browser hear, whose words come while they are said. It must start in the press itself. */
  listens() {
    const {text} = this, live = this.live = new hears(), before = text.value.slice(0, text.selectionStart), after = text.value.slice(text.selectionEnd), from = before && !/\s$/.test(before) ? before + ' ' : before;
    let last = text.value, done;
    this.over = new Promise(all => { done = all; });
    Object.assign(live, {lang: navigator.language, interimResults: true, continuous: true});
    live.onresult = ({results}) => {
      // Who types, or has sent it, goes on alone.
      if (this.live !== live) return;
      if (text.value !== last) return void this.quits();
      const words = [...results].map(one => one[0].transcript.trim()).filter(Boolean).join(' ');
      text.value = last = from + words + after; text.setSelectionRange(from.length + words.length, from.length + words.length);
      text.dispatchEvent(new Event('input'));
    };
    live.onerror = ({error}) => {
      if (this.live !== live) return;
      if (/^(no-speech|aborted)$/.test(error)) return;
      this.live = null; this.shows('rests');
      if (error !== 'service-not-allowed') { this.failed = true; done(); }
      if (error === 'not-allowed') return this.told(IOS ? 'This page may not hear you: allow the microphone and speech recognition for it in Settings.' : DENIED);
      if (error !== 'service-not-allowed') return this.told(`${this.by} did not write it down: ${error}`);
      hears = null;
      for (const one of ears) if (one.state === 'rests') one.shows('rests');
      // Who ends it now does not speak any more.
      if (this.ending) { this.failed = true; done(); return this.told('Apple does not write it down for this page. Speak again: another company writes it down then.'); }
      if (this.type) this.records().then(done, done); else { done(); this.told(`This browser does not write down speech: ${error}`); }
    };
    live.onend = () => { clearTimeout(late); if (this.live === live) { this.live = null; this.shows('rests'); } if (hears) done(); };
    const late = setTimeout(() => live.stop(), MOST_MS);
    this.shows('hears');
    try { live.start(); } catch (error) { clearTimeout(late); this.live = null; this.shows('rests'); done(); this.told(`This browser does not write down speech: ${error.message}`); }
  }
  async records() {
    this.shows('asks');
    let stream;
    try { stream = await navigator.mediaDevices.getUserMedia({audio: true}); } catch (error) {
      this.shows('rests');
      return this.told(error.name === 'NotAllowedError' ? DENIED : `No microphone: ${error.message}`);
    }
    const parts = [], from = Date.now(), over = () => { for (const track of stream.getTracks()) track.stop(); clearTimeout(this.late); };
    if (this.gone || this.state !== 'asks') return over();
    let recorder;
    try { recorder = new MediaRecorder(stream, {mimeType: this.type, audioBitsPerSecond: 32_000}); recorder.start(); } catch (error) {
      over(); this.shows('rests');
      return this.told(`This browser does not record: ${error.message}`);
    }
    const turn = this.turn = {};
    this.recorder = recorder;
    let done;
    this.over = new Promise(all => { done = all; });
    recorder.ondataavailable = ({data}) => parts.push(data);
    recorder.onstop = async () => {
      over();
      if (this.gone || this.recorder !== recorder) return done();
      this.recorder = null;
      if (Date.now() - from < LEAST_MS) return this.shows('rests'), done();
      this.shows('writes');
      try { const words = await this.hear(new Uint8Array(await new Blob(parts).arrayBuffer()), recorder.mimeType); if (this.turn === turn) this.write(words); } catch (error) { if (!this.gone && this.turn === turn) { this.failed = true; this.told(error.message); } }
      if (this.turn === turn) this.shows('rests');
      done();
    };
    this.late = setTimeout(() => { if (recorder.state === 'recording') recorder.stop(); }, MOST_MS);
    this.shows('hears');
  }
  /** Puts `words` where the person writes. */
  write(words) {
    if (this.gone) return;
    const {text} = this, {selectionStart: start, selectionEnd: end, value} = text;
    text.setRangeText((start && !/\s$/.test(value.slice(0, start)) ? ' ' : '') + words, start, end, 'end');
    text.dispatchEvent(new Event('input'));
    // On a phone they are read before the keyboard covers half of the screen.
    if (!PHONE.matches) text.focus();
  }
  drop() { this.gone = true; ears.delete(this); clearInterval(this.clock); this.live?.abort(); if (this.recorder) this.recorder.stop(); }
}
