--- `cosmic pack [file|-] [-o <out>] [--with launcher] [--without parts] [--arch system] [--rebase] [--refresh datasets] [--page dir [--first modules] [--app]]`:
--- shows what a cosmic binary carries, or writes a copy that carries other parts. The file is this cosmic by default,
--- or any program `cosmic build` wrote. `-` reads the file from standard input, and `-o -` writes the copy to
--- standard output.
---
--- The parts are `launcher` and one core per system: `linux-x86_64`, `linux-aarch64`, `macos-arm64`, and
--- `wasi-wasm32` (which no host runs directly, but is used to write a wasm program).
---
--- With no `-o` and no `--page`, pack prints one line for each part: its name, its state and its size. The states
--- are:
---
--- - `runs`: what starts the program. This is the launcher of a portable program, or the core of a host program.
--- - `carried`: a core the launcher can start.
--- - `kept`: a part a host program keeps, so that `--with launcher` can add the launcher back.
--- - `placeholder`: no core, only a script that says so. A tool booted for its host alone has these.
---
--- With `-o`, pack writes a new file. The input file is never modified.
---
--- - `--without launcher` writes a host program with this system's core (or the core `--arch` names) at the start of
---   the file. The kernel runs it with no shell, PATH or cache. It keeps the launcher and the other cores so the
---   launcher can be added back, and keeps the host core once, raw.
--- - `--with launcher` writes a portable program again from a host program that kept its launcher and cores. When
---   every core stays, the result is the original portable program, byte for byte, and pack says so. If this cosmic
---   compresses the host core to different bytes, the program is still the same (each core decodes to the same
---   digest), and pack reports that the bytes differ.
--- - `--without <system>` drops that system's core and puts a placeholder in its place. The program cannot run on
---   that system, and no later `pack` brings the core back. `--without` takes a comma-separated list.
--- - `--arch <system>` names the core a host program runs. It defaults to the file's own core for a host program, and
---   to this system's core for a portable one. `--without launcher --arch wasi-wasm32` writes a WebAssembly module
---   and keeps no other part.
--- - A host program made with no kept parts (`cosmic build --host`) has no launcher to add back.
---
--- Other changes, which go with those above:
---
--- - `--rebase` writes the file's program with this cosmic's launcher and cores instead of its own, so a program
---   built by another cosmic runs on this one's runtime. With `--without launcher`, it writes a host program using
---   this cosmic's core (or the core `--arch` names) and keeps the rest. Pass `--without` for any cores it does not
---   need to keep.
--- - `--refresh all` (or a list: `cacert`, `onecrl`, `tzdata`) replaces the data the file carries with each dataset's
---   newest release, with no rebuild. Use it to update the CA certificates a binary trusts, the certificates it
---   refuses as revoked, and its time zone database when they go out of date. Each dataset is fetched upstream. To
---   read from a file with no network, pass `--cacert`, `--onecrl` or `--tzdata`.
---
--- The datasets are:
---
--- - `cacert`: Mozilla's CA root store from the newest NSS release's certdata.txt, including the dates after which a
---   root is not trusted for new server certificates. A file may be certdata.txt or a PEM bundle, which names no
---   dates.
--- - `onecrl`: revoked certificates from Mozilla's OneCRL. A fetched copy has its content signature checked, as
---   Firefox does.
--- - `tzdata`: the time zones. A file is PyPI's tzdata sdist, or a zoneinfo directory such as /usr/share/zoneinfo.
---
--- Every row is checked before anything is written. A `cacert` or `onecrl`
--- older than the file's own is refused. Where the versions of two CA bundles
--- have no order, or a file names no version, pack takes the new one and says
--- so. The bill of materials records each release (`cosmic bom list <file>`),
--- a CA bundle that names no version by its digest, with the last version
--- known after a `+`.
---
--- `--page <dir>` writes, in a folder that is made if missing, what a page of
--- the web needs to run the program. The file is a portable program that
--- carries the core for `wasi-wasm32`; `--with launcher` makes one of a host
--- program that keeps its launcher. The files are:
---
--- - `core.wasm`, the core. Programs of one cosmic have the same, so a page
---   loads it once for all.
--- - `program/`, the database it runs, in parts of 256 KiB: `0.wasm` and on,
---   which are no modules but have the type of file that web hosts compress,
---   and `index.json`, which says how they lie and how many a start waits for.
--- - `host.mjs`, the script that runs them in a web worker. Its
---   `loadProgram(url)` loads the core and those parts from the folder's
---   address, and the others behind them, for its `Host`.
--- - `keys.mjs`, whose `Keys` stores a person's API keys in the browser. The
---   program sends `key:HOST` in an authorization header, and the page puts
---   the key for HOST there. The program cannot read the key.
--- - `passkey.mjs`, whose `makePasskey(title)` and `askPasskey()` answer a
---   page with `{id, key}`: 32 bytes that only that passkey gives, as the key
---   of an encrypted [`cosmic.volume`].
--- - `worker_http.mjs`, whose `fetched` takes the program's https
---   to the browser's `fetch`: `new Host({schemes: {tls: fetched}})`. A site
---   answers it as it lets other pages read it (CORS). Its `Incoming` and
---   `lines` read and write the HTTP/1.1 of a connection.
--- - `launcher.bin`, all that lies before the database in the portable
---   program, for a page that gives its visitor the program as a file.
---
--- The first parts hold the main module and what it requires as it loads. `--first <modules>` takes a comma-separated
--- list of extra modules to include with their dependencies, such as modules required inside a function on most runs.
--- A module that is not there yet is loaded when it is required, so the list changes how soon a program runs, not
--- what it does.
---
--- `--app` makes the page an app, which a person can install and which starts without a network. The folder is
--- that of the whole site: put the site's own files there first, and run the command again after each change. It
--- writes:
---
--- - `index.html`, `worker.js`, `app.webmanifest` and `icon.svg`, only where the folder has none
---   (the icon only with the manifest). They are a page
---   that shows what the program writes and gives it the lines that are typed, and they are yours to change. An
---   iPhone takes its icon from a PNG that `<link rel="apple-touch-icon">` names.
--- - `files.json`, the SHA-256 of every file in the folder. It leaves out `launcher.bin`, each name
---   that begins with `.`, and `_headers`, `_redirects`, `_routes.json` and `_worker.js`, which are for a web host.
--- - `offline.js`, a service worker that keeps the files of that list. A page takes it with
---   `navigator.serviceWorker.register('offline.js')`, and `navigator.serviceWorker.ready` resolves once all are
---   kept. After that, a load asks the network for `files.json` and the page, and loads only files that changed.
---   From then on, a part of the program that does not match its index never reaches the program.
---
--- A page of your own also needs `<link rel="manifest" href="app.webmanifest">` to be installed. Each visitor keeps
--- the whole folder, so leave out large files that few need. To end an app, remove `files.json` from the server: the
--- next load, where the answer is 404, lets go of all that was kept.
---
--- The server must give each file as it lies in the folder: a page is not kept where one has another digest. A
--- browser takes a service worker only from https or localhost.
---
--- `--page` cannot be combined with any other option but `--first` and `--app`. Write a changed copy with `-o` first.
---
--- Before doing anything, pack checks every byte of the input file against its embedded digest and refuses a damaged
--- file, regardless of which part is damaged. With `--rebase`, it checks this cosmic too, because it copies its
--- launcher.
---
--- Exit statuses:
---
--- - 0: printed or wrote successfully.
--- - 2: invalid command line.
--- - 5: cannot read the file, the file is damaged, cannot write the copy, or the file does not carry a requested
---   part.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "show or change a binary's launcher and cores",
  usage = "[file|-] [-o <out>] [--with launcher] [--without parts] [--arch system] [--rebase] [--refresh datasets] [--page dir [--first modules] [--app]]",
  examples = {
    { line = "", about = "show the parts this cosmic carries" },
    { line = "app -o app.host --without launcher", about = "write a host program that keeps the rest" },
    { line = "app.host -o app --with launcher", about = "write the portable program again" },
    { line = "-o cosmic.new --refresh all", about = "write this cosmic with newer CA roots, revocations and time zones" },
    { line = "app -o app.linux --without macos-arm64", about = "write a portable program without the macOS core" },
    { line = "app --page site/app", about = "write the files a web page needs to run the program" },
    { line = "app --page site --app", about = "write a site that can be installed and starts without a network" },
  },
  spec = {
    ["-o"] = { value = "path", about = "write the new binary here (- for standard output)", dash = "output" },
    ["--with"] = { value = "launcher", about = "add the launcher back to a host program pack wrote" },
    ["--without"] = { value = "parts", about = "leave out these parts: launcher, or a system's core" },
    ["--arch"] = { value = "system", about = "choose the system whose core runs in a host program (default: the file's own, " ..
        "or this host's for a portable file)" },
    ["--page"] = { value = "dir", about = "write here what a web page needs to run the program" },
    ["--first"] = { value = "modules", about = "with --page, also load these modules before start" },
    ["--app"] = { about = "with --page, make the page an app that starts without a network" },
    ["--rebase"] = { about = "use this cosmic's launcher and cores with the file's program" },
    ["--bom"] = { value = "kind", moved = "`cosmic bom <list|licenses|cyclonedx> <file>` shows a file's components" },
    ["--refresh"] = { value = "datasets", about = "replace data with newer releases: all, or cacert, onecrl, tzdata" },
    ["--cacert"] = { value = "file", about = "refresh the CA roots from this certdata.txt (NSS's) or PEM bundle", dash = "input" },
    ["--onecrl"] = { value = "file", about = "refresh the revoked certificates from this OneCRL changeset", dash = "input" },
    ["--tzdata"] = { value = "file", about = "refresh the time zones from this tzdata sdist or zoneinfo directory", dash = "input" },
  },
}

return command
