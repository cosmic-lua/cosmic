--- Fetches, verifies and runs the one pinned zig: what [`bin/zig`] hands
--- off to once it has a bootstrap cosmic.
---
---     cosmic --standalone internal/build/zig.tl [args...]
---
--- This file runs standalone against the bootstrap binary's own embedded standard library, never the tree it sits in,
--- so it requires `cosmic.*` modules only. It runs four other scripts the same way, and loads nothing else from the
--- tree:
---
--- - [`internal/build/paths.tl`]: resolves the output directory.
--- - [`internal/build/patch.tl`]: patches the vendored trees before a build (`patch`).
--- - [`internal/build/retire.tl`]: runs once a day to remove what no run uses anymore.
--- - [`internal/build/zig_fetch.tl`]: fetches the pinned zig when it is not installed yet.
---
--- Because nothing else is loaded, a bootstrap older or newer than the tree, a core edit nobody has booted yet, or a
--- syntax error elsewhere in the tree cannot stop zig from running, which is what rebuilds all of those. A syntax
--- error in one of those files can.
---
--- The pin is [`bin/zig.pin`]: a `version` line, then one line per host naming that host's release tarball's sha256.
--- `COSMIC_ZIG` names an already-installed zig and skips all of this. A name without a slash is looked up on `PATH`,
--- as a shell would.
---
--- Otherwise the release is cached at `$XDG_CACHE_HOME/cosmic/zig/<version>-<host>-<sha>` (default
--- `$HOME/.cache/cosmic/zig/...`, with no fallback when neither is set; see [`Fs.cache_dir`], which also refuses a
--- cache directory someone else can write to). `<sha>` is the first 16 hex digits of the host's sha256
--- ([`Zig.install_name`]). If `<install>/zig` already exists, it is used as is. Otherwise
--- [`internal/build/zig_fetch.tl`], run standalone like `patch`, downloads `zig-<host>-<version>.tar.xz`, checks it
--- against the pin's sha256, and unpacks it into place ([`Zig.ensure_installed`]). Keeping the downloader in a
--- separate file keeps download and unpack code out of this module's import closure, which internal.build.c and every
--- test that reaches it import.
---
--- `build` gets a prefix flag naming the repository's build directory from internal/build/paths.tl (finding the root
--- from this script's own path), and flags naming zig's two caches. The global cache holds what zig builds of its own
--- (libc, compiler-rt, the standard library). The project cache holds what this build compiles. Both are keyed by
--- content, and every checkout shares them: `COSMIC_ZIG_GLOBAL_CACHE` and `COSMIC_ZIG_CACHE` when set, else
--- `zig-global` and `zig-project` in this user's cosmic cache directory, else (when there is no cache directory)
--- `zig-global` and `zig-cache` in the build directory.
---
--- zig keys a C object by its source path, and each checkout has its own absolute paths. To avoid recompiling in a
--- fresh worktree, build.zig compiles every C file (vendor/'s and the tree's own) from copies in the project cache.
--- zig runs in the caller's working directory.
---
--- Every other subcommand replaces this process with zig, with both caches set in the environment
--- ([`Zig.passthrough_environment`]). `build` runs zig as a child instead, between two snapshots of what the build
--- reads ([`Zig.snapshot`]). A source edited while zig compiles can land in one of a step's inputs and not another's
--- (two links of one core, say), and the resulting failure names neither. If the snapshots differ, this script
--- reports which files changed and builds again, even if zig succeeded, because its output may mix the two versions.
--- It gives up after three such builds ([`Zig.watched`]).
---
--- The child stays in this terminal's process group, so Ctrl-C reaches zig directly. While zig runs, this process
--- catches SIGHUP, SIGINT and SIGTERM, forwards any signal zig has not acted on, and waits for zig to exit before
--- ending the same way ([`Zig.run`]): dying from the signal that ended zig, dying from a SIGTERM zig never received,
--- or exiting with zig's status.
---
--- Exit codes follow the shell's: 127 when zig cannot be found, 126 when
--- it is found but cannot be run, 1 for anything else that stops it from
--- starting.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Log = require("cosmic.log")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Signal = require("cosmic.signal")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

local record Zig
  refused_status: integer
  record Pin
    version: string
    shas: mut {string:string}
  end

  --- Where [`bin/zig.pin`]'s release for a host is installed: `path`,
  --- whether it is there yet or not, with the pin and host that name it.
  record Install
    path: string
    pin: Pin
    host: string
  end

  --- How a watched build ended ([`Zig.watched`]).
  record Watched
    --- Its last run's exit status, 1 for a run that passed but raced an edit.
    status: integer
    --- Whether a source moved while its last run ran.
    moved: boolean
  end

  PATCHED_TREE: string
  --- The name of a manifest of patched trees, below.
  MANIFEST: string
end

local log = Log.new("bin/zig")

--- Parses [`bin/zig.pin`]'s text: a `version <v>` line, then `<host> <sha256>` lines. Each line is read as its first
--- two words, so trailing blanks or a `\r` never become part of a value. The first line naming a key wins over any
--- later line.
function Zig.read_pin(text: string): Zig.Pin?, string
  local version = ""
  local shas: mut {string:string} = {}
  local seen: mut {string:boolean} = {}
  for line in text:gmatch("[^\n]+") do
    local key, value = line:match("^([%w_.%-]+)%s+(%S+)")
    if key ~= nil and value ~= nil and seen[key] ~= true then
      seen[key] = true
      if key == "version" then
        version = value
      else
        shas[key] = value
      end
    end
  end
  if version == "" then
    return nil, "names no version"
  end
  return { version = version, shas = shas }, ""
end

--- Returns `<arch>-<os>` from `uname(2)`'s raw `sysname` and `machine`, normalized to the names [`bin/zig.pin`] and
--- zig's releases use.
function Zig.host(sysname: string, machine: string): string?, string
  local os: string
  if sysname == "Linux" then
    os = "linux"
  elseif sysname == "Darwin" then
    os = "macos"
  else
    return nil, "unsupported host " .. sysname .. "; cosmic builds on Linux and macOS"
  end
  local arch: string
  if machine == "x86_64" or machine == "amd64" then
    arch = "x86_64"
  elseif machine == "aarch64" or machine == "arm64" then
    arch = "aarch64"
  else
    return nil, "unsupported host cpu " .. machine
  end
  return arch .. "-" .. os, ""
end

--- Returns the repository root from this script's own path (Lua's `arg[0]`).
function Zig.repo_root(script_path: string): string?, string
  local abs, trouble = Fs.absolute(script_path)
  if abs == nil then
    return nil, tostring(trouble)
  end
  local root = abs:match("^(.*)/internal/build/[^/]+%.tl$")
  if root == nil then
    return nil, script_path .. ": expected to run as .../internal/build/zig.tl"
  end
  return root, ""
end

--- Returns the number of steps `zig build` runs at once on `cpus` processors, unless the caller passes `-j<n>`. zig's
--- own default is one fewer than the processor count, which keeps about two compiles going in practice: the three
--- targets' vendored libraries, each bound by one long SQLite compile, run one after another while most processors
--- sit idle. `-j` bounds steps only; each compile still spreads its files over every processor.
function Zig.build_jobs(cpus: integer): integer
  return math.max(8, 2 * cpus)
end

--- Returns `argv` as zig receives it. For `build`, this inserts flags ahead of the caller's arguments: installing
--- under `output` (the build directory internal/build/paths.tl names), setting zig's project cache to `project`, and
--- running [`build_jobs`] steps at once for `cpus` processors unless the caller passes `-j`. Any other subcommand
--- passes through unchanged.
---
--- `zig build` takes no flag for its global cache, only ZIG_GLOBAL_CACHE_DIR ([`Zig.build_environment`]). zig keeps
--- build.zig's configuration until an input build.zig declared it read changes. `--cache-poison=disallowed` makes
--- build.zig fail rather than quietly reconfigure on every build (for example, if it calls `findProgram`). zig cannot
--- catch a read that build.zig does not declare; build.zig declares each (`dependOn*`).
---
--- `--build-file` names build.zig by its absolute path, so `bin/zig build` runs from any working directory and its
--- build root has a path. A build root found in the working directory has no path in zig 0.17's own library
--- (compiler/Maker.zig's `findBuildRoot`), which causes the cache to key every file in the tree by its absolute path
--- and forces another checkout to recompile the vendored libraries. patch/zig-lib/05 fixes that for a bare
--- `zig build`. Passing `--build-file` keeps it fixed when zig runs without that library (`COSMIC_ZIG`, or a caller's
--- `ZIG_LIB_DIR`).
function Zig.build_args(root: string, project: string, output: string,
                        argv: {string}, cpus: integer, defines?: {string}): {string}
  local out: mut {string} = {}
  if argv[1] == "build" then
    out = {
      "build",
      "--build-file", root .. "/build.zig",
      "--cache-dir", project,
      "--prefix", output,
      "--cache-poison=disallowed",
    }
    for _, define in ipairs(defines or {}) do
      out[#out + 1] = define
    end
    local jobs_given = false
    for i, word in ipairs(argv) do
      if i >= 2 and word:match("^%-j") ~= nil then
        jobs_given = true
      end
    end
    if not jobs_given then
      table.insert(out, "-j" .. tostring(Zig.build_jobs(cpus)))
    end
    for i, word in ipairs(argv) do
      if i >= 2 then
        out[#out + 1] = word
      end
    end
    return out
  end
  for _, word in ipairs(argv) do
    out[#out + 1] = word
  end
  return out
end

--- Runs `script` under `root` standalone on this binary with `words`, capturing stdout, in `given` or else this
--- process's environment. Used by [`patch`], [`Zig.ensure_installed`] and [`seeded`]. The binary starts past its
--- launcher ([`Proc.relaunch`]), like a test worker, so running the script takes no shell and lands on this same
--- core. A binary with no artifact to relaunch starts as [`Proc.executable`] names it.
local function standalone(root: string, script: string,
                          words: {string}, given?: {string:string}): Child.Result?, string
  local argv: mut {string} = {}
  local env: mut {string:string} = {}
  for name, value in pairs(given or Env.all()) do
    env[name] = value
  end
  local fds: mut {integer:integer | string} = {}
  local relaunch, _ = Proc.relaunch()
  if relaunch ~= nil then
    for _, word in ipairs(relaunch.argv) do
      argv[#argv + 1] = word
    end
    for name, value in pairs(relaunch.env) do
      env[name] = value
    end
    for number, fd in pairs(relaunch.fds) do
      fds[number] = fd
    end
  else
    local self, self_trouble = Proc.executable()
    if self == nil then
      return nil, tostring(self_trouble)
    end
    argv[#argv + 1] = self
  end
  argv[#argv + 1] = "--standalone"
  argv[#argv + 1] = root .. "/" .. script
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local result, trouble = Child.run(argv, { env = env, fds = fds, stdout = "capture", timeout_ns = Child.FOREVER })
  if result == nil then
    return nil, script .. ": " .. tostring(trouble)
  end
  return result, ""
end

--- Returns `install/zig`, fetching the release into `install` first if `install/zig` does not already exist. A cache
--- hit never touches the network. [`internal/build/zig_fetch.tl`] runs standalone from `root` to fetch the release,
--- so this file loads no download or unpack code.
function Zig.ensure_installed(root: string, cache: string, install: string, pin: Zig.Pin,
                              host: string): string?, string
  local zig = install .. "/zig"
  local installed_status, look_trouble = Fs.status(zig)
  if installed_status == nil then
    return nil, tostring(look_trouble)
  end
  local installed = installed_status.exists
  if installed then
    return zig, ""
  end
  local result, trouble = standalone(root, "internal/build/zig_fetch.tl",
    { cache, install, pin.version, host, pin.shas[host] or "" })
  if result == nil then
    return nil, trouble
  end
  if not result.ok then
    local why = result.stdout or ""
    if why == "" then why = "internal/build/zig_fetch.tl failed" end
    return nil, why
  end
  local placed, placed_trouble = Fs.status(zig)
  if placed == nil then
    return nil, tostring(placed_trouble)
  end
  if not placed.exists then
    return nil, "could not install zig into " .. install
  end
  return zig, ""
end

--- Returns the executable path for `name`. If `name` cannot run, returns nil and a shell exit status: 126 if a
--- regular file in `path` has that name, or 127 otherwise. A name containing a slash passes through unchanged; a bare
--- name searches `path`.
-- The status is read from the files, not from [`Proc.find`]'s failure:
-- the bootstrap compiles this module against the seed's cosmic.proc,
-- whose failure is words.
function Zig.resolve(name: string, path: string): (string) | (nil, integer)
  local found, _ = Proc.find(name, path)
  if found ~= nil then return found end
  for dir in (path .. ":"):gmatch("([^:]*):") do
    local st, _ = sys.stat((if dir == "" then "." else dir end) .. "/" .. name)
    if st ~= nil and st.kind == "file" then return nil, 126 end
  end
  return nil, 127
end

--- The pattern of a tree internal/build/patch.tl writes, `<name>-<key>`, the key a sha256 in hex, for
--- [`internal/build/retire.tl`]: not its scratch or a stamp.
Zig.PATCHED_TREE = "^[%w_.%-]+%-" .. string.rep("%x", 64) .. "$"

--- The pattern of a manifest of those trees ([`patch`]), a file dated by its own modification time.
Zig.MANIFEST = "^manifest%-" .. string.rep("%x", 64) .. "%.tsv$"

--- Returns the path of the stamp file whose modification time records the last use of `path` ([`Zig.mark_used`]). It
--- is a sibling file, so the directory's own bytes remain as installed.
local function used_stamp(path: string): string
  return path .. ".used"
end

--- Records the current time as the last use of the install or patched library at `path`, for
--- [`internal/build/retire.tl`]. If the stamp cannot be written, the function does not fail and the directory keeps
--- its previous timestamp.
function Zig.mark_used(path: string)
  local stamp = used_stamp(path)
  local fd, _ = sys.open(stamp, sys.O_WRONLY | sys.O_CREAT | sys.O_NOFOLLOW, 0x1a4)
  if fd ~= nil then local _, _ = sys.close(fd) end
  local now = Clock.now_ns() // Clock.seconds(1)
  local _, _ = sys.utimensat(stamp, nil, nil, now, 0)
end

--- Minimum interval in seconds between retirement passes over a directory, matching [`internal/build/retire.tl`].
local SPARED_S <const> = 24 * 3600

--- Runs [`internal/build/retire.tl`] standalone from `root` to remove entries in `dir` matching `dirs` and `files`,
--- except `keep`, that no run has dated for thirty days: installs no pin names under the zig cache, patched libraries
--- no record set names beside an install, or patched vendor trees and manifests no build names. Because this starts a
--- process, it runs only if no pass ran in the previous day, a check the script also makes. Failure of the script
--- does not fail this run.
local function retire(root: string, dir: string, dirs: string, files: string, keep: string)
  local last, _ = sys.lstat(dir .. "/.retired")
  local now = Clock.now_ns() // Clock.seconds(1)
  if last ~= nil and last.kind == "file" and now - last.mtime >= 0 and now - last.mtime < SPARED_S then
    return
  end
  local _, _ = standalone(root, "internal/build/retire.tl", { dir, dirs, files, keep })
end

--- Number of hex digits from a pin's sha256 used in its install directory name. The name only has to distinguish pins
--- that one cache sees over time, such as a re-released tarball with an unchanged version or a hand-edited pin.
--- Downloads are still verified against the full sha256, and the cache belongs to this user alone ([`Fs.cache_dir`]).
--- 64 bits of a sha256 do not collide by chance among those pins, and choosing a colliding pin gains an author
--- nothing because they write the full sha256 anyway. The full digest would also work; 16 keeps paths short enough to
--- read and type.
local INSTALL_SHA_DIGITS <const> = 16

--- Returns the install directory name for `pin`'s release on `host`: `<version>-<host>-<sha>`, using the first
--- `INSTALL_SHA_DIGITS` of the host's sha256 for `<sha>`. A pin with a changed sha256 and an unchanged version
--- therefore names a new install instead of reusing the old one. Returns nil and an error message if `pin` names no
--- sha256 for `host`, or if the sha256 is not 64 hex digits.
-- An install no pin names any more is removed once no run has used it for thirty days ([`retire`]).
function Zig.install_name(pin: Zig.Pin, host: string): string?, string
  local sha256 = pin.shas[host]
  if sha256 == nil then
    return nil, "names no sha256 for " .. host
  end
  if #sha256 ~= 64 or sha256:match("^%x+$") == nil then
    return nil, "names a sha256 for " .. host .. " that is not 64 hex digits"
  end
  return pin.version .. "-" .. host .. "-" .. sha256:sub(1, INSTALL_SHA_DIGITS):lower(), ""
end

--- Returns the install record under `cache` for the release that [`bin/zig.pin`] names for this host, whether or not
--- it is installed yet. When installed, the directory holds the files extracted from a download verified against the
--- pin's sha256. Returns nil and an error message if the pin or host cannot be read, or if the pin names no
--- well-formed sha256 for the host ([`install_name`]).
function Zig.pinned_install(root: string, cache: string): Zig.Install?, string
  local text, ptrouble = Fs.read(root .. "/bin/zig.pin")
  if text == nil then
    return nil, tostring(ptrouble)
  end
  local pin, trouble = Zig.read_pin(text)
  if pin == nil then
    return nil, root .. "/bin/zig.pin " .. trouble
  end
  local names, utrouble = sys.uname()
  if names == nil then
    return nil, "uname: " .. utrouble
  end
  local host, htrouble = Zig.host(names.sysname, names.machine)
  if host == nil then
    return nil, htrouble
  end
  local name, ntrouble = Zig.install_name(pin, host)
  if name == nil then
    return nil, root .. "/bin/zig.pin " .. ntrouble
  end
  return { path = cache .. "/" .. name, pin = pin, host = host }, ""
end

--- Returns the path to the pinned zig binary under `cache` if it is installed. This starts zig directly without
--- [`bin/zig`], which would fetch it first. Returns nil and an error message if zig is not installed or the pin
--- cannot be read ([`pinned_install`]).
function Zig.pinned_program(root: string, cache: string): string?, string
  local install, trouble = Zig.pinned_install(root, cache)
  if install == nil then return nil, trouble end
  local zig = install.path .. "/zig"
  local there, _ = Fs.status(zig)
  if there == nil or not there.exists then return nil, zig .. " is not there" end
  return zig, ""
end

--- Returns the key for a patched zig library ([`patched_lib`]), given `records` mapping each record name to its
--- bytes. The key is the first 16 hex digits of the sha256 over each record's name and content sha256, in name order.
--- Editing, adding, or removing a record produces a new key; the directory containing the library identifies the zig
--- release it patches.
function Zig.lib_key(records: {string:string}): string
  local names: mut {string} = {}
  for name in pairs(records) do
    names[#names + 1] = name
  end
  table.sort(names)
  local lines: mut {string} = {}
  for _, name in ipairs(names) do
    local bytes = records[name]
    if bytes ~= nil then
      lines[#lines + 1] = name .. " " .. Hash.hex_sha256(bytes) .. "\n"
    end
  end
  return Hash.hex_sha256(table.concat(lines)):sub(1, 16)
end

--- Returns `install/lib-<key>` ([`Zig.lib_key`]), the zig library directory from `install` with every record under
--- `root/patch/zig-lib/` applied. If it does not exist yet, internal/build/patch.tl runs standalone to write it, so
--- this file loads no tree-copying or patch-applying code.
---
--- zig compiles `zig build`'s maker and the cache code it runs from its library at run time, so a record there fixes
--- `zig build` without a custom zig binary. The compiler's own copy of that code is fixed only in a rebuilt zig.
--- Record 07 patches the allocator, which a wasm core uses from that library.
---
--- Returns nil and "" if there are no records. Returns nil and an error message if the library cannot be written;
--- every zig command then fails (`cc` and `env` among them) instead of running with a library the tree did not ask
--- for. Concurrent builds that start before the directory exists each copy it, and all but the first to finish
--- discard theirs.
-- A `lib-<key>` no record set names any more (each record edit leaves the one before, 234 MB for zig 0.17) is removed
-- once no run has used it for thirty days ([`retire`]).
-- TODO: drop patch/zig-lib/01 to 06 once bin/zig.pin
-- names a zig whose library carries its fixes (cosmic-lua/zig's branches
-- cache-same-contents-hit and build-root-path, not yet sent upstream).
local function patched_lib(root: string, install: string): string?, string
  local dir = root .. "/patch/zig-lib"
  local present_status, present_trouble = Fs.status(dir)
  if present_status == nil then
    return nil, tostring(present_trouble)
  end
  local present = present_status.exists
  if not present then
    return nil, ""
  end
  local names, list_trouble = Fs.list(dir)
  if names == nil then
    return nil, tostring(list_trouble)
  end
  local records: mut {string:string} = {}
  local any = false
  for _, name in ipairs(names) do
    if #name > 4 and name:sub(-4) == ".txt" then
      local data, read_trouble = Fs.read(dir .. "/" .. name)
      if data == nil then
        return nil, tostring(read_trouble)
      end
      records[name] = data
      any = true
    end
  end
  if not any then
    return nil, ""
  end
  local out = install .. "/lib-" .. Zig.lib_key(records)
  -- Mark `out` as used before checking whether it exists, so a concurrent retire pass cannot remove it between the
  -- check and use.
  Zig.mark_used(out)
  local made_status, made_trouble = Fs.status(out)
  if made_status == nil then
    return nil, tostring(made_trouble)
  end
  local made = made_status.exists
  if made then
    retire(root, install, "^lib%-%x+$", "", Fs.basename(out))
    return out, ""
  end
  local result, trouble = standalone(root, "internal/build/patch.tl",
    { "--zig-lib", root, install .. "/lib", out })
  if result == nil then
    return nil, trouble
  end
  if not result.ok then
    return nil, "internal/build/patch.tl could not patch zig's library into " .. out
  end
  return out, ""
end

--- The zig to run, and the directory of its pinned install, if it is one.
local record Located
  zig: string
  install?: string
end

--- Returns `COSMIC_ZIG` with no install directory if set, or the pinned release for this host, fetching it if needed.
--- Returns nil and an error message if it cannot be obtained.
local function locate(root: string): Located?, string
  local env_zig = Env.read("COSMIC_ZIG")
  if env_zig ~= nil and env_zig ~= "" then
    return { zig = env_zig }, ""
  end
  local cache, ctrouble = Fs.cache_dir("zig")
  if cache == nil then
    return nil, tostring(ctrouble)
  end
  local install, trouble = Zig.pinned_install(root, cache)
  if install == nil then
    return nil, trouble
  end
  -- Mark `install.path` as used before checking whether it exists, so a concurrent retire pass cannot remove it
  -- between the check and use.
  Zig.mark_used(install.path)
  local zig, install_trouble = Zig.ensure_installed(root, cache, install.path, install.pin,
    install.host)
  if zig == nil then
    return nil, install_trouble
  end
  retire(root, cache, "^%d", "", Fs.basename(install.path))
  return { zig = zig, install = install.path }, ""
end

--- Returns the path for one of zig's caches: `variable` from `environment` (or the process environment if
--- `environment` is nil) if set, otherwise `tool` in this user's cosmic cache directory (created by
--- [`Fs.cache_dir`]), otherwise `fallback`. internal/build/zig_caches.tl implements the same rule without creating
--- directories for the test harness, which cannot load this file (internal/build/zig_caches_test.tl keeps the two in
--- sync).
local function located(variable: Env.Name, tool: string, fallback: string,
                       environment: {string:string}?): string
  local given = ""
  if environment ~= nil then
    given = environment[variable] or ""
  else
    given = Env.read(variable) or ""
  end
  if given ~= "" then
    return given
  end
  local made, _ = Fs.cache_dir(tool, { environment = environment })
  if made ~= nil then return made end
  return fallback
end

--- Returns the path to zig's global cache: `COSMIC_ZIG_GLOBAL_CACHE` if set, otherwise `zig-global` in this user's
--- cosmic cache directory (created if needed), otherwise `zig-global` in the build directory `output`.
function Zig.global_cache(output: string, environment?: {string:string}): string
  return located("COSMIC_ZIG_GLOBAL_CACHE", "zig-global", output .. "/zig-global", environment)
end

--- Returns the path to this build's zig cache: `COSMIC_ZIG_CACHE` if set, otherwise `zig-project` in this user's
--- cosmic cache directory (shared by every checkout and created if needed), otherwise `zig-cache` in the build
--- directory `output`.
function Zig.project_cache(output: string, environment?: {string:string}): string
  return located("COSMIC_ZIG_CACHE", "zig-project", output .. "/zig-cache", environment)
end

--- Returns the environment for a zig command other than `build`. It copies `environment` and sets
--- ZIG_GLOBAL_CACHE_DIR to the global cache and ZIG_LOCAL_CACHE_DIR to the project cache, unless the caller already
--- sets either variable. Without them, `zig cc` keeps its own global cache under `zig` in the user's cache directory,
--- which neither CI restores nor a sandboxed test is given ([`internal.build.caches`]).
function Zig.passthrough_environment(output: string,
                                     environment: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    out[name] = value
  end
  if (out["ZIG_GLOBAL_CACHE_DIR"] or "") == "" then
    out["ZIG_GLOBAL_CACHE_DIR"] = Zig.global_cache(output, environment)
  end
  if (out["ZIG_LOCAL_CACHE_DIR"] or "") == "" then
    out["ZIG_LOCAL_CACHE_DIR"] = Zig.project_cache(output, environment)
  end
  return out
end

--- Returns the environment for `zig build`, copied from `environment` with three overrides: ZIG_GLOBAL_CACHE_DIR set
--- to `shared` regardless of the caller's value so every build of every checkout shares it, COSMIC_ZIG_PROGRAM set to
--- `program` (the zig binary to run), and ZIG_DEBUG_CMD set.
---
--- build.zig's `zigCommand` starts `program` from COSMIC_ZIG_PROGRAM so that no step's cache key holds the path.
---
--- zig compiles the maker that runs `zig build` for the host's own CPU model. It builds in ReleaseSafe unless
--- ZIG_DEBUG_CMD is set to any value, which selects Debug: 10 s for Debug instead of 98 s for ReleaseSafe on an
--- x86_64 Linux host, with no slower tree builds (a boot takes 7 s either way). A cache restored on a runner with a
--- different CPU model, as GitHub's Linux runners vary, compiles the maker again; zig provides no way to choose the
--- model. A Debug maker logs at debug level, so a build prints zig's `debug:` lines (such as a configuration cache
--- hit) on standard error.
function Zig.build_environment(shared: string, program: string,
                               environment: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    out[name] = value
  end
  out["ZIG_GLOBAL_CACHE_DIR"] = shared
  out["COSMIC_ZIG_PROGRAM"] = program
  out["ZIG_DEBUG_CMD"] = "1"
  return out
end

--- Returns the shell exit status for a failed exec error `number`.
function Zig.exec_status(number: integer): integer
  if number == sys.ENOENT or number == sys.ENOTDIR then
    return 127
  end
  return 126
end

--- The files outside the trees below that a build reads: CI's cache key
--- names some, and a boot reads the pinned release's name and fetcher.
local watched_files: {string:boolean} = {
  ["bin/cosmic-bootstrap"] = true,
  ["internal/ci/cosmic-driver.pin"] = true,
  ["bin/zig.pin"] = true,
  ["build.zig"] = true,
  ["build.zig.zon"] = true,
}

--- The trees whose every file a build may read: the core's C and zig,
--- the vendored sources and their patch records (CI's cache key), and
--- the Teal trees the boot compiles and stages.
local watched_trees: {string:boolean} = {
  ["core"] = true,
  ["vendor"] = true,
  ["patch"] = true,
  ["internal"] = true,
  ["cosmic"] = true,
  ["cmd"] = true,
}

--- Returns true if a walk of the root skips `entry` (with bare name `name`): hidden entries, `o` (the build directory
--- older tools wrote), and `eval/`, which no build reads. This file runs standalone and cannot require
--- internal/build/identity.tl, where this rule is defined.
local function unwatched(entry: string, name: string, _kind: Fs.Kind): boolean
  return name:sub(1, 1) == "." or entry == "o" or entry == "eval"
end

--- Returns true if a build reads the file at `path`, relative to the root. This covers CI's cache key
--- ([`bin/zig.pin`], `build.zig`, `build.zig.zon`, `core/`, `test/portable/*.c`, `vendor/`, `patch/`) and what the
--- boot stages: the tool's own trees in full (including [`internal/build/patch.tl`], the applier), Teal files
--- anywhere else, and the doc guides whose examples it runs.
local function watches(path: string): boolean
  if watched_files[path] == true then
    return true
  end
  local first = path:match("^([^/]+)/")
  if first == nil then
    return String.ends_with(path, ".tl")
  end
  if watched_trees[first] == true then
    return true
  end
  if path:match("^test/portable/[^/]+%.c$") ~= nil or
      path:match("^doc/guides/[^/]+%.md$") ~= nil or
      path:match("^doc/guides/internal/[^/]+%.md$") ~= nil then
    return true
  end
  return first ~= "bin" and first ~= "doc" and String.ends_with(path, ".tl")
end

--- Returns a map of the files a build reads under `root`, keyed by relative path, with each value encoding size,
--- modification and change times, inode, and device. This is enough to detect an edit, replacement, addition, or
--- removal, at the cost of a walk and one stat per file.
function Zig.snapshot(root: string): {string:string}?, string
  -- Follows symlinks, matching work.stage.
  local walked, trouble = Fs.walk(root, { follow = true, skip = unwatched })
  if walked == nil then
    return nil, tostring(trouble)
  end
  local seen: mut {string:string} = {}
  for _, path in ipairs(walked) do
    if watches(path) then
      -- A file gone between the listing and the stat is absent.
      local st, _ = sys.stat(root .. "/" .. path)
      if st ~= nil then
        local stamp = string.format("%d %d.%09d %d %d %d.%09d", st.size, st.mtime,
          st.mtime_ns, st.ino, st.dev, st.ctime, st.ctime_ns)
        seen[path] = stamp
      end
    end
  end
  return seen, ""
end

--- Returns the sorted paths that differ between two snapshots: changed, added or removed.
function Zig.changed(before: {string:string}, after: {string:string}): {string}
  local out: mut {string} = {}
  for path, was in pairs(before) do
    if after[path] ~= was then
      out[#out + 1] = path
    end
  end
  for path in pairs(after) do
    if before[path] == nil then
      out[#out + 1] = path
    end
  end
  table.sort(out)
  return out
end

--- Returns a message reporting that a build raced an edit. It lists the first five paths that changed, how many more
--- changed, and whether the build runs again (`again`) or is left to the caller.
function Zig.race_report(paths: {string}, again?: boolean): string
  local named: mut {string} = {}
  for i, path in ipairs(paths) do
    if i > 5 then break end
    named[#named + 1] = path
  end
  local list = table.concat(named, ", ")
  if #paths > 5 then
    list = list .. " and " .. tostring(#paths - 5) .. " more"
  end
  return "sources changed during the build: " .. list ..
    (if again == true then "; building again" else "; run it again" end)
end

local MS <const> = Clock.ms(1)
local POLL_NS <const> = Clock.ms(20)
local PASS_ON_NS <const> = Clock.ms(250)
--- Delay before a build first reports its progress, and the interval between later reports.
local FIRST_NOTE_NS <const> = Clock.seconds(30)
local NOTE_NS <const> = Clock.minutes(1)

--- State shared between [`Zig.run`] and the function that watches its child.
local record Signals
  --- The last signal taken but not yet passed on to the child, or 0 if none is pending.
  mut pending: integer
end

--- Returns a map from pid to parent pid for each process on this host. It reads /proc on Linux, and runs `ps`
--- elsewhere (also returning each process's command line if `commanded` is true). Returns nil if neither can be read,
--- such as when a signal sent to this process ends `ps`.
local function parents(commanded: boolean): {integer:integer}?, {integer:string}?
  local found: mut {integer:integer} = {}
  local names, _ = Fs.list("/proc")
  for _, name in ipairs(names or {}) do
    local pid = if name:match("^%d+$") ~= nil then math.tointeger(tonumber(name)) else nil end
    if pid ~= nil then
      -- A process gone since the listing has no file to read. Its name, in
      -- parentheses, may hold any byte: the last `)` ends it.
      local text, _ = Fs.read("/proc/" .. name .. "/stat")
      local parent = math.tointeger(tonumber((text or ""):match("^.*%) %a (%d+) ")))
      if parent ~= nil then found[pid] = parent end
    end
  end
  if next(found) ~= nil then return found, nil end
  local listed, _ = Child.run({ "/bin/ps", "-axww", "-o", if commanded then "pid=,ppid=,command=" else "pid=,ppid=" end }, { stdout = "capture", stderr = "null",
    timeout_ns = Clock.seconds(5) })
  if listed == nil or not listed.ok then return nil, nil end
  local commands: mut {integer:string} = {}
  for own, above, command in (listed.stdout or ""):gmatch("[ \t]*(%d+)[ \t]+(%d+)([^\n]*)") do
    local pid, parent = math.tointeger(tonumber(own)), math.tointeger(tonumber(above))
    if pid ~= nil and parent ~= nil then
      found[pid] = parent
      commands[pid] = command
    end
  end
  return found, commands
end

--- Returns a summary of what the build processes in `commands` are doing, most informative first, for a waiting user,
--- or nil if no command is recognized. zig shows its steps only on a terminal, and does not name a step until it
--- finishes.
function Zig.doing(commands: {string}): string?
  local at: mut {string} = {}
  local function add(what: string, pattern: string)
    for _, command in ipairs(commands) do
      if (command .. " "):find(pattern) ~= nil then
        at[#at + 1] = what
        return
      end
    end
  end
  add("linking the vendored libraries (a minute or two)", "zig ld%.lld .*%-%-lto%-obj%-path=")
  add("compiling the tree's Teal (a minute or two)", "cosmic%-core .*%-%-boot ")
  add("compiling C", "zig clang .* %-c ")
  if #at == 0 then return nil end
  return table.concat(at, ", ")
end

--- Returns the command line of each process descended from `pid`, with its words joined by spaces.
function Zig.descended(pid: integer): {string}
  local above, listed = parents(true)
  local found: mut {string} = {}
  if above == nil then return found end
  for each in pairs(above) do
    -- The walk up to `pid` is bounded because a pid reused while reading the list could form a parent cycle.
    local at: integer? = each
    for _ = 1, 32 do
      at = if at ~= nil then above[at] else nil end
      if at == pid then
        -- Nil if the process has already ended.
        local command = if listed ~= nil then listed[each] else (Fs.read("/proc/" .. tostring(each) .. "/cmdline")) end
        if command ~= nil then
          local words = command:gsub("[%z\n]", " ")
          found[#found + 1] = words
        end
        break
      end
    end
  end
  return found
end

--- SIGSTOP and SIGCONT on Linux; macOS numbers them 17 and 19.
-- TODO: take both from [`cosmic.sys`], which names neither yet, once internal/ci/cosmic-driver.pin names a release
-- that does.
local SIGSTOP <const> = 19
local SIGCONT <const> = 18

--- Sends `signal` to the child `pid` and to every process descended from it. `zig build` execs its maker at zig's own
--- pid, and the maker exits immediately on a signal. A signal sent to the maker alone leaves the compiles it started
--- running to completion without a parent. Each process is stopped before its children are listed so it cannot start
--- a child that is missed, and is resumed once `signal` has been sent to all of them. The rest of this process group,
--- such as a pipeline's `tee` or the script that ran this, receives no signal. If the process list cannot be read
--- after three attempts, `signal` is sent to the processes found so far. If SIGKILL ends this process mid-walk, any
--- processes already stopped remain stopped.
function Zig.signal_tree(pid: integer, signal: integer)
  local name, _ = sys.uname()
  local darwin = name ~= nil and name.sysname == "Darwin"
  local stop, go_on = if darwin then 17 else SIGSTOP end, if darwin then 19 else SIGCONT end
  local held: mut {integer} = { pid }
  local _, _ = sys.kill(pid, stop)
  local seen: mut {integer:boolean} = { [pid] = true }
  local failed = 0
  while failed < 3 do
    local above = parents(false)
    if above == nil then failed = failed + 1 end
    local grew = above == nil
    -- Each pass takes the children of what is held; a grandchild waits
    -- for the pass after its parent's.
    for child, parent in pairs(above or {}) do
      if seen[parent] == true and seen[child] ~= true then
        seen[child] = true
        held[#held + 1] = child
        local _, _ = sys.kill(child, stop)
        grew = true
      end
    end
    if not grew then break end
  end
  for _, each in ipairs(held) do
    local _, _ = sys.kill(each, signal)
  end
  for _, each in ipairs(held) do
    local _, _ = sys.kill(each, go_on)
  end
end

--- Runs `argv` (`argv[1]` an exact path) to completion in this process group, sharing the standard streams, and
--- returns its exit status.
---
--- A [`Signal.guard`] holds SIGHUP, SIGINT and SIGTERM during the run so this process outlives the child regardless
--- of which signal arrives. A terminal's Ctrl-C reaches the child directly because they share a process group. A
--- signal sent to this process alone does not reach the child. If the child does not exit within a quarter second,
--- this function forwards the signal to the child and every process it started ([`Zig.signal_tree`]). The delay keeps
--- a child that the terminal already interrupted from being interrupted twice.
---
--- If the child is ended by SIGHUP, SIGINT or SIGTERM, this process ends with the same signal, as a shell expects of
--- an interrupted command. The same happens for a SIGTERM the child never received, whether the child exited before
--- the signal was forwarded or the signal arrived after the child ended. For a SIGINT the child never received, the
--- child's exit status wins instead, as bash settles a Ctrl-C that a command caught and exited from. A terminal's
--- Ctrl-C also reaches the child, and a Ctrl-C caught cleanly within the quarter second looks the same here as a
--- SIGINT sent to this process alone. A terminal never sends SIGTERM.
---
--- When `noted` is true, a long run reports what it is doing ([`Zig.doing`]) after half a minute and every minute
--- after that. Linking the vendored libraries alone takes over a minute during which zig prints nothing.
function Zig.run(argv: {string}, env?: {string:string}, noted?: boolean): integer
  local opened, guard_trouble = Signal.guard()
  if opened == nil then
    log:complain("signal guard: " .. tostring(guard_trouble))
    return 1
  end
  -- Released below; an error that leaves `supervise` first closes it
  -- instead, delivering what it holds.
  local g <close> = opened
  local signals: Signals = { pending = 0 }
  local function supervise(): Child.Result?, string
    local h, trouble = Child.start(argv, { process_group = false, env = env, timeout_ns = Child.FOREVER })
    if h == nil then
      return nil, tostring(trouble)
    end
    local pass_on_at = 0
    local started = Clock.monotonic_ns()
    local note_at = started + FIRST_NOTE_NS
    while true do
      local state, wait_trouble = h:try_wait()
      if state == nil then
        -- End the child rather than leave it running unsupervised.
        local _, _ = h:close()
        return nil, tostring(wait_trouble)
      end
      if state.finished then
        return state.result, ""
      end
      local now = Clock.monotonic_ns()
      local taken = g:take()
      if taken ~= 0 then
        -- Repeated signals within the window are forwarded once, using the last signal.
        if signals.pending == 0 then
          pass_on_at = now + PASS_ON_NS
        end
        signals.pending = taken
      end
      if signals.pending ~= 0 and now >= pass_on_at then
        Zig.signal_tree(h.pid, signals.pending)
        signals.pending = 0
      end
      if noted == true and now >= note_at then
        note_at = now + NOTE_NS
        local what = Zig.doing(Zig.descended(h.pid))
        log:complain("still building after " .. tostring((now - started) // Clock.seconds(1)) .. " s" ..
            (if what ~= nil then ": " .. what else "" end))
      end
      local _, _ = sys.nanosleep(POLL_NS)
    end
  end
  local result, trouble = supervise()
  local caught, release_trouble = g:release()
  -- Taken after the release, so a signal landing between the last
  -- round and the release is kept.
  local untaken = g:take()
  if caught == nil then
    log:complain("signal guard: " .. tostring(release_trouble))
  end
  -- A signal the child never got is re-raised only when it is SIGTERM,
  -- which a terminal never sends. A Ctrl-C the child caught and exited
  -- from cleanly is settled by its status, as bash settles it.
  -- Signal provenance identifies a sender, not whether kill targeted
  -- this process or its group. A never-passed SIGINT may already have
  -- reached a child that caught it and exited cleanly, so its status
  -- wins; a SIGTERM is still a cancellation the child did not act on.
  local unpassed = signals.pending
  if untaken ~= 0 then
    unpassed = untaken
  end
  if unpassed ~= sys.SIGTERM then
    unpassed = 0
  end
  if result == nil then
    log:complain((argv[1] or "") .. ": " .. trouble)
    if caught ~= nil and unpassed ~= 0 then
      local _, _ = sys.kill(Proc.pid(), unpassed)
    end
    return 1
  end
  local signal = result.signal
  if signal ~= sys.SIGHUP and signal ~= sys.SIGINT and signal ~= sys.SIGTERM then
    signal = unpassed
  end
  if caught ~= nil and signal ~= nil and signal ~= 0 then
    local _, _ = sys.kill(Proc.pid(), signal)
  end
  return Child.shell_status(result)
end

--- Maximum total runs of a build when sources change while it runs: the first run, plus one more for each change. An
--- edit during a boot leaves the build unfinished, not its work. zig and the shared compiles reuse the unchanged
--- files, so the next run costs only what the edit changed.
local MOST_BUILDS <const> = 3

--- Runs `step`, a whole build of `root`, between two snapshots of `root`. Returns the step's status and whether a
--- source changed during its last run. If a source changed, `step` runs again, up to [`MOST_BUILDS`] runs in total.
--- If a source still changes on the last run, this function reports the race and fails. A failed step is also run
--- again when a source changed, because it may have failed on a half-written file or two mismatched files. If the
--- edit itself is at fault, the next run reports the error for the current tree. A step ended by a signal is not run
--- again. If the first snapshot cannot be taken, the build runs unwatched rather than stopping. If `idle` is given
--- and `step` returns `idle`, it built nothing, so it raced nothing and is not run again.
function Zig.watched(root: string, step: function(): integer, idle?: integer): Zig.Watched
  local runs = 0
  while true do
    runs = runs + 1
    local before, _ = Zig.snapshot(root)
    local status = step()
    if before == nil or status > 128 or status == idle then
      return { status = status, moved = false }
    end
    local after, trouble = Zig.snapshot(root)
    local moved: {string}
    if after == nil then
      moved = { trouble }
    else
      moved = Zig.changed(before, after)
    end
    if #moved == 0 then
      return { status = status, moved = false }
    end
    local again = runs < MOST_BUILDS
    log:complain(Zig.race_report(moved, again))
    if not again then
      return { status = if status == 0 then 1 else status end, moved = true }
    end
  end
end

--- Runs [`internal/build/patch.tl`] standalone on this binary to write each patched vendored tree into `project`'s
--- `cosmic-vendor` directory. Writes the manifest it prints, which lists each tree's directory, to an immutable file
--- named by its contents beside those trees. This shared absolute path keys Zig's configuration without changing
--- across checkouts. build.zig compiles every vendored file from these content-named directories, so each file's path
--- is the same from every checkout. Any tree or manifest not dated by a build for thirty days is removed
--- ([`retire`]). patch.tl dates each tree it lists before looking for it, so trees used by this build are never
--- removed.
local function patch(root: string, project: string): string?, string
  local made, make_trouble = Fs.mkdirs(project .. "/cosmic-vendor")
  if not made then return nil, tostring(make_trouble) end
  local directory, directory_trouble = Fs.absolute(project)
  if directory == nil then return nil, tostring(directory_trouble) end
  local result, trouble = standalone(root, "internal/build/patch.tl",
    { root, directory .. "/cosmic-vendor" })
  if result == nil then
    return nil, trouble
  end
  if not result.ok then
    return nil, "internal/build/patch.tl failed"
  end
  local text = result.stdout or ""
  local name = "manifest-" .. Hash.hex_sha256(text) .. ".tsv"
  local manifest = directory .. "/cosmic-vendor/" .. name
  -- Date the manifest before reading it so no concurrent run retires it between this read and zig's read.
  local now = Clock.now_ns() // Clock.seconds(1)
  local _, _ = sys.utimensat(manifest, nil, nil, now, 0)
  retire(root, directory .. "/cosmic-vendor", Zig.PATCHED_TREE, Zig.MANIFEST, name)
  local stored, _ = Fs.read(manifest)
  if stored == text then return manifest, "" end
  local written, write_trouble = Fs.write(manifest, text)
  if not written then
    return nil, tostring(write_trouble)
  end
  return manifest, ""
end

--- Names of the checkout's rebuild lock files in the build directory, matching internal/build/rebuild_lock.tl and
--- internal/build/paths.tl's `Layout` (checked by internal/build/paths_test.tl). This standalone entry point takes
--- flock first and takes SQLite's transaction only when flock_kind says the two lock kinds are separate. The SQL half
--- remains for older checkouts and bisects whose tools take only the SQL lock.
local lock_name <const> = "/rebuild.lock"
local holder_name <const> = "/rebuild.lock.pid"

--- Matches `handed_variable` in internal/build/rebuild_lock.tl. Set to the lock's path in the environment of a child
--- of the lock holder, so the child proceeds under that hold instead of waiting for it.
local handed_variable <const> = "COSMIC_REBUILD_LOCK_HANDED"

--- Matches `doing` in internal/build/rebuild_lock.tl (checked by internal/build/zig_test.tl): describes what a lock
--- holder of each role is doing, as reported by a waiting run.
local doing: {string:string} = {
  test = "is running its tests",
  rebuild = "is rebuilding the tool",
  write = "is writing its projection",
  remake = "is making its working database again",
}

--- Wait interval before a waiting boot reports that it is still waiting.
local reminder_ns <const> = Clock.seconds(15)

--- Returns true if `given` asks only for `bin/zig build boot` (the boot of a checkout's loop, which a release's core
--- can stand in for via [`seeded`]). A boot of every core, of the checked core, or with any zig flag is handled by
--- zig.
function Zig.plain_boot(given: {string}): boolean
  return #given == 2 and given[1] == "build" and given[2] == "boot"
end

--- Returns true if `given` (the arguments after bin/zig) builds a step that boots and writes the working database in
--- the build directory beside a tool. Those steps are `boot` and `sanitized`. `sanitized` also stages the tree there
--- and puts the checked core's tool in the build directory's `sanitized`.
function Zig.boots(given: {string}): boolean
  if given[1] ~= "build" then
    return false
  end
  for i = 2, #given do
    if given[i] == "boot" or given[i] == "sanitized" then
      return true
    end
  end
  return false
end

--- Returns a description of the run holding the lock in the build directory `output`, including what it is doing and
--- how long it has held the lock, matching `holder` in internal/build/rebuild_lock.tl.
function Zig.holder(output: string): string
  local text, _ = Fs.read(output .. holder_name)
  local pid: integer? = nil
  local what = doing["rebuild"] or ""
  if text ~= nil then
    local number, named = text:match("^(%d+)\n(%l*)\n?$")
    pid = math.tointeger(tonumber(number))
    local other = doing[named or ""]
    if other ~= nil then
      what = other
    end
  end
  local who = "another cosmic run"
  local since = ""
  if pid ~= nil and pid ~= Proc.pid() then
    local alive, _ = sys.kill(pid, 0)
    if alive then
      who = "another cosmic run (pid " .. tostring(pid) .. ")"
      -- Read the file's age in whole seconds, matching `held_for` in internal/build/rebuild_lock.tl. A date centuries
      -- from now would overflow an integer number of nanoseconds.
      local st, _ = sys.stat(output .. holder_name)
      local held_s = if st == nil then -1 else Clock.now_ns() // Clock.seconds(1) - st.mtime end
      if held_s >= 120 then
        since = " (it has held the lock for " .. tostring(held_s // 60) .. " min)"
      elseif held_s >= 0 then
        since = " (it has held the lock for " .. tostring(held_s) .. " s)"
      end
    end
  end
  return who .. " in this checkout " .. what .. since
end

--- Begins the lock's transaction on `db`, waiting up to `wait_ns`. Returns "held", "busy" if another run holds the
--- lock, or nil and an error message for any other failure.
local function begin(db: Sqlite.Handle, path: string, wait_ns: integer): string?, string
  db:busy_timeout(wait_ns)
  local begun, why = db:exec("BEGIN IMMEDIATE")
  if begun then
    return "held", ""
  end
  if why.kind == "cancelled" then
    return nil, path .. ": interrupted while waiting for the write lock"
  end
  if why.code == Sqlite.BUSY then
    return "busy", ""
  end
  return nil, path .. ": " .. why.message
end

--- Both halves of the lock: the flock descriptor and the SQL handle that follows it. No second descriptor is closed
--- while the SQL half is held, because closing any descriptor of that inode releases this process's fcntl locks. A
--- `<close>` local releases both halves, closing the SQL handle first, however its block ends.
local class Lock
  fd: integer
  mut db: Sqlite.Handle?

  function __close(self)
    local db = self.db
    if db ~= nil then local _, _ = db:close() end
    local _, _ = sys.close(self.fd)
  end
end

--- Requests both halves of `lock` on `path`, waiting up to `wait_ns` in total. Returns "held", "busy", or "gone" if
--- `path` is no longer the file that was locked, as after `cosmic cache clean` sets a build directory aside under
--- its lock. Returns nil and an error message if the lock cannot be requested.
local function take(lock: Lock, path: string, wait_ns: integer): string?, string
  local started = Clock.monotonic_ns()
  local flocked, trouble, errno = sys.flock(lock.fd, "exclusive", Clock.ceil(wait_ns, MS))
  if not flocked then
    if sys.errno_name(errno) == "ETIMEDOUT" then return "busy", "" end
    return nil, path .. ": " .. trouble
  end
  local own, _ = sys.fstat(lock.fd)
  local st, _ = sys.stat(path)
  if own == nil or st == nil or own.dev ~= st.dev or own.ino ~= st.ino then return "gone", "" end
  local kind, kind_trouble = sys.flock_kind(lock.fd)
  if kind == nil then return nil, path .. ": " .. kind_trouble end
  if kind == "apart" then
    local db: Sqlite.Handle
    local lock_db = lock.db
    if lock_db ~= nil then
      db = lock_db
    else
      local opened, db_trouble = Sqlite.open(path, { writable = true })
      if opened == nil then return nil, path .. ": " .. db_trouble.message end
      lock.db = opened
      db = opened
    end
    local left = math.max(0, wait_ns - (Clock.monotonic_ns() - started))
    return begin(db, path, left)
  end
  return "held", ""
end

--- Runs `run` under the lock of the build directory `out`, as [`Zig.with_lock`] describes. Returns nil if `out` is
--- gone once the lock is held, or was gone before the lock was requested.
local function under_lock(out: string, environment: {string:string},
                          run: function({string:string}): integer): integer?
  local made, made_trouble = Fs.mkdirs(out, 0x1c0)
  if not made then
    log:complain(out .. ": " .. tostring(made_trouble))
    return 1
  end
  local path = out .. lock_name
  local fd, open_trouble, open_errno = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x1a4)
  if fd == nil then
    if open_errno == sys.ENOENT then return nil end
    log:complain(path .. ": " .. open_trouble)
    return 1
  end
  local descriptor: integer = fd
  local function hold(lock: Lock): integer?
    local taken, trouble = take(lock, path, 0)
    local handed = false
    if taken == "busy" then
      local given_path = environment[handed_variable]
      if given_path ~= nil and given_path ~= "" then
        local given, _ = sys.stat(given_path)
        local own, _ = sys.fstat(descriptor)
        handed = given ~= nil and own ~= nil and given.dev == own.dev and given.ino == own.ino
      end
      if not handed then
        log:complain(Zig.holder(out) .. "; waiting for it (one run at a time holds " .. path .. ")")
        local waited_ns = 0
        while taken == "busy" do
          taken, trouble = take(lock, path, reminder_ns)
          if taken == "busy" then
            waited_ns = waited_ns + reminder_ns
            local minutes = waited_ns // Clock.minutes(1)
            -- Matches `elapsed` in internal/build/rebuild_lock.tl.
            local said = tostring(waited_ns // Clock.seconds(1)) .. " s"
            if minutes >= 2 then said = tostring(minutes) .. " min" end
            log:complain("still waiting, " .. said .. " on: " ..
                Zig.holder(out) .. " (one run at a time holds " .. path .. ")")
          end
        end
      end
    end
    if taken == nil then
      log:complain(trouble)
      return 1
    end
    if taken == "gone" then return nil end
    if not handed then
      local aside = out .. holder_name .. "." .. tostring(Proc.pid())
      local written, _ = Fs.write(aside, tostring(Proc.pid()) .. "\nrebuild\n")
      if written then local _, _ = Fs.rename(aside, out .. holder_name) end
    end
    local env: mut {string:string} = {}
    for key, value in pairs(environment) do
      env[key] = value
    end
    env[handed_variable] = path
    return run(env)
  end
  local lock <close>: Lock = { fd = fd, db = nil }
  return hold(lock)
end

--- Takes the boot lock, or accepts a parent's handoff only when the handoff names the held descriptor's inode. One
--- wait budget covers both halves. Both halves are released when `run` ends, including when it raises. If the build
--- directory is gone once the wait ends, recreates it and requests its lock again, up to three times in total.
function Zig.with_lock(output: string, environment: {string:string},
                       run: function({string:string}): integer): integer
  for _ = 1, 3 do
    local status = under_lock(output, environment, run)
    if status ~= nil then return status end
  end
  log:complain(output .. ": the lock taken is not the one in the build directory, three times in a row; run the command again")
  return 1
end

--- The exit status of a boot whose stage refused the tree and reported why, whether from a seeded boot or from zig
--- ([`Zig.stage_refused`]). Matches `uncompiled` in internal/build/exit_status.tl, the exit status every verb uses
--- for code that does not compile. The pinned release also exits with this status when it refuses this file; the mark
--- the stage leaves lets internal/build/reboot.tl tell the two apart.
Zig.refused_status = 4

--- The mark filename that internal/build/boot.tl's `--stage` leaves in the build directory when the tree's checker
--- refuses the tree. Matches [`Layout.refused`] in internal/build/paths.tl, which internal/build/zig_test.tl checks.
local refused_name <const> = "/carried.db.refused"

--- Returns true if a boot into the build directory `output` left the mark showing that its stage refused the tree.
--- bin/zig then exits with [`Zig.refused_status`], as a seeded boot does on refusal.
function Zig.stage_refused(output: string): boolean
  local status, _ = Fs.status(output .. refused_name)
  return status ~= nil and status.exists
end

--- Returns the boot exit status for internal/build/seeded_boot.tl's exit `status`, with `moved` reporting whether a
--- source moved during its last run ([`Zig.watched`]):
---
--- - 0 if `status` is 0 (booted).
--- - 1 if `moved` is true (a source kept moving, which a longer boot with zig would also hit).
--- - [`Zig.refused_status`] if `status` is 3 (seeded_boot's `refused`, because its stage refused the tree and zig
---   would refuse it too).
--- - nil for any other status, leaving the boot to zig.
function Zig.seeded_status(status: integer, moved: boolean): integer?
  if status == 0 then return 0 end
  if moved then return 1 end
  if status == 3 then return Zig.refused_status end
  return nil
end

--- The exit status of internal/build/seeded_boot.tl when no release's core matches the tree's and it built nothing.
local unmatched_status <const> = 4

--- State shared between [`seeded`] and the function that boots under the lock.
local record Race
  --- True if a source moved during the last boot run.
  mut moved: boolean
end

--- Boots the tree at `root` without zig using the core of a release whose C matches the tree's, if `given` is a plain
--- boot and such a release exists (via internal/build/seeded_boot.tl, which reports what it did). Runs before looking
--- for zig, so a seeded boot fetches no zig, and holds the build directory's lock as a build does. If a source moves
--- while it runs, retries and checks again whether the tree's C matches the release's ([`Zig.watched`]). Leaves the
--- boot to zig in all other cases: a boot that is not plain, no matching release, or a failed step.
---
--- Returns the boot's exit status if it ends here: 0 if it booted, or [`Zig.refused_status`] if the tree's checker
--- refused the tree (a zig boot of the same C would refuse it too with the same findings). Returns nil if zig is to
--- boot.
local function seeded(root: string, given: {string}): integer?
  if not Zig.plain_boot(given) or Env.get("COSMIC_BOOT_SEED") == "0" then return nil end
  -- If the caller names a zig or bootstrap cosmic, boot with it instead (internal/build/seeded_boot.tl explains why
  -- and refuses them too).
  for _, name in ipairs({ "COSMIC_BOOTSTRAP", "COSMIC_ZIG", "ZIG_LIB_DIR" }) do
    if (Env.get(name) or "") ~= "" then return nil end
  end
  local selected, _ = standalone(root, "internal/build/paths.tl", { "--prepare", root })
  if selected == nil or not selected.ok then return nil end
  local output = (selected.stdout or ""):gsub("\n$", "")
  if output == "" then return nil end
  local environment: mut {string:string} = {}
  for name, value in pairs(Env.all()) do
    environment[name] = value
  end
  local project = Zig.project_cache(output, environment)
  local race: Race = { moved = false }
  local status = Zig.with_lock(output, environment, function(env: {string:string}): integer
    local ended = Zig.watched(root, function(): integer
      -- Leave patch failures for the zig build to report, because it patches again.
      local manifest, _ = patch(root, project)
      if manifest == nil then return 1 end
      local result, _ = standalone(root, "internal/build/seeded_boot.tl", { root, output, manifest }, env)
      if result == nil then return 1 end
      return Child.shell_status(result)
    end, unmatched_status)
    race.moved = ended.moved
    return ended.status
  end)
  return Zig.seeded_status(status, race.moved)
end

--- Runs the entry point for `argv`, the arguments after this script's path `script`.
function Zig.enter(argv: {string}, script: string): integer
  local found_root, root_trouble = Zig.repo_root(script)
  if found_root == nil then
    log:complain(root_trouble)
    return 2
  end
  local root: string = found_root
  local ended = seeded(root, argv)
  if ended ~= nil then return ended end
  local found, ztrouble = locate(root)
  if found == nil then
    log:complain(ztrouble)
    return 1
  end
  local zig = found.zig
  -- The pinned release runs on its library with patch/zig-lib/'s records
  -- applied, unless the caller names a library of their own.
  local environment: mut {string:string} = {}
  for name, value in pairs(Env.all()) do
    environment[name] = value
  end
  -- Resolve a relative stand-in path to an absolute path. The seed compile runs at the tree's root, and zig keys the
  -- file by its path, so both read the same file.
  local stand_in = environment["COSMIC_BOOTSTRAP"] or ""
  if stand_in ~= "" and stand_in:sub(1, 1) ~= "/" then
    local whole, _ = Fs.absolute(stand_in)
    if whole ~= nil then environment["COSMIC_BOOTSTRAP"] = whole end
  end
  local install = found.install
  if install ~= nil and (environment["ZIG_LIB_DIR"] or "") == "" then
    local lib, lib_trouble = patched_lib(root, install)
    if lib_trouble ~= "" then
      log:complain(lib_trouble)
      return 1
    end
    if lib ~= nil then environment["ZIG_LIB_DIR"] = lib end
  end
  local program, status = Zig.resolve(zig, Env.get("PATH") or "/usr/bin:/bin")
  if program == nil then
    log:complain(zig .. ": " .. (if status == 127 then "not found" else "permission denied" end))
    return status
  end

  local given: mut {string} = {}
  for _, word in ipairs(argv) do
    given[#given + 1] = word
  end
  if Zig.boots(given) then
    for i, word in ipairs(given) do
      if i >= 2 and (word == "--prefix" or word:sub(1, 9) == "--prefix=" or
          word:sub(1, 2) == "-p") then
        log:complain("boot and sanitized use the project's build directory; do not pass --prefix or -p")
        return 2
      end
    end
  end
  -- A build creates the build directory; no other command here writes to it. Other commands query it only when zig's
  -- caches fall back to it because neither an environment variable nor a cache directory names them.
  local function named(variable: string, tool: string): boolean
    if (environment[variable] or "") ~= "" then return true end
    local directory, _ = Fs.cache_dir(tool, { environment = environment, make = false })
    return directory ~= nil
  end
  local output = ""
  if given[1] == "build" or not (named("COSMIC_ZIG_GLOBAL_CACHE", "zig-global") and
      named("COSMIC_ZIG_CACHE", "zig-project")) then
    local words = if given[1] == "build" then { "--prepare", root } else { root } end
    local selected, selection_trouble = standalone(root, "internal/build/paths.tl", words)
    if selected == nil or not selected.ok then
      local why = "internal/build/paths.tl failed"
      if selected == nil then why = selection_trouble end
      log:complain(why)
      return 1
    end
    output = (selected.stdout or ""):gsub("\n$", "")
    if output == "" then
      log:complain("internal/build/paths.tl named no output directory")
      return 1
    end
  end
  local project = Zig.project_cache(output, environment)
  local shared = Zig.global_cache(output, environment)
  if given[1] == "build" then
    -- Patch the vendored trees after taking the snapshot, so any edit to a vendored file during patching is caught
    -- like any other source change.
    local function build(env?: {string:string}): integer
      local whole, _ = Fs.absolute(program)
      local zig_env = Zig.build_environment(shared, whole or program, env or environment)
      local built = Zig.watched(root, function(): integer
        -- A mark left by an earlier stage would report that this run's stage refused the tree even if it never ran.
        if Zig.boots(given) then local _, _ = Fs.remove(output .. refused_name) end
        local manifest, patch_trouble = patch(root, project)
        if manifest == nil then
          log:complain(patch_trouble)
          return 1
        end
        local options: mut {string} = { "-Dpatched=" .. manifest,
          -- Keyed in zig's configuration cache as an option (build.zig
          -- seedCompiler says why); the seed compile reads the variable.
          "-Dbootstrap=" .. (zig_env["COSMIC_BOOTSTRAP"] or "") }
        local build_argv: mut {string} = { program }
        for _, a in ipairs(Zig.build_args(root, project, output,
            given, Proc.cpu_count(), options)) do
          build_argv[#build_argv + 1] = a
        end
        -- On a terminal zig shows its steps itself.
        return Zig.run(build_argv, zig_env, not sys.isatty(2))
      end)
      -- A refusal of a tree that changed during the build does not apply to the current tree.
      if built.moved and Zig.boots(given) then local _, _ = Fs.remove(output .. refused_name) end
      return built.status
    end
    if Zig.boots(given) then
      local booted = Zig.with_lock(output, environment, build)
      if booted ~= 0 and Zig.stage_refused(output) then return Zig.refused_status end
      return booted
    end
    return build()
  end
  local exec_argv: mut {string} = { zig }
  for _, a in ipairs(Zig.build_args(root, project, output, given,
      Proc.cpu_count())) do
    exec_argv[#exec_argv + 1] = a
  end
  local _, trouble, number = sys.execve(program, exec_argv,
    Zig.passthrough_environment(output, environment))
  log:complain(program .. ": " .. tostring(trouble))
  return Zig.exec_status(math.tointeger(number) or 0)
end

--- Calls [`Zig.enter`] with `argv` and this script's path (`arg[0]`).
function Zig.main(argv: {string}): integer
  return Zig.enter(argv, (assert(arg[0], "zig: no script path")))
end

return Zig
