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
- names are cosmic's own. bytes ([`Codec.Bytes`]) are a `Uint8Array`, and where
  cosmic takes bytes or text, a page may give either.
- a [`Failure`] is thrown as a `CosmicError` with its `kind`; a mistake of the caller
  too, with the kind `raised`.
- an object such as a key or a database stays in cosmic. `using`, or the garbage
  collector, lets it go. the end of a `using` closes it, or gives up (`abort`) a
  file or archive that was not closed.
- a function of the page may be given where cosmic takes one, and may itself call
  cosmic. it cannot be async. what it throws comes out of the call as it was.
- what a `for` of Teal walks is an iterator: `for (const m of pattern.find_all(text))`.
- text that is not UTF-8 is an error, such as a line of [`Stream.lines`] with other bytes.
- one call carries 256 MiB at most.
- an integer past 2^53 is an error, never a rounded number. a moment of `Time` is a
  bigint, and a page may give a bigint for any integer.
- a position in a text counts bytes of UTF-8, from 1, as in Teal.
- options and objects of JSON are written-out objects: a `Map`, a `Date` or another
  class is refused.
- in a field or a list, the types say `Uint8Array` for bytes and `number` for an
  integer; text and a bigint work there too.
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
  connection. [`js/core.js`] puts a call on the stream `js:` and resumes the program
  once, and the answer is there when that returns.

[`Codec.Bytes`]: ../cosmic/codec.tl
[`Failure`]: ../cosmic/failure.tl
[`js.yml`]: ../.github/workflows/js.yml
[`js/answer.tl`]: answer.tl
[`js/core.js`]: core.js
[`js/glue.tl`]: glue.tl
[`js/page.tl`]: page.tl
[`js/publish.tl`]: publish.tl
[`js/types.tl`]: types.tl
[`Stream.lines`]: ../cosmic/stream.tl
