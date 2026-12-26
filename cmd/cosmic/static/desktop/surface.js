// What an app in Teal draws on (Ui.surface of cosmic/ui.tl), in the worker of its program: a line of the program's says what to draw, from a closed
// list, and goes to the canvas here, never by the page. It names no address, so nothing is fetched for it.
import {Shaders} from './shader.js';

const LINE_MOST = 64 << 20, MARKS = '{"marks":', WORKS = -1, encoder = new TextEncoder();
const number = value => Number(value) || 0;

/** What each word of a line draws with `pen` on `one`, a surface, which knows the colors of the desktop by name. */
const DRAWS = {
  __proto__: null,
  clear: (pen, one, color) => { pen.clearRect(0, 0, one.wide + 1, one.tall + 1); if (color) DRAWS.rect(pen, one, 0, 0, one.wide + 1, one.tall + 1, color); },
  rect: (pen, one, x, y, wide, tall, color) => { fills(pen, one, color); pen.fillRect(x, y, wide, tall); },
  circle: (pen, one, x, y, radius, color) => { fills(pen, one, color); pen.beginPath(); pen.arc(x, y, Math.max(0, number(radius)), 0, 7); pen.fill(); },
  line: (pen, one, points, color, wide) => { fills(pen, one, color); trace(pen, points); pen.strokeStyle = pen.fillStyle; pen.lineWidth = wide; pen.lineJoin = pen.lineCap = 'round'; pen.stroke(); },
  shape: (pen, one, points, color) => { fills(pen, one, color); trace(pen, points); pen.fill(); },
  text: (pen, one, x, y, text, color, size, align) => { fills(pen, one, color); pen.font = `${number(size)}px system-ui, sans-serif`; pen.textAlign = align; pen.fillText(text, x, y); },
  shade: (pen, one, code, values, data) => {
    // "=" stands for the bytes that the card has.
    if (data !== '=') { one.held?.destroy(); one.held = null; if (data) one.held = one.shaders.keep(bytes_of(data)); }
    // The card lost them meanwhile, and the app is asked again.
    else if (!one.held) return;
    const from = one.shaders.draw(one, code, values);
    if (from) { pen.save(); pen.resetTransform(); pen.drawImage(from, 0, 0); pen.restore(); }
  },
  pixels: (pen, one, x, y, wide, tall, bytes) => {
    const from = new OffscreenCanvas(wide, tall);
    from.getContext('2d').putImageData(new ImageData(new Uint8ClampedArray(bytes_of(bytes).buffer), wide, tall), 0, 0);
    pen.imageSmoothingEnabled = false; pen.drawImage(from, x, y);
  },
};
/** A color that is none draws nothing. */
function fills(pen, {colors}, color) { pen.fillStyle = '#0000'; pen.fillStyle = Object.hasOwn(colors, color) ? colors[color] : String(color); }
const bytes_of = text => Uint8Array.fromBase64?.(text) ?? Uint8Array.from(atob(text), one => one.charCodeAt(0));
function trace(pen, points) { pen.beginPath(); for (let i = 0; i + 1 < points.length; i += 2) pen.lineTo(points[i], points[i + 1]); }

export class Surfaces {
  /** `push` gives the program a line, `say` tells the person what went wrong, and `paints` tells that a surface is seen, once. */
  constructor(push, say, paints) { Object.assign(this, {push, say, paints, all: new Map(), said: new Set(), questions: 0, left: '', passes: false, text: new TextDecoder()}); this.shaders = new Shaders(why => this.once(why), () => { for (const one of this.all.values()) { one.late = !!one.question; this.ask(one); } }, () => { for (const one of this.all.values()) one.held = null; }); }
  /** Has the surface `id`, which the program calls `name`, be `wide` by `tall`, with `scale` pixels to one of the program's, on `canvas`, or on the
   *  one that it has; or have another name alone; or, where it is `gone`, be no more. */
  take({surface: id, gone, canvas, ...how}) {
    const one = this.all.get(id) ?? (canvas && {id, pen: canvas.getContext('2d'), shaders: this.shaders});
    if (!one) return;
    if (gone) { one.held?.destroy(); one.held = null; one.gone = true; one.pen.canvas.width = one.pen.canvas.height = 0; this.all.delete(id); return; }
    this.all.set(id, one);
    if (canvas) canvas.oncontextrestored = () => this.ask(one);
    // What was asked is drawn at the size that it was asked for, and the next at this one, so a slow app is not asked again and again.
    if (one.question) one.next = {...one.next, ...how}; else { this.be(one, how); this.ask(one); }
  }
  /** Has `one` be as `how` says. Under another name it is another drawing, so what the card has for it goes, and the canvas is empty once that is drawn. */
  be(one, how) {
    if (how && one.name !== how.name) { one.held?.destroy(); one.held = null; one.other = true; }
    Object.assign(one, how);
  }
  /** Has the program draw `one` when the screen is next painted, once however often it is asked. */
  ask(one) {
    // What came while the card was at work is drawn after it.
    if (one.question) { one.late ||= one.question === WORKS; return; }
    const question = one.question = ++this.questions;
    requestAnimationFrame(ms => { if (one.question === question) this.push(JSON.stringify({surface: one.name, question, seconds: ms / 1000, width: one.wide, height: one.tall, gpu: this.shaders.can, held: !!one.held})); });
  }
  asks() { for (const one of this.all.values()) this.ask(one); }
  /** Says `why` once, as it may come with each frame. */
  once(why) { why = why.slice(0, 1000); if (this.said.size < 20 && !this.said.has(why)) { this.said.add(why); this.say(why); } }
  /** Takes the lines that draw out of `bytes`, which the program printed, and returns the rest. */
  takes(bytes) {
    const lines = (this.left + this.text.decode(bytes, {stream: true})).split('\n'), last = lines.length - 1; this.left = '';
    let rest = '', ended = false;
    for (const [i, line] of lines.entries()) {
      // Only a line that may draw waits for its end.
      if (this.passes || !(line.startsWith(MARKS) || (i === last && MARKS.startsWith(line)))) { if (!this.passes) this.view = line[0] === '{'; rest += line; this.passes = i === last; if (i < last) { rest += '\n'; ended ||= this.view; } }
      else if (i < last) this.draw(line);
      else if ((this.left = line).length > LINE_MOST) throw new Error('what the app draws at once has more than 64 MB');
    }
    // After each view what it knows may be another.
    if (ended) this.asks();
    return rest ? encoder.encode(rest) : null;
  }
  draw(line) {
    const {question, marks, moves, unknown} = JSON.parse(line), one = [...this.all.values()].find(one => one.question === question);
    if (!one) return;
    const {pen, wide, tall, scale} = one, {canvas} = pen, across = Math.round(wide * scale), down = Math.round(tall * scale);
    // A canvas is empty after a change of its size, so that waits for what is drawn then: not for the answer about a name that is gone.
    if (!unknown && (one.other || canvas.width !== across || canvas.height !== down)) { one.other = false; canvas.width = across; canvas.height = down; }
    pen.setTransform(scale, 0, 0, scale, 0, 0);
    for (const [what, ...how] of marks) try { DRAWS[what](pen, one, ...how); } catch (error) { this.once(`it did not draw a ${what}: ${error.message}`); }
    if (!one.painted && !unknown && !marks.some(([what, code]) => what === 'shade' && this.shaders.waits(code))) { one.painted = true; requestAnimationFrame(() => requestAnimationFrame(() => this.paints(one.id))); }
    const ends = () => { if (one.gone) return; const {next, late} = one; this.be(one, next); Object.assign(one, {question: 0, next: null, late: false, drawn: null}); if (moves || next || late) this.ask(one); };
    if (one.drawn) { one.question = WORKS; one.drawn.then(ends); } else ends();
  }
}
