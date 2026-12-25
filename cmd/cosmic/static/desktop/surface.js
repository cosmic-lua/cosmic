// What an app in Teal draws on (Ui.surface of cosmic/ui.tl), in the worker of its program: a line of the program's says what to draw, from a closed
// list, and goes to the canvas here, never by the page. It names no address, so nothing is fetched for it.
const LINE_MOST = 64 << 20, SIDE_MOST = 4096, encoder = new TextEncoder();
const number = value => Number(value) || 0;

/** What each word of a line draws with `pen`; `ink` gives a color, which may be a name of the desktop's. */
const DRAWS = {
  clear: (pen, ink, color) => { pen.clearRect(0, 0, SIDE_MOST, SIDE_MOST); if (color) { paint(pen, 'fillStyle', ink(color)); pen.fillRect(0, 0, SIDE_MOST, SIDE_MOST); } },
  rect: (pen, ink, x, y, wide, tall, color) => { paint(pen, 'fillStyle', ink(color)); pen.fillRect(x, y, wide, tall); },
  circle: (pen, ink, x, y, radius, color) => { paint(pen, 'fillStyle', ink(color)); pen.beginPath(); pen.arc(x, y, Math.max(0, number(radius)), 0, 7); pen.fill(); },
  line: (pen, ink, points, color, wide) => { trace(pen, points); paint(pen, 'strokeStyle', ink(color)); pen.lineWidth = wide; pen.lineJoin = pen.lineCap = 'round'; pen.stroke(); },
  shape: (pen, ink, points, color) => { trace(pen, points); paint(pen, 'fillStyle', ink(color)); pen.fill(); },
  text: (pen, ink, x, y, text, color, size, align) => { paint(pen, 'fillStyle', ink(color)); pen.font = `${number(size)}px system-ui, sans-serif`; pen.textAlign = align; pen.fillText(text, x, y); },
  pixels: (pen, ink, x, y, wide, tall, bytes) => {
    const from = new OffscreenCanvas(wide, tall);
    from.getContext('2d').putImageData(new ImageData(Uint8ClampedArray.from(atob(bytes), one => one.charCodeAt(0)), wide, tall), 0, 0);
    pen.imageSmoothingEnabled = false; pen.drawImage(from, x, y);
  },
};
/** A color that is none draws nothing. */
function paint(pen, style, color) { pen[style] = '#0000'; pen[style] = color; }
function trace(pen, points) { pen.beginPath(); for (let i = 0; i + 1 < points.length; i += 2) pen.lineTo(points[i], points[i + 1]); }

export class Surfaces {
  /** `push` gives the program a line, and `say` tells the person what went wrong. */
  constructor(push, say) { Object.assign(this, {push, say, all: new Map(), left: '', text: new TextDecoder()}); }
  /** Has the surface `name` be `wide` by `tall`, with `scale` pixels to one of the program's, on `canvas`, or on the one that it has. */
  take({surface: name, canvas = null, wide, tall, scale, colors}) {
    const pen = canvas ? canvas.getContext('2d') : this.all.get(name)?.pen;
    if (!pen) return;
    this.all.set(name, {pen, wide, tall, scale, ink: color => colors[color] ?? String(color), asked: false});
    this.ask(name);
  }
  /** Has the program draw `name` when the screen is next painted, once however often it is asked. */
  ask(name) {
    const one = this.all.get(name);
    if (!one || one.asked) return;
    one.asked = true;
    requestAnimationFrame(ms => { if (this.all.get(name) === one) this.push(JSON.stringify({surface: name, seconds: ms / 1000, width: one.wide, height: one.tall})); });
  }
  /** Takes the lines that draw out of `bytes`, which the program printed, and returns the rest. */
  takes(bytes) {
    const lines = (this.left + this.text.decode(bytes, {stream: true})).split('\n'); this.left = lines.pop();
    if (this.left.length > LINE_MOST) { this.left = ''; this.say('a line of the app has more than 64 MB'); }
    const rest = lines.filter(line => {
      if (!line.startsWith('{"marks":')) return true;
      try { this.draw(JSON.parse(line)); } catch (error) { this.say(`it did not draw: ${error.message}`); }
      return false;
    });
    // After each view what it knows may be another.
    if (rest.length) for (const name of this.all.keys()) this.ask(name);
    return rest.length ? encoder.encode(rest.join('\n') + '\n') : null;
  }
  draw({surface, width, marks, moves}) {
    const one = this.all.get(surface);
    // What was drawn for another size comes too late.
    if (!one || width !== one.wide) return;
    const {pen, wide, tall, scale, ink} = one, {canvas} = pen, across = Math.round(wide * scale), down = Math.round(tall * scale);
    one.asked = false;
    // A canvas is empty after a change of its size, so that waits for what is drawn then.
    if (canvas.width !== across || canvas.height !== down) { canvas.width = across; canvas.height = down; }
    pen.setTransform(scale, 0, 0, scale, 0, 0);
    try { for (const [what, ...how] of marks) if (Object.hasOwn(DRAWS, what)) DRAWS[what](pen, ink, ...how); } finally { if (moves) this.ask(surface); }
  }
}
