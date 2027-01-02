// Runs the program of this page. Its disk, the folder /disk, holds one database that stays in this browser, and no other file of the program does:
//
//   local volume <close> = assert(Volume.open("/disk/disk.db", { exclusive = true }))
//   assert(volume:mount("/home"))
//
// The program then keeps its files below /home. `cosmic pack --page DIR --app` wrote this file once: it is yours to change.
import {Disk} from './disk.mjs';
import {Host, loadProgram} from './host.mjs';
import {fetched} from './worker_http.mjs';

const encoder = new TextEncoder(), early = [];
let host;
onmessage = ({data}) => { if (host) host.stdin.push(encoder.encode(data)); else early.push(data); };

try {
  const {module, bytes, rest} = await loadProgram('.');
  rest.then(() => postMessage({loaded: true}));
  const disk = await Disk.open(`app ${encodeURIComponent(new URL('.', location).pathname)}`, {wait: 5000}), decoders = {1: new TextDecoder(), 2: new TextDecoder()};
  const made = new Host({args: ['app', '--database', '/app.db'], files: {'/app.db': bytes}, env: {HOME: '/home', PWD: '/home', PATH: '/bin', TERM: 'dumb'},
    schemes: {tls: fetched}, workers: crossOriginIsolated, out: (fd, some) => postMessage({text: decoders[fd].decode(some, {stream: true})})});
  made.parents('/home/');
  made.mount('/disk', disk);
  made.stdin.opened();
  host = made;
  for (const text of early) made.stdin.push(encoder.encode(text));
  postMessage({text: `\nthe program ended with ${await made.run(module)}\n`});
} catch (error) { postMessage({text: `\nthe program did not start: ${error.message}\n`}); }
