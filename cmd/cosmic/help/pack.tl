--- `cosmic pack [file|-] [-o <out>] [--with launcher] [--without parts] [--arch system] [--rebase] [--refresh datasets] [--page dir [--first modules] [--app [--online files]]]`:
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
--- Every row is checked before anything is written. A `cacert` or `onecrl` older than the file's own is refused. If
--- the versions of two CA bundles have no order, or a file names no version, pack takes the new one and says so. The
--- bill of materials records each release (`cosmic bom list <file>`). A CA bundle that names no version is recorded
--- by its digest, with the last known version after a `+`.
---
--- `--page <dir>` writes what a web page needs to run the program into that folder, creating it if missing. The file
--- is a portable program that carries the `wasi-wasm32` core. `--with launcher` makes a portable program from a host
--- program that keeps its launcher. The files are:
---
--- - `core.wasm`: the core. Programs from the same cosmic share the same core, so a page loads it once for all of
---   them.
--- - `program/`: the database the core runs, split into 256 KiB parts. The parts (`0.wasm` and on) are not modules,
---   but use a file type that web hosts compress. `index.json` describes how the parts are laid out and how many
---   parts startup waits for.
--- - `host.mjs`: the script that runs the program in a web worker. Its `loadProgram(url)` loads the core and the
---   initial parts from the folder's URL, and loads the remaining parts in the background, for its `Host`.
--- - `disk.mjs`: `Disk` is a store in the browser for one database of one program, for its `Host`.
--- - `keys.mjs`: `Keys` keeps a person's API keys in the browser. The program sends `key:HOST` in an authorization
---   header, and `Keys` replaces it with the key for HOST. The program cannot read the key, but it can add one or sign the
---   person in by the files of [`cosmic.factotum.srv`]. It needs a page of cosmic itself, because it runs `cosmic machine --keys`.
--- - `passkey.mjs`: `createPasskey(title)` makes a passkey, and `askPasskey()` asks for one. Each returns `{id, key}` to a
---   page: 32 bytes that only that passkey produces, as the key of an encrypted [`cosmic.volume`]. A new passkey comes
---   without `key` in some browsers. Then ask for it once the password manager has stored it.
--- - `services.mjs`: `offerServices(host, names)` gives the program the services of `cosmic machine --page`: the service NAME
---   is the Unix socket `/dev/machine/host/NAME`, which a program mounts.
--- - `worker_http.mjs`: `fetched` sends the program's HTTPS requests through the browser's `fetch`
---   (`new Host({schemes: {tls: fetched}})`). A site responds according to its CORS rules. `Incoming` and `lines`
---   read and write HTTP/1.1 on a connection.
--- - `launcher.bin`: everything before the database in the portable program, for a page that gives its visitor the
---   program as a file.
---
--- The first parts hold the main module and what it requires as it loads. `--first <modules>` takes a comma-separated
--- list of extra modules to include with their dependencies, such as modules required inside a function on most runs.
--- A module that is not there yet is loaded when it is required, so the list changes how soon a program runs, not
--- what it does.
---
--- `--app` makes the page an installable app that starts without a network. The folder holds the whole site: put the
--- site's own files there first, and run the command again after each change. It writes:
---
--- - `index.html`, `worker.js`, `app.webmanifest` and `icon.svg`: each written only if missing from the folder (the
---   icon only with the manifest). Together they form a page that shows what the program writes and sends typed lines
---   to the program. `worker.js` gives the program the folder `/disk`, which keeps one database, `/disk/disk.db`, in the
---   browser. A program that keeps files there opens it as a [`cosmic.volume`] with `exclusive` and mounts it. You can
---   edit the files. An iPhone takes its icon from a PNG that `<link rel="apple-touch-icon">`
---   names.
--- - `files.json`: the SHA-256 of every file in the folder. It leaves out what `--online` names,
---   `launcher.bin`, names that begin with `.`, and `_headers`, `_redirects`, `_routes.json` and `_worker.js`, which
---   are for a web host.
--- - `offline.js`: a service worker that caches the files listed in `files.json`. A page registers it with
---   `navigator.serviceWorker.register('offline.js')`, and `navigator.serviceWorker.ready` resolves once all files
---   are cached. On later loads, it requests `files.json` and the page from the network, and downloads only files
---   that changed. From then on, a part of the program that does not match its index never reaches the program.
---   An address `~NAME` beside `index.html` shows `index.html` too, never a file of that name. A page can use the
---   name, such as for one of several documents. For the first visit, the server must also answer it with
---   `index.html`.
---
--- A page of your own also needs `<link rel="manifest" href="app.webmanifest">` to be installed. Each visitor caches
--- all files in `files.json`. `--online <files>` takes a comma-separated list of the site's own files and folders to
--- leave out of it, such as large files that few visitors need: `--online docs,help.html`. The browser loads those
--- from the network by the server's cache rules. To end an app, remove `files.json` from the server: the next load
--- gets a 404 response and clears all cached files.
---
--- The server must serve each file unchanged: the page is not cached if any file has a different digest. A browser
--- accepts a service worker only from https or localhost.
---
--- `--page` cannot be combined with any option except `--first`, `--app` and `--online`. Write a changed copy with `-o` first.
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
  usage = "[file|-] [-o <out>] [--with launcher] [--without parts] [--arch system] [--rebase] [--refresh datasets] [--page dir [--first modules] [--app [--online files]]]",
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
    ["--online"] = { value = "files", about = "with --app, leave these files and folders out of what the app keeps" },
    ["--rebase"] = { about = "use this cosmic's launcher and cores with the file's program" },
    ["--bom"] = { value = "kind", moved = "`cosmic bom <list|licenses|cyclonedx> <file>` shows a file's components" },
    ["--refresh"] = { value = "datasets", about = "replace data with newer releases: all, or cacert, onecrl, tzdata" },
    ["--cacert"] = { value = "file", about = "refresh the CA roots from this certdata.txt (NSS's) or PEM bundle", dash = "input" },
    ["--onecrl"] = { value = "file", about = "refresh the revoked certificates from this OneCRL changeset", dash = "input" },
    ["--tzdata"] = { value = "file", about = "refresh the time zones from this tzdata sdist or zoneinfo directory", dash = "input" },
  },
}

return command
