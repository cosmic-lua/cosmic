// The sky behind the windows. A few stars are the page's own, and so is one for each thing its visitor has done (`light`);
// over them lies the picture that the visitor's own program draws (`paint`), a file that is shown as an image, in which
// nothing runs. The page's stars are drawn once, and again when the window changes size. Now and then one star brightens
// and fades; between two there is nothing to do, and none does where less motion is asked for or the page is hidden.
/** Where the stars of what was done stand, in hundredths of the sky: beside a terminal in the middle, where there is room. */
const DONE = [[9, 22], [91, 13], [14, 71], [87, 66], [30, 7], [72, 93], [5, 47], [95, 40], [47, 95], [58, 5], [22, 90], [81, 28], [12, 9], [93, 88], [17, 42], [84, 82], [38, 91], [64, 97], [3, 84], [68, 4], [97, 24], [41, 3], [2, 30], [76, 95], [27, 82], [89, 52], [55, 90], [18, 60], [79, 11]];
/** How far a star goes around the middle on its way out, in radians. */
const SWIRL = 1.1;
/** How many times larger the picture is while one star of it is looked at. */
const CLOSE = 2.2;
const known = new Map();
/** The red, green and blue of any color of CSS. */
function rgb(color) {
  if (!known.has(color)) {
    const pen = new OffscreenCanvas(1, 1).getContext('2d');
    pen.fillStyle = color; pen.fillRect(0, 0, 1, 1);
    known.set(color, [...pen.getImageData(0, 0, 1, 1).data.slice(0, 3)]);
  }
  return known.get(color);
}
export function sky(canvas, loading) {
  const calm = matchMedia('(prefers-reduced-motion: reduce)');
  let stars = [], all = [], timer, lit = [];
  const place = number => { const [x, y] = DONE[(number - 1) % DONE.length]; return {x: x * canvas.clientWidth / 100, y: y * canvas.clientHeight / 100}; };
  function draw() {
    const scale = Math.min(devicePixelRatio || 1, 2), {clientWidth: wide, clientHeight: tall} = canvas, pen = canvas.getContext('2d');
    canvas.width = wide * scale; canvas.height = tall * scale;
    pen.scale(scale, scale);
    // The same sky each time.
    let seed = 20261224;
    const next = () => { seed = Math.imul(seed ^ seed >>> 15, 0x2c1b3c6d) + 0x9e3779b9 | 0; return ((seed ^ seed >>> 12) >>> 0) / 2 ** 32; };
    stars = []; all = [];
    const of = getComputedStyle(canvas), [star_color, glow, ember] = ['--star', '--glow', '--ember'].map(name => of.getPropertyValue(name).trim());
    for (let left = Math.round(wide * tall / 3600); left > 0; left--) {
      const far = next() ** 3, star = {x: next() * wide, y: next() * tall, size: 0.45 + 0.75 * far, light: 0.2 + 0.6 * far, tint: next()};
      star.color = star.tint < 0.12 ? glow : star.tint < 0.18 ? ember : star_color;
      pen.globalAlpha = star.light;
      pen.fillStyle = star.color;
      pen.beginPath(); pen.arc(star.x, star.y, star.size, 0, 7); pen.fill();
      all.push(star);
      if (far > 0.35) stars.push(star);
    }
    for (const {x, y} of lit.map(place)) {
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
    if (calm.matches || document.hidden || !stars.length || flying || canvas.classList.contains('still')) return;
    timer = setTimeout(() => {
      const {x, y} = stars[Math.floor(Math.random() * stars.length)];
      glint.style.transform = `translate(${x}px, ${y}px)`;
      glint.animate([{opacity: 0}, {opacity: 0.85, offset: 0.4}, {opacity: 0}], {duration: 2600, easing: 'ease-in-out'}).onfinish = shine;
    }, 1500 + Math.random() * 4000);
  }
  canvas.classList.add('still');
  let settle, flying = false;
  draw(); shine();
  new ResizeObserver(() => { clearTimeout(settle); settle = setTimeout(() => { if (!flying) { draw(); shine(); } }, 60); }).observe(canvas);
  canvas.addEventListener('look', () => { if (!flying) draw(); });
  document.addEventListener('visibilitychange', shine); calm.addEventListener('change', shine);
  /** The stars of the galaxy as they stand now, in its own plane, and the way from there to the canvas. */
  function galaxy() {
    const node = loading.querySelector('.galaxy'), size = node.offsetWidth / 200, box = canvas.getBoundingClientRect(), at = node.getBoundingClientRect(), out = [];
    for (const ring of node.children) {
      const turned = new DOMMatrix(getComputedStyle(ring).transform);
      for (const path of ring.children) {
        const [tint, wide, light] = ['stroke', 'stroke-width', 'opacity'].map(name => path.getAttribute(name));
        for (const [, x, y] of path.getAttribute('d').matchAll(/M(-?\d+) (-?\d+)/g)) {
          const {x: u, y: v} = turned.transformPoint({x: x * size, y: y * size});
          out.push({far: Math.hypot(u, v), angle: Math.atan2(v, u), size: wide * size / 2, light: Number(light), tint: rgb(tint)});
        }
      }
    }
    return {out, plane: new DOMMatrix(getComputedStyle(node).transform), x: at.x + at.width / 2 - box.x, y: at.y + at.height / 2 - box.y};
  }
  /** Lets the galaxy go: each star of the sky was one of its stars, and goes to its place on a spiral in the galaxy's plane, the
   *  outer ones first. The others go farther, and out. Answers when they are there. */
  function fly(lasts) {
    const {out, plane, x, y} = galaxy(), back = plane.inverse(), round = 2 * Math.PI, turn = angle => ((angle % round) + round) % round;
    // Those that lie on about the same line from the middle go together, so that few ways cross.
    const goals = all.map(star => { const {x: u, y: v} = back.transformPoint({x: star.x - x, y: star.y - y}); return {star, far: Math.hypot(u, v), angle: Math.atan2(v, u), tint: rgb(star.color)}; })
      .sort((a, b) => turn(a.angle) - turn(b.angle));
    out.sort((a, b) => turn(a.angle - SWIRL) - turn(b.angle - SWIRL));
    const most = Math.max(...out.map(({far}) => far)), chosen = new Map(goals.map((goal, i) => [Math.floor(i * out.length / goals.length), goal]));
    const ways = out.map((from, i) => {
      const goal = chosen.get(i), angle = goal ? goal.angle : from.angle - SWIRL * 1.2;
      // The galaxy turns against the clock, and so does the way out.
      return {from, goal, far: goal ? goal.far : from.far * 2.6 + 60, by: -turn(from.angle - angle), wait: 0.3 * (1 - from.far / most)};
    });
    // A sky with more stars than the galaxy has: the rest appear.
    const rest = goals.filter(goal => ![...chosen.values()].includes(goal));
    const pen = canvas.getContext('2d'), scale = Math.min(devicePixelRatio || 1, 2), tilt = Math.atan2(plane.b, plane.a), flat = Math.hypot(plane.c, plane.d);
    return new Promise(done => {
      const first = performance.now(), step = now => {
        const t = (now - first) / lasts;
        if (t >= 1 || document.hidden) return done();
        pen.setTransform(scale, 0, 0, scale, 0, 0); pen.clearRect(0, 0, canvas.clientWidth, canvas.clientHeight);
        for (const {from, goal, far, by, wait} of ways) {
          const part = Math.min(1, Math.max(0, (t - wait) / 0.7)), way = part * part * part * (part * (6 * part - 15) + 10);
          const light = from.light + ((goal ? goal.star.light : 0) - from.light) * (goal ? way : Math.min(1, way * 1.5));
          if (light <= 0) continue;
          const angle = from.angle + by * way, r = from.far + (far - from.far) * way, at = plane.transformPoint({x: r * Math.cos(angle), y: r * Math.sin(angle)});
          pen.globalAlpha = light; pen.fillStyle = `rgb(${from.tint.map((one, i) => Math.round(one + ((goal ? goal.tint[i] : one) - one) * way)).join(' ')})`;
          const wide = from.size + ((goal ? goal.star.size : from.size) - from.size) * way;
          // In the galaxy a star is as flat as its plane.
          pen.beginPath(); pen.ellipse(x + at.x, y + at.y, wide, wide * (flat + (1 - flat) * way), tilt, 0, 7); pen.fill();
        }
        for (const {star, tint} of rest) { pen.globalAlpha = star.light * t; pen.fillStyle = `rgb(${tint.join(' ')})`; pen.beginPath(); pen.arc(star.x, star.y, star.size, 0, 7); pen.fill(); }
        requestAnimationFrame(step);
      };
      step(first);
      document.addEventListener('visibilitychange', () => document.hidden && done(), {once: true});
    });
  }
  let shown = null, looks, open = false, flown = Promise.resolve();
  return {
    /** Ends the wait: the galaxy's stars go to their places, and the windows come after them, both faster for whoever is in a
     *  `hurry`. Where the galaxy was not seen, all is there at once. */
    open(hurry = false) {
      if (open) return;
      open = true;
      const end = () => { document.body.classList.remove('arriving', 'hurry'); flying = false; draw(); shine(); loading?.remove(); };
      if (!loading || !(Number(getComputedStyle(loading).opacity) > 0.2) || calm.matches || document.hidden) { canvas.classList.remove('still'); return end(); }
      flying = true;
      flown = fly(hurry ? 1500 : 3600).then(end, end);
      document.body.classList.add('arriving'); document.body.classList.toggle('hurry', hurry);
      canvas.classList.remove('still'); loading.classList.add('gone');
    },
    opened: () => open,
    /** Lights the stars of `numbers`; `fresh` ones flare. */
    light(numbers, fresh = false) {
      const more = numbers.filter(number => !lit.includes(number));
      if (!more.length) return;
      lit = numbers; if (!flying) draw();
      if (fresh && !calm.matches) for (const {x, y} of more.map(place)) {
        const flare = document.createElement('i');
        flare.className = 'glint flare'; canvas.after(flare);
        flare.animate([{opacity: 0, transform: `translate(${x}px, ${y}px) scale(1)`}, {opacity: 1, transform: `translate(${x}px, ${y}px) scale(3)`, offset: 0.25}, {opacity: 0, transform: `translate(${x}px, ${y}px) scale(1)`}], {duration: 3200, easing: 'ease-out'}).onfinish = () => flare.remove();
      }
    },
    /** Takes the windows away for a moment, so that the picture is seen. `at`, where a star stands in it as parts of its width
     *  and height, brings that one near. Ends early for whoever presses a key or taps, and answers when the windows are back. */
    async gaze(at, longer = 0) {
      if (!shown || document.hidden) return;
      const near = at?.length === 2, lasts = (!calm.matches && longer) || (near ? 5600 : 2800), way = 2240 / lasts, over = new AbortController(), {classList} = document.body;
      clearTimeout(looks); classList.remove('looking'); classList.add('gazing');
      let moves = null;
      try {
        // A keyboard that goes gives the picture back its room.
        for (let left = 10; left && classList.contains('typing'); left--) await new Promise(done => setTimeout(done, 80));
        if (near && shown && !calm.matches) {
          const {clientWidth: wide, clientHeight: tall} = shown, size = Math.max(wide / shown.naturalWidth, tall / shown.naturalHeight);
          // As `object-fit: cover` places it. The star goes to the middle, a little above it.
          const x = wide / 2 + (at[0] - 0.5) * shown.naturalWidth * size, y = tall / 2 + (at[1] - 0.5) * shown.naturalHeight * size, to = `translate(${wide / 2 - x * CLOSE}px, ${tall * 0.45 - y * CLOSE}px) scale(${CLOSE})`;
          if (x > 0 && x < wide) moves = shown.animate([{transform: 'none', easing: 'cubic-bezier(.5, 0, .2, 1)'}, {transform: to, offset: way}, {transform: to, offset: 1 - way / 2, easing: 'cubic-bezier(.5, 0, .3, 1)'}, {transform: 'none'}], {duration: lasts});
        }
        await new Promise(done => {
          setTimeout(done, lasts - (near ? 700 : 0));
          for (const what of ['keydown', 'pointerdown']) addEventListener(what, () => {
            moves?.finish(); done();
            // The tap that ends it is not for the window that lies there.
            if (what === 'pointerdown') { classList.add('back'); setTimeout(() => classList.remove('back'), 500); }
          }, {signal: over.signal, capture: true});
          document.addEventListener('visibilitychange', done, {signal: over.signal});
        });
      } finally { over.abort(); classList.remove('gazing'); }
    },
    /** Shows the picture at `url`, or none. A `fresh` one is seen through the windows for a moment. One that is damaged changes nothing. */
    async paint(url, fresh = false) {
      const image = url && Object.assign(document.createElement('img'), {className: 'heaven', alt: '', src: url});
      await flown;
      if (image && !await image.decode().then(() => true, () => false)) return;
      const last = shown;
      shown = image;
      if (image) { (last ?? glint).after(image); image.animate([{opacity: 0}, {opacity: 1}], {duration: calm.matches ? 0 : fresh ? 1600 : 1200, easing: 'ease-out'}); }
      if (last) last.animate([{opacity: 1}, {opacity: 0}], {duration: calm.matches ? 0 : 900}).onfinish = () => last.remove();
      document.body.classList.toggle('painted', !!image);
      if (image && fresh) { document.body.classList.add('looking'); clearTimeout(looks); looks = setTimeout(() => document.body.classList.remove('looking'), 3200); }
    },
  };
}
