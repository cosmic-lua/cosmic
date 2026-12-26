// The tailnet as files, for whatever reads and writes files:
//
//   /net/status                  read: a line of JSON, with this machine's `name` and `address` where it `joined` a tailnet
//   /net/peers/NAME/status       read: a line of JSON for the machine NAME, as `machines` gives it (agent.js)
//   /net/peers/NAME/tcp/PORT     open: connects to that port of it; then read what it says, and write to it
//   /net/listen/PORT             open: listens on that port for the next machine of the tailnet that calls; then read and write as above
//
// The names of ports are not listed, as each opening of one is a connection. An agent connects where the person let it, as by any
// other way (`connect` in kernel.js), and whoever listens asks once for each port. `cosmic tailscale` joins and leaves.
const encoder = new TextEncoder();

/** Answers one opening of the file `rest`, as `peers/neo/tcp/80?rw`, by `hand`, for `program` of `kernel`. */
export function netted(rest, hand, kernel, program, to, on) {
  const fail = error => to({why: error.message}), [, name, kind, port] = /^(?:peers\/([^/]+)\/(tcp|status)|listen|status)(?:\/(\d+))?\?r?w?$/.exec(rest) ?? [];
  // Whoever writes waits until it is on its way.
  const told = (write, close) => on(bytes => { write(bytes); to({done: true}); }, close);
  if (kind === 'tcp') return void kernel.connect('tcp', `${name}:${port}`, program, to, told).catch(fail);
  if (rest.startsWith('listen/')) return void hears(Number(port), hand, kernel, to, on).catch(fail);
  on(() => {}, () => {});
  if (!rest.endsWith('?r')) return fail(new Error('it is only read'));
  const says = async () => {
    const {machines, ...own} = await hand.act('machines');
    if (name) return machines.find(one => one.name === name) ?? Promise.reject(new Error('that machine is not there any more'));
    const {name: called, address} = own.joined ? await kernel.cosmic('status') : {};
    return {...own, ...(called ? {name: called, address} : {})};
  };
  says().then(said => { to({opened: true}); to({bytes: encoder.encode(JSON.stringify(said) + '\n')}); to({end: true}); }, fail);
}

/** Listens on `port`, and has the stream be the connection of the first that calls. It is open before that, so whoever reads waits as for any input,
 *  and what is written waits for the call. */
async function hears(port, hand, kernel, to, on) {
  let over = false, bound = false, called = false, unsent = 0;
  const off = () => { over = true; if (bound && !called) kernel.cosmic('listen', {port, off: true}).catch(() => {}); };
  on(() => {}, off);
  await hand.hears(port);
  if (over) return;
  await kernel.cosmic('listen', {port}); bound = true;
  if (over) return off();
  to({opened: true});
  kernel.tcp({port}, message => { if (message.opened) { called = true; while (unsent) { unsent--; to({done: true}); } } else to(message); },
    (write, close) => on(bytes => { write(bytes); if (called) to({done: true}); else unsent++; }, () => { off(); close(); }), false, 'called');
}
