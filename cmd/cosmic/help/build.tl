--- `cosmic build [options] [path...]`: builds the tree in the working directory and writes one executable for each
--- cmd/<name>/main.tl in the tree. If you pass paths, it writes executables only for programs under those paths (see
--- cmd). The tree is found as `test` finds it.
---
--- Where it writes:
---
--- - Each executable is bin/<name> in the build directory. `cosmic build` prints each path on its own line on
---   standard output.
--- - The build directory is `$XDG_CACHE_HOME/cosmic/trees/<key>` (or `~/.cache/cosmic/trees/<key>`). `<key>` is the
---   SHA-256 of the project root's canonical path.
--- - `COSMIC_BUILD_HOME=/absolute/path` puts the `<key>` directories there instead.
---
--- The executable:
---
--- - That one file is the whole program. Copied alone to a host with no cosmic, it runs with an empty environment
---   (`env -i ./name`) on every supported system.
--- - It is a /bin/sh launcher with a core for each system, and the program appended. The launcher calls uname, stat
---   and the like from the PATH (the shell's default when none is set).
--- - A host's first run copies its core into a private cache: `$COSMIC_PORTABLE_CACHE`, else
---   `$XDG_CACHE_HOME/cosmic/cores`, else the home directory's cache, else `$TMPDIR` or /tmp, under
---   cosmic-cores-<uid>.
--- - The launcher `exec`s the core once ready, so the process you start is the program's own and signals reach it
---   directly.
--- - `--host` writes this cosmic's own core and the program alone, which the kernel runs directly, with no shell,
---   PATH or cache. It runs only on this system and processor. Use it for a container with no /bin/sh, or a host with
---   nowhere to write. It writes the same bin/<name>, and replaces a launcher build of it (and the other way round).
--- - A program already built is changed with `cosmic pack`: `cosmic pack
---   <program> -o <out> --rebase --without launcher` writes this cosmic's
---   core and that program's database, so a portable program becomes native with no tree. A program can do the same
---   of itself with [`Store.own_database`] and [`Store.host_program`].
--- - `--arch <system>` writes the same native form for another system, with that system's core from this cosmic:
---   `linux-x86_64`, `linux-aarch64` or `macos-arm64`. It takes the place of `--host` and takes the same other
---   options. It needs a cosmic that carries every core (a release, or a boot with `-Dboot-cores=all`), not a native
---   tool, which carries only its own core. The result runs only on that system.
--- - `--arch wasi-wasm32` writes a WebAssembly module instead, for WASI preview 1 with wasm exceptions. A browser
---   page or another host runs it, and gives it its files, words and output. It has no network, no child processes
---   and no terminal. Calling one raises and names the call.
---
--- Certificates and time zones:
---
--- - Each executable carries every CA root that this cosmic does. Its requests trust the minimal roots
---   ([`Http.default_roots`]), unless `--roots mozilla` makes them trust every root. COSMIC_CA_ROOTS picks the roots
---   in the same way when the program runs.
--- - Both kinds of executable carry this binary's CA roots, the certificates it refuses as revoked, and time zones.
---   To get newer ones later, run `cosmic pack <path> -o <copy> --refresh all` to write a copy.
---
--- The commit it was built from:
---
--- - `--stamp` writes the project's commit into each executable as `YYYYMMDD-<commit>`, cosmic's release format. This
---   combines the UTC day of the commit's committer date and the full commit. It adds `+modified` if a file under the
---   project differs from that commit, or is in neither the commit nor .gitignore. It also adds `+modified` if the
---   build reads a file that is not the commit's (a source that git ignores). The program reads the stamp with
---   [`Store.stamp`].
--- - The build reads git without a git binary. Outside a git checkout or before the first commit, `--stamp` fails the
---   build.
--- - Without `--stamp`, the build reads no git and the program has no stamp, so two builds of the same files are the
---   same bytes.
---
--- In cosmic's own tree, the program is the tool itself, which `bin/zig build boot` builds. There, `build` rebuilds a
--- stale tool and prints the tool's path. `-o` writes a copy to dir/cosmic, which runs any project as a release does,
--- with the cores that boot built. `build` takes no other option and no path there.
---
--- Failures:
---
--- - A file that does not compile (including a test) holds back only the programs that need it. The build writes the
---   other programs, removes the old executable of each program held back, and exits 4.
--- - An import cycle, a `global` in a declaration file, or a source that cannot be read stops the whole tree. The
---   build writes nothing.
--- - If a write fails, the build still names the refusal and exits 5.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "write an executable per cmd/<name>/main.tl",
  usage = "[options] [path...]",
  examples = {
    { line = "", about = "write an executable per program" },
    { line = "--host cmd/tally", about = "write one program, native to this system" },
    { line = "--arch linux-aarch64 cmd/tally", about = "write one program, native to linux-aarch64" },
    { line = "--stamp", about = "write every program with the commit it is built from" },
  },
  spec = {
    ["--host"] = { about = "write this system's native executable: no launcher, runs only here" },
    ["--arch"] = { value = "system", about = "write another system's native executable (like --host): linux-x86_64, " ..
        "linux-aarch64 or macos-arm64; it runs only there; wasi-wasm32 writes a wasm module" },
    ["--from"] = { moved = "`cosmic pack <program> -o <out> --rebase --without launcher` makes a built program native" },
    ["--out"] = { moved = "-o <dir> names the directory" },
    ["-o"] = { value = "dir", about = "also write each executable to dir/<name>, made if missing; a program " ..
        "not built leaves none there or in bin/" },
    ["--stamp"] = { about = "record the git commit the files are built from, and +modified if they differ from it, " ..
        "for Store.stamp to read; fails outside a git checkout" },
    ["--roots"] = { value = "set", choices = { "minimal", "mozilla" }, about = "set the CA roots its requests trust by " ..
        "default, minimal when not given; every root goes along either way" },
  },
}

return command
