// The sky behind the windows. A few stars are the page's own, and so is one for each thing its visitor has done (`light`);
// over them lies the picture that the visitor's own program draws (`paint`), a file that is shown as an image, in which
// nothing runs. The page's stars are drawn once, and again when the window changes size. Now and then one star brightens
// and fades; between two there is nothing to do, and none does where less motion is asked for or the page is hidden.
/** Where the stars of what was done stand, in hundredths of the sky: beside a terminal in the middle, where there is room. */
const DONE = [[9, 22], [91, 13], [14, 71], [87, 66], [30, 7], [72, 93], [5, 47], [95, 40], [47, 95], [58, 5], [22, 90], [81, 28], [12, 9], [93, 88], [17, 42], [84, 82], [38, 91]];
export function sky(canvas, loading) {
  const calm = matchMedia('(prefers-reduced-motion: reduce)');
  let stars = [], timer, lit = [];
  const place = number => { const [x, y] = DONE[(number - 1) % DONE.length]; return {x: x * canvas.clientWidth / 100, y: y * canvas.clientHeight / 100}; };
  /** Where a star at `x`, `y` is on its way out of the galaxy: `way` is 0 in it and 1 at its place. */
  let way = 1;
  const from = (x, y, turn) => { const wide = canvas.clientWidth, tall = canvas.clientHeight, a = turn * 40, r = 8 + 90 * turn ** 0.7, u = r * Math.cos(a), v = r * Math.sin(a) * 0.5;
    return [x * way + (wide / 2 + u * 0.95 + v * 0.31) * (1 - way), y * way + (tall * 0.42 - u * 0.31 + v * 0.95) * (1 - way)]; };
  function draw() {
    const scale = Math.min(devicePixelRatio || 1, 2), {clientWidth: wide, clientHeight: tall} = canvas, pen = canvas.getContext('2d');
    canvas.width = wide * scale; canvas.height = tall * scale;
    pen.scale(scale, scale);
    // The same sky each time.
    let seed = 20261224;
    const next = () => { seed = Math.imul(seed ^ seed >>> 15, 0x2c1b3c6d) + 0x9e3779b9 | 0; return ((seed ^ seed >>> 12) >>> 0) / 2 ** 32; };
    stars = [];
    for (let left = Math.round(wide * tall / 6000); left > 0; left--) {
      const far = next() ** 3, star = {x: next() * wide, y: next() * tall, size: 0.45 + 0.75 * far, light: 0.2 + 0.6 * far, tint: next()};
      pen.globalAlpha = star.light;
      pen.fillStyle = star.tint < 0.12 ? '#97c4ff' : star.tint < 0.18 ? '#ffde80' : '#fafafa';
      const [x, y] = way === 1 ? [star.x, star.y] : from(star.x, star.y, next_turn(left));
      pen.beginPath(); pen.arc(x, y, star.size, 0, 7); pen.fill();
      if (far > 0.35) stars.push(star);
    }
    if (way === 1) for (const {x, y} of lit.map(place)) {
      const glow = pen.createRadialGradient(x, y, 0, x, y, 9);
      glow.addColorStop(0, '#ffcc8166'); glow.addColorStop(1, '#ffcc8100');
      pen.globalAlpha = 1; pen.fillStyle = glow; pen.fillRect(x - 9, y - 9, 18, 18);
      pen.fillStyle = '#ffe3b8'; pen.beginPath(); pen.arc(x, y, 1.7, 0, 7); pen.fill();
    }
  }
  const glint = document.createElement('i');
  glint.className = 'glint'; canvas.after(glint);
  function shine() {
    clearTimeout(timer);
    if (calm.matches || document.hidden || !stars.length || canvas.classList.contains('still')) return;
    timer = setTimeout(() => {
      const {x, y} = stars[Math.floor(Math.random() * stars.length)];
      glint.style.transform = `translate(${x}px, ${y}px)`;
      glint.animate([{opacity: 0}, {opacity: 0.85, offset: 0.4}, {opacity: 0}], {duration: 2600, easing: 'ease-in-out'}).onfinish = shine;
    }, 1500 + Math.random() * 4000);
  }
  /** A number from 0 to 1 for the star `n`, which takes none of those that place it. */
  function next_turn(n) { return n * 0.618034 % 1; }
  canvas.classList.add('still');
  let settle;
  draw(); shine();
  new ResizeObserver(() => { clearTimeout(settle); settle = setTimeout(() => { draw(); shine(); }, 60); }).observe(canvas);
  document.addEventListener('visibilitychange', shine); calm.addEventListener('change', shine);
  let shown = null, looks;
  return {
    /** Ends the wait: the galaxy's stars go to their places, where it was on the screen, and else they stand there at once. */
    open() {
      if (!canvas.classList.contains('still')) return;
      canvas.classList.remove('still'); shine();
      const seen = loading && Number(getComputedStyle(loading).opacity) > 0.2, end = () => { way = 1; draw(); loading?.remove(); };
      if (!seen || calm.matches || document.hidden) return end();
      loading.classList.add('gone');
      const first = performance.now(), step = now => { const t = (now - first) / 1700; if (t >= 1) return end(); way = 1 - (1 - Math.max(0, t)) ** 3; draw(); requestAnimationFrame(step); };
      way = 0; requestAnimationFrame(step);
    },
    /** Lights the stars of `numbers`; `fresh` ones flare. */
    light(numbers, fresh = false) {
      const more = numbers.filter(number => !lit.includes(number));
      if (!more.length) return;
      lit = numbers; draw();
      if (fresh && !calm.matches) for (const {x, y} of more.map(place)) {
        const flare = document.createElement('i');
        flare.className = 'glint flare'; canvas.after(flare);
        flare.animate([{opacity: 0, transform: `translate(${x}px, ${y}px) scale(1)`}, {opacity: 1, transform: `translate(${x}px, ${y}px) scale(3)`, offset: 0.25}, {opacity: 0, transform: `translate(${x}px, ${y}px) scale(1)`}], {duration: 3200, easing: 'ease-out'}).onfinish = () => flare.remove();
      }
    },
    /** Shows the picture at `url`, or none. A `fresh` one is seen through the windows for a moment. One that is damaged changes nothing. */
    async paint(url, fresh = false) {
      const image = url && Object.assign(document.createElement('img'), {className: 'heaven', alt: '', src: url});
      if (image && !await image.decode().then(() => true, () => false)) return;
      const last = shown;
      shown = image;
      if (image) { (last ?? glint).after(image); image.animate([{opacity: 0}, {opacity: 1}], {duration: calm.matches ? 0 : fresh ? 1600 : 500, easing: 'ease-out'}); }
      if (last) last.animate([{opacity: 1}, {opacity: 0}], {duration: calm.matches ? 0 : 900}).onfinish = () => last.remove();
      document.body.classList.toggle('painted', !!image);
      if (image && fresh) { document.body.classList.add('looking'); clearTimeout(looks); looks = setTimeout(() => document.body.classList.remove('looking'), 3200); }
    },
  };
}
