// Gives the programs of a page the sockets of a host such as `cosmic machine --page`, as Unix sockets in /run:
//
//   const {sockets} = await (await fetch('/sockets')).json();
//   offerSockets(host, sockets);   // a `Host` of host.mjs, before it runs
//
// `/run/NAME.sock` is the socket NAME. With the socket `computer`, where a `cosmic machine` serves, `/run/computer/PATH` is the Unix socket at /PATH of
// that computer, so a link gives it a name of its own: `ln -s /run/computer/home/ann/build.sock /run/build.sock`. Each connection, and each opening as a
// file, is a new one at the other end.

const encoder = new TextEncoder();

/** How long a connection that its program closed may take to give the computer what it was sent. */
const LAST_MS = 5000;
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
  /** Ends `stream` with its WebSocket, which has broken off unless its end was told before. */
  const ends = (socket, stream) => { socket.onclose = ({wasClean}) => { if (wasClean && stream.open) stream.end(); else stream.fail('the connection failed'); }; };
  host.schemes.socket = (url, stream) => {
    const socket = open(named(url));
    socket.onopen = () => stream.opened();
    // An empty message is the end of the bytes.
    socket.onmessage = ({data}) => { if (data.byteLength) stream.push(new Uint8Array(data)); else stream.finish(); };
    ends(socket, stream);
    return {write: bytes => socket.send(bytes), close: () => socket.close(), unsent: () => socket.bufferedAmount};
  };
  // The protocol is that of `cosmic.machine`: a line of JSON for each request and event.
  host.schemes.computer = (url, stream) => {
    const socket = open('computer'), ask = what => socket.send(encoder.encode(JSON.stringify({id: 'socket', ...what}) + '\n'));
    const decoder = new TextDecoder();
    let rest = '';
    socket.onopen = () => { ask({connect: named(url)}); stream.opened(); };
    socket.onmessage = ({data}) => {
      const lines = (rest + decoder.decode(data, {stream: true})).split('\n');
      rest = lines.pop();
      for (const line of lines) {
        const {output, eof, error, exit} = JSON.parse(line);
        if (output) stream.push(Uint8Array.from(atob(output), char => char.charCodeAt(0)));
        if (error) stream.fail(error);
        if (eof) stream.finish();
        if (exit !== undefined) socket.close();
      }
    };
    ends(socket, stream);
    return {
      write(bytes) { for (let at = 0; at < bytes.length; at += INPUT_MOST) ask({input: base64(bytes.subarray(at, at + INPUT_MOST))}); },
      close() {
        if (socket.readyState !== WebSocket.OPEN) return socket.close();
        ask({eof: true});
        setTimeout(() => socket.close(), LAST_MS);
      },
      unsent: () => socket.bufferedAmount,
    };
  };
  for (const name of names) host.offer_socket(`/run/${name}.sock`, `socket:${encodeURIComponent(name)}`);
  if (names.includes('computer')) host.offer_sockets('/run/computer', 'computer:');
  host.env = {...host.env, COSMIC_SOCKETS: '/run'};
}
