// The sky behind the windows: drawn once, and drawn again when the window changes size. Now and then one star brightens
// and fades; between two there is nothing to do, and none does where less motion is asked for or the page is hidden.
export function sky(canvas) {
  const calm = matchMedia('(prefers-reduced-motion: reduce)');
  let stars = [], timer;
  function draw() {
    const scale = Math.min(devicePixelRatio || 1, 2), {clientWidth: wide, clientHeight: tall} = canvas, pen = canvas.getContext('2d');
    canvas.width = wide * scale; canvas.height = tall * scale;
    pen.scale(scale, scale);
    // The same sky each time.
    let seed = 20261224;
    const next = () => { seed = Math.imul(seed ^ seed >>> 15, 0x2c1b3c6d) + 0x9e3779b9 | 0; return ((seed ^ seed >>> 12) >>> 0) / 2 ** 32; };
    stars = [];
    const of = getComputedStyle(canvas), [star_color, glow, ember] = ['--star', '--glow', '--ember'].map(name => of.getPropertyValue(name).trim());
    for (let left = Math.round(wide * tall / 3600); left > 0; left--) {
      const far = next() ** 3, star = {x: next() * wide, y: next() * tall, size: 0.45 + 0.75 * far, light: 0.2 + 0.6 * far, tint: next()};
      pen.globalAlpha = star.light;
      pen.fillStyle = star.tint < 0.12 ? glow : star.tint < 0.18 ? ember : star_color;
      pen.beginPath(); pen.arc(star.x, star.y, star.size, 0, 7); pen.fill();
      if (far > 0.35) stars.push(star);
    }
  }
  const glint = document.createElement('i');
  glint.className = 'glint'; canvas.after(glint);
  function shine() {
    clearTimeout(timer);
    if (calm.matches || document.hidden || !stars.length) return;
    timer = setTimeout(() => {
      const {x, y} = stars[Math.floor(Math.random() * stars.length)];
      glint.style.transform = `translate(${x}px, ${y}px)`;
      glint.animate([{opacity: 0}, {opacity: 0.85, offset: 0.4}, {opacity: 0}], {duration: 2600, easing: 'ease-in-out'}).onfinish = shine;
    }, 1500 + Math.random() * 4000);
  }
  let settle;
  draw(); shine();
  new ResizeObserver(() => { clearTimeout(settle); settle = setTimeout(() => { draw(); shine(); }, 60); }).observe(canvas);
  canvas.addEventListener('look', draw);
  document.addEventListener('visibilitychange', shine); calm.addEventListener('change', shine);
}
