// `−` and `+` beside what is selected: they select the next smaller and the next larger piece of the text around it, from a word to all of it. What a
// piece is, cosmic says (cmd/cosmic/tabos/pieces.tl), by the sizes that the person's open.tl names and its own.

/** How much of a text on each side of a selection is looked at. */
const NEAR = 50_000, BLOCKS = 'p, li, td, th, tr, pre, h1, h2, h3, h4, h5, h6, blockquote, .part, .theirs, .mine', ROWS = 'li, td, th, tr, .part';

/** The text of `root`, with an end of line between two blocks, which a page draws and no letter says, and which text of the page stands where in it. */
function laid(root) {
  const parts = [], walk = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  let text = '', block = null;
  while (walk.nextNode()) {
    const {currentNode: node} = walk, now = node.parentElement.closest(BLOCKS);
    // What only sets the lines of the page's source apart is not seen.
    if (!node.data || (!node.data.trim() && now !== node.parentElement && node.parentElement.matches('ul, ol, table, tbody, thead, tr, blockquote, .page'))) continue;
    if (block && now !== block && !text.endsWith('\n')) text += now?.matches(ROWS) && block.matches(ROWS) ? '\n' : '\n\n';
    block = now ?? block; parts.push({node, at: text.length}); text += node.data;
  }
  return {text, parts};
}

/** The text that `got` of comment.js was selected in: {text, start, stop, picks(start, stop)}, or null. */
function around({field, range, root}) {
  if (field) return {text: field.value, start: field.selectionStart, stop: field.selectionEnd, picks: (start, stop) => field.setSelectionRange(start, stop)};
  if (!range || !root) return null;
  const {text, parts} = laid(root), inside = parts.filter(({node}) => range.intersectsNode(node)), first = inside[0], last = inside.at(-1);
  if (!first) return null;
  return {
    text, start: first.at + (first.node === range.startContainer ? range.startOffset : 0), stop: last.at + (last.node === range.endContainer ? range.endOffset : last.node.length),
    picks: (start, stop) => {
      const from = parts.findLast(({at}) => at <= start), to = parts.findLast(({at}) => at < stop);
      if (from?.node.isConnected && to?.node.isConnected) getSelection().setBaseAndExtent(from.node, Math.min(start - from.at, from.node.length), to.node, Math.min(stop - to.at, to.node.length));
    },
  };
}

/** What the selection of a page is now, to know it again. */
export const chosen = () => {
  const {activeElement: field} = document, {anchorNode, anchorOffset, focusNode, focusOffset} = getSelection();
  return field?.matches('textarea') && field.selectionEnd > field.selectionStart ? [field, field.selectionStart, field.selectionEnd] : [anchorNode, anchorOffset, focusNode, focusOffset];
};

/** The two buttons, with the name of the size between them: `node`, and `shows(got, began)`, which asks `sizes` for what `got` of comment.js is in, and gives the
 *  place where the selection began. After a press, `picked(place)` is called with that place. */
export function sizing({sizes, picked}) {
  const node = document.createElement('span'), name = document.createElement('span'), button = (textContent, ariaLabel, id) => Object.assign(document.createElement('button'), {textContent, ariaLabel, id});
  const less = button('−', 'Select less', 'less'), more = button('+', 'Select more', 'more');
  node.className = 'size'; node.append(less, name, more);
  return {node, async shows(got, began) {
    const there = around(got);
    if (!there) return null;
    const {text, start, stop} = there, from = Math.max(0, start - NEAR), to = Math.min(text.length, stop + NEAR), place = Math.min(stop, Math.max(start, began ?? start));
    const said = await sizes({before: text.slice(from, start), left: text.slice(start, place), right: text.slice(place, stop), after: text.slice(stop, to), prose: !got.field && !!got.root?.matches('.page, .theirs, .mine'), cut: from > 0 || to < text.length});
    return () => {
      name.textContent = said.name;
      for (const [one, piece] of [[less, said.less], [more, said.more]]) {
        one.disabled = !piece;
        one.onclick = piece ? () => { there.picks(from + piece[0], from + piece[1]); picked(place); } : null;
      }
    };
  }};
}
