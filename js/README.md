# cosmic as JavaScript modules

the standard library for a web page: a page imports a module, and calls it as Teal
does. the code runs in the page, as wasm.

```js
import {Key} from 'https://run.cosmic.as/20261227-0123abcde/key.js';
const key = Key.generate('p256');
const signature = key.sign('message');
```

- the address names the version: the day and commit of a release, as a pin of cosmic
  does. `https://run.cosmic.as/latest` names the newest one there. a release that was not
  the newest when the day's run came has none. what is at a version never
  changes, so a browser keeps it for a year and does not ask again.
- a call answers at once, with no promise. the first import starts cosmic, which
  all modules of one version share.
- a function of [`cosmic.http`], [`cosmic.net`], [`cosmic.tailnet`] or [`cosmic.agent`] gives a promise, as it may
  wait for the network. many may wait at once, and the direct calls go on meanwhile.
- names are cosmic's own. bytes ([`Codec.Bytes`]) are a `Uint8Array`, and where
  cosmic takes bytes or text, a page may give either.
- a [`Failure`] is thrown as a `CosmicError` with its `kind`; a mistake of the caller
  too, with the kind `raised`.
- an object such as a key or a database stays in cosmic. `using`, or the garbage
  collector, lets it go. the end of a `using` closes it, or gives up (`abort`) a
  file or archive that was not closed. one whose functions give promises is for
  `await using`. a node of a tailnet runs until it is closed, whoever holds it.
- a function of the page may be given where cosmic takes one, and may itself call
  cosmic. it may be async where the call that takes it gives a promise. what it throws
  comes out of the call as it was, or as the `cause` of the error where cosmic says what failed by it.
  where no call waits for it, as for `log` of a node, `serve` of [`Net.with_loopback`] or `on` of an
  agent with `stopping`, it is an uncaught error of the page.
- a direct call that has to wait, as for the rest of a response that [`Stream.read_all`]
  is given, throws. the response's own `read` gives a promise.
- one import works in a page or in a worker, each with a cosmic of its own.
- what a `for` of Teal walks is an iterator: `for (const m of pattern.find_all(text))`.
- text that is not UTF-8 is an error, such as a line of [`Stream.lines`] with other bytes.
- one call carries 256 MiB at most.
- an integer past 2^53 is never rounded: within JSON and a row of a database it is a bigint,
  and anywhere else an error. a moment of `Time` is always a bigint, and a page may give a bigint for any integer.
- a position in a text counts bytes of UTF-8, from 1, as in Teal.
- options and objects of JSON are written-out objects: a `Map`, a `Date` or another
  class is refused.
- in a field or a list, the types say `Uint8Array` for bytes and `number` for an
  integer; text and a bigint work there too.
- the network is the browser's: `https` goes by `fetch`, so a server says by CORS which
  pages may read it, and a page reaches no other port or protocol but a WebSocket. what is on a
  tailnet is reached through a node, by the option `dial`.
- a page's own scripts can read the memory of the wasm, and so a secret key in it.
  WebCrypto can hold a key that no script reads: use it where that is enough.

## the whole of cosmic

`cosmic/` at a version is the tool itself, as `cosmic pack --page` writes it: a page
checks and runs Teal, or starts a shell, on files that it holds. it runs in a worker
of the page's own, since a browser starts none from another site:

```js
import {Host, loadProgram} from 'https://run.cosmic.as/20261227-0123abcde/cosmic/host.mjs';
const {module, bytes} = await loadProgram('https://run.cosmic.as/20261227-0123abcde/cosmic');
const files = {'/cosmic.db': bytes, '/work/a.tl': new TextEncoder().encode('print("hello")')};
const args = ['cosmic', '--database', '/cosmic.db', 'a.tl'], decoder = new TextDecoder();
const host = new Host({args, files, env: {PWD: '/work'}, out: (fd, some) => postMessage(decoder.decode(some))});
host.stdin.end();
const status = await host.run(module);
```

`loadProgram` waits for the parts that common commands need, about a seventh of the
program, and loads the others behind them. a command that needs one sooner loads it itself.

## a node of a tailnet

```js
const node = await Tailnet.new({hostname: 'page', ephemeral: true, on_login_url: url => show(url)});
await node.up();
const reply = await Http.get('http://wiki/', {timeout_ns: 30e9, dial: (host, port) => node.dial(host, port)});
```

a control server's key is to be given in `control_key` where cosmic has none for it, as no
page may read it from there.
a node that is not ephemeral keeps its keys in `state`, a directory; the files here are
in memory, so it is a new node when the page is loaded again.

## an agent

```js
const add = {
  name: 'add', snippet: 'Adds', guidelines: [], description: 'Adds a and b.',
  schema: {type: 'object', properties: {a: {type: 'number'}, b: {type: 'number'}}},
  run: async ({a, b}) => ({text: `${a + b}`, is_error: false}),
};
await using agent = await Agent.new({cwd: '/', sign: () => ({'x-api-key': key}), tools: [add]});
agent.on = event => { if (event.kind === 'delta') show(event.text); };
await agent.prompt('what is 2 and 3?');
```

what a tool throws is an error that the model reads, and the turn goes on.
a field of an object that a program may change, such as `on` or `model`, is set as in Teal.
`provider: OpenRouter.provider`, of `agent_openrouter.js`, asks another API. cosmic's own tool, `run`, wants a worker to run its
snippets in, which a page cannot give yet: an agent here has the tools of the page.

## make and test

```sh
bin/zig build boot -Dboot-cores=all
bin/cosmic js/generate.tl          # lays the modules out in js/out
node js/check.mjs                  # holds them to what Node says
bin/cosmic js/generate.tl --left   # what does not cross, and why
```

the workflow [`js.yml`] does the same for the newest release once a day, or by hand, and
[`js/publish.tl`] puts it in the R2 bucket `cosmic-js`, whose address is run.cosmic.as
and whose CORS policy lets every site read it.

## how it works

- [`js/types.tl`] reads the functions and types of the modules from their sources.
- [`js/glue.tl`] writes typed Teal that reads what a function takes and writes what
  it gives. the checker holds it to the library, so a changed signature is never a
  wrong call. [`js/page.tl`] writes the JavaScript, and the types for TypeScript.
- [`js/answer.tl`] is the program: it waits for a call as it would for a
  connection. [`js/core.js`] puts a call on the stream `js:calls` and resumes the program,
  and the answer of a direct call is there when that returns. a call that may wait is a
  task of its own, and the page goes on with the program as what its tasks wait for comes.
- which modules may wait is a list in [`js/types.tl`]: all functions of one do, or none.

[`Codec.Bytes`]: ../cosmic/codec.tl
[`cosmic.agent`]: ../cosmic/agent/init.tl
[`cosmic.http`]: ../cosmic/http/init.tl
[`cosmic.net`]: ../cosmic/net.tl
[`cosmic.tailnet`]: ../cosmic/tailnet/init.tl
[`Failure`]: ../cosmic/failure.tl
[`js.yml`]: ../.github/workflows/js.yml
[`js/answer.tl`]: answer.tl
[`js/core.js`]: core.js
[`js/glue.tl`]: glue.tl
[`js/page.tl`]: page.tl
[`js/publish.tl`]: publish.tl
[`js/types.tl`]: types.tl
[`Net.with_loopback`]: ../cosmic/net.tl
[`Stream.lines`]: ../cosmic/stream.tl
[`Stream.read_all`]: ../cosmic/stream.tl
