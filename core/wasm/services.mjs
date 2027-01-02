// Gives the programs of a page the services of a host such as `cosmic machine --page`, as Unix sockets in /dev/machine/host:
//
//   const {services} = await (await fetch('/services')).json();
//   offerServices(host, services);   // a `Host` of host.mjs, before it runs, and again after its `resume`, as the names may be others by then
//
// `/dev/machine/host/NAME` is the service NAME, which speaks 9P2000.L. A program in the page mounts it. Each connection is a new one at the other end.

/** How often a connection looks whether it has sent what was written. */
const LOOK_MS = 10;

/** Puts the services `names`, which the host has at `base`, into /dev/machine/host of `host`. */
export function offerServices(host, names, base = '/services/') {
  host.schemes.service = (url, stream) => {
    const socket = new WebSocket(new URL(base + url.replace(/^\w+:/, '').replace(/\?.*$/, ''), location.href).href.replace(/^http/, 'ws'));
    socket.binaryType = 'arraybuffer';
    socket.onopen = () => stream.opened();
    socket.onmessage = ({data}) => { if (data.byteLength) stream.push(new Uint8Array(data)); };
    // A service that ends its connection is gone for all that was asked.
    socket.onclose = () => stream.fail('the connection failed');
    return {
      write(bytes) {
        const idle = socket.bufferedAmount === 0;
        socket.send(bytes);
        // Tells a program that waits for it when it is gone, of which a WebSocket has no event.
        const look = () => { if (socket.bufferedAmount > 0 && socket.readyState === WebSocket.OPEN) setTimeout(look, LOOK_MS); else host.shared.changed(); };
        if (idle) look();
      },
      close: () => socket.close(),
      unsent: () => socket.bufferedAmount,
    };
  };
  for (const [path, {url}] of [...host.nodes]) if (/^service:/.test(url)) host.nodes.delete(path);
  for (const name of names) host.offer_socket(`/dev/machine/host/${name}`, `service:${encodeURIComponent(name)}`);
}
