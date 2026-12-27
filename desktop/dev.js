// What desktop/dev.tl adds to the page while a person edits it: a saved file loads the page again, a stylesheet alone takes the old one's place,
// and Teal that does not compile is shown until it does.
const here = new URL(import.meta.url), wait = ms => new Promise(done => setTimeout(done, ms));
let css = here.searchParams.get('css');
const seen = here.searchParams.get('page'), told = document.createElement('pre');
Object.assign(told.style, {position: 'fixed', inset: 'auto 0 0', zIndex: 99999, margin: 0, padding: '12px 16px', maxHeight: '50vh', overflow: 'auto', whiteSpace: 'pre-wrap', font: '13px/1.5 monospace', background: '#3b0d0d', color: '#ffd9d9'});

/** Lays each stylesheet of the page anew. The old one stays until the new one is there, so nothing flashes. */
function styled() {
  for (const old of document.querySelectorAll('link[rel=stylesheet]')) {
    const link = old.cloneNode(), url = new URL(old.href);
    url.searchParams.set('css', css); link.href = url;
    link.onload = () => old.remove(); link.onerror = () => link.remove();
    old.after(link);
  }
}
for (let trouble = ''; ;) {
  try {
    const now = await (await fetch(`/dev/changes?${new URLSearchParams({page: seen, css, trouble: trouble.length})}`)).json();
    if (now.page !== seen) { location.reload(); break; }
    if (now.css !== css) { css = now.css; styled(); }
    trouble = now.trouble; told.textContent = trouble;
    if (trouble) document.body.append(told); else told.remove();
  } catch { await wait(500); }
}
