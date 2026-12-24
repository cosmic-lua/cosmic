// Files dropped on the page, and pictures pasted: each is kept as a file of the tab under a name of its own, then shown.
const FILE_MOST = 24 << 20, SHOWN_MOST = 4;

/** The media type of a picture made of pixels, by its first bytes, or null. SVG is none: it is a page, with scripts. */
export function raster(bytes) {
  const head = String.fromCharCode(...bytes.subarray(0, 12));
  return head.startsWith('\x89PNG\r\n\x1a\n') ? 'image/png' : head.startsWith('\xff\xd8\xff') ? 'image/jpeg' : /^GIF8[79]a/.test(head) ? 'image/gif'
    : /^RIFF[^]{4}WEBP/.test(head) ? 'image/webp' : null;
}

/** A name for a file called `given` that none of `taken` has. The names with a dot first are the programs' own. */
export function free(given, taken) {
  const name = given.normalize('NFC').replace(/[\p{C}\p{Zl}\p{Zp}/\\]+/gu, '-').replace(/^[.\s]+/, '').trim() || 'file';
  const [, stem, end] = /^(.+?)(\.\w{1,8})?$/.exec(name);
  let short = stem;
  // The store takes 200 bytes.
  while (new TextEncoder().encode(short).length > 160) short = [...short].slice(0, -1).join('');
  for (let i = 1; ; i++) { const one = short + (i > 1 ? '-' + i : '') + (end ?? ''); if (!taken.has(one)) return one; }
}

/** Takes what is dropped on the page or pasted. `page` is what the desktop does for it. */
export function dropping(page) {
  let turn = Promise.resolve();
  async function keep(files, terminal) {
    const names = [], pictures = [];
    for (const file of files) {
      try {
        if (file.size > FILE_MOST) throw new Error('a file here holds 24 MB at most');
        const bytes = new Uint8Array(await file.arrayBuffer().catch(() => { throw new Error('it could not be read; a folder is not taken'); }));
        const name = free(file.name, new Set(await page.taken()));
        await page.write(name, bytes);
        names.push(name); if (raster(bytes)) pictures.push(name);
      } catch (error) { page.refused(`${file.name} was not kept: ${error.message}`); }
    }
    if (!names.length) return;
    // Where a line is being written, the names are for it, as in other terminals. Else they are to be seen.
    if (terminal && !terminal.asking && (!terminal.idle || terminal.input.value.trim())) return terminal.name(names);
    if (pictures.length < names.length || pictures.length > SHOWN_MOST) page.files();
    for (const name of pictures.slice(0, SHOWN_MOST)) await page.view(name);
  }
  const take = (files, target) => {
    if (page.ready()) turn = turn.then(() => keep(files, page.terminal(target))).catch(error => page.refused(error.message));
  };
  const drag = on => document.body.classList.toggle('drag', on), holds = event => event.dataTransfer?.types.includes('Files');
  // A file dropped where nothing takes it would lead the browser away from the page.
  addEventListener('dragover', event => { if (holds(event)) { event.preventDefault(); event.dataTransfer.dropEffect = page.ready() ? 'copy' : 'none'; drag(page.ready()); } });
  addEventListener('dragleave', event => { if (!event.relatedTarget) drag(false); });
  addEventListener('drop', event => {
    if (!holds(event)) return;
    event.preventDefault(); drag(false);
    take([...event.dataTransfer.files], event.target);
  });
  addEventListener('paste', event => {
    const files = [...event.clipboardData.files];
    // An office program gives its text as a picture too: a field takes the text.
    if (!files.length || event.target.closest?.('input, textarea') && event.clipboardData.types.includes('text/plain')) return;
    event.preventDefault(); event.stopPropagation();
    take(files, event.target);
  }, true);
}
