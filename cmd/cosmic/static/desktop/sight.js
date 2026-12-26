// What is out of sight in a terminal or a talk is not laid out (`content-visibility` in style.css). Two things follow.

/** A scroll that a finger began is over when none came for this long. */
const STILL_MS = 150;
const SCROLLS = '.term, .talk:not(.term .talk)';
/** The words of `node`, or of `parts` of it, as they are laid out, all of them: the browser tells nothing of what it has not laid out. */
export function said(node, parts = [node]) {
  const scrolls = node.closest(SCROLLS) ?? node.querySelector(SCROLLS), at = scrolls?.scrollTop;
  node.classList.add('whole');
  try { return parts.map(one => one.innerText || one.textContent).join('\n'); } finally {
    node.classList.remove('whole');
    // Whoever reads further up stays there.
    if (scrolls && scrolls.scrollTop !== at) scrolls.scrollTop = at;
  }
}

/** Keeps the end of `node`, which scrolls, in sight for whoever reads there, also as what comes in sight turns out higher
 *  than it was held to be. `down()` goes there, and `watch(one)` is for each thing in it that may change its height.
 *  `wants` says whether `node` is one to keep so now. */
export function ends(node, wants = () => true) {
  let there = true, last = 0, touched = false, glides = false, quiet;
  const down = () => { node.scrollTop = node.scrollHeight; last = node.scrollTop; there = true; };
  const at_end = () => node.scrollHeight - node.scrollTop - node.clientHeight < 2;
  // The browser tells of a scroll later: what came since is below, and only one who goes up leaves the end.
  node.addEventListener('scroll', () => { there = at_end() || there && node.scrollTop >= last; last = node.scrollTop; });
  node.addEventListener('toggle', () => { if (at_end()) there = true; }, true);
  // What the person opens grows below them, and moves nothing.
  node.addEventListener('click', event => { if (event.target.closest('summary')) there = false; }, true);
  // Under a finger, and while what it pushed glides on or springs back, to go to the end would fight with it: that waits until all is still.
  const rests = () => { clearTimeout(quiet); if (glides && !touched) quiet = setTimeout(() => { glides = false; if (there && wants() && !at_end()) down(); }, STILL_MS); };
  node.addEventListener('touchmove', () => { touched = glides = true; clearTimeout(quiet); }, {passive: true});
  for (const what of ['touchend', 'touchcancel']) node.addEventListener(what, () => { touched = false; rests(); }, {passive: true});
  node.addEventListener('scroll', rests);
  const sizes = new ResizeObserver(() => { if (there && !glides && wants()) down(); });
  sizes.observe(node);
  return {down, watch: one => sizes.observe(one)};
}
