// Holds the script of cosmic.html.patch to what a browser itself makes of the same HTML. page_check.mjs runs it in a page: `cases` are of
// internal/ci/testdata/wasm/cmd/patched/main.tl. All it needs is within it. It returns how many changes it made.

export async function checkPatch({script, cases}) {
  const {apply} = await import(URL.createObjectURL(new Blob([script], {type: 'text/javascript'})));
  const fail = (words, at) => { throw new Error(`patch: ${words}: ${JSON.stringify(at)}`); };
  const root = document.body.appendChild(document.createElement('div'));
  const shown = pieces => pieces.map(piece => { const box = document.implementation.createHTMLDocument('').createElement('div'); box.innerHTML = piece; box.normalize(); return document.adoptNode(box.firstChild); });
  let count = 0;
  for (const one of cases) {
    root.replaceChildren(...shown(one.was));
    const next = shown(one.now);
    try { apply(root, one.changes); } catch (error) { fail(error.message, one); }
    count += one.changes.length;
    if (root.childNodes.length !== next.length || next.some((node, n) => !node.isEqualNode(root.childNodes[n]))) fail(`${root.innerHTML.slice(0, 2000)} is not the page`, one);
    const values = at => [...at.querySelectorAll('input, textarea, option')].map(({value, checked, selected}) => [value, checked, selected]).join();
    for (const [n, node] of next.entries()) { root.after(node); if (values(node) !== values(root.children[n])) fail(`a field shows ${values(root.children[n])}, not ${values(node)}`, one); node.remove(); }
  }
  // What a person did stays.
  const is = (now, wanted, what) => { if (now !== wanted) fail(what, [String(now), String(wanted)]); };
  root.innerHTML = '<p>one two</p><details><summary>s</summary>t</details><p><input value="a"><textarea>b</textarea></p><div style="overflow: auto; height: 20px"><p>1<p>2<p>3<p>4</div>';
  const [text, fold, fields, box] = root.children, [field, area] = fields.children, at = getSelection();
  fold.open = true; box.scrollTop = 30; const top = box.scrollTop;
  at.setBaseAndExtent(text.firstChild, 4, text.firstChild, 7);
  apply(root, [{path: [0, 0], from: 7, gone: 0, text: ' three'}, {path: [1, 1], from: 0, gone: 1, text: 'T'}]);
  is(at.toString(), 'two', 'the selection is lost'); is(fold.open, true, 'the fold is shut');
  apply(root, [{nodes: [[3], -1, 1, [0], 1, -1]}]);
  is([...root.children].map(node => [text, fold, fields, box].indexOf(node)).join(), '3,1,0,2', 'the pieces are not moved');
  is(at.toString(), 'two', 'a move loses the selection'); is(box.scrollTop, top, 'a move loses the place'); is(top > 0, true, 'nothing scrolls');
  field.focus(); field.value = 'typed';
  apply(root, [{path: [3, 0], attributes: {value: 'c'}}, {nodes: [[3], 3, -1]}]);
  is(document.activeElement, field, 'a move loses the focus'); is(field.value, 'typed', 'what is typed is lost');
  apply(root, [{path: [0, 0], attributes: {value: 'd'}}], {keeps: () => false});
  is(field.value, 'd', 'a field keeps a value that it is not to keep');
  area.value = 'typed'; apply(root, [{path: [0, 1, 0], from: 1, gone: 0, text: 'c'}]);
  is(area.value, 'bc', 'a text field does not show its new value');
  root.remove();
  return count;
}
