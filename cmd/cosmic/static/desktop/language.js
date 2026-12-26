// What `cosmic lsp` says of a file in an editor as the person types: each place that a build would refuse, and why. One server runs for
// each project, from the first key in one of its files until a while after its last editor closed.
import {classed as el} from './dom.js';
import {Hints, part} from './hints.js';
const HERE = '/home/tab/', QUIET_MS = 250, LEFT_MS = 60_000, LOOK_MS = 10_000, STARTS = 3, encoder = new TextEncoder(), decoder = new TextDecoder();
const address = path => 'file://' + path.split('/').map(encodeURIComponent).join('/');

/** One `cosmic lsp`, below the folder `root`, by `start(words, {out, env})`. */
class Server {
  constructor(start, root, note) {
    // By their addresses, the open files: each the `node` of its editor, and `says`, which takes its problems.
    this.files = new Map(); this.held = new Uint8Array(); this.asked = new Map(); this.count = 1; this.note = note; this.began = performance.now();
    this.program = start(['lsp', '--stdio'], {env: {PWD: (HERE + root).replace(/\/$/, '')}, out: (bytes, fd) => { if (fd !== 2) this.take(bytes); }});
    this.program.done.then(() => { this.over = true; this.lived = performance.now() - this.began > LEFT_MS; for (const answer of this.asked.values()) answer(null); });
    this.send({id: 1, method: 'initialize', params: {rootUri: address((HERE + root).replace(/\/$/, '')), capabilities: {}}});
    this.send({method: 'initialized', params: {}});
  }
  send(message) {
    const body = encoder.encode(JSON.stringify({jsonrpc: '2.0', ...message}));
    this.program.input(encoder.encode(`Content-Length: ${body.length}\r\n\r\n`)); this.program.input(body);
  }
  /** Asks it, and gives its answer, or null where it has none. */
  ask(method, params) { return new Promise(done => { if (this.over) return done(null); this.asked.set(++this.count, done); this.send({id: this.count, method, params}); }); }
  take(bytes) {
    const all = new Uint8Array(this.held.length + bytes.length);
    all.set(this.held); all.set(bytes, this.held.length); this.held = all;
    for (;;) {
      const head = /^Content-Length: (\d+)\r\n(?:[^\r\n]+\r\n)*\r\n/.exec(decoder.decode(this.held.subarray(0, 512)));
      if (!head || this.held.length < head[0].length + Number(head[1])) return;
      const end = head[0].length + Number(head[1]), {id, method, params, result} = JSON.parse(decoder.decode(this.held.subarray(head[0].length, end)));
      this.held = this.held.slice(end);
      if (method === 'window/showMessage') this.note(params.message);
      else if (method === 'textDocument/publishDiagnostics') this.files.get(params.uri)?.says(params.diagnostics);
      else if (this.asked.has(id)) { const answer = this.asked.get(id); this.asked.delete(id); answer(result ?? null); }
    }
  }
  /** Tells it of the file at `uri`: that it is `didOpen`, `didChange`, `didSave` or `didClose`. */
  tell(what, uri, more = {}, beside = {}) { this.send({method: 'textDocument/' + what, params: {textDocument: {uri, ...more}, ...beside}}); }
}

/** The servers of the desktop. `start` runs a program, `names()` gives the names of all files, and `page(markdown)` the nodes that show a text, and
 *  `note(text)` tells the person of something. */
export class Language {
  constructor(start, names, page, note) { Object.assign(this, {start, names, page, note, servers: new Map(), starts: new Map()}); }
  /** The folder of the project that `path` is in: the nearest that git keeps, or the first of its name, or none. */
  root(path) {
    const names = this.names();
    for (let at = path.lastIndexOf('/'); at > 0; at = path.lastIndexOf('/', at - 1)) if (names.some(name => name.startsWith(path.slice(0, at) + '/.git/'))) return path.slice(0, at);
    return path.includes('/') ? path.slice(0, path.indexOf('/')) : '';
  }
  server(root) {
    const was = this.servers.get(root), starts = was?.lived ? 0 : this.starts.get(root) ?? 0;
    if (was && !was.over) return was;
    // One that ends by itself again and again has a fault that another start does not mend.
    if (starts >= STARTS) return null;
    this.starts.set(root, starts + 1);
    const made = new Server(this.start, root, this.note);
    this.servers.set(root, made); this.looks();
    return made;
  }
  /** Has the servers let go of the editors that are no longer there, and ends a server that has had none for a while. */
  looks() {
    this.timer ??= setInterval(() => {
      for (const [root, server] of this.servers) {
        for (const [uri, {node, says}] of server.files) if (!node.isConnected) { says([]); server.files.delete(uri); if (!server.over) server.tell('didClose', uri); }
        if (server.files.size) server.empty = undefined; else server.empty ??= performance.now();
        if (server.over || (!server.files.size && performance.now() - server.empty > LEFT_MS)) { this.servers.delete(root); if (!server.over || server.lived) this.starts.delete(root); if (!server.over) server.program.kill(); }
      }
      if (!this.servers.size) { clearInterval(this.timer); this.timer = undefined; }
    }, LOOK_MS);
  }
  /** A file that another wrote may change what is told of those that are open. */
  touched(path) {
    if (!/\.(tl|tmpl)$/.test(path)) return;
    for (const [root, server] of this.servers) {
      if (server.over || !(root === '' || path.startsWith(root + '/'))) continue;
      server.changes ??= new Set(); server.changes.add(address(HERE + path));
      clearTimeout(server.tells);
      server.tells = setTimeout(() => { const changes = [...server.changes].map(uri => ({uri, type: 2})); server.changes = null; server.send({method: 'workspace/didChangeWatchedFiles', params: {changes}}); }, QUIET_MS);
    }
  }
  /** Follows what is typed in `editor`, of [`editor`], from now on: `input` and `pointermove` take what happens there, and `tell` says that its text is
   *  another. Each is told the path of the file that it shows. */
  follow(editor) {
    const {node, text} = editor, shows = problems(editor), file = {node, says: found => shows(found, told)};
    let path, uri, server = null, told, version = 0, waits;
    const mine = () => server && !server.over && server.files.get(uri) === file;
    const tell = typed => {
      const now = text.value;
      if (!mine()) {
        const root = this.root(path), held = this.servers.get(root)?.files.get(uri);
        // Of the editors of one file, the server knows the one that the person types in.
        if (!typed && held?.node.isConnected) return;
        server = this.server(root);
        if (!server) return shows([], now);
        const anew = server.files.has(uri);
        held?.says([]);
        server.files.set(uri, file); told = now;
        // Another editor of the same file had it until now.
        if (anew) server.tell('didClose', uri);
        server.tell('didOpen', uri, {languageId: 'teal', version: ++version, text: now});
      } else if (now !== told) { told = now; server.tell('didChange', uri, {version: ++version}, {contentChanges: [{text: now}]}); }
    };
    const hints = new Hints(editor, (what, position) => { clearTimeout(waits); tell(true); return server?.ask('textDocument/' + what, {textDocument: {uri}, position}) ?? Promise.resolve(null); }, this.page);
    /** Whether `cosmic lsp` knows of the file `now`, which the editor shows. */
    const at = now => {
      if (now !== path) {
        clearTimeout(waits); hints.close(); shows([], text.value);
        if (mine()) { server.files.delete(uri); server.tell('didClose', uri); }
        path = now; uri = address(HERE + path);
      }
      return /\.tl$/.test(path) && !path.startsWith('.');
    };
    const later = typed => { clearTimeout(waits); waits = setTimeout(tell, QUIET_MS, typed); };
    return {tell(path) { if (at(path)) later(); }, input(path, event) { if (at(path)) { later(true); hints.typed(event); } }, pointermove(path, event) { if (at(path)) hints.points(event); }};
  }
}

/** The problems of all editors are one highlight of the page. */
const wrong = self.Highlight && new Highlight();
if (wrong) CSS.highlights.set('wrong', wrong);

/** Shows the problems of an editor's text in place and in a list below. It gives what takes them: `(found, now)`, where `now` is the text that they are
 *  of. */
function problems({node, text, colors, reveal}) {
  const list = node.appendChild(el('div', 'problems'));
  let marks = [], last = [], of = null;
  const paint = () => {
    if (!wrong || (last.length && of !== text.value)) return;
    for (const mark of marks) wrong.delete(mark);
    marks = last.flatMap(({range: {start, end}}) => {
      const mark = new Range(), from = part(colors.nodes[start.line], start.character, start.character), to = part(colors.nodes[end.line], end.character, end.character);
      if (!from || !to) return [];
      mark.setStart(from.startContainer, from.startOffset); mark.setEnd(to.startContainer, to.startOffset); wrong.add(mark);
      return [mark];
    });
  };
  colors.colored = paint;
  return (found, now) => {
    last = found; of = now;
    list.replaceChildren(...found.map(({range: {start}, message}) => {
      const one = el('button', ''), at = el('span', 'at');
      at.textContent = String(start.line + 1); one.append(at, message.replace(/ \([a-z_]+\): /, ': '));
      one.onclick = () => { const from = text.value.split('\n').slice(0, start.line).reduce((sum, line) => sum + line.length + 1, 0) + start.character; text.focus(); text.setSelectionRange(from, from); reveal(); };
      return one;
    }));
    // The line of the caret stays in view where it was.
    const line = document.activeElement === text && colors.nodes[text.value.slice(0, text.selectionStart).split('\n').length - 1], under = () => line ? line.offsetTop + line.offsetHeight - text.scrollTop - text.clientHeight : 0, was = under();
    node.style.setProperty('--low', list.offsetHeight + 'px');
    if (was <= 0 && under() > 0) text.scrollTop += under();
    paint();
  };
}
