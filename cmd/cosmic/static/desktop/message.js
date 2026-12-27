// The box of a message, which an app shows by `Ui.message`: a field that grows, a microphone and Send. It is the page's, one for each window. The
// app says where it stands, and hears what is sent there. So what the person writes stays, whatever the app does meanwhile, and the page knows
// that they wrote what is sent.
import {heard_in} from './hear.js';

export class Message {
  /** `load` gets what this computer hears by (hear.js), and `bare()` says whether a message without words may go. `moves()` hears that the app shows it or not. */
  constructor(load, bare, moves = () => {}) {
    const text = Object.assign(document.createElement('textarea'), {rows: 1, placeholder: 'Message', ariaLabel: 'Message'}), node = Object.assign(document.createElement('div'), {className: 'message'});
    // `at` is the part of the app that it stands in, and `going` what was sent and the app has not answered yet.
    Object.assign(this, {text, node, bare, moves, at: null, had: false, going: [], early: []});
    // It is prose: phone.js leaves the signs that a phone puts in it.
    text.dataset.path = 'message.txt';
    node.append(text); this.ear = heard_in(node, text, load);
    node.append(Object.assign(document.createElement('button'), {type: 'button', className: 'main', textContent: 'Send', onclick: () => { this.sends(); this.focus(); }}));
    text.oninput = () => this.fits();
    text.onkeydown = event => { if (event.key !== 'Enter' || event.shiftKey || event.isComposing) return; event.preventDefault(); if (!event.repeat) this.sends(); };
  }
  get value() { return this.text.value; }
  /** All that the person wrote and no agent has. */
  get unsent() { return [...this.early, ...this.going.map(({text}) => text), this.value].filter(Boolean).join('\n'); }
  /** Has it stand in the part `at`. */
  stands(at) { if (this.at === at) return; this.keeps_caret(); this.at = at; at.replaceChildren(this.node); this.moves(); }
  /** The part `at` goes, and its text stays. */
  leaves(at) { if (this.at !== at) return; this.keeps_caret(); this.at = null; this.node.remove(); this.moves(); }
  keeps_caret() { if (document.activeElement === this.text) this.had = [this.text.selectionStart, this.text.selectionEnd]; }
  /** The app has shown its view: the caret is back where it was, unless the person went on elsewhere. */
  shown() {
    if (!this.at?.isConnected) return;
    this.fits();
    if (this.had && (!document.activeElement || document.activeElement === document.body)) { this.focus(); this.text.setSelectionRange(...this.had); }
    this.had = false;
    for (const one of this.early.splice(0)) this.gives(one);
  }
  focus() { this.text.focus({preventScroll: true}); }
  /** It is as high as its text. */
  fits() { const {text} = this; if (!text.isConnected) return; text.style.height = 'auto'; text.style.height = `${text.scrollHeight + text.offsetHeight - text.clientHeight}px`; }
  /** Adds `more` to what stands there, or puts it before that where it was written `first`. */
  puts(more, first = false) {
    const {text} = this, was = text.value, {selectionStart: from, selectionEnd: to} = text;
    if (!more || was === more) return;
    text.value = !was ? more : first ? `${more}\n${was}` : `${was} ${more}`;
    if (was) { const by = first ? more.length + 1 : 0; text.setSelectionRange(from + by, to + by); }
    this.fits();
  }
  /** A key that was pressed before the app showed it: whether it took that. What is sent then goes once it is shown. */
  types(key) {
    const {text} = this;
    if ([...key].length === 1) text.value += key; else if (key === 'Backspace') text.value = [...text.value].slice(0, -1).join(''); else if (key === 'Enter') { if (text.value.trim()) this.early.push(text.value); text.value = ''; } else return false;
    return true;
  }
  /** Gives the text to the app, once what is being said stands in it. The box is empty at once, for what they write next. */
  async sends() {
    if (this.ear.state !== 'rests') {
      if (this.late) return;
      this.late = true;
      try { if (!await this.ear.ends()) return; } finally { this.late = false; }
    }
    const {value} = this.text;
    if ((!value.trim() && (this.going.length || !this.bare())) || !this.gives(value)) return;
    this.text.value = ''; this.fits();
  }
  /** Gives `text` to the app that shows the box: whether there is one. */
  gives(text) {
    const {at} = this, by = at?.tell, count = by?.(at.does, 'send', text);
    if (count !== undefined) this.going.push({text, by, count});
    return count !== undefined;
  }
  /** Takes `say` from what was sent, once for each time that the person sent it: whether it was there. */
  takes(say) { const i = this.going.findIndex(({text}) => text.trim() === say.trim()); return i >= 0 && !!this.going.splice(i, 1); }
  /** The app `by` has answered all up to `count`. */
  heard(by, count) { this.going = this.going.filter(one => one.by !== by || one.count > count); }
  /** The app `by` has ended: what it did not answer stands in the box again. */
  ends(by) { const left = [...this.early.splice(0), ...this.going.filter(one => one.by === by).map(({text}) => text)].join('\n'); this.heard(by, Infinity); this.puts(left, true); }
  drop() { this.ear.drop(); }
}
