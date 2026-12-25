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
 *  than it was held to be. `down()` goes there, and `watch(one)` is for each thing in it that may change its height. */
export function ends(node) {
  let there = true;
  const down = () => { node.scrollTop = node.scrollHeight; there = true; };
  const look = () => { there = node.scrollHeight - node.scrollTop - node.clientHeight < 2; };
  node.addEventListener('scroll', look); node.addEventListener('toggle', look, true);
  // What the person opens grows below them, and moves nothing.
  node.addEventListener('click', event => { if (event.target.closest('summary')) there = false; }, true);
  const sizes = new ResizeObserver(() => { if (there) down(); });
  sizes.observe(node);
  return {down, watch: one => sizes.observe(one)};
}
