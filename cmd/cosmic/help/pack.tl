--- `cosmic pack [file|-] [-o <out>] [--with launcher] [--without parts]
--- [--arch system] [--rebase] [--refresh datasets] [--page dir [--first modules]]`: shows what a cosmic binary carries, or writes a
--- copy that carries other parts. The file is this cosmic by default, or
--- any program `cosmic build` wrote; `-` reads it from standard input,
--- and `-o -` writes the copy to standard output.
---
--- The parts are the launcher and one core for each system:
--- `launcher`, `linux-x86_64`, `linux-aarch64` and `macos-arm64`, and
--- `wasi-wasm32`, which no system runs but a wasm program is written from.
---
--- With no `-o` and no `--page`, it prints one line for each part: its name, its state and
--- its size. The states are:
---
--- - `runs`: what starts the program. This is the launcher of a portable
---   program, or the core of a host program.
--- - `carried`: a core the launcher can start.
--- - `kept`: a part a host program keeps, so that `--with launcher` can
---   add the launcher back.
--- - `placeholder`: no core, only a script that says so. A tool booted for
---   its host alone has these.
---
--- With `-o`, it writes a new file. The file it reads is never written.
---
--- - `--without launcher` writes a host program: the core for this system
---   (or the one `--arch` names) at the start of the file, which the kernel
---   runs with no shell, PATH or cache. It keeps the launcher and the other
---   cores, so the launcher can be added back. It keeps the host core once,
---   raw.
--- - `--with launcher` writes a portable program again from a host program
---   that keeps them. When every core stays, the result is the portable
---   program the host program was made from, byte for byte, and pack says
---   so. Where this cosmic compresses the host core to other bytes, the
---   program is the same (each core decodes to the same digest), and pack
---   says that the bytes differ.
--- - `--without <system>` leaves out that system's core: a placeholder
---   stands in its place, so the program no longer runs there, and no later
---   `pack` brings it back. `--without` takes a list split by commas.
--- - `--arch <system>` names the core a host program runs: by default the
---   file's own for a host program, and this system's for a portable one.
---   `--without launcher --arch wasi-wasm32` writes a WebAssembly module,
---   which keeps no other part.
--- - A host program made with no kept parts (`cosmic build --host`) has no
---   launcher to add back.
---
--- Other changes, which go with those above:
---
--- - `--rebase` writes the file's program with this cosmic's launcher and
---   cores instead of its own, so a program built by another cosmic runs on
---   this one's runtime. With `--without launcher` it writes a host
---   program of this cosmic's core (or `--arch`'s) that keeps the rest, as
---   any host program pack writes; add `--without` for the cores it need
---   not keep.
--- - `--refresh all` (or a list: `cacert`, `onecrl`, `tzdata`) replaces the
---   data the file carries with each dataset's newest release, with no
---   rebuild. It is how to update the CA certificates a binary trusts, the
---   certificates it refuses as revoked, and its time zone database, when
---   they go out of date. Each is fetched upstream; `--cacert`, `--onecrl`
---   and `--tzdata` read one from a file instead, with no network.
---
--- The datasets are:
---
--- - `cacert`: the CA roots, Mozilla's root store as NSS's newest release
---   holds it in certdata.txt, with the dates after which it trusts a root
---   for no new server certificate. A file is that, or a PEM bundle, which
---   names no dates.
--- - `onecrl`: the revoked certificates, Mozilla's OneCRL. A fetched one has
---   its content signature checked, as Firefox checks it.
--- - `tzdata`: the time zones. A file is PyPI's tzdata sdist, or a zoneinfo
---   directory such as /usr/share/zoneinfo.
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
--- The first parts hold the main module and what it requires as it loads.
--- `--first <modules>`, a list split by commas, adds others, with what they
--- require: those that a function of the program requires, where most starts
--- come to it. A module that is not there yet is loaded when it is required,
--- so the list changes how soon a program runs, not what it does.
---
--- `--page` goes with no other option: write a changed copy with `-o` first.
---
--- It checks every byte of the file against the digest the file carries
--- first, and refuses a damaged one, whichever part the damage is in. With
--- `--rebase` it checks this cosmic too, whose launcher it copies.
---
--- It exits 0 when it printed or wrote, 5 when it cannot read the file, finds
--- it damaged or cannot write the copy, or when the file does not carry a part that is asked
--- for, and 2 for a command line that it refuses.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "show or change a binary's launcher and cores",
  usage = "[file|-] [-o <out>] [--with launcher] [--without parts] [--arch system] [--rebase] [--refresh datasets] [--page dir [--first modules]]",
  examples = {
    { line = "", about = "show the parts this cosmic carries" },
    { line = "app -o app.host --without launcher", about = "write a host program that keeps the rest" },
    { line = "app.host -o app --with launcher", about = "write the portable program again" },
    { line = "-o cosmic.new --refresh all", about = "write this cosmic with newer CA roots, revocations and time zones" },
    { line = "app -o app.linux --without macos-arm64", about = "write a portable program without the macOS core" },
    { line = "app --page site/app", about = "write the files a web page needs to run the program" },
  },
  spec = {
    ["-o"] = { value = "path", about = "write the new binary here (- for standard output)", dash = "output" },
    ["--with"] = { value = "launcher", about = "add the launcher back to a host program pack wrote" },
    ["--without"] = { value = "parts", about = "leave out these parts: launcher, or a system's core" },
    ["--arch"] = { value = "system", about = "choose the system whose core runs in a host program (default: the file's own, " ..
        "or this host's for a portable file)" },
    ["--page"] = { value = "dir", about = "write here what a web page needs to run the program" },
    ["--first"] = { value = "modules", about = "with --page, also load these modules before start" },
    ["--rebase"] = { about = "use this cosmic's launcher and cores with the file's program" },
    ["--bom"] = { value = "kind", moved = "`cosmic bom <list|licenses|cyclonedx> <file>` shows a file's components" },
    ["--refresh"] = { value = "datasets", about = "replace data with newer releases: all, or cacert, onecrl, tzdata" },
    ["--cacert"] = { value = "file", about = "refresh the CA roots from this certdata.txt (NSS's) or PEM bundle", dash = "input" },
    ["--onecrl"] = { value = "file", about = "refresh the revoked certificates from this OneCRL changeset", dash = "input" },
    ["--tzdata"] = { value = "file", about = "refresh the time zones from this tzdata sdist or zoneinfo directory", dash = "input" },
  },
}

return command
