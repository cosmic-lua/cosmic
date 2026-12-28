--- `cosmic release [list | get | pin <file> | launcher <file>] [--commit hex] [--until time] [options]`: finds
--- cosmic's own releases, picks one, and verifies it. The releases are the `YYYYMMDD-<commit>` prereleases of
--- cosmic-lua/cosmic on GitHub and those promoted from them. Each Monday, the newest becomes the latest release. Each
--- release holds `cosmic`, which starts on every system through its launcher. Newer releases also hold a host program
--- `cosmic-<system>` for each system (`cosmic pack --without launcher`). Every command except `list` selects
--- `cosmic`, or that system's host program with `--system`. Other assets are ignored. An older cosmic that expects
--- exactly three assets skips every release that holds host programs. Download a newer cosmic by its URL first.
---
--- Finding a release:
---
--- `cosmic release` finds releases from their tags and main's history, newest commit first, because the API's list of
--- releases serves only 1000 and is not ordered by time.
---
--- - With no criterion, it picks the release of the latest commit on main that has one.
--- - `--commit` picks the release whose commit starts with the hex prefix (7 to 40 digits). It reads only the
---   releases for tags whose commit starts with that prefix, and refuses a prefix that matches more than 10.
--- - `--until` picks the latest release published at or before an RFC 3339 time, or by the end of a date in UTC.
--- - `--commit` and `--until` can be given together.
---
--- Each release is verified first. Its SHA256SUMS must give one digest for cosmic, and its source.json must give the
--- same commit and digest.
---
--- `--system <system>` (`linux-x86_64`, `linux-aarch64` or `macos-arm64`) selects the release's host program instead
--- of `cosmic`, verified against its own digest in SHA256SUMS. It fails if the release has no host program for that
--- system. A pin for a host program names its URL. bin/cosmic-bootstrap accepts only a pin of `cosmic`, and a
--- launcher runs a host program only on its own system. Pass `--system` again to move such a pin.
---
--- What it does with the release:
---
--- - With no command, it prints the release as the three lines of internal/ci/cosmic-driver.pin (commit, URL,
---   sha256), or as an object with `--json`. It downloads no binary.
--- - `list` prints the matching releases instead, latest commit first, up to `-n` (default 20, one request each).
---   Each line shows the publish time and commit, or a JSON object with `--json`. It verifies none of them.
--- - `get -o <file>` writes the binary to `<file>`. `get --cache` writes it where bin/cosmic-bootstrap caches the
---   pin's binary (`$XDG_CACHE_HOME/cosmic/bootstrap/cosmic-<sha256>`) and prints that path. Both rename the file
---   into place only after its sha256 matches the release's digest. If `-o` (or `pin`'s file) is a device, a FIFO, or
---   `/dev/stdout`, it writes in place with no execute bit once the whole binary is verified. Only the system's own
---   names (`/dev/stdout`, `/dev/fd/N`) are followed. Any other link to a device is refused.
--- - `pin <file>` writes the three pin lines to `<file>` after verifying the binary's bytes. `pin -` prints them.
---   `pin` and `launcher` also take `-o` and `--cache` to keep the verified binary.
--- - `launcher <file>` sets up a project to run on the release. It writes the pin to `<file>.pin` and writes a shell
---   script (a project's bin/cosmic) to `<file>` that runs the pinned release with the given arguments. The script
---   downloads the release once, runs it only when its sha256 matches the pin, and caches it where `get --cache`
---   does. Setting COSMIC_TOOL=<path> makes the script run another cosmic instead, such as one that `cosmic build`
---   printed in a checkout of cosmic. To move the pin later, run `cosmic release pin <file>.pin`.
---
--- When GH_TOKEN is set, API requests send it. Every redirect must stay on https. Requests to GitHub use a classical
--- key exchange, because GitHub does not offer a post-quantum one yet. Trust in a release, and the secrecy of
--- GH_TOKEN, depend on that exchange.
--- @public

local Flags = require("cosmic.flags")

--- `own` with the options every `release` command takes to select a release.
local function release_spec(own: {string: boolean | Flags.Option}): {string: boolean | Flags.Option}
  local spec: mut {string: boolean | Flags.Option} = {
    ["--commit"] = { value = "hex", about = "select the release whose commit starts with this (7 to 40 hex digits)" },
    ["--until"] = { value = "time", about = "select the newest release at or before this RFC 3339 time, or by the end of this UTC date" },
  }
  for name, option in pairs(own) do
    spec[name] = option
  end
  return spec
end

local SYSTEM <const>: Flags.Option = { value = "system",
  about = "select the host binary for this system (linux-x86_64, linux-aarch64, macos-arm64), not the portable one" }

--- `own` with the options that keep a `release` command's verified binary: `-o` and `--cache`.
local function kept(own: {string: boolean | Flags.Option}): {string: boolean | Flags.Option}
  local spec: mut {string: boolean | Flags.Option} = {
    ["-o"] = { value = "file", about = "write the verified binary here, mode 0755" },
    ["--system"] = SYSTEM,
    ["--cache"] = { about = "write the verified binary into bin/cosmic-bootstrap's cache and print its path" },
  }
  for name, option in pairs(own) do
    spec[name] = option
  end
  return spec
end

local command: Flags.Command = {
  about = "find, verify and download a release",
  usage = "[list | get | pin | launcher] [options]",
  examples = {
    { line = "", about = "show the latest release" },
    { line = "list", about = "list the recent releases" },
    { line = "get -o cosmic", about = "download and verify the latest" },
    { line = "pin --commit 1a2b3c4 internal/ci/cosmic-driver.pin", about = "pin a project to a release" },
  },
  subcommands = {
    show = {
      typed = "",
      -- A line that names no command runs this one, so its usage is the verb's.
      usage = "[list | get | pin | launcher] [options]",
      about = "print the matching release as a pin; downloads no binary",
      spec = release_spec({ ["--json"] = { about = "print it as JSON" }, ["--system"] = SYSTEM }),
    },
    list = {
      about = "print the matching releases, newest first, verifying none",
      spec = release_spec({
        ["-n"] = { value = "count", integer = { min = 1 }, default = "20", about = "print at most this many" },
        ["--json"] = { about = "print one JSON object per release, one per line" },
      }),
    },
    get = {
      about = "download the release and verify it",
      spec = release_spec(kept({})),
    },
    pin = {
      about = "verify the release and write internal/ci/cosmic-driver.pin's three lines to a file or - (standard output)",
      usage = "[options] <file>|-",
      spec = release_spec(kept({})),
    },
    launcher = {
      about = "write a project's launcher to a file, mode 0755, and the release as its pin, <file>.pin",
      usage = "[options] <file>",
      spec = release_spec(kept({})),
    },
  },
}

return command
