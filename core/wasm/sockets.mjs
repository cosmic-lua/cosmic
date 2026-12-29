// Gives the programs of a page the sockets of a host such as `cosmic machine --page`, as Unix sockets in /run:
//
//   const {sockets} = await (await fetch('/sockets')).json();
//   offerSockets(host, sockets);   // a `Host` of host.mjs, before it runs, and again after its `resume`, as the names may be others by then
//
// `/run/NAME.sock` is the socket NAME. With the socket `computer`, where a `cosmic machine` serves, `/run/computer/PATH` is the Unix socket at /PATH of
// that computer, so a link gives it a name of its own: `ln -s /run/computer/home/ann/build.sock /run/build.sock`. Each connection, and each opening as a
// file, is a new one at the other end. The programs of a `cosmic machine` in the page find them with its option `--socket /run`.

const encoder = new TextEncoder();

/** How long the other end has to take what was written, after its program closed the connection. The page cannot see how much it took. */
const LAST_MS = 60000;
/** How often a connection looks whether it has sent what was written. */
const LOOK_MS = 10;
/** The most bytes of one line's input. */
const INPUT_MOST = 1 << 16;

/** What `url`, `SCHEME:PATH` with a query, names. */
const named = url => decodeURIComponent(url.replace(/^\w+:/, '').replace(/\?.*$/, ''));

const base64 = bytes => {
  let text = '';
  for (let at = 0; at < bytes.length; at += 8192) text += String.fromCharCode(...bytes.subarray(at, at + 8192));
  return btoa(text);
};

/** Puts the sockets `names`, which the host has at `base`, into /run of `host`, and names the folder in the environment of its programs. */
export function offerSockets(host, names, base = '/sockets/') {
  const open = name => {
    const socket = new WebSocket(new URL(base + encodeURIComponent(name), location.href).href.replace(/^http/, 'ws'));
    socket.binaryType = 'arraybuffer';
    return socket;
  };
  /** Ends `stream` with its WebSocket, which has broken off unless the end of its bytes came before. */
  const ends = (socket, stream) => { socket.onclose = () => { if (stream.finished) stream.end(); else stream.fail('the connection failed'); }; };
  /** Sends `messages`, and tells a program that waits for it when they are gone, of which a WebSocket has no event. */
  const sends = (socket, ...messages) => {
    const idle = socket.bufferedAmount === 0;
    for (const message of messages) socket.send(message);
    const look = () => { if (socket.bufferedAmount > 0 && socket.readyState === 1) setTimeout(look, LOOK_MS); else host.shared.changed(); };
    if (idle) look();
  };
  host.schemes.socket = (url, stream) => {
    const socket = open(named(url));
    socket.onopen = () => stream.opened();
    // An empty message is the end of the bytes.
    socket.onmessage = ({data}) => { if (data.byteLength) stream.push(new Uint8Array(data)); else stream.finish(); };
    ends(socket, stream);
    return {write: bytes => sends(socket, bytes), close: () => socket.close(), unsent: () => socket.bufferedAmount};
  };
  // The protocol is that of `cosmic.machine`: a line of JSON for each request and event.
  host.schemes.computer = (url, stream) => {
    const socket = open('computer'), ask = (...all) => sends(socket, ...all.map(what => encoder.encode(JSON.stringify({id: 'socket', ...what}) + '\n')));
    const decoder = new TextDecoder();
    let rest = '';
    socket.onopen = () => { ask({connect: named(url)}); stream.opened(); };
    socket.onmessage = ({data}) => {
      const lines = (rest + decoder.decode(data, {stream: true})).split('\n');
      rest = lines.pop();
      for (const line of lines) {
        const {output, eof, error, exit} = JSON.parse(line);
        if (output) stream.push(Uint8Array.from(atob(output), char => char.charCodeAt(0)));
        // An input that the other end no longer took is no fault of what it said.
        if (error && !stream.finished) stream.fail(error);
        if (eof) stream.finish();
        if (exit !== undefined) { stream.end(); socket.close(); }
      }
    };
    ends(socket, stream);
    return {
      write(bytes) { ask(...Array.from({length: Math.ceil(bytes.length / INPUT_MOST)}, (_, i) => ({input: base64(bytes.subarray(i * INPUT_MOST, (i + 1) * INPUT_MOST))}))); },
      close() {
        if (socket.readyState !== WebSocket.OPEN) return socket.close();
        ask({eof: true});
        setTimeout(() => socket.close(), LAST_MS);
      },
      unsent: () => socket.bufferedAmount,
    };
  };
  for (const [path, {url, paths}] of [...host.nodes]) if (/^(socket|computer):/.test(url ?? paths)) host.nodes.delete(path);
  host.parents('/run/');
  for (const name of names) host.offer_socket(`/run/${name}.sock`, `socket:${encodeURIComponent(name)}`);
  if (names.includes('computer')) host.offer_sockets('/run/computer', 'computer:');
  host.env = {...host.env, COSMIC_SOCKETS: '/run'};
}
