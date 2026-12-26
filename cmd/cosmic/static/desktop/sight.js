// What is out of sight in a terminal or a talk is not laid out (`content-visibility` in style.css). Two things follow.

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
  let there = true, last = 0;
  const down = () => { node.scrollTop = node.scrollHeight; last = node.scrollTop; there = true; };
  const at_end = () => node.scrollHeight - node.scrollTop - node.clientHeight < 2;
  // The browser tells of a scroll later: what came since is below, and only one who goes up leaves the end.
  node.addEventListener('scroll', () => { there = at_end() || there && node.scrollTop >= last; last = node.scrollTop; });
  node.addEventListener('toggle', () => { if (at_end()) there = true; }, true);
  // What the person opens grows below them, and moves nothing.
  node.addEventListener('click', event => { if (event.target.closest('summary')) there = false; }, true);
  const sizes = new ResizeObserver(() => { if (there && wants()) down(); });
  sizes.observe(node);
  return {down, watch: one => sizes.observe(one)};
}
