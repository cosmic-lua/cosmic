// The microphone of a talk: one press begins, the next ends, and the words go into the message, where the person reads them
// before they send it. The sound goes to the company that writes it down (cmd/cosmic/tabos/hear.tl), or stays in the tab where
// that does it (voice.js), and is kept nowhere.
const MOST_MS = 120_000, LEAST_MS = 300, TYPES = ['audio/webm;codecs=opus', 'audio/mp4', 'audio/ogg;codecs=opus'];
const SHAPE = 'M9 1.5a2.5 2.5 0 0 1 2.5 2.5v5a2.5 2.5 0 0 1-5 0V4A2.5 2.5 0 0 1 9 1.5zM3.5 9a5.5 5.5 0 0 0 11 0M9 14.5V19M6 19h6';

export class Ear {
  /** For the field `text`: `hear(bytes, type, loaded, signal)` gives the words, or null where the person wants none, tells
   *  `loaded` how much of what that takes is here, of 1, and ends with `signal`; `told(why)` says why there are none. */
  constructor(text, hear, told) {
    Object.assign(this, {text, hear, told, recorder: null, state: 'rests'});
    this.type = self.MediaRecorder && navigator.mediaDevices ? TYPES.find(type => MediaRecorder.isTypeSupported(type)) : null;
    if (!this.type) return;
    this.node = document.createElement('button');
    Object.assign(this.node, {type: 'button', className: 'ear', onclick: () => { if (this.state === 'rests') this.begin(); else if (this.state === 'hears') this.recorder.stop(); else this.ends?.abort(); }});
    this.shows('rests');
  }
  shows(state) {
    const {node} = this, svg = (name, all) => { const one = document.createElementNS('http://www.w3.org/2000/svg', name); for (const key in all) one.setAttribute(key, all[key]); return one; };
    this.state = state; clearInterval(this.clock);
    node.classList.toggle('on', state === 'hears'); node.classList.toggle('writes', state === 'writes'); node.disabled = state === 'asks';
    node.ariaLabel = node.title = state === 'hears' ? 'Stop, and write down what was said' : state === 'writes' ? 'Leave it: write nothing down' : 'Speak: OpenRouter or OpenAI writes it down, whose key is here, or else this page';
    if (state === 'rests' || state === 'asks') { const image = svg('svg', {viewBox: '0 0 18 21', 'aria-hidden': 'true'}); image.append(svg('path', {d: SHAPE})); node.replaceChildren(image); }
    else if (state === 'writes') node.textContent = '…';
    else { const from = Date.now(), tick = () => { const s = Math.floor((Date.now() - from) / 1000); node.textContent = `■ ${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`; }; tick(); this.clock = setInterval(tick, 250); }
  }
  async begin() {
    this.shows('asks');
    let stream;
    try { stream = await navigator.mediaDevices.getUserMedia({audio: true}); } catch (error) {
      this.shows('rests');
      return this.told(error.name === 'NotAllowedError' ? 'The browser does not let this page hear you: allow the microphone for it, beside its address.' : `No microphone: ${error.message}`);
    }
    const parts = [], from = Date.now(), over = () => { for (const track of stream.getTracks()) track.stop(); clearTimeout(this.late); };
    if (this.gone) return over();
    let recorder;
    try { recorder = new MediaRecorder(stream, {mimeType: this.type, audioBitsPerSecond: 32_000}); recorder.start(); } catch (error) {
      over(); this.shows('rests');
      return this.told(`This browser does not record: ${error.message}`);
    }
    this.recorder = recorder;
    recorder.ondataavailable = ({data}) => parts.push(data);
    recorder.onstop = async () => {
      over(); this.recorder = null;
      if (this.gone) return;
      if (Date.now() - from < LEAST_MS) return this.shows('rests');
      this.shows('writes');
      const {signal} = this.ends = new AbortController(), left = new Promise(done => signal.addEventListener('abort', () => done(null)));
      const loaded = part => { if (!signal.aborted) this.node.textContent = `${Math.floor(part * 100)}%`; };
      try { this.write(await Promise.race([left, this.hear(new Uint8Array(await new Blob(parts).arrayBuffer()), recorder.mimeType, loaded, signal)])); } catch (error) { if (!this.gone) this.told(error.message); }
      this.shows('rests');
    };
    this.late = setTimeout(() => { if (recorder.state === 'recording') recorder.stop(); }, MOST_MS);
    this.shows('hears');
  }
  /** Puts `words` where the person writes. The keyboard stays where it is, if they have gone on elsewhere since. */
  write(words) {
    if (this.gone || words == null) return;
    const {text} = this, {selectionStart: start, selectionEnd: end, value} = text;
    text.setRangeText((start && !/\s$/.test(value.slice(0, start)) ? ' ' : '') + words, start, end, 'end');
    text.dispatchEvent(new Event('input'));
    if (document.activeElement === document.body || text.form.contains(document.activeElement)) text.focus();
  }
  drop() { this.gone = true; clearInterval(this.clock); this.ends?.abort(); if (this.recorder) this.recorder.stop(); }
}
