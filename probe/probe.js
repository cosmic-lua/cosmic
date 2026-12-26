if (self === top) {
  const lines = []; let was = '';
  const say = text => lines.push(`${Date.now() % 1e6} ${text}\n`);
  setInterval(() => { if (lines.length) fetch('/probe-log', {method: 'POST', body: lines.splice(0).join('')}); }, 400);
  addEventListener('error', e => say('error ' + e.message)); addEventListener('unhandledrejection', e => say('rejected ' + e.reason?.message));
  for (const what of ['touchstart', 'touchend', 'touchcancel', 'mousedown', 'mouseup', 'click', 'focusin', 'focusout', 'contextmenu', 'selectstart']) addEventListener(what, e => say(`${what} ${e.target.className || e.target.localName || e.target}`), true);
  document.addEventListener('selectionchange', () => say('selection ' + JSON.stringify(getSelection().toString().slice(0, 60))));
  const look = () => {
    const term = document.querySelector('.window.front .term'), bar = document.querySelector('.window.front > header, .window > header')?.getBoundingClientRect(), v = visualViewport, r = x => Math.round(x * 10) / 10;
    const now = `scroll=${r(term?.scrollTop ?? -1)}/${r((term?.scrollHeight ?? 0) - (term?.clientHeight ?? 0))} page=${r(scrollY)} bar=${r(bar?.top ?? -1)} seen=${r(v.offsetTop)}+${r(v.height)} inner=${innerHeight} typing=${document.body.classList.contains('typing')}`;
    if (now !== was) { was = now; say(now); }
    requestAnimationFrame(look);
  };
  requestAnimationFrame(look);
  say(navigator.userAgent);
  const fill = setInterval(() => {
    if (!document.querySelector('.term')?.textContent.includes('$')) return; const t = self.tab?.front?.(); if (!t?.idle) return;
    clearInterval(fill); setTimeout(() => { t.print(Array.from({length: 120}, (_, i) => `row${i} alpha beta gamma delta\n`).join('')); say('filled'); document.activeElement?.blur(); }, 2500);
  }, 500);
}
