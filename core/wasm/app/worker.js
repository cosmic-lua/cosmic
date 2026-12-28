// Runs the program of this page. What it keeps below /home stays in this browser. `cosmic pack --page DIR --app` wrote this file once: it is yours to change.
import {Host, PrivateFiles, loadProgram} from './host.mjs';
import {fetched} from './worker_http.mjs';

// What a browser keeps for a site lies beside whatever could open it, so this key is no secret.
const KEY = new Uint8Array(32), encoder = new TextEncoder(), early = [];
let host;
onmessage = ({data}) => { if (host) host.stdin.push(encoder.encode(data)); else early.push(data); };

try {
  const {module, bytes, rest} = await loadProgram('.');
  rest.then(() => postMessage({loaded: true}));
  const files = await PrivateFiles.open(`app ${encodeURIComponent(new URL('.', location).pathname)}`, {key: KEY, module, wait: 5000}), decoders = {1: new TextDecoder(), 2: new TextDecoder()};
  const made = new Host({args: ['app', '--database', '/app.db'], files: {'/app.db': bytes}, env: {HOME: '/home', PWD: '/home', PATH: '/bin', TERM: 'dumb'},
    schemes: {tls: fetched}, workers: crossOriginIsolated, out: (fd, some) => postMessage({text: decoders[fd].decode(some, {stream: true})})});
  made.mount('/home', files);
  made.stdin.opened();
  host = made;
  for (const text of early) made.stdin.push(encoder.encode(text));
  postMessage({text: `\nthe program ended with ${await made.run(module)}\n`});
} catch (error) { postMessage({text: `\nthe program did not start: ${error.message}\n`}); }
