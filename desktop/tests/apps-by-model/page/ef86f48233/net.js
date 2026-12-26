// The tailnet as files, for whatever reads and writes files:
//
//   /net/status                  read: a line of JSON, with this machine's `name` and `address` where it `joined` a tailnet
//   /net/peers/NAME/status       read: a line of JSON for the machine NAME, as `machines` gives it (agent.js)
//   /net/peers/NAME/tcp/PORT     open: connects to that port of it; then read what it says, and write to it
//   /net/listen/PORT             open: listens on that port for the next machine of the tailnet that calls; then read and write as above
//
// The names of ports are not listed, as each opening of one is a connection. A program connects where the person let it, as by any
// other way (`connect` in kernel.js), and whoever listens asks once for each port. `cosmic tailscale` joins and leaves.
const encoder = new TextEncoder();

/** Answers one opening of the file `rest`, as `peers/neo/tcp/80?rw`, by `hand`, for `program` of `kernel`. */
export function netted(rest, hand, kernel, program, to, on) {
  const fail = error => to({why: error.message}), [, name, kind, port] = /^(?:peers\/([^/]+)\/(tcp|status)|listen|status)(?:\/(\d+))?\?r?w?$/.exec(rest) ?? [];
  // Whoever writes waits until it is on its way.
  const told = (write, close) => on(bytes => { write(bytes); to({done: true}); }, close);
  if (kind === 'tcp') return void kernel.connect('tcp', `${name}:${port}`, program, to, told, {to: kernel.peers.get(name)}).catch(fail);
  if (rest.startsWith('listen/')) return void hears(Number(port), hand, kernel, to, on).catch(fail);
  on(() => {}, () => {});
  if (!rest.endsWith('?r')) return fail(new Error('it is only read'));
  const says = async () => {
    const {machines, ...own} = await hand.does('machines');
    if (name) return machines.find(one => one.address === kernel.peers.get(name)) ?? Promise.reject(new Error('that machine is not there any more'));
    const {name: called, address} = own.joined ? await kernel.cosmic('status') : {};
    return {...own, ...(called ? {name: called, address} : {})};
  };
  says().then(said => { to({opened: true}); to({bytes: encoder.encode(JSON.stringify(said) + '\n')}); to({end: true}); }, fail);
}

/** Listens on `port`, and has the stream be the connection of the first that calls. It is open before that, so whoever reads waits as for any input,
 *  and what is written waits for the call, as long as the program runs. */
async function hears(port, hand, kernel, to, on) {
  const over = new AbortController(), fail = error => to({why: error.message});
  on(() => {}, () => over.abort());
  await hand.hears(port, over.signal);
  if (over.signal.aborted) return;
  // A listener is a connection that is not there yet, and has its number.
  const {conn} = await kernel.cosmic('listen', {port}), called = kernel.cosmic('called', {conn});
  let turn = called, there = false;
  const ends = () => { kernel.conns.delete(conn); kernel.cosmic('send', {conn}).catch(() => {}); };
  // What was written to one that called goes there first, and a wait for the call ends at once.
  const close = () => { if (there) turn.then(ends, ends); else ends(); };
  if (over.signal.aborted) return void called.catch(() => {}), close();
  kernel.conns.set(conn, (bytes, why) => to(bytes ? {bytes} : why ? {why} : {end: true}));
  on(bytes => { turn = turn.then(() => kernel.sends(conn, bytes)).then(() => to({done: true})); turn.catch(fail); }, close);
  called.then(() => { there = true; }, error => { kernel.conns.delete(conn); fail(error); });
  to({opened: true});
}
