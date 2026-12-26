// The search of the pages to read (cmd/cosmic/pages.tl). names.json says where each name of cosmic is. An address with no page of
// its own, /docs/Csv.decode say, is answered with the list of its kind, and goes on from here to where the name is.
const field = document.getElementById('search'), found = document.getElementById('found'), MOST = 40;
const KIND = {docs: 'library', errors: 'error', guides: 'guide', help: 'command'};
let names;
const known = () => names ??= fetch('/names.json').then(got => { if (!got.ok) throw new Error(`the names did not load (${got.status})`); return got.json(); }).catch(error => { names = undefined; throw error; });
/** The names that hold each word of `words`, those that begin with it first, and the shorter ones before the longer. */
function like(all, words) {
  const asked = words.toLowerCase().split(/\s+/).filter(Boolean);
  if (!asked.length) return [];
  const near = name => name === asked[0] ? 0 : name.split('.').some(part => part.startsWith(asked[0])) ? 1 : 2;
  return Object.keys(all).map(name => [name, name.toLowerCase()]).filter(([, low]) => asked.every(word => low.includes(word)))
    .map(([name, low]) => [near(low), name.length, name]).sort((a, b) => a[0] - b[0] || a[1] - b[1] || (a[2] < b[2] ? -1 : 1)).map(([, , name]) => name);
}
function show(all, list, none) {
  found.replaceChildren(...list.slice(0, MOST).map(name => {
    const item = document.createElement('li'), link = document.createElement('a'), kind = document.createElement('small');
    link.href = '/' + all[name]; kind.textContent = KIND[all[name].split('/')[0]] ?? ''; link.append(name, kind); link.onclick = () => { found.hidden = true; }; item.append(link); return item;
  }));
  if (none) { const says = document.createElement('p'); says.textContent = none; found.prepend(says); }
  found.hidden = false;
}
async function search() {
  const words = field.value.trim();
  if (!words) { found.hidden = true; return; }
  try {
    const all = await known(), list = like(all, words);
    if (field.value.trim() === words) show(all, list, list.length ? '' : 'No name has this in it.');
  } catch (error) { show({}, [], error.message); }
}
field.hidden = false;
field.addEventListener('input', search);
field.addEventListener('keydown', event => {
  if (event.key === 'Escape') { field.value = ''; found.hidden = true; }
  if (event.key === 'Enter' || event.key === 'ArrowDown') { const first = found.querySelector('a'); if (!found.hidden && first) { event.preventDefault(); if (event.key === 'Enter') first.click(); else first.focus(); } }
});
// The page says its own address; where the browser is at another, that one has none.
const own = new URL(document.querySelector('link[rel=alternate]').href).pathname.replace(/\.md$/, ''), at = location.pathname.replace(/\/$/, '');
if (at !== own && at.replace(/\.html$/, '') !== own) {
  let name = at.slice(at.indexOf('/', 1) + 1);
  try { name = decodeURIComponent(name); } catch { /* It is shown as it stands. */ }
  known().then(all => {
    const there = [name, name.replace(/\.html$/, '')].find(one => Object.hasOwn(all, one));
    if (there) return location.replace('/' + all[there]);
    document.querySelector('main').prepend(found); found.className = 'lost';
    // Cloudflare leads a name with a sign in it to that name as a file.
    name = name.replace(/\.html$/, '');
    const last = name.split(/[.\s-]/).at(-1);
    show(all, [...new Set([...like(all, name), ...like(all, last)])], `Nothing here is called ${name}.`); field.value = name;
  }, error => show({}, [], error.message));
}
