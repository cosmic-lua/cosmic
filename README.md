# cosmic

cosmic is a runtime for self-contained command-line programs. One
executable holds the language, the compiler, the standard
library and the build. A program that cosmic builds is also one
executable. It carries a database of its compiled modules, and reads no
source files when it runs.

## build

```text
bin/zig build boot
```

`boot` builds the core for this host and stages the working database.
Both go in the build directory, outside the checkout:
`~/.cache/cosmic/trees/<key>`, where `<key>` is the SHA-256 of the
checkout's canonical path. When `$XDG_CACHE_HOME` is set, the build
directory is `$XDG_CACHE_HOME/cosmic/trees/<key>`. When
`COSMIC_BUILD_HOME` is set, it must be an absolute path, and the build
directory is under it ([`internal/build/paths.tl`]).

[`bin/cosmic`] runs the tool from the build directory, from any
directory. It boots first if there is no tool yet. `bin/cosmic cache`
prints the paths and sizes of the build directory and the shared
caches, and `bin/cosmic cache clean` removes them.

The tool holds the core for this host only. To build a program that
runs on every target, `cosmic build` needs every release core.
`cosmic build` boots them itself the first time, or you can run
`bin/zig build boot -Dboot-cores=all`.

## install

cosmic publishes a prerelease of main once the full CI run passes on
Linux and macOS. This happens each day that main has changed, some hours
after a change lands, so most commits have no prerelease of their own.
There are no version numbers. Each Monday, the newest prerelease becomes
the latest release (`releases/latest`). Pick a release from the
[releases page](https://github.com/cosmic-lua/cosmic/releases) or with

```sh
gh release list -R cosmic-lua/cosmic
```

A release's tag is `YYYYMMDD-<sha>`: the UTC date of its commit and the
commit's 40 hex digits. Each release has these assets:

- `cosmic`: one executable for every platform. A small shell launcher
  starts the core for the system it runs on.
- `cosmic-linux-x86_64`, `cosmic-linux-aarch64` and `cosmic-macos-arm64`:
  the same tool with the launcher taken out (`cosmic pack --without
  launcher`). The kernel runs that system's core directly, with no shell
  and no unpacked cache. It still carries the launcher and the other
  cores, so `cosmic pack --with launcher` gives back `cosmic`.
- `native-host.tar.gz`: the library that runs `cosmic` in the process of
  an app for macOS or iOS, with its header.
- `SHA256SUMS`: the digest of each of these files.
- `source.json`: the commit and the CI run that made the release.

They download from

```text
https://github.com/cosmic-lua/cosmic/releases/download/<tag>/<asset>
```

for example, with `<tag>` as `20261018-0123456789abcdef0123456789abcdef01234567`:

```sh
tag=20261018-0123456789abcdef0123456789abcdef01234567
base=https://github.com/cosmic-lua/cosmic/releases/download/$tag
curl -fsSLO "$base/cosmic" -O "$base/SHA256SUMS"
grep '  cosmic$' SHA256SUMS | sha256sum -c   # shasum -a 256 -c on macOS
chmod +x cosmic
./cosmic help
```

Check the download against `SHA256SUMS` before you run it. Its line
for the executable is `<sha256>  cosmic`. To get the host program
instead, download `cosmic-<system>` in place of `cosmic`, and check its
own line. On macOS, a host program downloaded by a browser is
quarantined: `xattr -d com.apple.quarantine cosmic-macos-arm64` lets
it run. From a checkout,
`bin/cosmic release get -o cosmic` does these steps for you: it picks a
release, downloads it, and checks it against `SHA256SUMS` and
`source.json` (`bin/cosmic help release`). Add `--system linux-x86_64`
for that system's host program.

## run a file

```sh
echo 'print("hello from the database")' > hello.tl
bin/cosmic hello.tl
```

```output
hello from the database
```

## learn more

cosmic's code is Teal, typed Lua: see [teal-language.org](https://teal-language.org).
The tool documents itself, in a release binary too:

- `cosmic help` lists every verb, and `cosmic help <verb>` describes one.
- `cosmic docs` lists your modules, the standard library and the guides, and
  `cosmic docs <name or words>` shows one or searches them all.
- `cosmic docs quickstart` is a tour of the standard library, and
  `cosmic docs project` builds a first project: its files, tests,
  program, and the verbs that run them. Their sources are
  [doc/guides/quickstart.md](doc/guides/quickstart.md) and
  [doc/guides/project.md](doc/guides/project.md).
- `cosmic docs file-service` makes a program that serves files over 9P
  to `cosmic sh`, other cosmic programs and agents, and `cosmic docs page`
  connects such services to https://use.cosmic.as.
- `cosmic docs skill` prints a skill (a `SKILL.md`) for a coding agent
  that writes cosmic programs. Keep it where the agent reads its skills:
  `cosmic docs skill > .claude/skills/cosmic/SKILL.md`.

## design

[doc/design.md](doc/design.md) says what cosmic is for and how it is
built. [doc/writing.md](doc/writing.md) says how this documentation is
written and what its examples promise.

[`bin/cosmic`]: bin/cosmic
[`internal/build/paths.tl`]: internal/build/paths.tl
