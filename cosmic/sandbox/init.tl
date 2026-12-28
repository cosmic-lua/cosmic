--- A policy for a program held to nothing at all, built from plain typed records and pure functions. A
--- [`Sandbox.Policy`] lists the paths a program reads, writes, runs and creates, the system calls it makes, the
--- environment it sees and the resources it spends. Anything not listed is refused. [`Child.start`] runs a child
--- under a policy (`Child.start(argv, { timeout_ns = limit, policy = p })`). If the policy cannot be met, the program
--- does not start. There is no best-effort mode.
---
--- - [`Sandbox.union`] joins policies into one: it resolves profile grants, joins the letters of a path, unions the
---   lists, and refuses two values for one `set_env` name or one limit.
--- - [`Sandbox.intersect`] returns what stacked layers hold: only what every layer allows. [`Sandbox.held`] returns
---   the policy that [`Sandbox.restrict`] holds this process to.
--- - [`Sandbox.allows`] checks whether a policy gives letters at a path.
--- - [`Sandbox.permits`] checks whether a policy lets a program read, write, run, create or remove a path by its real
---   name ([`Sandbox.real`]), for code that acts for a held program outside the sandbox.
--- - [`Sandbox.profile`] returns what a named profile holds on this host: "system", "programs" and "proc".
--- - [`Sandbox.loaders`] returns what a program needs to read and run to start.
--- - [`Sandbox.restrict`] holds the calling process, and what it starts, to a policy for good.
--- - [`Sandbox.check`] checks whether a policy's values are valid.
---
--- Reading and writing a policy as JSON lives in [`cosmic.policy`]. It is separate from this module so a program that
--- only runs a child under a policy does not carry a JSON reader and a schema checker.
---
---     local policy: Sandbox.Policy = { grants = { { path = "data", letters = "r" } }, setup = { tmp = true } }
---     local merged = assert(Sandbox.union(policy, { grants = { { calls = "fork" } } }))
---     print(Sandbox.paths(merged)[1]!.path, Sandbox.calls(merged)[1]) -- data  fork
---
--- Nothing here raises on a policy's contents. A function that fails returns `nil` and why, under the module's name.
---
--- This module holds the policy's data and the host paths it names. Enforcement belongs to [`Child.start`] for a
--- child and [`Sandbox.restrict`] for the running process. On Linux, they use Landlock for paths (the root of
--- `isolate` file alone, under the `nest` promise, which Landlock's refusal of mounts gives up), a seccomp filter for
--- system calls, and rlimits. A child also uses the namespaces needed by `isolate`, a loopback grant, a `u` grant and
--- `limits.processes`. A `connect` grant needs a network relay run by [`Child.start`]. On Linux it runs in the
--- child's own network; on macOS it runs on the host's loopback behind a token. On macOS, a Seatbelt profile holds
--- both a child and the running process. In a web page, the page's host holds a child to fewer grants
--- ([`Child.start`]).

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local interpreter = require("internal.cosmic.interpreter")
local Proc = require("cosmic.proc")
local Rand = require("cosmic.rand")
local rules = require("cosmic.sandbox.policy")
local Seatbelt = require("cosmic.sandbox.seatbelt")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")

-- What holds the running process lives in the raw process table, under the reserved `internal.cosmic.` namespace (see
-- cosmic/store.tl for why). Its restriction takes the checks (threads, descriptors) with it.
local type raw_process = require("internal.cosmic.process")

local raw = require("internal.cosmic.process")

local record Sandbox
  --- How far a program is isolated from the host
  --- ([`rules.Isolate`]).
  type Isolate = rules.Isolate

  --- A part of what a program may do beyond its basics
  --- ([`rules.Promise`]): `fork`, `jit`, `fattr`, `nest`, `setid`.
  type Promise = rules.Promise

  --- One thing a program may do: reach a path, make system calls beyond its basics, or reach a host
  --- ([`rules.Grant`]).
  type Grant = rules.Grant

  --- A grant of one path, and how it is reached ([`rules.Path`]).
  type Path = rules.Path

  --- A grant of system calls beyond a program's basics ([`rules.Calls`]): `{ calls = "fork" }`.
  type Calls = rules.Calls

  --- A grant of a host the program may reach through the sandbox's relay ([`rules.Connect`]):
  --- `{ connect = "github.com:443" }`.
  type Connect = rules.Connect

  --- A grant of a secret the program uses at one host and never holds ([`rules.Credential`]):
  --- `{ credential = "GH_TOKEN", host = "api.github.com" }`.
  type Credential = rules.Credential

  --- A grant of a profile's grants ([`rules.Profile`]): `{ profile = "system" }`.
  type Profile = rules.Profile

  --- A grant of a variable of the caller's environment ([`rules.Env`]): `{ env = "HOME" }`.
  type Env = rules.Env

  --- A grant of an address of the program's own network ([`rules.Loopback`]): `{ loopback = "127.0.0.2" }`.
  type Loopback = rules.Loopback

  --- A cap on the letters of the other grants at a path and beneath it
  --- ([`rules.Cap`]): `{ at_most = ".git", letters = "r" }`.
  type Cap = rules.Cap

  --- A cap under a grant that gives more, which a kernel layer must hold
  --- apart ([`rules.Live`]).
  type Live = rules.Live

  --- The result of [`Sandbox.check`] or [`Sandbox.allows`]: `ok`, or not `ok` and `why` ([`rules.Verdict`]).
  type Verdict = rules.Verdict

  --- Resource limits on every process the program starts
  --- ([`rules.Limits`]).
  type Limits = rules.Limits

  --- What a program is held to; every field is optional, and what a policy
  --- leaves out it does not have ([`rules.Policy`]).
  type Policy = rules.Policy

  --- What a start sets up for a program, which is not a right: the
  --- variables set, the temporary directory, the user and group, and the
  --- database ([`rules.Setup`]).
  type Setup = rules.Setup

  --- A database a policy runs a program on: its path, and the SHA-256 of
  --- its bytes where the policy is to hold to that ([`rules.Database`]).
  type Database = rules.Database

  --- The kernel layers a child is held by ([`rules.Layers`]).
  type Layers = rules.Layers

  --- A socket family a filter lets a program make ([`rules.Socket`]).
  type Socket = rules.Socket

  --- A namespace a child starts in ([`rules.Namespace`]).
  type Namespace = rules.Namespace

  --- What [`Sandbox.reach`] finds.
  record Reach
    --- Who gives the user its rights: "user" (its own bits, as owner or
    --- group, where it was named), "other", "owner" or "" for no one.
    by: string
    --- With no one, what its owner lacks, as words.
    lacks: string
  end

  --- The file the kernel reads to start a program, past its own bytes
  --- ([`Sandbox.interpreter`]).
  type Interpreter = interpreter.Found

  --- What an xcrun shim starts as under a policy ([`Sandbox.xcrun_start`]).
  record XcrunStart
    --- The developer directory's tool the shim runs, by its real path.
    tool: string
    --- The SDKROOT xcrun would set for it; nil where the environment names
    --- one already or the developer directory holds no macOS SDK.
    sdkroot?: string
    --- When the start is a script whose `#!` interpreter is a shim (named directly or found by /usr/bin/env), this
    --- holds what the tool's argv starts with ahead of the script's arguments. It matches how the kernel and env
    --- would run the shim: the interpreter as the `#!` line names it (or the name, for env), the line's words, and
    --- the script as given. Nil for the shim itself, whose argv is kept.
    argv?: {string}
  end

  --- What [`Sandbox.check`] holds a policy to.
  record CheckOptions
    --- Hold a grant's letters to the order of "rwxcu", each once.
    exact?: boolean
  end

  --- What [`Sandbox.restrict`] takes beside the policy.
  record RestrictOptions
    --- The descriptors above 2 that the process keeps open. Any other open descriptor, except the runtime's own,
    --- makes the call fail. A restriction does not close descriptors, and an open descriptor remains reachable
    --- regardless of the grants.
    fds: {integer}
  end
end

--- What a function returns for a failure of this module: nil and `why`
--- under its name.
local refuse <const> = Failure.refuser("sandbox")

--- Checks whether the values of `p` are valid for a policy. Returns a [`Sandbox.Verdict`] with `ok`, or not `ok` and
--- `why` naming the field by its path (`$.grants[0].letters: ...`, arrays counted from 0). Fields already enforced by
--- types are not rechecked, only what types do not stop: an unknown profile, a letter outside "rwxcu", a malformed
--- address, or a ".." in a path. With `opts.exact`, a grant's `letters` must also be in the order of "rwxcu", each
--- once, as the text [`PolicyJson.decode`] reads. [`Sandbox.union`] takes any order and writes this one.
---
--- Returns a verdict, not a failure: its reason says why a policy is not valid as text, so a verdict that is not `ok`
--- is a result and not an error.
---
---     local verdict = Sandbox.check({ grants = { { path = "x", letters = "xr" } } }, { exact = true })
---     print(verdict.ok, verdict.why) -- false  sandbox: $.grants[0].letters: "xr" is not in the order of "rwxcu", each letter once: "rx"
function Sandbox.check(p: Sandbox.Policy, opts?: Sandbox.CheckOptions): Sandbox.Verdict
  return rules.check(p, opts ~= nil and opts.exact == true)
end

--- Returns the path and letters of a grant written on a command line: `PATH` (read-only), or `PATH:LETTERS` (the
--- letters after the last colon). Both `cosmic sandbox --grant` and `cosmic agent --grant` use this format, and a
--- path containing a colon still accepts letters (`a:b:r`). The letters are not checked here. [`Sandbox.check`]
--- checks them.
---
---     print(Sandbox.split_grant("work:rwc").letters) -- rwc
---     print(Sandbox.split_grant("data").letters) -- r
function Sandbox.split_grant(text: string): Sandbox.Path
  local path, letters = text:match("^(.+):(%a+)$")
  if path == nil or letters == nil then return { path = text, letters = "r" } end
  return { path = path, letters = letters }
end

--- Returns the path grants of `p`, in order.
---
---     local p: Sandbox.Policy = { grants = { { path = "data", letters = "r" }, { calls = "fork" } } }
---     print(#Sandbox.paths(p), Sandbox.paths(p)[1]!.path) -- 1  data
function Sandbox.paths(p: Sandbox.Policy): {Sandbox.Path}
  return rules.paths(p)
end

--- Returns the system calls granted by `p` beyond a program's basics, in order.
---
---     local p: Sandbox.Policy = { grants = { { path = "data", letters = "r" }, { calls = "fork" } } }
---     print(table.concat(Sandbox.calls(p), ",")) -- fork
function Sandbox.calls(p: Sandbox.Policy): {Sandbox.Promise}
  return rules.calls(p)
end

--- Returns whether `p` lets its program build sandboxes of its own by granting `{ calls = "nest" }`.
---
---     print(Sandbox.nests({ grants = { { calls = "nest" } } })) -- true
function Sandbox.nests(p: Sandbox.Policy): boolean
  return rules.nests(p)
end

--- Returns the "host:port" hosts granted by `p`, in order.
---
---     local p: Sandbox.Policy = { grants = { { path = "data", letters = "r" }, { connect = "github.com:443" } } }
---     print(table.concat(Sandbox.connects(p), ",")) -- github.com:443
function Sandbox.connects(p: Sandbox.Policy): {string}
  return rules.connects(p)
end

--- Returns the credential grants of `p`, in order.
---
---     local p: Sandbox.Policy = { grants = { { credential = "GH_TOKEN", host = "api.github.com" } } }
---     print(Sandbox.credentials(p)[1]!.host) -- api.github.com
function Sandbox.credentials(p: Sandbox.Policy): {Sandbox.Credential}
  return rules.credentials(p)
end

--- Returns whether `p` reaches the network through a relay by holding a `connect` or `credential` grant.
---
---     print(Sandbox.relayed({ grants = { { connect = "github.com:443" } } })) -- true
function Sandbox.relayed(p: Sandbox.Policy): boolean
  return rules.relayed(p)
end

--- Returns the profiles named by `p`, in order. Returns an empty list for a merged policy, where profiles are already
--- expanded into their grants.
---
---     local p: Sandbox.Policy = { grants = { { profile = "system" }, { path = "data", letters = "r" } } }
---     print(table.concat(Sandbox.profiles(p), ",")) -- system
function Sandbox.profiles(p: Sandbox.Policy): {string}
  return rules.profiles(p)
end

--- Returns the caller's environment variables passed through by `p`, in order.
---
---     local p: Sandbox.Policy = { grants = { { env = "HOME" }, { env = "LANG" } } }
---     print(table.concat(Sandbox.env(p), ",")) -- HOME,LANG
function Sandbox.env(p: Sandbox.Policy): {string}
  return rules.env(p)
end

--- Returns the 127/8 addresses that `p` gives to the program's own network, in order.
---
---     local p: Sandbox.Policy = { grants = { { loopback = "127.0.0.2" } } }
---     print(table.concat(Sandbox.loopback(p), ",")) -- 127.0.0.2
function Sandbox.loopback(p: Sandbox.Policy): {string}
  return rules.loopback(p)
end

--- Returns the caps of `p`, in order.
---
---     local p: Sandbox.Policy = { grants = { { path = ".", letters = "rw" }, { at_most = ".git", letters = "r" } } }
---     print(Sandbox.caps(p)[1]!.at_most) -- .git
function Sandbox.caps(p: Sandbox.Policy): {Sandbox.Cap}
  return rules.caps(p)
end

--- Returns the caps of `merged` that lie under a grant giving more letters than the cap allows, each paired with the
--- deepest such grant. These are the caps a kernel layer must enforce separately. A relative path is resolved under
--- `base` when `base` is given. A cap and a grant for the same path, one relative and one absolute, are not matched
--- here: merge [`Sandbox.named`] first.
---
---     local merged = assert(Sandbox.union({ grants = { { path = ".", letters = "rw" }, { at_most = ".git", letters = "r" } } }))
---     local live = Sandbox.live_caps(merged)[1]!
---     print(live.cap.at_most, live.over, live.under.path) -- .git  w  .
function Sandbox.live_caps(merged: Sandbox.Policy, base?: string): {Sandbox.Live}
  return rules.live_caps(merged, base)
end

--- Returns a copy of `p` with each relative path in its grants, caps, and grant `from` fields resolved beneath `base`
--- (the absolute directory the program runs in). Every other field stays as it is. Merge the result with
--- [`Sandbox.union`] to match a cap and a grant for the same path when one is relative and the other is absolute,
--- which merging as written leaves apart.
---
---     local p = Sandbox.named({ grants = { { path = "/srv/data", letters = "rw" }, { at_most = "data", letters = "r" } } }, "/srv")
---     local merged = assert(Sandbox.union(p))
---     print(Sandbox.paths(merged)[1]!.letters) -- r
function Sandbox.named(p: Sandbox.Policy, base: string): Sandbox.Policy
  return rules.named(p, base)
end

--- Returns why the caps of `merged` cannot be held by what its grants reach, or nil if they can. A cap must name an
--- existing path by its real path. On Linux, a grant reached through a link or from `from` whose real path lies
--- beneath or above a cap, while its name does not, must give no letter the cap leaves out. The merge matches caps
--- and grants by name, while a Landlock rule or bind holds the file.
---
--- For the same reason, a grant that writes must not reach another name (a hard link) of a file a cap holds. A name
--- that may lie where this process cannot read counts as one: beneath a cap for a file the grant reaches, or beneath
--- the grant in a directory this process may enter or owns. On Linux, a grant that gives more than a cap must also
--- reach no other mount that shows what the cap holds.
---
--- Every file beneath the caps is checked by its stat. If one has a name outside the caps, or a directory beneath the
--- caps cannot be read, every file beneath the grants that write is checked too. A relative path is resolved under
--- `base`, or this process's working directory.
---
---     local merged = assert(Sandbox.union({ grants = { { path = "/", letters = "r" }, { at_most = "/", letters = "r" } } }))
---     print(Sandbox.caps_unreached(merged)) -- nil
function Sandbox.caps_unreached(merged: Sandbox.Policy, base?: string): string?
  return rules.caps_unreached(merged, base)
end

--- Returns the policy for profile `name` on this host, or nil and a Failure if `name` is unknown or this host cannot
--- provide it. The paths come from the running host when the profile is resolved (here or in [`Sandbox.union`]), so a
--- policy merged on one OS and started on another carries the first host's paths.
---
--- - "system": grants read-only access (`r`) to the host's programs, libraries and the files a libc reads to start,
---   each only where it exists. On Linux, this grants `r` on /usr, the library and binary directories,
---   /etc/ld.so.cache, nsswitch.conf, passwd, group, localtime, and the null, zero and random devices. The loader
---   maps libraries without `x`, and [`Child.start`] grants the program a policy starts. Another program run by path
---   needs its own grant, though readable code can still run if mapped, as the ELF loader does. On macOS, it uses
---   macOS's own list instead (/usr, /bin, /sbin, the system frameworks, dyld's cryptexes and state, the accounts and
---   time zone, and the same devices). A policy naming "system" is held to this same list on macOS without being
---   merged, so the profile means the same given directly, merged or through [`PolicyJson.decode`].
--- - "programs": grants `rx` to run the host's programs, on /usr, /bin, /sbin and the library directories that hold
---   the loader (on macOS, /usr, /bin and /sbin), so a shell can run the tools it names. A shell runs most tools in
---   child processes, which no profile grants. Add `{ calls = "fork" }` beside "programs"
---   (`cosmic sandbox --programs` does), or the shell cannot fork.
--- - "proc": grants the kernel's process information: `r` on /proc on Linux, and nothing on macOS, where sysctl
---   reports it with no file to grant. A policy naming "proc" reads the same on both. This exposes every process's
---   entries, not only this one's; `isolate` "proc" is separate and gives the sandbox a /proc of its own.
---
---     local system = Sandbox.paths(assert(Sandbox.profile("system")))[1]!
---     print(system.path, system.letters) -- /usr  r (Linux and macOS)
---     local proc = Sandbox.paths(assert(Sandbox.profile("proc")))[1]
---     print(if proc ~= nil then proc.path else nil end) -- /proc (nil on macOS)
function Sandbox.profile(name: string): (Sandbox.Policy) | (nil, Failure)
  return rules.profile(name)
end

--- Returns a [`Sandbox.Database`] for `path` with the SHA-256 of its current bytes, or nil and a Failure if the file
--- cannot be read. [`Child.start`] runs a program on this database only while the file matches that digest. A
--- database named by path alone (`{ path = ... }`) has no digest check; use this function to attach one.
---
---     local db = assert(Sandbox.database("/etc/hostname"))
---     print(#db.sha256!) -- 64
function Sandbox.database(path: string): (Sandbox.Database) | (nil, Failure)
  return rules.database(path)
end

--- Returns the union of the given policies, or nil and a Failure if they conflict or contain invalid values. Each
--- policy's profile grants are resolved ([`Sandbox.profile`]) and added before the policy's own grants.
---
--- Path grants are joined by path and `from`. Each path is cleaned first ("a//b/./c/" becomes "a/b/c"); ".." is
--- refused because cleaning it could name a different directory than the kernel resolves after a link. The letters
--- for a path are the union of each grant's letters, ordered as "rwxcu" regardless of input order.
---
--- Lists become deduplicated, sorted unions, and `tmp` holds if any policy sets it. Each limit, `user`, `group`,
--- `mark` and `database` takes the one value given, and two different values fail. Two different values for one
--- `set_env` name also fail, without printing the values since they may be secrets. A name with a value in one policy
--- and a digest in another must have the value's digest.
---
--- The result has no profile grant, includes every list and table (empty or not), and includes "proc" whenever
--- `isolate` has "file", which implies it. This is the form [`PolicyJson.encode`] writes and [`Child.start`] accepts.
--- Values that the policy type does not reject (an unknown profile, a letter outside "rwxcu", a malformed address)
--- fail naming their field, as [`PolicyJson.decode`] does.
---
---     local a: Sandbox.Policy = { grants = { { path = "/srv", letters = "x" }, { calls = "fork" } } }
---     local b: Sandbox.Policy = { grants = { { path = "/srv", letters = "r" }, { calls = "fork" }, { calls = "jit" } } }
---     local merged = assert(Sandbox.union(a, b))
---     print(Sandbox.paths(merged)[1]!.letters, table.concat(Sandbox.calls(merged), ",")) -- rx  fork,jit
function Sandbox.union(...: Sandbox.Policy): (Sandbox.Policy) | (nil, Failure)
  return rules.merge(...)
end

--- Returns the intersection of the given policies, keeping only what every policy allows, just as the kernel stacks
--- Landlock rulesets and seccomp filters. [`Sandbox.union`] builds one layer; this computes the meet of layers,
--- giving the effective policy of a child started under it or a process restricted by each layer in turn
--- ([`Sandbox.restrict`]). Returns nil and a Failure if no layer is given or if [`Sandbox.union`] refuses a layer.
---
--- Each policy is merged first:
---
--- - A path keeps only the letters every layer gives it. A grant with `from` meets only a grant with the same path
---   and source.
--- - `calls`, `credential`, `env` and `loopback` keep only the members every layer names.
--- - A `connect` target is what every layer's targets reach.
--- - `isolate` is the union, since more isolation gives fewer rights.
--- - `tmp` holds only if every layer has it, and `whole` holds if any layer has it.
--- - Each limit is the lowest value given.
--- - Start settings that are not rights join as in a union: `set_env`, `user`, `group`, `database` and `mark`,
---   failing if layers disagree.
---
--- Paths are matched as written after cleaning, while the kernel matches the files they name. Links (`/lib` to
--- `/usr/lib`) and relative paths from different directories are not resolved, so pass real, absolute paths when the
--- result must be exact. A `connect` target of "*" matches names alone, since the relay opens no address or tailnet
--- node by it.
---
---     local a: Sandbox.Policy = { grants = { { path = "/srv", letters = "rwx" }, { connect = "*:443" } } }
---     local b: Sandbox.Policy = { grants = { { path = "/srv/data", letters = "r" }, { connect = "api.github.com:*" } } }
---     local both = assert(Sandbox.intersect(a, b))
---     local path = Sandbox.paths(both)[1]!
---     print(path.path, path.letters, Sandbox.connects(both)[1]) -- /srv/data  r  api.github.com:443
function Sandbox.intersect(...: Sandbox.Policy): (Sandbox.Policy) | (nil, Failure)
  return rules.intersect(...)
end

--- Reports whether `policy` allows each of `letters` at `path`, as Landlock reads its grants. Returns a
--- [`Sandbox.Verdict`] that is `ok` when a grant on `path` or a directory above it gives every letter. Otherwise `ok`
--- is false and `why` gives the reason.
---
--- Merges `policy` first, so it may grant profiles. Compares `path` as written after cleaning. To check a real file,
--- resolve its links first, because the kernel reads the path it opens. Checks each letter at `path` itself. To check
--- whether a file may be created or removed, pass its parent directory with `c`. Landlock grants `c` beneath a
--- directory, and a `c` grant on a plain file gives nothing. Refuses empty `letters` or letters outside "rwxcu".
---
--- Use this check as a second layer for code in a process without a kernel layer, never as the only layer. A verdict
--- that is not `ok` means "no", not a failure or an error.
---
---     local p = { grants = { { path = "/srv", letters = "rw" } } }
---     print(Sandbox.allows(p, "/srv/a/b", "r").ok, Sandbox.allows(p, "/etc", "r").ok) -- true  false
function Sandbox.allows(policy: Sandbox.Policy, path: string, letters: string): Sandbox.Verdict
  local merged, why = rules.merge(policy)
  if merged == nil then return { ok = false, why = tostring(why) } end
  return rules.allows(merged, path, letters)
end

--- Returns the real path of the absolute `path` with links followed. If `path` does not exist yet, returns the real
--- path of the nearest existing parent directory joined with the remaining components. Returns nil and a Failure if
--- `path` is not absolute, if the missing tail contains `.` or `..`, or if an existing component does not resolve (a
--- dangling link, which a create would follow out of a grant).
---
---     print(Sandbox.real("/tmp/not-yet/file")) -- /private/tmp/not-yet/file on macOS
function Sandbox.real(path: string): (string) | (nil, Failure)
  if path:sub(1, 1) ~= "/" then
    return nil, Failure.new("sandbox: " .. path .. " is not an absolute path")
  end
  local real: string? = nil
  local rest, at = "", path
  while real == nil do
    local found, _ = Fs.absolute(at)
    real = found
    if real == nil then
      local name = Fs.basename(at)
      if name == ".." or name == "." then
        return nil, Failure.new("sandbox: " .. path .. ": a " .. name .. " below existing files has no real path")
      end
      -- mutation: redundant: `/` always resolves; without this a system where it did not would be asked forever
      if at == Fs.dirname(at) then
        return nil, Failure.new("sandbox: " .. path .. ": no directory above it resolves")
      end
      local there, _ = sys.lstat(at)
      if there ~= nil then
        return nil, Failure.new("sandbox: " .. at .. " exists but does not resolve, such as a dangling link")
      end
      rest = "/" .. name .. rest
      at = Fs.dirname(at)
    end
  end
  return (if real == "/" then "" else real end) .. rest
end

--- The letter [`Sandbox.permits`] asks for each of its actions, and
--- whether it is asked of the directory that holds the name.
local ACTIONS <const>: {string:{letter: string, directory: boolean}} = {
  read = { letter = "r", directory = false }, write = { letter = "w", directory = false },
  run = { letter = "x", directory = false }, create = { letter = "c", directory = true },
  remove = { letter = "c", directory = true },
}

--- Checks whether `policy` allows a sandboxed program to perform `action` at the absolute `path`. Returns the real
--- path it checked, or nil and a Failure. `action` is "read", "write", "run", "create" or "remove".
---
--- - "create" and "remove" require `c` on the parent directory, as Landlock grants it. They do not follow a link at
---   the last component, matching unlink and create.
--- - "write" to a path that does not exist yet requires `w` and `c` on its parent directory, since writing creates
---   the file and a grant on the path alone named the file that was there.
--- - Every other case checks the path's real name ([`Sandbox.real`]), so a link out of a grant is checked at its
---   target and a dangling link is refused.
---
--- Each grant is resolved to its real path on this call, with relative grants resolved from `cwd` (or this process's
--- working directory if nil). The kernel resolved grants once at start, so pass a policy with the start-time real
--- paths if the program can change what a grant's path names. The policy is merged first ([`Sandbox.union`]); one
--- that does not merge permits nothing. A grant with `from`, and a grant of "/tmp" itself when the policy isolates
--- files and has its own `tmp`, name different files inside the sandbox than outside; they permit nothing here and a
--- refusal names them. A grant beneath /tmp is the host's directory, bound in, so it counts. /proc is refused because
--- outside its own pid namespace it is this process's /proc.
---
--- Use this as a second layer, never the only one, when code acts for a held program in a process that no kernel
--- layer holds. The program runs beside it and can change a name between the check and its use. Act through
--- [`Sandbox.dir`], which opens the real name this returns with no link followed. [`Sandbox.allows`] is the plain
--- rule under it.
---
---     local policy: Sandbox.Policy = { grants = { { path = "/srv/data", letters = "rwc" } } }
---     print(Sandbox.permits(policy, "/srv/data/new.txt", "create")) -- /srv/data/new.txt
---     print(Sandbox.permits(policy, "/srv/other", "read")) -- nil  sandbox: ...
function Sandbox.permits(policy: Sandbox.Policy, path: string, action: string, cwd?: string): (string) | (nil, Failure)
  local asked = ACTIONS[action]
  if asked == nil then
    return nil, Failure.new(string.format("sandbox: %q is not an action: read, write, run, create or remove", action))
  end
  local merged, why = rules.merge(policy)
  if merged == nil then return nil, why end
  local setup = merged.setup or {}
  local letter, of_directory = asked.letter, asked.directory
  local creates = false
  local real = ""
  if of_directory or action == "write" then
    local name = Fs.basename(path)
    local holder, holder_why = Sandbox.real(Fs.dirname(path))
    if holder == nil then return nil, holder_why end
    if name == "." or name == ".." or name == "" or name == "/" then
      return nil, Failure.new("sandbox: " .. path .. " does not name a file in a directory")
    end
    real = holder .. "/" .. name
    if action == "write" then
      local there, _ = sys.lstat(real)
      if there == nil then
        creates = true
      else
        local resolved, resolve_why = Sandbox.real(path)
        if resolved == nil then return nil, resolve_why end
        real = resolved
      end
    end
  else
    local resolved, resolve_why = Sandbox.real(path)
    if resolved == nil then return nil, resolve_why end
    real = resolved
  end
  local named = if real == "" then "/" else real end
  if named == "/proc" or named:sub(1, 6) == "/proc/" then
    return nil, Failure.new("sandbox: " .. named .. ": /proc is this process's own outside a sandbox's pid namespace")
  end
  local isolated_tmp = false
  for _, kind in ipairs(merged.isolate or {}) do
    if kind == "file" and setup.tmp == true then isolated_tmp = true end
  end
  local base = cwd
  if base == nil then
    local here, _ = sys.getcwd()
    base = here
  end
  -- A new name has no grant of its own yet: its `w`, as its `c`, comes
  -- from its directory's.
  local checked = if of_directory or creates then Fs.dirname(named) else named end
  local grants: mut {Sandbox.Grant} = {}
  local skipped: mut {string} = {}
  for _, grant in ipairs(rules.paths(merged)) do
    local at = grant.path
    if at:sub(1, 1) ~= "/" and base ~= nil then
      at = base .. (if base:sub(-1) == "/" then "" else "/" end) .. at
    end
    -- The start reads "/tmp" and "tmp" alike as the letters of its own /tmp.
    local own_tmp = isolated_tmp and grant.from == nil and (grant.path == "/tmp" or grant.path == "tmp")
    if grant.from ~= nil or own_tmp then
      -- Its real name, as `checked` is one: /tmp is /private/tmp on macOS.
      local real_at, _ = Sandbox.real(at)
      local held = real_at or at
      local covers = held == "" or held == "/" or checked == held or checked:sub(1, #held + 1) == held .. "/"
      if covers then
        local why_skipped = if own_tmp then "is the sandbox's own /tmp" else "has from" end
        skipped[#skipped + 1] = string.format("%q %s", grant.path, why_skipped)
      end
    else
      local resolved, _ = Fs.absolute(at)
      grants[#grants + 1] = { path = resolved or at, letters = grant.letters }
    end
  end
  -- A cap takes back beneath it what the grants above give.
  for _, cap in ipairs(rules.caps(merged)) do
    local at = cap.at_most
    if at:sub(1, 1) ~= "/" and base ~= nil then
      at = base .. (if base:sub(-1) == "/" then "" else "/" end) .. at
    end
    local real_at, _ = Sandbox.real(at)
    grants[#grants + 1] = { at_most = real_at or at, letters = cap.letters }
  end
  local verdict = rules.allows({ grants = grants }, checked, letter)
  if verdict.ok and creates then
    -- Opening a new name to write it needs w on it and c in its directory.
    verdict = rules.allows({ grants = grants }, checked, "c")
  end
  if not verdict.ok then
    local note = ""
    if #skipped > 0 then
      note = " (" .. table.concat(skipped, ", ") .. ", so names other files inside the sandbox)"
    end
    return nil, Failure.new(string.format("sandbox: the policy does not permit %s %s: %s%s", action, named, verdict.why, note))
  end
  return named
end

--- Returns an open [`Fs.Dir`] and the entry name for `action` on the absolute `path`. It checks `path` with
--- [`Sandbox.permits`] and opens the parent directory at the real path with no link anywhere on its path
--- ([`Fs.dir`]). Because a descriptor holds the directory and each operation names one entry with no link followed, a
--- program cannot redirect the operation out of what was checked by moving the directory or swapping in a link after
--- it opens. If a link is swapped in before it opens, the call fails. Act through the [`Fs.Dir`] by the returned name
--- (`read`, `write`, `status`, `mkdir`) and close it.
---
--- `action` is "read", "write" or "create", the operations [`Fs.Dir`] supports. Writing through [`Fs.Dir`] creates a
--- new file and renames it over the entry, so "write" requires `c` on the directory beside `w`, as Landlock does.
--- Returns nil and a Failure if `policy` does not permit the action, if `path` is "/", or if a link is met on the way
--- (a name changed since the check).
---
---     local policy: Sandbox.Policy = { grants = { { path = "/srv/data", letters = "rwc" } } }
---     local dir, name = Sandbox.dir(policy, "/srv/data/note.txt", "write")
---     if dir == nil then error(name) end
---     local _ <close> = dir
---     assert(dir:write(name, "kept"))
function Sandbox.dir(policy: Sandbox.Policy, path: string, action: string, cwd?: string): (Fs.Dir, string) | (nil, Failure)
  if action ~= "read" and action ~= "write" and action ~= "create" then
    return refuse("dir: " .. string.format("%q", action) .. " is not a directory action: read, write or create")
  end
  local real, why = Sandbox.permits(policy, path, action, cwd)
  if real == nil then return nil, why end
  if real == "/" then return refuse("dir: / has no parent directory") end
  -- The write renames a file it makes over the name.
  if action == "write" then
    local made, made_why = Sandbox.permits(policy, real, "create", cwd)
    if made == nil then
      return nil, Failure.new(tostring(made_why) .. " (a write through a directory creates a file and renames it over the target)")
    end
  end
  local opened, failure = Fs.dir(Fs.dirname(real))
  if opened == nil then return nil, Failure.new("sandbox: " .. tostring(failure)) end
  return opened, Fs.basename(real)
end

--- The policies [`Sandbox.restrict`] has held this process to, merged,
--- in the order it was given them.
local restricted: mut {Sandbox.Policy} = {}

--- What [`Sandbox.held`] returns, rebuilt as each restriction adds a layer.
local held_now: Sandbox.Policy? = nil

--- Records `merged` (the paths, caps, calls and limits [`Sandbox.restrict`] just held this process to) with `extra`
--- grants beside its own. Each relative path is made absolute against the directory it was opened from.
local function record_held(merged: Sandbox.Policy, extra: {Sandbox.Path})
  local cwd, _ = sys.getcwd()
  local grants: mut {Sandbox.Grant} = {}
  for _, list in ipairs({ rules.paths(merged), extra }) do
    for _, grant in ipairs(list) do
      local path = grant.path
      if path:sub(1, 1) ~= "/" and cwd ~= nil then path = cwd .. "/" .. path end
      grants[#grants + 1] = { path = path, letters = grant.letters, from = grant.from }
    end
  end
  for _, cap in ipairs(rules.caps(merged)) do
    local path = cap.at_most
    if path:sub(1, 1) ~= "/" and cwd ~= nil then path = cwd .. "/" .. path end
    grants[#grants + 1] = { at_most = path, letters = cap.letters }
  end
  for _, promise in ipairs(rules.calls(merged)) do
    grants[#grants + 1] = { calls = promise }
  end
  local held, _ = rules.merge({ grants = grants, limits = merged.limits })
  if held == nil then return end
  restricted[#restricted + 1] = held
  held_now = rules.intersect(table.unpack(restricted))
end

--- Returns the policy this process holds itself to: the intersection ([`Sandbox.intersect`]) of every policy applied
--- by [`Sandbox.restrict`], or nil if none was applied. Each restriction records its relative paths made absolute
--- against the directory the call was made in, where the kernel opened them. On macOS it also includes the runtime
--- grants the profile adds (the store's files, this program's and its core's). This does not include a policy that
--- [`Child.start`] put this process under. What starts a program tells it what it needs to know of that.
---
---     print(Sandbox.held()) -- nil, in a process never restricted
function Sandbox.held(): Sandbox.Policy?
  return held_now
end

--- Returns the rlimits that `limits` sets for each process, keyed by the names [`Child.start`] and
--- [`Sandbox.restrict`] use. `nofile` is `open_files` or 1024 (this process's hard limit if that is lower), `core` is
--- 0, and `fsize` and `cpu` are set when `limits` gives them.
---
---     print(Sandbox.rlimits({ cpu_seconds = 5 })["cpu"]) -- 5
function Sandbox.rlimits(limits?: Sandbox.Limits): mut {string:integer}
  return rules.rlimits(limits)
end

--- Returns the size in bytes of a sandbox's own /tmp under `limits`: its [`tmp_bytes`], or 256 MiB.
---
---     print(Sandbox.tmp_bytes({ tmp_bytes = 65536 })) -- 65536
function Sandbox.tmp_bytes(limits?: Sandbox.Limits): integer
  return rules.tmp_bytes(limits)
end

--- How deep a chain of `#!` interpreters [`Sandbox.loaders`] follows,
--- as the kernel does (it follows four).
local MAX_CHAIN <const> = 4

--- The file the kernel reads to start a program ([`internal.cosmic.interpreter`]).
local interpreter_of <const> = interpreter.of

--- `path` made absolute against `cwd` (the process's own when nil).
local function absolute(path: string, cwd?: string): (string) | (nil, Failure)
  if path:sub(1, 1) == "/" then return path end
  local base = cwd
  if base == nil then
    local got, why = sys.getcwd()
    if got == nil then return nil, Failure.new(tostring(why)) end
    base = got
  end
  return base .. "/" .. path
end

--- Returns what the program at `path` names to read after its own bytes: a script's `#!` interpreter with the words
--- that follow it, or an ELF loader. Returns nil if the file names neither or cannot be read.
---
---     print(Sandbox.interpreter("/cosmic/no/such/program") == nil) -- true
function Sandbox.interpreter(path: string): Sandbox.Interpreter?
  return interpreter_of(path)
end

--- Returns the search path env(1) uses when the environment has no PATH. This matches execvp: /usr/bin:/bin on macOS,
--- and /usr/local/bin:/bin:/usr/bin on Linux (glibc uses /bin:/usr/bin and musl prepends /usr/local/bin, which is
--- harmless when nothing is found there).
local function default_path(): string
  if rules.on_macos() then return "/usr/bin:/bin" end
  return "/usr/local/bin:/bin:/usr/bin"
end

--- Returns whether every entry in `search` (a PATH) is absolute. An empty or relative entry names a directory
--- relative to where env runs, which cannot be searched here.
local function all_absolute(search: string): boolean
  for dir in (search .. ":"):gmatch("([^:]*):") do
    if dir:sub(1, 1) ~= "/" then return false end
  end
  return true
end

--- Returns the program name from a `#!/usr/bin/env name` line when `found` is an env interpreter and the rest of the
--- line is a lone name. Returns nil for any other line (an option, a variable, more words, or a path).
local function env_name(found: Sandbox.Interpreter): string?
  if found.path:match("[^/]+$") ~= "env" then return nil end
  local rest = found.rest
  if rest == "" or rest:find("[%s/=]") ~= nil or rest:sub(1, 1) == "-" then return nil end
  return rest
end

--- The link macOS's /bin/sh reads to find the shell it runs.
local SH_VARIANT <const> = "/private/var/select/sh"

--- The library every xcrun shim of macOS's /usr/bin links, by the path
--- its load command names.
local XCSELECT <const> = "/usr/lib/libxcselect.dylib"

--- The most of a program [`xcrun_shim`] reads: a shim is about 120 KB,
--- its load commands in the first pages of each slice.
local SHIM_HEAD <const> = 262144

--- Returns whether `real` (a program in /usr/bin) is a macOS xcrun shim (git, python3, make, clang, ...). A shim
--- links libxcselect, which finds the tool it runs in the developer directory.
local function xcrun_shim(real: string): boolean
  if not rules.on_macos() or real:match("^/usr/bin/[^/]+$") == nil then return false end
  -- These two link libxcselect to choose the developer directory, not to
  -- run a tool of it.
  if real == "/usr/bin/xcrun" or real == "/usr/bin/xcode-select" then return false end
  local fd, _ = sys.open(real, sys.O_RDONLY | sys.O_NONBLOCK)
  if fd == nil then return false end
  local head, _ = sys.read(fd, SHIM_HEAD)
  local _, _ = sys.close(fd)
  return head ~= nil and head:find(XCSELECT, 1, true) ~= nil
end

--- Returns the developer directory where xcrun finds tools: `env`'s DEVELOPER_DIR, else the one xcode-select chose
--- (/var/db/xcode_select_link), else the Command Line Tools directory. Returns nil if DEVELOPER_DIR is not an
--- absolute path.
local function developer_dir(env?: {string:string}): string?
  local developer = if env ~= nil then env["DEVELOPER_DIR"] else nil end
  if developer ~= nil then
    if developer:sub(1, 1) == "/" then return developer end
    return nil
  end
  local chosen, _ = sys.realpath("/var/db/xcode_select_link")
  return chosen or "/Library/Developer/CommandLineTools"
end

--- Returns whether `real` (a real path) and every directory above it are owned by root and not writable by group or
--- others. This identifies files only root could have placed, like Xcode and Command Line Tools.
local function root_held(real: string): boolean
  local at = real
  while true do
    local found, _ = sys.stat(at)
    if found == nil or found.uid ~= 0 or (found.mode & 18) ~= 0 then return false end
    if at == "/" then return true end
    at = at:match("^(.*)/[^/]*$") or "/"
    if at == "" then at = "/" end
  end
end

--- Returns the real path of the tool that the xcrun shim `name` runs, searched in [`developer_dir`]'s usr/bin and
--- then its default toolchain's usr/bin. The file must be a program anyone can execute. Returns nil if no such tool
--- is found.
local function xcrun_tool(name: string, env?: {string:string}): string?
  local developer = developer_dir(env)
  if developer == nil then return nil end
  for _, at in ipairs({ developer .. "/usr/bin/" .. name,
      developer .. "/Toolchains/XcodeDefault.xctoolchain/usr/bin/" .. name }) do
    local real, _ = sys.realpath(at)
    if real ~= nil then
      local found, _ = sys.stat(real)
      if found ~= nil and found.kind == "file" and (found.mode & 73) == 73 then return real end
    end
  end
  return nil
end

--- Returns what the xcrun shim at `real` needs in its place ([`Sandbox.xcrun_start`]), or nil if no tool in `env`'s
--- developer directory can stand for it.
local function shim_start(real: string, env?: {string:string}): Sandbox.XcrunStart?
  local tool = xcrun_tool(assert(real:match("[^/]+$")), env)
  if tool == nil then return nil end
  if env ~= nil and env["DEVELOPER_DIR"] ~= nil and not root_held(tool) then return nil end
  if env ~= nil and env["SDKROOT"] ~= nil then return { tool = tool } end
  local developer = assert(developer_dir(env), "xcrun_tool found a developer directory")
  for _, sdk in ipairs({ developer .. "/SDKs/MacOSX.sdk",
      developer .. "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" }) do
    local found, _ = sys.realpath(sdk)
    if found ~= nil then return { tool = tool, sdkroot = found } end
  end
  return { tool = tool }
end

--- Returns the tool ([`xcrun_tool`]) and SDKROOT that an xcrun shim would use when `path` is a macOS /usr/bin xcrun
--- shim (git, python3, make, clang, ...), or nil otherwise. `path` is relative to `cwd` (this process's directory
--- when nil), and `env` is the environment the program will run in. If `env` sets DEVELOPER_DIR, the tool must be
--- owned by root in directories only root can write ([`root_held`]), like Command Line Tools and App Store Xcode.
--- This stops the environment from steering a start to a file someone else placed. The developer directory chosen by
--- xcode-select is root's choice (its link is in /var/db) and is trusted regardless of owner, since a CI runner's
--- Xcode belongs to the runner user. The SDK is the real path of the developer directory's macOS SDK (Command Line
--- Tools' SDKs/MacOSX.sdk or Xcode's platform SDK). It is nil if `env` already sets SDKROOT or neither SDK exists.
---
--- A policy start runs the tool with that SDKROOT and the given argv, because the shim itself needs more than a start
--- grants ([`Sandbox.loaders`]). The start grants only the tool. Anything else the tool reads in the developer
--- directory (git's libexec, python3's framework, clang's SDK) must be granted by the policy. If a script's `#!` line
--- names a shim, or names /usr/bin/env with a name that resolves to a shim on an absolute PATH, it starts that shim's
--- tool with the script ([`XcrunStart`]'s `argv`). xcrun itself, TOOLCHAINS, and env with flags (`-S`) or extra words
--- after the name are not followed.
---
--- A shim that the program runs in turn (such as git from a shell or cc from make) runs as itself. It works under the
--- "system" and "programs" profiles, `fork`, the policy's `tmp`, and `rx` on the enclosing developer directory:
--- /Library/Developer/CommandLineTools, or the whole Xcode .app (xcodebuild loads frameworks beside its Developer
--- directory) with `r` on /Library/Preferences/com.apple.dt.Xcode.plist, which records that the license was agreed
--- to. Without `tmp`, cc has no directory for its temporary files and fails, and each Xcode shim runs xcodebuild
--- again to find its tool, which takes seconds.
---
---     print(Sandbox.xcrun_start("/bin/sh")) -- nil
function Sandbox.xcrun_start(path: string, cwd?: string, env?: {string:string}): Sandbox.XcrunStart?
  local whole, _ = absolute(path, cwd)
  if whole == nil then return nil end
  local real, _ = sys.realpath(whole)
  if real == nil then return nil end
  if xcrun_shim(real) then return shim_start(real, env) end
  -- A script: the kernel runs its absolute interpreter with the line's
  -- words, split at white space, and /usr/bin/env runs the name it finds
  -- on an absolute PATH, each with the script.
  local found = Sandbox.interpreter(real)
  if found == nil or not rules.on_macos() or found.path:sub(1, 1) ~= "/" then return nil end
  -- As the kernel's exec, which refuses a script no one may execute.
  local script, _ = sys.stat(real)
  if script == nil or (script.mode & 73) == 0 then return nil end
  local interpreter_real, _ = sys.realpath(found.path)
  if interpreter_real == nil then return nil end
  local words: mut {string} = {}
  local shim = interpreter_real
  -- TODO: follow env's `-S` and words after the name, which env_name
  -- leaves to env, whose shim then fails under the profile.
  local name = env_name(found)
  if name ~= nil and interpreter_real == "/usr/bin/env" then
    local search = (env and env["PATH"]) or default_path()
    if not all_absolute(search) then return nil end
    local on_path, _ = Proc.find(name, search)
    if on_path == nil then return nil end
    local real_path, _ = sys.realpath(on_path)
    if real_path == nil then return nil end
    shim = real_path
  else
    for word in found.rest:gmatch("[^ \t]+") do
      words[#words + 1] = word
    end
  end
  if not xcrun_shim(shim) then return nil end
  local start = shim_start(shim, env)
  if start == nil then return nil end
  local argv: mut {string} = { if name ~= nil and interpreter_real == "/usr/bin/env" then name else found.path end }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  argv[#argv + 1] = path
  return { tool = start.tool, sdkroot = start.sdkroot, argv = argv }
end

--- Returns the real paths (with no links) that the program at `path` needs to start: the program itself, its `#!`
--- interpreter or ELF PT_INTERP loader, and each further interpreter as far as the kernel follows. A policy must
--- grant `r` and `x` on these files for the program to start. `path` is relative to `cwd` (this process's directory
--- when nil). Returns nil and a Failure if the program or an interpreter it names does not exist.
---
--- On macOS, /bin/sh is followed by the shell that /private/var/select/sh names. An xcrun shim in /usr/bin (git,
--- python3, make, ...) fails and names the tool to start instead if one is found, because the shim needs more than
--- the files a start reads ([`Sandbox.xcrun_start`] returns what a policy start runs in its place). If `env` (the
--- environment the program will run in) sets DEVELOPER_DIR, that directory is used as the developer directory.
---
--- A script starting with `#!/usr/bin/env python3` names /usr/bin/env, and the program env finds is part of its start
--- too. When `env` is given, the result also lists that program (found on `env`'s PATH, or /bin:/usr/bin without one)
--- and its interpreters after env's. If PATH does not contain the program, this call fails instead of waiting for the
--- script to run. Without `env`, the list stops at env's own files.
---
---     local files = assert(Sandbox.loaders("/bin/sh"))
---     print(#files >= 1) -- true
function Sandbox.loaders(path: string, cwd?: string, env?: {string:string}): ({string}) | (nil, Failure)
  local files: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local at: string? = path
  local after: string? = nil
  -- Two chains, the program's and the one env finds, each as long as the
  -- kernel follows.
  for _ = 0, 2 * MAX_CHAIN + 1 do
    if at == nil then
      at, after = after, nil
      if at == nil then break end
    end
    local whole, why = absolute(at, cwd)
    if whole == nil then return refuse(tostring(why)) end
    local real, trouble = sys.realpath(whole)
    if real == nil then return refuse(whole .. ": " .. trouble) end
    if seen[real] == true then
      at = nil
    else
      seen[real] = true
      files[#files + 1] = real
      local found = Sandbox.interpreter(real)
      local next_file: string? = if found ~= nil then found.path else nil end
      if next_file == nil and real == "/bin/sh" and rules.on_macos() then
        -- macOS's /bin/sh is a stub that runs the shell /private/var/select/sh
        -- names (bash, unless the admin chose another), as an exec of its own.
        local variant, _ = sys.realpath(SH_VARIANT)
        if variant ~= nil and variant ~= real then next_file = variant end
      end
      -- An xcrun shim is a stub too, but it cannot be followed by granting the tool it runs. It loads libxcrun from
      -- the developer directory and writes a cache in the user's temporary directory. If the cache is missing, it
      -- runs xcodebuild to find the tool (seen on a macOS 15 runner, 2026-12-08). A start grants none of these.
      if next_file == nil and xcrun_shim(real) then
        local name = assert(real:match("[^/]+$"))
        local tool = xcrun_tool(name, env)
        local instead = if tool ~= nil then "start the tool it runs, " .. tool .. ", instead"
          else "no tool named " .. name .. " was found in the developer directory's usr/bin or its default " ..
            "toolchain (xcode-select --install installs one; xcrun --find " .. name .. " names it)" end
        return refuse(real .. " is an xcrun shim, which loads libxcrun from the developer directory, " ..
            "writes a cache in the user's temporary directory and may run xcodebuild, none of which a start " ..
            "grants: " .. instead)
      end
      local name = if env ~= nil and found ~= nil and after == nil then env_name(found) else nil end
      if env ~= nil and found ~= nil and name ~= nil then
        local given = env["PATH"]
        local search = given or default_path()
        local program, _ = Proc.find(name, search)
        if program == nil and all_absolute(search) then
          local which = if given ~= nil then "the PATH it will run with (" .. search .. ")"
            else "env's own search path (" .. search .. "), as it will run with no PATH" end
          return refuse(real .. " starts through `#!" .. found.path .. " " .. name .. "`, and " ..
              "no directory of " .. which .. " holds " .. name ..
              " as a program it may run: set PATH in the policy's set_env, or grant PATH in its env")
        end
        -- A relative PATH entry finds a name relative to where env runs,
        -- which this cannot know.
        if program ~= nil and program:sub(1, 1) == "/" then after = program end
      end
      at = next_file
    end
  end
  return files
end

-- What the restriction calls of other modules, taken as it loads, so a
-- caller that replaces a library table's member does not change it.
-- A database handle's methods are its class's, which Teal code cannot
-- replace; a Lua chunk could, as it could the core's own methods.
local executable_path <const> = Proc.executable
local core_path <const> = sys.core_path
local store_paths <const> = Store.paths
local store_databases <const> = Store.databases
local stat <const> = sys.stat
local seatbelt_resolve <const> = Seatbelt.resolve
local seatbelt_compile <const> = Seatbelt.compile

--- What [`Sandbox.restrict`] returns for a failure: nil and `why`.
local function denied(why: string): (true) | (nil, Failure)
  return nil, Failure.new("sandbox: restrict: " .. why)
end

--- Returns "" if this process is shown to be in its own loopback-only network namespace where `addresses` may be
--- used, or the reason it is not. [`Child.start`] sets COSMIC_SANDBOX_OUTSIDE_NET ("net:[N] 127.0.0.1 ...") when its
--- policy gives loopback in a network namespace, naming its own namespace and the granted loopback addresses. This
--- check passes when every address in `addresses` is listed there, and this process's namespace (/proc/self/ns/net)
--- differs from that namespace and has only the `lo` interface (/proc/self/net/dev). A socket made there reaches only
--- what is in the namespace, so a restriction can leave sockets to the start's hold. The claim comes from the start:
--- a caller that sets it falsely for a process could leave that process unheld anyway. Linux only; elsewhere there is
--- no /proc to read.
local function network_isolated(addresses: {string}): string
  local said = sys.getenv("COSMIC_SANDBOX_OUTSIDE_NET") or ""
  local outside = said:match("^(%S+)") or ""
  if outside == "" then return "no start recorded the outside network namespace" end
  local given: mut {string: boolean} = {}
  for address in said:gmatch("%s(%S+)") do
    given[address] = true
  end
  for _, address in ipairs(addresses) do
    if given[address] ~= true then return "its start gave it no loopback " .. address end
  end
  local own, own_why = sys.readlink("/proc/self/ns/net")
  if own == nil then return "/proc/self/ns/net: " .. tostring(own_why) end
  if own == outside then return "it shares the network namespace of the start that held it" end
  local dev, dev_why = Fs.read("/proc/self/net/dev")
  if dev == nil then return "/proc/self/net/dev: " .. tostring(dev_why) end
  local seen = false
  for name in dev:gmatch("\n%s*([^%s:|]+):") do
    if name ~= "lo" then
      return "its network namespace has the interface " .. name .. " beside loopback"
    end
    seen = true
  end
  if not seen then return "/proc/self/net/dev lists no loopback" end
  return ""
end

--- Returns why `merged` cannot hold the running process, or "". It reports options that only a child can have,
--- because they need a namespace this process is not in or a relay it does not have.
local function not_in_process(merged: Sandbox.Policy): string
  local setup = merged.setup or {}
  local database = setup.database
  if database ~= nil then
    return "database \"" .. database.path .. "\" sets the program a child runs, which a " ..
      "running process cannot change: start a child with Child.start and a policy instead"
  end
  -- A merged policy holds every list, empty where it names none.
  local isolate, connect, loopback = merged.isolate or {}, rules.connects(merged), rules.loopback(merged)
  local env = rules.env(merged)
  if #isolate > 0 then
    return "isolate \"" .. isolate[1] .. "\" needs a namespace of its own: start " ..
      "a child with Child.start and a policy instead"
  end
  if #connect > 0 then
    return "connect \"" .. connect[1] .. "\" needs a relay in a network namespace of " ..
      "its own: start a child with Child.start and a policy instead"
  end
  local credential = rules.credentials(merged)[1]
  if credential ~= nil then
    return "credential \"" .. credential.credential .. "\" needs a relay in a network namespace of " ..
      "its own: start a child with Child.start and a policy instead"
  end
  local first_loopback = loopback[1]
  if first_loopback ~= nil then
    local isolated = network_isolated(loopback)
    if isolated ~= "" then
      return "loopback \"" .. first_loopback .. "\" needs a network namespace of its own, which this process " ..
        "is not shown to be in (" .. isolated .. "): start a child with Child.start and a policy instead"
    end
  end
  if rules.nests(merged) then
    return "calls \"nest\" needs isolate file, which only a child can have"
  end
  for _, grant in ipairs(rules.paths(merged)) do
    if grant.from ~= nil then
      return "grant \"" .. grant.path .. "\" has from, which needs isolate file, which only a " ..
        "child can have"
    end
    -- On macOS, the profile holds a `u` grant as network-outbound to the socket's path, like a child's profile, and
    -- refuses every other. On Linux, the filter must let the process create sockets, including inet sockets, which
    -- only its own network namespace confines ([`network_isolated`]). Landlock restricts which socket files it
    -- connects to (ABI 9, which core/sandbox_rules.c's ruleset asks for).
    if grant.letters:find("u", 1, true) and not rules.on_macos() then
      local isolated = network_isolated({})
      if isolated ~= "" then
        return "grant \"" .. grant.path .. "\" has u, which needs a network namespace of its own, which " ..
          "this process is not shown to be in (" .. isolated .. "): start a child with Child.start and a " ..
          "policy instead"
      end
    end
  end
  local first_env = env[1]
  if first_env ~= nil then
    return "env \"" .. first_env .. "\" sets a child's environment, which a running " ..
      "process already has"
  end
  for name, _ in pairs(setup.set_env or {}) do
    return "set_env \"" .. name .. "\" sets a child's environment, which a running " ..
      "process already has"
  end
  for name, _ in pairs(setup.set_env_digests or {}) do
    return "set_env_digests \"" .. name .. "\" holds a digest, not a value to set"
  end
  if setup.tmp == true then
    return "tmp is a directory made for a child, which a running process makes for itself"
  end
  if (merged.limits or {}).processes ~= nil then
    return "limits.processes counts the processes of a user namespace of its own, which only " ..
      "a child has"
  end
  if (merged.limits or {}).tmp_bytes ~= nil then
    return "limits.tmp_bytes limits a sandbox's own /tmp, which only a child has"
  end
  if (merged.limits or {}).memory_bytes ~= nil then
    return "limits.memory_bytes needs a cgroup, which only a child runs in"
  end
  if (merged.limits or {}).cpu_percent ~= nil then
    return "limits.cpu_percent needs a cgroup, which only a child runs in"
  end
  local user = setup.user
  local group = setup.group
  if user ~= nil and (user ~= sys.getuid() or
      (group ~= nil and group ~= sys.getgid())) then
    return "user " .. tostring(user) .. " is who a child runs as; a running process stays the " ..
      "user it is (" .. tostring(sys.getuid()) .. ")"
  end
  return ""
end

--- Returns why the store prevents a restriction, or "". A store database in WAL mode or one that cannot be read fails
--- this check. Even when a database is opened read-only, SQLite opens its write-ahead log for writing and recreates
--- the log on a read after the last connection closes it. A restriction can neither stop the process from writing
--- that log (which would change what the store reads) nor let SQLite recreate it. Reading each database once forces
--- any WAL database to create its log, which is how this check detects WAL mode. The store's connections cannot query
--- the journal mode, and a database inside this program's own file has its header at no offset a path can tell.
local function store_unheld(): string
  for _, db in ipairs(store_databases()) do
    local rows, why = db:rows("SELECT count(*) FROM sqlite_schema")
    if rows == nil then return "the store cannot be read: " .. tostring(why) end
  end
  for _, path in ipairs(store_paths()) do
    if path:sub(-4) == "-wal" then
      local found, why, errno = stat(path)
      if found ~= nil then
        return "the store's database " .. path:sub(1, -5) .. " is in WAL mode: SQLite keeps " ..
          "its log open for writing, and makes it again once closed, which a restriction can " ..
          "neither keep from the program nor allow"
      end
      if errno ~= sys.ENOENT then
        return "whether the store's database " .. path:sub(1, -5) .. " is in WAL mode cannot " ..
          "be told: " .. path .. ": " .. why
      end
    end
  end
  return ""
end

--- Returns the extra path grants added beside a policy on macOS so the runtime can still reach its own files by path.
--- A profile refuses any ungranted path, though it does not check open descriptors. It grants read access to each
--- existing store file ([`Store.paths`]), read-write access to its shared-memory file as SQLite opens it, and
--- read-execute access to this program's own file ([`Proc.executable`]). A write-ahead log gets read access only,
--- never write or create, because writing it would change what the store reads (and the restriction refuses a WAL
--- database). A portable start runs a core unpacked from its file at a different path, so that core
--- ([`sys.core_path`], which opens nothing) gets read-execute access too, letting the process start itself again.
local function runtime_grants(): {Sandbox.Path}
  local grants: mut {Sandbox.Path} = {}
  for _, path in ipairs(store_paths()) do
    local found, _ = stat(path)
    if found ~= nil then
      grants[#grants + 1] = { path = path, letters = if path:sub(-4) == "-shm" then "rw" else "r" end }
    end
  end
  local executable, _ = executable_path()
  if executable ~= nil then grants[#grants + 1] = { path = executable, letters = "rx" } end
  local core, _ = core_path()
  if core ~= nil and core ~= executable then
    grants[#grants + 1] = { path = core, letters = "rx" }
  end
  return grants
end

--- Applies [`Sandbox.restrict`] on macOS by compiling `policy` with [`Seatbelt.compile`], adding [`runtime_grants`]
--- beside its own grants, and applying the profile and limits to this process. `policy` is the caller's policy after
--- [`not_in_process`] passed it: the profile resolves "system" to macOS paths rather than the Linux paths
--- [`Sandbox.union`] produces.
local function held_by_seatbelt(policy: Sandbox.Policy, kept: {integer}): (true) | (nil, Failure)
  local setup = policy.setup or {}
  local grants: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(policy.grants or {}) do
    grants[#grants + 1] = grant
  end
  for _, grant in ipairs(runtime_grants()) do
    grants[#grants + 1] = grant
  end
  local held: Sandbox.Policy = { grants = grants,
    limits = policy.limits, setup = { user = setup.user, group = setup.group, mark = setup.mark } }
  local options, resolve_trouble = seatbelt_resolve(held)
  if options == nil then return denied(tostring(resolve_trouble)) end
  local profile, compile_trouble = seatbelt_compile(held, options)
  if profile == nil then return denied(tostring(compile_trouble)) end
  local done, why, failure = raw.restrict_self({ grants = {}, promises = {},
    rlimits = profile.rlimits, seatbelt = { profile = profile.text, parameters = profile.parameters } },
    kept)
  if not done then
    if failure == sys.ENOSYS then
      return denied("this system cannot hold a process: " .. why)
    end
    return denied(why)
  end
  return true
end

--- Restricts the calling process and everything it starts permanently to the policy's `grants` and `limits`. Landlock
--- restricts paths (a process with no grant reaches no file except its own program and already-open files), a seccomp
--- filter restricts system calls, and rlimits restrict resources. Limits are set first because the filter refuses
--- setrlimit to a process that holds CAP_SYS_RESOURCE. Nothing lifts this restriction, and the process cannot start a
--- program its grants do not allow to run. The policy is merged first with [`Sandbox.union`], so it may grant
--- profiles. Its limits use a child's defaults: no core dump and 1024 open files (or this process's hard limit if
--- lower). A limit is only ever lowered, never raised. `cpu_seconds` sets RLIMIT_CPU, which counts CPU time the
--- process has already spent; lowering it below that ends the process with SIGKILL at once.
---
--- If no grant includes `x`, every execve is permanently refused. Landlock refuses every file, and on Linux a seccomp
--- filter derived from the grants refuses execve and execveat first (with EPERM, whereas Landlock fails with EACCES)
--- in every thread. This second layer covers what no ruleset reaches, such as a memfd run by its descriptor. It does
--- not block foreign code: a process can still map a readable file executable, which native code could run without
--- execve (the cosmic environment has no call that does). This layer checks grant letters only: even one `x` grant,
--- whether its path exists or not, omits the filter and leaves Landlock alone to refuse the rest.
---
--- If no grant with `x` covers this program's own file or a parent directory (or the file cannot be determined), the
--- process cannot run its core again. It is marked undumpable and does not pass its artifact's descriptor to any
--- child, so nothing it starts can reach the artifact through its /proc/<pid>/fd.
---
--- A `loopback` grant works on Linux when the process's start gave it its own loopback-only network namespace
--- ([`network_isolated`] explains how this is checked). The restriction then leaves sockets to that start's hold, so
--- the process can still listen and connect on the addresses that start gave. Each grant's address must be one of
--- those addresses; the restriction does not narrow ports. A `u` grant works in that namespace too: the process can
--- create unix sockets and connect to the socket files its `u` grants name, enforced by Landlock from ABI 9 (an older
--- kernel refuses the grant). It cannot create inet sockets unless a `loopback` grant allows one.
---
--- A later call narrows the restriction. The kernel enforces every ruleset and filter applied, so anything a later
--- call grants beyond an earlier one has no effect. Limits narrow the same way, but lowering a limit requires
--- `setrlimit`. An earlier call's filter allows `setrlimit` only when the process cannot raise a hard limit (lacking
--- CAP_SYS_RESOURCE, as a program started under a policy does), so any number of calls may lower limits there. If the
--- process holds CAP_SYS_RESOURCE, set every limit in the first call.
---
--- Fails without adding any restriction if the policy uses options that only a child can have: `isolate`, `connect`,
--- `loopback` and a grant's `u` (except in the process's own network namespace, above), a grant's `from`, the `nest`
--- promise, `env`, `set_env`, `tmp`, `database`, and `limits.processes`. Each fails by its name. It also fails if the
--- process has another thread (a restriction binds only the thread that makes it), an unwaited child, or a descriptor
--- above 2 that `fds` does not list, other than those the runtime keeps itself (this program's own artifact and its
--- store databases). A restriction does not close descriptors, and an open descriptor remains reachable regardless of
--- the grants, so the caller names the ones it keeps. The runtime's own descriptors stay open and read-only, so a
--- restricted process can still read the whole store through them, including modules a test's closure leaves out. A
--- failure from the kernel calls, which run after these checks, can leave lowered limits in place, and the ruleset if
--- the filter failed; its message then ends "the process is now partly restricted".
---
--- A cap is refused, as [`Child.start`] refuses it, if it does not name an existing path by its real path, or if a
--- grant reached through a link (or `from`) lies beneath or above the cap by its real path but not by its name and
--- gives a letter the cap leaves out ([`Sandbox.caps_unreached`]).
---
--- Where the kernel has Landlock's signal scope (ABI 6), the ruleset sets it. The filter then lets a signal call take
--- any pid, and the scope refuses targets outside the process's domain. A process it starts can signal itself and
--- what it starts, and nothing outside. Below ABI 6, the filter's rules for signals take this process's pid. A
--- process started afterwards has another pid, so it cannot signal itself, and its abort() ends by SIGSEGV.
---
--- A policy with no `jit` also holds the process to MDWE where the kernel has it (Linux 6.3). No mapping of the
--- process, or of what it starts, may become executable if it was not already. That is not a boundary: a memfd mapped
--- twice, writable and executable, still runs what was written to it.
---
--- On macOS, Seatbelt holds the process instead. The policy compiles as [`Child.start`] compiles it, returning the same
--- refusals (including a promise Seatbelt cannot hold). Seatbelt applies the profile in this process after its limits,
--- and a refused path fails with EPERM. A profile holds every thread, so another thread does not refuse it. A child or
--- a descriptor does, as above. Beside the policy's own grants, the profile grants what the runtime reaches by path:
--- the store's files ([`Store.paths`]) to read, its shared-memory file to write, and this program's own file to read
--- and run. A portable start runs a core unpacked into a cache, and the profile grants that core to read and run too.
--- The process can then start this program again if the policy also grants the `fork` call and, for a portable start,
--- the shell that its launcher runs in (profile "programs"). On either platform, this call fails while a database of
--- the store is in WAL mode, because SQLite keeps its log open for writing. macOS applies one profile to a process. A
--- second call fails, and a later [`Child.start`] with a policy fails because its child's profile would be a second
--- one. A child started without a policy is held by this process's profile. On any other platform, this call fails and
--- says so.
function Sandbox.restrict(policy: Sandbox.Policy, opts?: Sandbox.RestrictOptions): (true) | (nil, Failure)
  local merged, why = Sandbox.union(policy)
  if merged == nil then return nil, why end
  if require("internal.cosmic.wasm").here then
    return denied("a web page can restrict a child, not the running program: start one with Child.start")
  end
  local trouble = not_in_process(merged)
  if trouble ~= "" then return denied(trouble) end
  local kept: mut {integer} = {}
  for _, fd in ipairs((opts and opts.fds) or {}) do
    if math.type(fd) ~= "integer" or fd < 3 then
      return denied("fds names " .. tostring(fd) .. ", which is not a descriptor above 2")
    end
    kept[#kept + 1] = fd
  end
  local logged = store_unheld()
  if logged ~= "" then return denied(logged) end
  if rules.on_macos() then
    local done, seatbelt_why = held_by_seatbelt(policy, kept)
    if not done then return nil, seatbelt_why end
    -- Seatbelt holds real paths, but the record meets caps and grants by
    -- name, as on Linux below.
    -- Where the directory cannot be named, it keeps the policy as written.
    local here_real, _ = sys.realpath(".")
    if here_real ~= nil then
      local named, _ = Sandbox.union(Sandbox.named(merged, here_real))
      if named ~= nil then merged = named end
    end
    record_held(merged, runtime_grants())
    return true
  end
  local here = assert(sys.realpath("."))
  -- Merge again with every relative path resolved under this directory so a cap and a grant for the same path meet
  -- even when one is relative and the other is absolute. Otherwise the merge leaves the grant its letters and
  -- Landlock gets them (Hold.held_caps does the same for a start).
  local named, named_why = Sandbox.union(Sandbox.named(merged, here))
  if named == nil then return nil, named_why end
  merged = named
  local unreached = rules.caps_unreached(merged, here)
  if unreached ~= nil then return denied(unreached) end
  local live = rules.live_caps(merged, here)
  if #live > 0 then
    return denied("cap \"" .. live[1]!.cap.at_most .. "\" is beneath grant \"" .. live[1]!.under.path ..
        "\", which gives more: Landlock cannot take a grant's letters back beneath it; start a " ..
        "child with Child.start and isolate \"file\" instead")
  end
  local grants: mut {raw_process.Grant} = {}
  for _, grant in ipairs(rules.paths(merged)) do
    grants[#grants + 1] = { path = grant.path, access = grant.letters }
  end
  local promises: mut {string} = {}
  for _, promise in ipairs(rules.calls(merged)) do
    promises[#promises + 1] = promise
  end
  -- A loopback grant or a `u` grant is allowed only in the process's own network namespace ([`network_isolated`]) and
  -- leaves sockets to the start's hold. The filter allows inet sockets for a loopback grant (held by the namespace)
  -- and unix sockets for either grant (whose socket files Landlock holds).
  local unix = false
  for _, grant in ipairs(grants) do
    if grant.access:find("u", 1, true) then unix = true end
  end
  local done, held, failure = raw.restrict_self({ grants = grants, promises = promises,
    rlimits = rules.rlimits(merged.limits), sockets = #rules.loopback(merged) > 0, unix_sockets = unix,
    whole = if (merged.setup or {}).whole == true then true else nil end }, kept)
  if not done then
    if failure == sys.ENOSYS then
      return denied("this system cannot hold a process: it needs Landlock and seccomp, " ..
          "which only Linux gives, or Seatbelt, which macOS does")
    end
    return denied(held)
  end
  record_held(merged, {})
  return true
end

--- How many ids a root caller's sandboxes choose their user from
--- ([`Sandbox.user_id`]).
local USER_POOL <const> = 4096

--- Returns whether any range in `text` covers every id from `low` to `high`. Each line of `text` is a uid_map or
--- gid_map entry: first inside id, first outside id, and count.
local function mapped_run(text: string, low: integer, high: integer): boolean
  for line in text:gmatch("[^\n]+") do
    local first, _, count = line:match("^%s*(%d+)%s+(%d+)%s+(%d+)")
    if first ~= nil then
      local from, many = math.tointeger(tonumber(first)), math.tointeger(tonumber(count))
      if from ~= nil and many ~= nil and from <= low and many > high - from then
        return true
      end
    end
  end
  return false
end

--- Returns whether `text` (a uid_map or gid_map as /proc/self/uid_map reads) maps `id`, so a process in the namespace
--- can take it.
---
---     print(Sandbox.maps_id("0 0 4294967295\n", 1000)) -- true
---     print(Sandbox.maps_id("0 100000 65536\n", 70000)) -- false
function Sandbox.maps_id(text: string, id: integer): boolean
  return mapped_run(text, id, id)
end

--- Returns the highest id mapped by `text` (a uid_map or gid_map), or nil if none is mapped.
local function highest_mapped(text: string): integer?
  local top: integer?
  for line in text:gmatch("[^\n]+") do
    local first, _, count = line:match("^%s*(%d+)%s+(%d+)%s+(%d+)")
    if first ~= nil then
      local from, many = math.tointeger(tonumber(first)), math.tointeger(tonumber(count))
      if from ~= nil and many ~= nil and many > 0 and many <= math.maxinteger - from and
          (top == nil or from + many - 1 > top) then
        top = from + many - 1
      end
    end
  end
  return top
end

--- Returns the user and group id a root caller's program runs as, which is never root. `uid_map` and `gid_map` hold
--- the caller's user namespace maps, as read from /proc/self/uid_map and gid_map. The pool is 4096 ids ending at the
--- highest id both maps hold. It excludes the topmost two host ids (-1 and -2 as signed ids) and 65534 and 65535,
--- which every system gives to nobody and the overflow id. On the host, the pool is 4294963198 to 4294967293, which
--- no distribution or container runtime assigns to a user (systemd keeps 2147483648 and up unallocated). In a
--- namespace that maps only 65536 ids, the pool is 61438 to 65533. `serial` picks offset `serial % 4096` in the pool,
--- so sandboxes with different serials get different users. Two sandboxes with equal serials share a user. Sharing a
--- user affects only files each owns that the other can reach, because each sandbox has a pid namespace and its own
--- user namespace's process count. Returns nil and a Failure if the namespace maps no such run of ids.
---
---     local id = assert(Sandbox.user_id("0 0 4294967295\n", "0 0 4294967295\n", 0))
---     print(id) -- 4294963198
function Sandbox.user_id(uid_map: string, gid_map: string, serial: integer): (integer) | (nil, Failure)
  local uid_top, gid_top = highest_mapped(uid_map), highest_mapped(gid_map)
  if uid_top == nil or gid_top == nil then
    return refuse("this user namespace maps no user or no group")
  end
  local top = math.min(uid_top, gid_top, 4294967293)
  if top == 65534 or top == 65535 then top = 65533 end
  local first = top - USER_POOL + 1
  if first < 1 or not mapped_run(uid_map, first, top) or not mapped_run(gid_map, first, top) then
    return refuse("this user namespace maps no run of " .. tostring(USER_POOL) .. " ids ending at " ..
        tostring(top) .. ", from which a sandbox's own user is taken: a root caller's program never " ..
        "runs as root, so it needs a namespace that maps more ids, as a host's does")
  end
  return first + serial % USER_POOL
end

--- Returns whether `id` is in the pool [`Sandbox.user_id`] draws a root caller's users from for `uid_map` and
--- `gid_map`. A policy's `user` may not name an id in this pool because a concurrent sandbox may be given it.
---
---     print(Sandbox.in_pool("0 0 4294967295\n", "0 0 4294967295\n", 4294963198)) -- true
---     print(Sandbox.in_pool("0 0 4294967295\n", "0 0 4294967295\n", 1000)) -- false
function Sandbox.in_pool(uid_map: string, gid_map: string, id: integer): boolean
  local first, _ = Sandbox.user_id(uid_map, gid_map, 0)
  return first ~= nil and id >= first and id < first + USER_POOL
end

--- Returns a new name that identifies every process held by one run's policies on macOS. Set it as each policy's
--- `setup.mark`, then call [`Sandbox.end_marked`] when the run ends. On Linux a run's pid namespace ends those
--- processes, so a mark is for macOS, where a program that leaves its process group and session (`setsid`, a double
--- fork) would otherwise outlive the run. No grant hides a process from its mark. The name is random, so no two runs
--- share one. Returns nil and a Failure if the system gives no random bytes.
---
---     local mark = assert(Sandbox.mark())
---     -- ... each policy with setup.mark = mark ...
---     local ended = assert(Sandbox.end_marked(mark))
function Sandbox.mark(): (string) | (nil, Failure)
  local bytes, why = Rand.entropy(16)
  if bytes == nil then return nil, Failure.within(why, "a mark") end
  return "cosmic.mark." .. Codec.hex(bytes)
end

--- Returns whether `name` has the form of a name made by [`Sandbox.mark`].
---
---     print(Sandbox.is_mark("com.apple.cfprefsd.agent")) -- false
function Sandbox.is_mark(name: string): boolean
  return rules.is_mark(name)
end

--- Ends every process of this user on macOS held by a profile whose policy sets `setup.mark` to `mark`. All matching
--- processes are stopped before any is killed so none can start another meanwhile. The search repeats until none
--- remain. Returns how many processes were killed, or nil and a Failure if processes cannot be listed or on any other
--- system (whose sandboxes end with their run). Refuses a name [`Sandbox.mark`] did not make.
function Sandbox.end_marked(mark: string): (integer) | (nil, Failure)
  if not rules.is_mark(mark) then
    return refuse(string.format("%q", mark) .. " is not a name made by Sandbox.mark")
  end
  local ended, _, errno = raw.seatbelt_end_marked(mark)
  if ended == nil then return nil, Failure.system(errno, mark) end
  return ended
end

--- Returns whether this host is macOS, which holds a sandboxed process with Seatbelt and has no Landlock, seccomp, or
--- namespaces.
---
---     print(Sandbox.on_macos()) -- false on Linux
function Sandbox.on_macos(): boolean
  return rules.on_macos()
end

--- Returns whether a kernel `release` (as `uname` and /proc/sys/kernel/osrelease report it) counts a user namespace's
--- processes separately from the user's processes in the namespace it was created in. `limits.processes` requires
--- Linux 5.17 or newer for this. A stable kernel that has the fixes under an older release is not recognized. Returns
--- false if `release` cannot be parsed.
---
---     print(Sandbox.counts_per_namespace("6.1.0-generic")) -- true
---     print(Sandbox.counts_per_namespace("5.15.0")) -- false
function Sandbox.counts_per_namespace(release: string): boolean
  local major, minor = release:match("^(%d+)%.(%d+)")
  if major == nil then return false end
  local m, n = math.tointeger(tonumber(major)), math.tointeger(tonumber(minor))
  return m ~= nil and n ~= nil and (m > 5 or (m == 5 and n >= 17))
end

--- Returns whether the user of a root caller's sandbox (which has no supplementary groups) can perform the grant
--- `letters` on the path `st` describes.
---
--- Without `uid`, the sandbox user owns no files and belongs to no file's group. `by` is `"other"` when the mode's
--- other bits grant all needed access, `"owner"` when only the owner bits do (an idmapped mount makes the sandbox
--- user the owner), and `""` (with what is missing) when neither does.
---
--- With `uid` and `gid` (a policy's `user` and `group`), the kernel's own order holds: owner bits for the file's
--- owner, group bits for its group, and later classes are not checked. `by` is `"user"` when the matching class
--- grants all needed access.
---
--- Reading needs `r` (and `x` for a directory). Writing or creating needs `w` (and `x` for a directory). Running
--- needs `x`. Connecting to a socket needs `w`. Only the mode is checked: an access control list, mount flags, or
--- file system rules can allow or refuse more, and entries beneath a directory have their own modes.
---
---     local st = assert(sys.stat("/etc/hostname"))
---     print(Sandbox.reach("r", st).by) -- other
function Sandbox.reach(letters: string, st: sys.Stat, uid?: integer, gid?: integer): Sandbox.Reach
  local need = 0
  local isdir = st.kind == "dir"
  for i = 1, #letters do
    local letter = letters:sub(i, i)
    if letter == "r" then
      need = need | 4 | (if isdir then 1 else 0 end)
    elseif letter == "w" or letter == "c" then
      need = need | 2 | (if isdir then 1 else 0 end)
    elseif letter == "x" then
      need = need | 1
    elseif letter == "u" then
      need = need | 2
    end
  end
  local other = st.mode & 7
  local group = (st.mode >> 3) & 7
  local owner = (st.mode >> 6) & 7
  local function lacking(bits: integer, whom: string): Sandbox.Reach
    local names: mut {string} = {}
    for bit, name in ipairs({ "execute", "write", "read" }) do
      if (need & (1 << (bit - 1))) ~= 0 and (bits & (1 << (bit - 1))) == 0 then
        names[#names + 1] = name
      end
    end
    return { by = "", lacks = "its mode " .. string.format("%04o", st.mode & 4095) ..
        " does not give " .. whom .. " the right to " .. table.concat(names, " and ") }
  end
  if uid ~= nil and st.uid == uid then
    if (owner & need) == need then return { by = "user", lacks = "" } end
    return lacking(owner, "its owner, user " .. tostring(uid) .. ",")
  end
  if gid ~= nil and st.gid == gid then
    if (group & need) == need then return { by = "user", lacks = "" } end
    if (owner & need) == need then return { by = "owner", lacks = "" } end
    return lacking(group, "its group, " .. tostring(gid) .. ",")
  end
  if (other & need) == need then return { by = "other", lacks = "" } end
  if (owner & need) == need then return { by = "owner", lacks = "" } end
  return lacking(owner, "its owner")
end

return Sandbox
