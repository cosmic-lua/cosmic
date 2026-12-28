// Holds the script of cosmic.html.patch to what a browser itself makes of the same HTML. page_check.mjs runs it in a page: `cases` are of
// patch_check.tl. All it needs is within it. It returns how many changes it made.

async function check({script, cases}) {
  const {apply} = await import(URL.createObjectURL(new Blob([script], {type: 'text/javascript'})));
  const fail = (words, at) => { throw new Error(`patch: ${words}: ${JSON.stringify(at)}`); };
  const root = document.body.appendChild(document.createElement('div'));
  const shown = pieces => pieces.map(piece => { const box = document.implementation.createHTMLDocument('').createElement('div'); box.innerHTML = piece; box.normalize(); return document.adoptNode(box.firstChild); });
  let count = 0;
  // Browsers differ in how they read odd HTML, so one run tells more than the first case that fails.
  const failed = [];
  for (const one of cases) {
    try {
      root.replaceChildren(...shown(one.was));
      const next = shown(one.now);
      apply(root, one.changes);
      count += one.changes.length;
      if (root.childNodes.length !== next.length || next.some((node, n) => !node.isEqualNode(root.childNodes[n]))) throw new Error(`${root.innerHTML.slice(0, 2000)} is not the page`);
      const values = at => [...at.querySelectorAll('input, textarea, option')].map(({value, checked, selected}) => [value, checked, selected]).join();
      for (const [n, node] of next.entries()) {
        root.after(node); const wanted = values(node); node.remove();
        if (wanted !== values(root.children[n])) throw new Error(`a field shows ${values(root.children[n])}, not ${wanted}`);
      }
    } catch (error) { failed.push([error.message, one]); }
  }
  if (failed.length) fail(`${failed.length} of ${cases.length} cases fail`, failed.sort((a, b) => JSON.stringify(a).length - JSON.stringify(b).length).slice(0, 8));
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
  // A selection in a field is not one of the page.
  field.focus(); field.setSelectionRange(0, 1); apply(root, [{nodes: [1, [3], 2, -1]}]);
  is(document.activeElement, field, 'a move loses the focus'); is(`${field.selectionStart} ${field.selectionEnd}`, '0 1', 'a move loses the cursor');
  field.focus(); field.value = ''; root.replaceChildren();
  apply(root, [{nodes: ['\n<p><input type=checkbox><select><option>1<option>2</select><textarea>b</textarea></p> ']}]);
  is(root.childNodes.length, 1, 'blanks come in');
  const [check, select, words] = root.firstChild.children, checked = value => apply(root, [{path: [0, 0], attributes: {checked: value}}]);
  check.checked = true; check.checked = false; checked(''); is(check.checked, true, 'a box shows an old value');
  check.focus(); check.checked = false; checked(false); checked(''); is(check.checked, false, 'a box loses what a person chose');
  select.value = '2'; select.focus();
  apply(root, [{path: [0, 1, 0], attributes: {selected: ''}}, {path: [0, 1], nodes: [2, '<option selected>3</option>']}]);
  is(select.value, '2', 'a list loses what a person chose');
  select.blur(); apply(root, [{path: [0, 1, 0], attributes: {selected: false}}, {path: [0, 1, 0], attributes: {selected: ''}}]);
  is(select.value, '1', 'a list shows an old value');
  words.focus(); words.value = 'typed'; apply(root, [{path: [0, 2, 0], from: 1, gone: 0, text: 'c'}]);
  is(words.value, 'typed', 'a text field loses what is typed');
  // The numbers of the children around a field change.
  for (const nodes of [[[1], 1, -2], [[3], 1, -3], [[0], -1]]) {
    root.innerHTML = '<div><i>1</i><i>2</i><i>3</i><input value=abc></div>'; const one = root.querySelector('input'); one.focus(); one.setSelectionRange(1, 2);
    apply(root, [{path: [0], nodes}]); is(document.activeElement, one, 'a move beside a field loses the focus'); is(`${one.selectionStart} ${one.selectionEnd}`, '1 2', 'a move beside a field loses the cursor');
    document.execCommand('insertText', false, 'X'); is(one.value, 'aXc', 'what is typed after a move is lost');
  }
  root.innerHTML = '<p>1<p>2<p>3<p>4'; at.setBaseAndExtent(root, 0, root, 4); apply(root, [{nodes: [[1], 1, -3]}]); is(root.textContent, '21', 'a selection of all fails');
  root.innerHTML = '<div><select multiple><option selected>1<option>2</select></div>'; const many = root.querySelector('select');
  many.focus(); for (const one of many.options) { one.selected = true; one.selected = false; }
  apply(root, [{path: [0, 0, 1], attributes: {selected: ''}}]); is(many.selectedOptions.length, 0, 'a list loses that nothing is chosen');
  root.innerHTML = '<p>x</p><p><label>Name</label><input value=abc></p>'; const late = root.querySelector('input'); late.focus(); late.setSelectionRange(1, 2);
  apply(root, [{nodes: [[1], 1, -1]}]); document.execCommand('insertText', false, 'X'); is(late.value, 'aXc', 'what is typed after a move of a field is lost');
  root.innerHTML = '<p><select></select></p>'; const empty = root.querySelector('select'); empty.focus();
  apply(root, [{path: [0, 0], nodes: ['<option>1</option>']}]); is(empty.value, '1', 'the first option of a list does not show');
  empty.blur(); apply(root, [{path: [0, 0], nodes: [1, '<option>2</option>']}]); is(empty.value, '1', 'a new option is chosen');
  // It stands in no list.
  root.innerHTML = '<div><datalist><option selected>1</datalist></div>'; apply(root, [{path: [0, 0, 0], attributes: {selected: false}}]);
  // Many moves and many changes in a long page take work in proportion.
  // A browser itself is slow to take many nodes out beside a selection, so there is none.
  at.removeAllRanges();
  const N = 4000; root.innerHTML = '<p><b>1</b>2</p>'.repeat(N);
  const began = performance.now();
  apply(root, [...Array(N).keys()].map(n => ({path: [n, 1], from: 0, gone: 1, text: '3'})));
  apply(root, [{nodes: [...[...Array(N - 1).keys()].map(n => [N - 1 - n]), 1, 1 - N]}]);
  apply(root, [{nodes: Array(N / 2).fill([1, -1]).flat()}]); is(root.childNodes.length, N / 2, 'pieces are lost');
  root.innerHTML = '<p><b>1</b><i>2</i></p>'.repeat(N); apply(root, [...Array(N).keys()].map(n => ({path: [n], nodes: [[1], 1, -1]})));
  root.innerHTML = `<div><select>${'<option>1</option>'.repeat(N)}</select></div>`; root.querySelector('select').focus();
  apply(root, [...Array(N).keys()].map(n => ({path: [0, 0, n], attributes: {value: '2', selected: n % 2 ? '' : false}})));
  root.innerHTML = '<p>1</p>'.repeat(5 * N); apply(root, [{nodes: [1, 1 - 5 * N]}]);
  const took = performance.now() - began; if (took > 8000) fail('the time is not in proportion', took);
  root.remove();
  return count;
}

/** Checks also as in a browser that has no `moveBefore`. */
export async function checkPatch(of) {
  const count = await check(of), {moveBefore} = Element.prototype;
  if (moveBefore) { delete Element.prototype.moveBefore; try { await check(of); } finally { Element.prototype.moveBefore = moveBefore; } }
  return count;
}
