// The pages of sites, of files and of what an agent drew, each in a frame with an origin of its own (frame.html), and what they ask
// of the desktop: another address, a request of their own site, a stream, a cookie.
import {el} from './dom.js';
import {from64, plain, to64} from './kernel.js';
import {told, variables} from './look.js';
import {named, reached} from './agent.js';
import {VERSION, beside} from './parts.js';
import {finder} from './find.js';
import {imaged} from './picture.js';
import {HOLD_MS} from './views.js';
import {bare} from './terminal.js';
import * as Measure from './measure.js';

const decoder = new TextDecoder(), encoder = new TextEncoder();
/** Waits a little for the service worker of a first visit, by which the page in a frame has its rules. */
const governed = () => !navigator.serviceWorker || !VERSION ? null
  : Promise.race([navigator.serviceWorker.ready, new Promise(done => setTimeout(done, 4000))]);
/** Whether the browser itself connects the page in `frame` to nothing, whatever its scripts do. No content policy covers all: a link may
 *  connect ahead, and so does Chromium where a page is about to go. Since 152 it has rules for that, which `held` in sw.js gives. */
export const holds = () => /Chrom(?:e|ium)\/(\d+)/.exec(navigator.userAgent)?.[1] >= 152;
const walled = frame => holds() && !!frame.contentDocument?.querySelector('meta[name=held]');
/** `url` with no user and password, for a title, which agents read. */
const unsigned = url => url.replace(/^(\w+:\/\/)?[^/?#]*@/, '$1');
/** The most letters of what a script that an agent tries gives back, and of a message to an agent. */
export const SENT_MOST = 1 << 16;
const BODY_MOST = 4 << 20;
/** What one page may have at a time, and up to how many windows a page may open more. */
const DRAWN = 'tab:/drawn', SELECTED_MOST = 4000, STREAMS_MOST = 6, ASKING_MOST = 64, APART_MOST = 8;
/** Whether the page `html` has the colors of the desktop from the start: it uses them, or has no style of its own. */
const wears = html => /var\(--|<c-/.test(html) || !/<style|\sstyle\s*=|stylesheet/i.test(html);
/** How long a script may take that an agent tries in its drawing. */
const TRY_MS = 10_000;
/** The headers that a frame's page asked for, as text. */
const heads = given => Object.fromEntries(Object.entries(given ?? {}).slice(0, 40).map(([name, value]) => [name, String(value).slice(0, 8192)]));
const open_out = url => { window.open(url, '_blank', 'noopener,noreferrer'); };

/** The sites of a desktop. `cosmic`, `kernel`, `tab`, `hosts` and `asker` are its own, `windows` has its windows by their keys,
 *  `shows(key, url, agent, id)` gives a new one, `finds(w)` opens the bar in which the person says what to find, and
 *  `offers(got)` shows the buttons for the words that are selected in a page, or none for null. */
export function sites({cosmic, kernel, tab, hosts, asker, windows, shows, finds, offers}) {
  // Who waits for the bytes of each stream, and how many windows there were.
  const pieces = new Map();
  let count = 0;
  /** Reads `url`, of the tab's own files or of a site of the tailnet or the tunnel, as `init` says: method, headers, body, `from` (the
   *  site whose page asks, or `agent`, which is told by `leads` of another site that it is sent to), `page` (it is to be shown). An address as it was typed may lack the
   *  scheme, which cosmic finds. */
  async function read(url, {method, headers, body, from, page, at} = {}) {
    const bare = !/^(\w+:\/\/|tab:)/.test(url), to = new URL(bare ? 'http://' + url.trim() : url);
    // As the browser reads it, an international name in its ASCII form, but with the port that was typed, also where it is http's own.
    const port = to.port || /^[/\\]*[^/?#\\]*:0*80(?=[/?#\\]|$)/.test(url.trim().replace(/[\t\r\n]/g, '')) ? ':' + (to.port || 80) : '', user = to.username || to.password ? `${to.username}:${to.password}@` : '';
    const href = bare ? user + to.hostname + port + to.pathname + to.search + to.hash : to.href;
    if (to.protocol === 'tab:') { const got = await cosmic('read', {path: decodeURIComponent(to.pathname.slice(1))}); return {status: 200, type: got.type, bytes: new Uint8Array(await got.blob.arrayBuffer()), url}; }
    if (!/^https?:$/.test(to.protocol)) throw new Error('Only http and https sites open here.');
    const got = await cosmic('fetch', {url: href, method: method === undefined ? undefined : String(method), headers, from, page, at, body: body == null ? undefined : to64(body)});
    // The node and the browser must read the address as the same site, or one could pass for another.
    if (new URL(got.url).origin !== got.site) throw new Error('an address that can be read in two ways: ' + got.url);
    return {status: got.status, type: got.type, bytes: from64(got.body), url: got.url, headers: got.headers, cookies: got.cookies, from: got.from, leads: got.leads};
  }
  /** Whether `host` opens here: the tailnet has it, or the WireGuard tunnel or an exit node carries it. */
  const known = async host => await kernel.route(plain(host)) === 'node';
  /** How many streams each site has not begun yet. */
  const beginning = new Map();
  /** A window that shows `url`, or, with `html`, a page that `agent` drew. */
  function browse(url, from, {agent, title, html, id} = {}) {
    const w = shows('site ' + ++count, url, agent, id), past = w.past = [], plain = /^tab:/, is_drawn = html !== undefined;
    let drawn = html, settled = Promise.resolve();
    const tools = el('div', null, {className: 'tools'}), back = el('button', '←', {ariaLabel: 'Back'}), again = el('button', '↻', {ariaLabel: 'Load again'});
    const where = el('input', null, {ariaLabel: 'Address', spellcheck: false, autocapitalize: 'off'}), keep = el('button', 'Keep');
    tools.append(back, again, where, keep);
    let frame, now, turn = 0, holds_on;
    // The page and, below it, the one before, which is only seen, until the page is painted: the window is never blank between them.
    const frames = el('div', null, {className: 'frames'});
    const appears = () => { clearTimeout(holds_on); holds_on = undefined; frame.classList.remove('unseen'); for (const one of [...frames.children]) if (one !== frame) one.remove(); };
    w.kind = () => { const at = now?.url ?? url; return is_drawn && at === DRAWN ? 'drawing' : plain.test(at) ? 'file' : 'site'; };
    w.site = () => { const at = now?.url ?? url; return plain.test(at) ? '' : URL.canParse(at) ? new URL(at).origin : at; };
    w.says = async () => { await settled; return {type: now?.type ?? '', body: to64(now?.bytes ?? new Uint8Array())}; };
    // What the page has to say, where an agent wrote it: see `tool` in frame.html.
    let port_now = null, measured = null;
    w.problems = [];
    w.dressed = () => { if (w.tools) port_now?.postMessage({look: variables()}); };
    // A frame looks in its page itself. Another page in it gets no words that the person typed for the one before.
    let finds_in = null;
    w.framed = true;
    w.finds = says => {
      if (w.tools && w.runs_it === false) return null;
      const sent = find => port_now?.postMessage({find});
      finds_in = says;
      return {look: text => sent({text}), go: step => sent({step}), drop: () => { finds_in = null; sent({}); }};
    };
    /** What is wrong with the drawing: what its scripts raised, and what does not fit. */
    w.check = async () => {
      await settled;
      const size = await new Promise(done => { measured = done; const late = Date.now() + 2500, ask = () => { if (port_now) port_now.postMessage({measure: true}); else if (Date.now() < late) setTimeout(ask, 30); }; ask(); setTimeout(() => done(null), 2500); });
      measured = null;
      const out = [...w.problems];
      if (!size) out.push('the page did not finish in 2.5 s'); else if (size[0] > size[2] + 2 || size[1] > size[3] + 2) out.push(`the page is ${size[0]}x${size[1]} and its window shows ${size[2]}x${size[3]} of it: the rest is scrolled to`);
      return out;
    };
    let tried = null, tries = 0;
    /** Runs `js` in the page, and tells what it gives and what the page shows then. */
    w.tries = async js => {
      const got = await sent({js});
      if (got.value?.length > SENT_MOST) throw new Error('the script returned more than 64 KB: return less');
      return {...(got.value === undefined ? {} : {value: String(got.value)}), text: String(got.text).slice(0, SENT_MOST), problems: [...w.problems]};
    };
    /** A picture of the page, which it draws of itself. */
    w.pictured = async () => {
      const {value} = await sent({picture: true}), [, type, body] = /^data:(image\/(?:png|jpeg));base64,([A-Za-z0-9+/=]{1,400000})$/.exec(value) ?? [];
      if (!type) throw new Error('the page gave no picture');
      return {type, body};
    };
    const sent = async what => {
      if (w.runs_it === false) throw new Error('the scripts of this page do not run in this browser');
      if (tried) throw new Error('a script runs in that page already');
      const id = ++tries; let watch;
      try {
        const got = await new Promise((done, fail) => {
          tried = {id, done, fail};
          // It may have gone to a site meanwhile, where nothing of an agent's runs.
          const ask = () => { if (tried?.id !== id) return; if (w.kind() !== 'drawing') fail(new Error('that window shows a site now')); else if (port_now) port_now.postMessage({script: id, ...what}); else setTimeout(ask, 30); };
          settled.then(ask); setTimeout(() => fail(new Error(`the script did not end in ${TRY_MS / 1000} s`)), TRY_MS);
          watch = setInterval(() => { if (!w.node.isConnected) fail(new Error('the window was closed')); }, 200);
        });
        if (got.error !== undefined) throw new Error(String(got.error).slice(0, 2000));
        return got;
      } finally { clearInterval(watch); if (tried?.id === id) tried = null; }
    };
    /** Who asks the person where a page leads to another site. */
    let helper = null, noes = 0;
    const hand = () => helper ??= Object.assign(tab.hand(), {page: w, line: false, from: `the page ${named(w)}`, noes}), rests = () => { helper?.end(); noes = helper?.noes ?? noes; helper = null; };
    w.draws = (title, html) => { w.name = title; drawn = html; go(DRAWN); };
    const go = (...how) => settled = goes(...how);
    async function goes(next, init = {}, going = true) {
      const mine = ++turn, began = performance.now(); rests();
      where.value = next; if (!plain.test(next)) w.title('Loading ' + unsigned(next)); keep.textContent = 'Keep';
      let page;
      if (is_drawn && next === DRAWN) page = {type: 'text/html', bytes: encoder.encode(drawn), url: DRAWN};
      else try {
        page = await read(next, {...init, page: true});
        // An agent, or a page of the desktop's own, goes on to another site only where the person lets it.
        for (let times = 0; page.leads && mine === turn; times++) {
          if (times === 8) throw new Error('too many redirects');
          const to = new URL(page.leads);
          w.title(unsigned(page.url));
          await hand().reach(...reached(to), {about: w.node});
          if (mine === turn) page = await read(to.href, {from: 'agent', page: true});
        }
      } catch (error) { page = {type: 'text/plain', bytes: encoder.encode(error.message), url: next, failed: true}; }
      if (mine !== turn) return;
      // Its components are put in as it is shown: the file keeps their tags.
      let wrong = [];
      if (plain.test(page.url) && /html/.test(page.type) && page.bytes.length < BODY_MOST) {
        const text = page.text = decoder.decode(page.bytes);
        if (/<c-/i.test(text)) { try { const {html, problems} = await cosmic('components', {html: text}); page.bytes = encoder.encode(html); wrong = problems; } catch (error) { wrong = [`its components: ${error.message}`]; } }
        if (mine !== turn) return;
      }
      const site = !page.failed && URL.canParse(page.url) && /^https?:$/.test(new URL(page.url).protocol) ? new URL(page.url).origin : null;
      const wired = site === null && !page.failed && /html/.test(page.type);
      // From here on nothing waits until the frame is another: the page before never acts as this one.
      if (wired) await governed();
      if (mine !== turn) return;
      if (!going) past.pop();
      past.push({url: page.url, from: page.from ?? init.from});
      now?.over.abort();
      const was = w.site(); page.over = new AbortController(); now = page; port_now = null; tried?.fail(new Error('the page changed before the script ended'));
      where.value = page.url === DRAWN ? '' : page.url; tools.hidden = w.kind() === 'drawing'; w.title(w.kind() === 'drawing' ? w.name : unsigned(page.url));
      // No allow-same-origin: the page gets an origin that is no one's, not this one, which holds the keys.
      const fresh = el('iframe', null, {title: page.url, referrerPolicy: 'no-referrer'});
      // One of an agent's lies in a frame that takes its connections from it: see `hold` there.
      w.tools = wired; w.runs_it = null;
      if (wired) fresh.src = beside('frame.html?held'); else { fresh.setAttribute('sandbox', 'allow-scripts allow-forms'); fresh.src = beside('frame.html'); }
      // The streams of the page, by its own number: `{stream}` with the node's, once it has begun.
      const opened = new Map(), heard = new Set();
      let asking = 0, leaving = false;
      const laid = performance.now();
      fresh.over = () => { for (const {stream} of opened.values()) if (stream !== undefined) { pieces.delete(stream); cosmic('unstream', {stream}).catch(() => {}); } opened.clear(); };
      fresh.onload = () => {
        fresh.onload = null;
        const {port1: port, port2} = new MessageChannel();
        port.onmessage = async ({data}) => {
          if (fresh !== frame) return;
          // Each is said once: a page that found its way to the port says no more by it.
          if ((data.ready || data.still) && heard.has(data.ready ? 'ready' : 'still')) return;
          if (data.ready || data.still) heard.add(data.ready ? 'ready' : 'still');
          if (data.painted) return appears();
          // A yes is for this text alone: the window may show another page next.
          if (data.ready) w.runs_it = walled(fresh) || w.let_run === new TextDecoder().decode(page.bytes);
          if (data.ready) { Measure.event('page', w.kind(), performance.now() - began, {bytes: page.bytes.length, framed: performance.now() - laid, ok: !page.failed}); port_now = port; w.problems = [...wrong]; port.postMessage({draw: {url: page.url, tools: wired, stands: wired && !w.runs_it, look: wired ? {variables: variables(), dress: w.kind() === 'drawing' || wears(page.text ?? new TextDecoder().decode(page.bytes))} : null, type: page.type, bytes: page.bytes, cookies: page.cookies, finder: String(finder), pictures: String(imaged)}}); finds_in?.({other: true}); }
          // A page that takes the keyboard by this has it already.
          // What the page says is selected: its own word for it, so no button runs that.
          else if (data.selected) { const {words, x, y} = data.selected, box = fresh.getBoundingClientRect(), raw = String(words).slice(0, SELECTED_MOST), scale = box.width / fresh.offsetWidth; if (document.activeElement === fresh && w.node.classList.contains('front')) offers(raw.trim() ? {words: bare(raw), raw, w, framed: true, from: `in window ${w.id}, ${JSON.stringify(w.name ?? w.heading())}`, at: {right: box.left + Math.min(Math.max(0, Number(x) * scale || 0), box.width), bottom: box.top + Math.min(Math.max(0, Number(y) * scale || 0), box.height)}} : null); }
          else if (data.finds) { if (document.activeElement === fresh && w.node.classList.contains('front')) finds(w); }
          else if (data.found) finds_in?.({count: Number(data.found.count) || 0, now: Number(data.found.now) || 0, more: data.found.more === true});
          else if (data.problem) { if (wired && w.problems.length < 20) w.problems.push(String(data.problem).slice(0, 500)); }
          else if (data.script) { if (tried?.id === data.script) tried.done(data); }
          else if (data.still && !w.runs_it) {
            if (w.problems.length < 20) w.problems.push('its scripts do not run: this browser cannot stop them from sending what they read to other hosts, so draw what stands still');
            const anyway = el('button', 'Run them anyway'), note = el('p', 'This browser cannot stop the scripts of a page from sending what they read to other hosts, so they are off. Chrome can, from version 152; if this is Chrome, load the desktop again. ', {className: 'soft still'});
            anyway.onclick = event => { if (event.isTrusted) { w.let_run = new TextDecoder().decode(page.bytes); again.onclick(); } };
            note.append(anyway); w.body.append(note);
          }
          else if (data.measured) measured?.(data.measured.map(Number));
          else if (data.title && w.kind() !== 'drawing') w.title(String(data.title).slice(0, 200));
          else if (data.go) {
            // The frame's page wrote this, whatever it says. A form goes to its own site alone.
            if (!URL.canParse(data.go)) return;
            const to = new URL(data.go), form = data.method === 'POST';
            if (!/^https?:$/.test(to.protocol)) return w.title('Not opened: ' + to.href);
            if (form) {
              if (to.origin !== site) return w.title('A form to another site was not sent: ' + to.origin);
              if (!(data.body?.length <= BODY_MOST)) return w.title('The form is too big.');
              return go(to.href, {method: 'POST', headers: {'content-type': String(data.type)}, body: data.body, from: site});
            }
            // A file's page, which a program or an agent may have written, goes nowhere by itself.
            if (site === null && !(await hosts.has(...reached(to)) && await known(to.hostname))) {
              if (leaving) return;
              leaving = true;
              const text = `Go to ${to.href.slice(0, 1000)} ?`, why = `The page ${named(w)} wants to leave for it.`;
              const yes = await (w.agent ? w.agent.leave(text, why, w.node, {to}) : asker.ask(text, why, {about: w.node}));
              // A page that was told no is not heard again.
              leaving = yes === false;
              if (!yes) return;
            }
            if (fresh !== frame) return;
            // A site that the node does not reach is the browser's to open, in a tab that knows nothing of this one.
            if (to.origin !== site && !await known(to.hostname)) return void open_out(to.href);
            if (data.apart) { if ([...windows.values()].filter(one => one.key.startsWith('site ')).length < APART_MOST) browse(to.href, site ?? 'agent'); } else go(to.href, {from: site ?? 'agent'});
          } else if (data.at) {
            if (URL.canParse(data.at) && new URL(data.at).origin === site) { where.value = data.at; past.at(-1).url = data.at; }
          } else if (data.cookie) {
            if (site !== null) cosmic('cookie', {url: page.url, line: String(data.cookie).slice(0, 4096)}).catch(() => {});
          } else if (data.stream) {
            const id = Number(data.stream), end = () => { opened.delete(id); port.postMessage({stream: id, end: true}); };
            if (opened.has(id)) return;
            if (site === null || opened.size >= STREAMS_MOST || (beginning.get(site) ?? 0) >= STREAMS_MOST) return end();
            // One that was given up is still asked for until the site answers, and counts as long.
            const mine = {}; opened.set(id, mine); beginning.set(site, (beginning.get(site) ?? 0) + 1);
            const settled = () => { const left = beginning.get(site) - 1; if (left) beginning.set(site, left); else beginning.delete(site); };
            try {
              const got = await cosmic('stream', {url: String(data.url), headers: heads(data.headers), from: site}).finally(settled);
              if (fresh !== frame || opened.get(id) !== mine) return void cosmic('unstream', {stream: got.stream}).catch(() => {});
              mine.stream = got.stream;
              port.postMessage({stream: id, begun: {status: got.status, type: got.type}});
              pieces.set(got.stream, bytes => bytes ? port.postMessage({stream: id, bytes}) : end());
            } catch { if (opened.get(id) === mine) end(); }
          } else if (data.stop) {
            const id = Number(data.stop), stream = opened.get(id)?.stream;
            opened.delete(id);
            if (stream !== undefined) { pieces.delete(stream); cosmic('unstream', {stream}).catch(() => {}); }
          } else if (data.id) {
            try {
              if (site === null || new URL(data.url).origin !== site || (data.body?.length ?? 0) > BODY_MOST || asking >= ASKING_MOST) throw null;
              asking++;
              const got = await read(String(data.url), {method: String(data.method ?? 'GET'), headers: heads(data.headers), body: data.body, from: site, at: past.at(-1).url}).finally(() => { asking--; });
              port.postMessage({id: data.id, ...got});
            } catch { port.postMessage({id: data.id, error: 'not reached'}); }
          }
        };
        fresh.contentWindow.postMessage('open', '*', [port2]);
      };
      w.body.querySelector('.still')?.remove(); frame?.over(); frame = fresh; port_now = null;
      // Nothing of one site stands under the address of another.
      if (was !== w.site()) frames.replaceChildren();
      for (const one of [...frames.children]) if (one.classList.contains('unseen')) one.remove(); else one.inert = true;
      fresh.className = 'unseen'; frames.append(fresh); holds_on ??= setTimeout(appears, HOLD_MS);
    }
    back.onclick = () => { if (past.length > 1) { past.pop(); const {url: to, from} = past.at(-1); go(to, {from}, false); } };
    again.onclick = () => { rests(); noes = 0; go(past.at(-1)?.url ?? where.value, {from: past.at(-1)?.from}, false); };
    where.onkeydown = event => { if (event.key === 'Enter') { rests(); noes = 0; go(where.value); } };
    keep.onclick = async () => {
      if (!now) return;
      const to = new URL(now.url), leaf = (to.hostname.split('.')[0] + to.pathname).replace(/\/$/, '').replace(/[^\w.\-]+/g, '-');
      const end = /html/.test(now.type) && !/\.html?$/.test(leaf) ? '.html' : /^text\/plain/.test(now.type) && !/\.\w+$/.test(leaf) ? '.txt' : '';
      try { await tab.write(leaf + end, now.bytes); keep.textContent = 'Kept'; } catch (error) { w.title(error.message); }
    };
    w.gone = () => { turn++; frame?.over(); rests(); };
    w.body.append(tools, frames);
    if (is_drawn) w.draws(title, html); else go(url, {from});
    return w;
  }

  told.add(() => { for (const w of windows.values()) w.dressed?.(); });
  return {
    browse,
    /** Opens a link of a file: a site of the tailnet in a window, and any other in a tab of the browser. */
    async browse_out(to) { if (await known(new URL(to).hostname).catch(() => false)) browse(to, 'agent'); else open_out(to); },
    /** Hands the bytes `body` of `stream` to the page that asked for it, or tells it that there are no more. */
    piece(stream, body) { const take = pieces.get(stream); if (body === undefined) pieces.delete(stream); take?.(body === undefined ? null : from64(body)); },
  };
}
