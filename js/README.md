# cosmic as JavaScript modules

A web page can import a module from the standard library and call it as
Teal does. The code runs in the page as wasm.

```js
import {Key} from 'https://run.cosmic.as/20261227-0123abcde/key.js';
const key = Key.generate('p256');
const signature = key.sign('message');
```

- The address names the version: the day and commit of a release, like a
  cosmic pin. `https://run.cosmic.as/latest` names the newest release
  there. A release that was not the newest when the day's run happened
  has no address. A version never changes, so a browser caches it for a
  year and does not ask again.
- A call returns at once, with no promise. The first import starts
  cosmic, which all modules of one version share.
- Functions in [`cosmic.http`], [`cosmic.net`], [`cosmic.tailnet`], and
  [`cosmic.agent`] return a promise because they may wait for the
  network. Many calls can wait at once while direct calls continue.
- Names match cosmic's own. Bytes ([`Codec.Bytes`]) are a `Uint8Array`.
  Where cosmic accepts bytes or text, a page can pass either.
- A [`Failure`] is thrown as a `CosmicError` with its `kind`. A caller
  mistake is also thrown as a `CosmicError`, with the kind `raised`.
- An object such as a key or a database stays in cosmic until `using` or
  the garbage collector releases it. The end of a `using` block closes
  the object, or aborts (`abort`) an unclosed file or archive. Use
  `await using` for an object whose methods return promises. A tailnet
  node runs until closed, regardless of who holds a reference.
- You can pass a page function where cosmic expects a function, and it
  can call cosmic. It can be async when the cosmic call returns a
  promise. Any error it throws comes out of the call directly, or as the
  `cause` of the error when cosmic wraps it. When no call waits for the
  function (such as a node's `log`, `serve` of [`Net.with_loopback`], or
  `on` of an agent with `stopping`), it becomes an uncaught error on the
  page.
- A direct call throws if it has to wait, such as passing a response to
  [`Stream.read_all`]. The response's own `read` returns a promise.
- An import works in a page or a worker, and each gets its own cosmic
  instance.
- Anything a Teal `for` loop walks is an iterator:
  `for (const m of pattern.find_all(text))`.
- Non-UTF-8 text is an error, such as a [`Stream.lines`] line containing
  invalid bytes.
- One call carries at most 256 MiB.
- An integer past 2^53 is never rounded. It becomes a bigint in JSON and
  database rows, and an error anywhere else. A `Time` moment is always a
  bigint, and a page can pass a bigint for any integer.
- A position in text counts UTF-8 bytes starting from 1, as in Teal.
- Options and JSON objects must be plain objects. A `Map`, a `Date`, or
  another class is refused.
- In a field or list, the types say `Uint8Array` for bytes and `number`
  for an integer. Text and bigint values also work there.
- Networking uses the browser. `https` goes through `fetch`, so a server
  controls access with CORS. A page cannot reach any other port or
  protocol except WebSocket. To reach a tailnet host, go through a
  node: pass a function that calls the node's `dial` as the `dial`
  option.
- A page's scripts can read wasm memory, including any secret key stored
  in it. WebCrypto can hold a key that no script can read. Use WebCrypto
  when it is enough.

## the whole of cosmic

`cosmic/` at a version is the tool itself, as `cosmic pack --page`
writes it. A page can check and run Teal, or start a shell, on files it
holds. It runs in the page's own worker, because a browser does not
start a worker from another site:

```js
import {Host, loadProgram} from 'https://run.cosmic.as/20261227-0123abcde/cosmic/host.mjs';
const {module, bytes} = await loadProgram('https://run.cosmic.as/20261227-0123abcde/cosmic');
const files = {'/cosmic.db': bytes, '/work/a.tl': new TextEncoder().encode('print("hello")')};
const args = ['cosmic', '--database', '/cosmic.db', 'a.tl'], decoder = new TextDecoder();
const host = new Host({args, files, env: {PWD: '/work'}, out: (fd, some) => postMessage(decoder.decode(some))});
host.stdin.end();
const status = await host.run(module);
```

`loadProgram` waits for the parts that common commands need, about a
seventh of the program, and loads the others after them. A command that
needs a part sooner loads it itself.

## show what a program sends

`patch.js` at a version is the script of [`cosmic.html.patch`]. It makes
the changes that a program of that version finds between two pages, and
keeps what a person has open, selected or typed:

```js
import {apply} from 'https://run.cosmic.as/20261227-0123abcde/patch.js';
worker.onmessage = ({data}) => apply(document.querySelector('main'), JSON.parse(data));
```

## a node of a tailnet

```js
const node = await Tailnet.new({hostname: 'page', ephemeral: true, on_login_url: url => show(url)});
await node.up();
const reply = await Http.get('http://wiki/', {timeout_ns: 30e9, dial: (host, port) => node.dial(host, port)});
```

If cosmic has no key for a control server, pass it in `control_key`,
because a page cannot read it from the control server. A node that is
not ephemeral keeps its keys in the `state` directory. Files here are in
memory, so reloading the page creates a new node.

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

The model reads any error that a tool raises, and the turn continues.
Set a mutable object field, such as `on` or `model`, as in Teal.
`provider: OpenRouter.provider` from `agent_openrouter.js` calls another
API. cosmic's own `run` tool needs a worker to run its snippets, which a
page cannot provide yet. An agent here has the tools of the page.

## make and test

```sh
bin/zig build boot -Dboot-cores=all
bin/cosmic js/generate.tl          # lays the modules out in js/out
node js/check.mjs                  # holds them to what Node says
bin/cosmic js/generate.tl --left   # what does not cross, and why
```

The workflow [`js.yml`] does the same for the newest release once a day
or on a manual run. [`js/publish.tl`] uploads the output to the R2
bucket `cosmic-js` at run.cosmic.as, where the CORS policy lets every
site read it.

## how it works

- [`js/types.tl`] reads the functions and types of the modules from
  their sources.
- [`js/glue.tl`] writes typed Teal that reads what a function takes and
  writes what it returns. The checker holds it to the library, so a
  changed signature never becomes a wrong call. [`js/page.tl`] writes
  the JavaScript and the TypeScript types.
- [`js/answer.tl`] is the program. It waits for a call as it would for a
  connection. [`js/core.js`] puts a call on the stream `js:calls` and
  resumes the program. For a direct call, the result is ready when
  resuming returns. A call that may wait runs as its own task, and the
  page resumes the program when what its tasks wait for arrives.
- [`js/types.tl`] lists which modules may wait. Either all functions of
  a module may wait, or none may.

[`Codec.Bytes`]: ../cosmic/codec.tl
[`cosmic.agent`]: ../cosmic/agent/init.tl
[`cosmic.html.patch`]: ../cosmic/html/patch.tl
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
