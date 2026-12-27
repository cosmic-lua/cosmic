// What desktop/dev.tl adds to the page while a person edits it: a saved file loads the page again, a stylesheet alone takes the old one's place,
// and Teal that does not compile is shown until it does.
const here = new URL(import.meta.url), wait = ms => new Promise(done => setTimeout(done, ms));
let css = here.searchParams.get('css');
const seen = here.searchParams.get('page'), told = document.createElement('pre');
Object.assign(told.style, {position: 'fixed', inset: 'auto 0 0', zIndex: 99999, margin: 0, padding: '12px 16px', maxHeight: '50vh', overflow: 'auto', whiteSpace: 'pre-wrap', font: '13px/1.5 monospace', background: '#3b0d0d', color: '#ffd9d9'});

/** Lays each stylesheet of the page anew. The old one stays until the new one is there, so nothing flashes. */
function styled() {
  for (const link of document.querySelectorAll('link[data-coming]')) link.remove();
  for (const old of document.querySelectorAll('link[rel=stylesheet]')) {
    const link = old.cloneNode(), url = new URL(old.href);
    url.searchParams.set('css', css); link.href = url; link.dataset.coming = '';
    link.onload = () => { old.remove(); delete link.dataset.coming; }; link.onerror = () => link.remove();
    old.after(link);
  }
}

// The notes: a box over the desktop, whose words desktop/dev.tl keeps in desktop/notes.jsonl. Its place and what is typed stay through a reload.
const box = document.createElement('form'), grip = document.createElement('div'), text = document.createElement('textarea'), last = document.createElement('div');
const kept = JSON.parse(sessionStorage['dev.note'] ?? '{}');
Object.assign(box.style, {position: 'fixed', zIndex: 99998, width: '300px', background: '#1d1d1d', border: '1px solid #ffde80', borderRadius: '8px', boxShadow: '0 8px 30px #000a', font: '13px/1.4 var(--sans)', color: '#d4d4d4'});
Object.assign(grip.style, {padding: '5px 10px', cursor: 'move', color: '#ffde80', userSelect: 'none', touchAction: 'none'});
Object.assign(text.style, {display: 'block', boxSizing: 'border-box', width: '100%', padding: '6px 10px', border: 0, outline: 0, resize: 'vertical', background: '#111', color: '#fafafa', font: 'inherit'});
Object.assign(last.style, {padding: '5px 10px', color: '#8a8a8a', whiteSpace: 'nowrap', overflow: 'hidden', textOverflow: 'ellipsis'});
grip.textContent = 'Notes'; text.rows = 3; text.placeholder = 'What should change?'; text.setAttribute('aria-label', 'Note'); text.value = kept.text ?? '';
last.textContent = 'Enter saves, Shift-Enter breaks the line'; last.setAttribute('role', 'status');
box.append(grip, text, last);
/** Puts the box at `x` and `y`, inside the window. */
function stands(x, y) {
  kept.x = x; kept.y = y;
  box.style.left = Math.max(0, Math.min(x, innerWidth - 300)) + 'px'; box.style.top = Math.max(0, Math.min(y, innerHeight - 130)) + 'px';
}
const keeps = () => { sessionStorage['dev.note'] = JSON.stringify({...kept, selected, text: text.value, typing: document.activeElement === text}); };
document.body.append(box); stands(kept.x ?? innerWidth - 320, kept.y ?? 40);
if (kept.typing) {
  // The page gives the focus to a window as it starts. Whoever was typing here goes on, until they press elsewhere.
  const back = () => setTimeout(() => text.focus()), over = () => text.removeEventListener('blur', back);
  text.focus(); text.setSelectionRange(text.value.length, text.value.length);
  text.addEventListener('blur', back); addEventListener('pointerdown', over, {capture: true, once: true}); setTimeout(over, 5000);
}
addEventListener('pagehide', keeps); addEventListener('resize', () => stands(kept.x, kept.y));
grip.onpointerdown = event => {
  const x = event.clientX - box.offsetLeft, y = event.clientY - box.offsetTop;
  grip.setPointerCapture(event.pointerId); grip.onpointermove = to => stands(to.clientX - x, to.clientY - y);
  grip.onlostpointercapture = () => { grip.onpointermove = null; };
};
// What is selected in the page, which a press in the box ends.
let selected = kept.selected ?? '';
box.addEventListener('pointerdown', () => { if (!box.contains(document.activeElement)) selected = String(getSelection()).slice(0, 500); }, true);
// What is typed here is not for the desktop, but for the keys that it takes before any field: that of search, and those that a program asked for.
for (const kind of ['keydown', 'keyup', 'paste', 'pointerdown', 'wheel']) box.addEventListener(kind, event => event.stopPropagation());
text.addEventListener('keydown', event => {
  if (event.key !== 'Enter' || event.shiftKey || event.isComposing) return;
  event.preventDefault(); box.requestSubmit();
});
/** The note that is on its way to the server, which a reload waits for. */
let sending = null;
async function send(note) {
  const front = document.querySelector('.window.front');
  last.textContent = 'Saving…';
  try {
    const answer = await fetch('/dev/notes', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({note, at: new Date().toISOString(), selected,
      window: front?.innerText.trim().split('\n')[0] ?? '', address: location.pathname + location.hash, size: `${innerWidth}x${innerHeight}`})});
    if (!answer.ok) throw new Error(await answer.text());
    last.textContent = 'Saved: ' + note; selected = '';
    if (text.value.trim() === note) text.value = '';
  } catch (error) { last.textContent = 'Not saved: ' + error.message; }
}
box.onsubmit = event => {
  event.preventDefault();
  const note = text.value.trim();
  if (note && !sending) sending = send(note).finally(() => { sending = null; });
};

for (let troubles = 0; ;) {
  try {
    const now = await (await fetch(`/dev/changes?${new URLSearchParams({page: seen, css, troubles})}`)).json();
    if (now.page !== seen) { await sending; location.reload(); break; }
    if (now.css !== css) { css = now.css; styled(); }
    troubles = now.troubles; told.textContent = now.trouble;
    if (now.trouble) document.body.append(told); else told.remove();
  } catch { await wait(500); }
}
