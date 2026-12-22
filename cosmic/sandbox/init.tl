--- A policy for a program held to nothing at all, and what it is built
--- from: plain typed records and pure functions. A [`Sandbox.Policy`]
--- names the paths a program reads, writes, runs and creates, the system
--- calls it makes, the environment it sees and the resources it spends;
--- what it does not name is refused. [`Child.start`] runs a child under
--- one (`Child.start(argv, { timeout_ns = limit, policy = p })`), and a policy is met or the
--- program does not start: there is no best-effort mode.
---
--- - [`Sandbox.union`] joins policies into one: it resolves profile grants,
---   joins the letters of a path, unions the lists, and refuses two values
---   for one `set_env` name or one limit.
--- - [`Sandbox.intersect`] is what stacked layers hold: only what each
---   allows. [`Sandbox.held`] is that for what holds this process: the
---   policy its start named and its own restrictions.
--- - [`Sandbox.allows`] says whether a policy gives letters at a path.
--- - [`Sandbox.permits`] says whether a policy lets a program read, write,
---   run, create or remove a path by its real name ([`Sandbox.real`]), for
---   code that acts for a held program outside the sandbox.
--- - [`Sandbox.profile`] is what a named profile holds on this host:
---   "system", "programs" and "proc".
--- - [`Sandbox.loaders`] is what a program needs read and run to start.
--- - [`Sandbox.restrict`] holds the calling process, and what it starts,
---   to a policy for good.
--- - [`Sandbox.check`] says whether a policy's values are ones a policy
---   may hold.
---
--- A policy's JSON text, read and written, is [`cosmic.policy`]'s,
--- apart from this module so that a program that only runs a child under a
--- policy does not carry a JSON reader and a schema checker.
---
---     local policy = { grants = { { path = "data", letters = "r" } }, setup = { tmp = true } }
---     local merged = assert(Sandbox.union(policy, { grants = { { calls = "fork" } } }))
---     print(Sandbox.paths(merged)[1].path, Sandbox.calls(merged)[1]) -- data  fork
---
--- Nothing here raises on a policy's contents: a function that fails
--- returns `nil` and why, under the module's name.
---
--- This is the policy's data and the host paths it names. What holds a
--- program to it is [`Child.start`]'s, or [`Sandbox.restrict`]'s for the
--- running process: Landlock for the paths (the root of `isolate` file
--- alone, under the `nest` promise, which Landlock's refusal of mounts
--- gives up), a seccomp filter for the system calls, and rlimits, and,
--- for a child, the namespaces `isolate`, a loopback grant, a `u` grant and
--- `limits.processes` need. `connect` needs a network relay, which a
--- child's start runs ([`Child.start`]): in the child's own network on
--- Linux, and on macOS on the host's loopback behind a token. On macOS a
--- Seatbelt profile holds a child and the running process alike
--- ([`Seatbelt.compile`]); the module that writes it, [`cosmic.sandbox.seatbelt`],
--- is required by its own name.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local interpreter = require("internal.cosmic.interpreter")
local Proc = require("cosmic.proc")
local rules = require("cosmic.sandbox.policy")
local Seatbelt = require("cosmic.sandbox.seatbelt")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")

-- What holds the running process lives in the raw process table, under
-- the reserved `internal.cosmic.` namespace -- see cosmic/store.tl for
-- why: its restriction takes the checks (threads, descriptors) with it.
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

  --- A policy's answer to [`Sandbox.check`] or [`Sandbox.allows`]: `ok`, or
  --- not and `why` ([`rules.Verdict`]).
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
    --- Where the start is a script whose `#!` interpreter is a shim, named
    --- or found by /usr/bin/env: what the tool's argv starts with, ahead
    --- of the script's arguments, as the kernel and env would have run the
    --- shim -- the interpreter as the `#!` line names it (the name, for
    --- env), the line's words, the script as given. Nil for the shim
    --- itself, whose argv is kept.
    argv?: {string}
  end

  --- What finds every process one run's policies hold on macOS, where no
  --- process group, session or namespace holds them all
  --- ([`Sandbox.mark`]): a directory of two files, `marked`, which each
  --- policy grants (`grant`), and `unmarked`, which none does.
  record Mark
    --- The directory, by its real name; [`Sandbox.unmark`] removes it.
    dir: string
    --- The file each of the run's policies grants, read only.
    marked: string
    --- The file beside it no policy grants.
    unmarked: string
    --- The grant of `marked` to add to each of the run's policies.
    grant: Path
  end

  --- What [`Sandbox.restrict`] takes beside the policy.
  record RestrictOptions
    --- The descriptors above 2 the process keeps open. Any other one it
    --- holds, bar the runtime's own, makes the call fail, since a
    --- restriction does not close a descriptor and what one names is
    --- reached whatever the grants say.
    fds: {integer}
  end
end

--- What a function returns for a failure of this module: nil and `why`
--- under its name.
local refuse <const> = Failure.refuser("sandbox")

--- Whether the values of `p` are ones a policy may hold: a [`Sandbox.Verdict`],
--- `ok`, or not `ok` and `why`, naming the field by its path
--- (`$.grants[0].letters: ...`, arrays counted from 0). What a
--- type holds is not looked at again, only what it does not stop: an
--- unknown profile, a letter outside "rwxcu", a malformed address, a
--- ".." in a path. With `exact`, a grant's `letters` must also be in the
--- order of "rwxcu", each once, as the text [`PolicyJson.decode`] reads is;
--- [`Sandbox.union`] takes any order and writes this one.
---
--- A verdict, not a failure: its reason says why a policy is not valid, as
--- text, so a verdict that is not `ok` is an answer and not an error.
---
---     local verdict = Sandbox.check({ grants = { { path = "x", letters = "xr" } } }, true)
---     print(verdict.ok, verdict.why) -- false  sandbox: $.grants[0].letters: "xr" is not in the order of "rwxcu", each letter once: "rx"
function Sandbox.check(p: Sandbox.Policy, exact?: boolean): Sandbox.Verdict
  return rules.check(p, exact)
end

--- The path and letters of a grant as a command line writes it: `PATH`,
--- read alone, or `PATH:LETTERS`, the letters after the last colon. So
--- `cosmic sandbox --grant` and `cosmic agent --grant` read a grant the
--- same way, and a path that holds a colon still takes letters (`a:b:r`).
--- The letters are not checked here: [`Sandbox.check`] judges them.
---
---     print(Sandbox.split_grant("work:rwc").letters) -- rwc
---     print(Sandbox.split_grant("data").letters) -- r
function Sandbox.split_grant(text: string): Sandbox.Path
  local path, letters = text:match("^(.+):(%a+)$")
  if path == nil or letters == nil then return { path = text, letters = "r" } end
  return { path = path, letters = letters }
end

--- The grants of `p` that name a path, in its order.
---
---     local p: Sandbox.Policy = { grants = { { path = "data", letters = "r" }, { calls = "fork" } } }
---     print(#Sandbox.paths(p), Sandbox.paths(p)[1].path) -- 1  data
function Sandbox.paths(p: Sandbox.Policy): {Sandbox.Path}
  return rules.paths(p)
end

--- The system calls the grants of `p` give beyond a program's basics, in its order.
---
---     local p: Sandbox.Policy = { grants = { { path = "data", letters = "r" }, { calls = "fork" } } }
---     print(table.concat(Sandbox.calls(p), ",")) -- fork
function Sandbox.calls(p: Sandbox.Policy): {Sandbox.Promise}
  return rules.calls(p)
end

--- The hosts the grants of `p` reach, "host:port", in its order.
---
---     local p: Sandbox.Policy = { grants = { { path = "data", letters = "r" }, { connect = "github.com:443" } } }
---     print(table.concat(Sandbox.connects(p), ",")) -- github.com:443
function Sandbox.connects(p: Sandbox.Policy): {string}
  return rules.connects(p)
end

--- The profiles the grants of `p` name, in its order; none in a merged
--- policy, whose profiles are their grants.
---
---     local p: Sandbox.Policy = { grants = { { profile = "system" }, { path = "data", letters = "r" } } }
---     print(table.concat(Sandbox.profiles(p), ",")) -- system
function Sandbox.profiles(p: Sandbox.Policy): {string}
  return rules.profiles(p)
end

--- The variables of the caller's environment the grants of `p` pass through, in its order.
---
---     local p: Sandbox.Policy = { grants = { { env = "HOME" }, { env = "LANG" } } }
---     print(table.concat(Sandbox.env(p), ",")) -- HOME,LANG
function Sandbox.env(p: Sandbox.Policy): {string}
  return rules.env(p)
end

--- The addresses of 127/8 the grants of `p` give the program's own network, in its order.
---
---     local p: Sandbox.Policy = { grants = { { loopback = "127.0.0.2" } } }
---     print(table.concat(Sandbox.loopback(p), ",")) -- 127.0.0.2
function Sandbox.loopback(p: Sandbox.Policy): {string}
  return rules.loopback(p)
end

--- The caps of `p`, in its order.
---
---     local p: Sandbox.Policy = { grants = { { path = ".", letters = "rw" }, { at_most = ".git", letters = "r" } } }
---     print(Sandbox.caps(p)[1].at_most) -- .git
function Sandbox.caps(p: Sandbox.Policy): {Sandbox.Cap}
  return rules.caps(p)
end

--- The caps of the merged `merged` that lie under a grant giving more
--- letters than they leave, each with the deepest such grant: the ones a
--- kernel layer must hold apart. A relative path is named under `base`
--- when it is given. A cap and a grant of one path, spelled one relative
--- and one absolute, are not met here: merge [`Sandbox.named`] first.
---
---     local merged = assert(Sandbox.union({ grants = { { path = ".", letters = "rw" }, { at_most = ".git", letters = "r" } } }))
---     local live = Sandbox.live_caps(merged)
---     print(live[1].cap.at_most, live[1].over, live[1].under.path) -- .git  w  .
function Sandbox.live_caps(merged: Sandbox.Policy, base?: string): {Sandbox.Live}
  return rules.live_caps(merged, base)
end

--- `p` with each relative path of its grants and caps (and a grant's
--- `from`) named beneath `base`, the absolute directory the program runs
--- in; every other field as it is. Merge the result
--- ([`Sandbox.union`]) to meet a cap and a grant of one path spelled one
--- relative and one absolute, which a merge as written leaves apart.
---
---     local p = Sandbox.named({ grants = { { path = "/srv/data", letters = "rw" }, { at_most = "data", letters = "r" } } }, "/srv")
---     local merged = assert(Sandbox.union(p))
---     print(Sandbox.paths(merged)[1].letters) -- r
function Sandbox.named(p: Sandbox.Policy, base: string): Sandbox.Policy
  return rules.named(p, base)
end

--- Why the caps of the merged `merged` cannot be held by what its grants
--- reach, or nil where they can: a cap must name a path that is there by
--- its real path, and on Linux a grant reached through a link, or from
--- `from`, whose real path lies beneath or above a cap where its name
--- does not, may give no letter the cap leaves out -- the merge meets caps
--- and grants by name, and a Landlock rule or bind holds the file. For the
--- same reason a grant that writes may reach no other name of a file a cap
--- holds (a hard link). On Linux a grant that gives more than a cap may
--- also reach no other mount that shows what the cap holds. Every file
--- beneath the caps is read by its stat, and, where one has a name outside
--- them, every file beneath the grants that write. A relative path is named
--- under `base`, or this process's working directory.
---
---     local merged = assert(Sandbox.union({ grants = { { path = "/", letters = "r" }, { at_most = "/", letters = "r" } } }))
---     print(Sandbox.caps_unreached(merged)) -- nil
function Sandbox.caps_unreached(merged: Sandbox.Policy, base?: string): string?
  return rules.caps_unreached(merged, base)
end

--- What the profile `name` holds on this host, as a policy: "system"
--- grants the host's programs, libraries and the few files a libc reads to
--- start, to read and not to run (`r` on /usr and the library and binary
--- directories: a library is mapped by the loader, which needs no `x`, and
--- a program a policy starts is granted by [`Child.start`]; one it runs
--- from there by its path needs a grant of its own, though code it can
--- read it can still run by mapping it, as the ELF loader does; `r` on
--- /etc/ld.so.cache, nsswitch.conf, passwd, group and localtime, and the
--- null, zero and random devices), each only where it exists; on macOS
--- it is macOS's own list instead (/usr, /bin, /sbin, the system
--- frameworks and dyld's cryptexes and state, the accounts and time zone,
--- and the same devices), the list a policy naming "system" is held to
--- there without being merged, so the profile means the same given
--- directly, merged or through [`PolicyJson.decode`]. The list is the
--- running host's, read when the profile is resolved ([`Sandbox.union`],
--- or here), so a policy merged on one OS and started on another carries
--- the first host's paths; "programs" runs the host's programs: `rx`
--- on /usr, /bin, /sbin and the library directories, which hold the loader
--- a program it runs starts by (on macOS /usr, /bin and /sbin), so a shell
--- under it can run the tools it names; "proc" is the kernel's process
--- information: `r` on /proc, where the host has one (Linux), and nothing
--- on macOS, where sysctl reports it with no file to grant, so a policy that
--- names it reads the same on both. That is every process's entries
--- there, not this one's alone; `isolate` "proc" is the other thing, a
--- /proc of the sandbox's own.
--- Nil and a Failure for a name it has not, or one this host cannot give.
---
---     local system = assert(Sandbox.profile("system"))
---     print(system.grants[1].path, system.grants[1].letters) -- /usr  r (Linux and macOS)
---     local proc = assert(Sandbox.profile("proc"))
---     print(proc.grants and proc.grants[1].path) -- /proc (nil on macOS)
function Sandbox.profile(name: string): (Sandbox.Policy) | (nil, Failure)
  return rules.profile(name)
end

--- The database at `path` with the SHA-256 of its bytes, taken now: a
--- [`Sandbox.Database`] that [`Child.start`] runs a program on only while
--- the file hashes to that. Nil and a Failure where the file cannot be read. A
--- database named by its path alone (`{ path = ... }`) is held to no
--- digest; this is where a path acquires one.
---
---     local db = assert(Sandbox.database("/etc/hostname"))
---     print(#db.sha256) -- 64
function Sandbox.database(path: string): (Sandbox.Database) | (nil, Failure)
  return rules.database(path)
end

--- What the policies given hold together: each one's profile grants resolved
--- ([`Sandbox.profile`]) and joined in before the policy's own, then
--- the grants joined by path (and `from`): the letters of one path are
--- the union of each grant's, in the order of "rwxcu", whatever order
--- they came in; each path is cleaned first ("a//b/./c/" is "a/b/c"; a
--- ".." is refused, since cleaning it could name another directory than
--- the kernel does after a link). Lists are unions, each member once, sorted; `tmp`
--- holds if any policy has it; a limit, `user` and `group` are the one
--- value given, and two different values for one are refused, as two different
--- values for one `set_env` name are (without saying them: they may be
--- secrets). Two different `database`s are refused too. A name
--- with a value in one policy and a digest in another must have the
--- value's digest. The result has no profile grant, has every
--- list and table, empty or not, and its `isolate` "file" holds "proc"
--- too, which it implies: it is what [`PolicyJson.encode`] writes and
--- [`Child.start`] meets. A value a policy's type does not stop -- an
--- unknown profile, a letter outside "rwxcu", a malformed address -- is
--- refused naming its field, as [`PolicyJson.decode`] does.
---
---     local a = { grants = { { path = "/srv", letters = "x" }, { calls = "fork" } } }
---     local b = { grants = { { path = "/srv", letters = "r" }, { calls = "fork" }, { calls = "jit" } } }
---     local merged = assert(Sandbox.union(a, b))
---     print(Sandbox.paths(merged)[1].letters, table.concat(Sandbox.calls(merged), ",")) -- rx  fork,jit
function Sandbox.union(...: Sandbox.Policy): (Sandbox.Policy) | (nil, Failure)
  return rules.merge(...)
end

--- What the policies given hold a program to stacked: only what every
--- one allows, as the kernel holds a process to every Landlock ruleset and
--- seccomp filter made. [`Sandbox.union`] builds one layer;
--- this is the meet of layers, the policy a child started under it, or a
--- process restricted by each in turn ([`Sandbox.restrict`]), really has.
--- Each is merged first. A path is reached with the letters every layer
--- gives it; the `calls`, `env` and `loopback` grants are the members every layer
--- names; a `connect` target is what each layer's targets reach; `isolate`
--- is the union, since more isolation is less right; `tmp` holds only
--- where each layer has it, and `whole` where any does; a limit is the
--- lowest given. What is not a
--- right, which the start sets up, joins as a union joins it: `set_env`,
--- and one `user`, `group` and `database`, refused where layers
--- disagree. A grant with `from` meets only a grant of its own path and
--- source. Nil and a Failure for no layer, or one [`Sandbox.union`] refuses.
---
--- Paths are met as written, cleaned, while the kernel meets the files
--- they name: a link (`/lib` to `/usr/lib`) or a relative path read from
--- two directories is not seen. Give real, absolute paths where the
--- result is to be exact. A `connect` target of "*" meets names alone,
--- since the relay opens no address or tailnet node by it.
---
---     local a = { grants = { { path = "/srv", letters = "rwx" }, { connect = "*:443" } } }
---     local b = { grants = { { path = "/srv/data", letters = "r" }, { connect = "api.github.com:*" } } }
---     local both = assert(Sandbox.intersect(a, b))
---     local path = Sandbox.paths(both)[1]
---     print(path.path, path.letters, Sandbox.connects(both)[1]) -- /srv/data  r  api.github.com:443
function Sandbox.intersect(...: Sandbox.Policy): (Sandbox.Policy) | (nil, Failure)
  return rules.intersect(...)
end

--- Whether `policy` lets a program do each of `letters` at `path`, as
--- Landlock reads its grants: a [`Sandbox.Verdict`], `ok` where a grant of
--- `path`, or of a directory above it, gives every letter, and otherwise not
--- `ok`, with `why`. The
--- policy is merged first, so it may grant profiles. `path` is compared
--- as written, cleaned: to check a real file, resolve its links first,
--- since the kernel reads the path it opens. Each letter is checked at
--- `path` itself: to ask whether a file may be made or removed, pass the
--- directory it is made or removed in with `c`, since Landlock grants `c`
--- beneath a directory and a `c` grant on a plain file gives nothing.
--- Letters outside
--- "rwxcu", or none, are refused. A second layer for code that runs in a
--- process no kernel layer holds, never the only one.
---
--- A verdict, not a failure: one that is not `ok` is the answer "no", not an error.
---
---     local p = { grants = { { path = "/srv", letters = "rw" } } }
---     print(Sandbox.allows(p, "/srv/a/b", "r").ok, Sandbox.allows(p, "/etc", "r").ok) -- true  false
function Sandbox.allows(policy: Sandbox.Policy, path: string, letters: string): Sandbox.Verdict
  local merged, why = rules.merge(policy)
  if merged == nil then return { ok = false, why = tostring(why) } end
  return rules.allows(merged, path, letters)
end

--- The real name of the absolute `path`, links followed: the real name
--- of the nearest directory above it that is there, and the rest, where
--- it is not there yet. Nil and a Failure for a path that is not absolute, a
--- `.` or `..` in what is not there, or a name in it that is there but
--- does not resolve (a dangling link, which a create would follow out of
--- a grant).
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
        return nil, Failure.new("sandbox: " .. path .. ": a " .. name .. " below the files that are there names no real path")
      end
      if at == Fs.dirname(at) then
        return nil, Failure.new("sandbox: " .. path .. ": no directory above it resolves")
      end
      local there, _ = sys.lstat(at)
      if there ~= nil then
        return nil, Failure.new("sandbox: " .. at .. " is there and does not resolve, as a dangling link does")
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

--- Whether `policy` lets a program held by it do `action` at the absolute
--- `path`: the real name it checked, or nil and a Failure.
--- `action` is "read", "write", "run", "create" or "remove". "create" and
--- "remove" ask `c` of the directory that holds the name, as Landlock
--- grants it, and do not follow a link that is the last name, as unlink
--- and a create of the name do not; "write" of a name not there yet asks
--- `w` and `c` of its directory, since writing it makes it, and a grant
--- of the name alone named the file that was there. Every other name is
--- checked by its real name ([`Sandbox.real`]), so a link out of a grant
--- is checked at its target, and a dangling link is refused.
---
--- Each grant is resolved by its real name as this is called, a relative
--- one from `cwd` (this process's working directory where nil), while
--- the kernel resolved it once, as the program started: give the policy
--- with the real names the start had where the program may change what
--- a grant's path names. The policy is merged first ([`Sandbox.union`]);
--- one that does not merge permits nothing. A grant with `from`, and a
--- grant of "/tmp" itself where the policy isolates files and has a
--- `tmp` of its own, name other files inside the sandbox than outside,
--- so they permit nothing here, and a refusal names them; a grant
--- beneath /tmp is the host's directory, bound in, so it counts; /proc is refused, since outside a pid namespace of its own it is
--- this process's.
---
--- For code that acts for a held program in a process no kernel layer
--- holds, as a second layer, never the only one: the program runs beside
--- it and can change a name between the check and its use, so act
--- through [`Sandbox.dir`], which opens the real name this returns with
--- no link followed. [`Sandbox.allows`] is the plain rule under it.
---
---     local policy = { grants = { { path = "/srv/data", letters = "rwc" } } }
---     print(Sandbox.permits(policy, "/srv/data/new.txt", "create")) -- /srv/data/new.txt
---     print(Sandbox.permits(policy, "/srv/other", "read")) -- nil  sandbox: ...
function Sandbox.permits(policy: Sandbox.Policy, path: string, action: string, cwd?: string): (string) | (nil, Failure)
  local asked = ACTIONS[action]
  if asked == nil then
    return nil, Failure.new(string.format("sandbox: %q is no action: read, write, run, create or remove", action))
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
      return nil, Failure.new("sandbox: " .. path .. " names no file in a directory")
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

--- The directory a program's `action` on the absolute `path` acts in,
--- and the name to act on there: what [`Sandbox.permits`] permits, its
--- directory opened at the real name the check gave with no link
--- anywhere on its path ([`Fs.dir`]). The directory is held by a
--- descriptor and each act names one entry in it with no link followed,
--- so a program that swaps a link onto the path after the directory is
--- open, or moves the directory, cannot send the act out of what was
--- checked, and one that swaps a link in before it opens makes it fail.
--- Act through the [`Fs.Dir`] by the name (`read`, `write`, `status`,
--- `mkdir`) and close it.
---
--- `action` is "read", "write" or "create", the acts a [`Fs.Dir`] has.
--- A write through it makes a new file and renames it over the name, so
--- "write" asks `c` of the directory beside `w`, as Landlock would of
--- that write. Nil and a Failure where `policy` does not permit it, for "/",
--- and where a link is met on the way (a name changed since the check).
---
---     local policy = { grants = { { path = "/srv/data", letters = "rwc" } } }
---     local dir <close>, name = Sandbox.dir(policy, "/srv/data/note.txt", "write")
---     assert(dir, name):write(name, "kept")
function Sandbox.dir(policy: Sandbox.Policy, path: string, action: string, cwd?: string): (Fs.Dir, string) | (nil, Failure)
  if action ~= "read" and action ~= "write" and action ~= "create" then
    return refuse("dir: " .. string.format("%q", action) .. " is no act of a directory held: read, write or create")
  end
  local real, why = Sandbox.permits(policy, path, action, cwd)
  if real == nil then return nil, why end
  if real == "/" then return refuse("dir: / is in no directory to act in") end
  -- The write renames a file it makes over the name.
  if action == "write" then
    local made, made_why = Sandbox.permits(policy, real, "create", cwd)
    if made == nil then
      return nil, Failure.new(tostring(made_why) .. " (a write through a directory makes a file and renames it over the name)")
    end
  end
  local opened, failure = Fs.dir(Fs.dirname(real))
  if opened == nil then return nil, Failure.new("sandbox: " .. tostring(failure)) end
  return opened, Fs.basename(real)
end

--- The policies [`Sandbox.restrict`] has held this process to, merged,
--- in the order it was given them.
local restricted: mut {Sandbox.Policy} = {}

--- The variable a policy's start names what its program is held to in ([`Sandbox.held_text`]).
local HELD_VARIABLE <const> = "COSMIC_SANDBOX_HELD"

--- The most bytes of [`Sandbox.held_text`]: past it a start names nothing, so a policy of thousands of grants does
--- not crowd the program's environment, which the kernel caps at 128 KiB a variable.
local HELD_TEXT_MOST <const> = 32768

--- `path` as an absolute path, against the absolute directory `base`.
local function held_path(path: string, base: string): string
  if path:sub(1, 1) == "/" then return path end
  if path == "." then return base end
  if path:sub(1, 2) == "./" then path = path:sub(3) end
  if base == "/" then return "/" .. path end
  return base .. "/" .. path
end

--- What [`Sandbox.held_text`] wrote, read back as a policy: nil for text that is empty or that it would not have
--- written (a line of another kind, letters or a limit a policy refuses), so a variable a caller set by hand names
--- nothing rather than half of something.
local function read_held_text(text: string): Sandbox.Policy?
  if text == "" then return nil end
  local promises: {string: Sandbox.Promise} = { fork = "fork", jit = "jit", fattr = "fattr", nest = "nest",
    setid = "setid" }
  local grants: mut {Sandbox.Grant} = {}
  local limits: Sandbox.Limits = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local kind, rest = line:match("^(%l+) (.+)$")
    if kind == nil or rest == nil then return nil end
    if kind == "path" or kind == "cap" then
      local letters, path = rest:match("^(%l+) (/.*)$")
      if letters == nil or path == nil then return nil end
      if kind == "path" then
        grants[#grants + 1] = { path = path, letters = letters }
      else
        grants[#grants + 1] = { at_most = path, letters = letters }
      end
    elseif kind == "calls" then
      local promise = promises[rest]
      if promise == nil then return nil end
      grants[#grants + 1] = { calls = promise }
    elseif kind == "limit" then
      local name, value = rest:match("^(%l[%l_]*) (%d+)$")
      local amount = math.tointeger(tonumber(value))
      -- A limit named twice is no text [`Sandbox.held_text`] writes.
      if amount == nil then
        return nil
      elseif name == "open_files" and limits.open_files == nil then
        limits.open_files = amount
      elseif name == "file_bytes" and limits.file_bytes == nil then
        limits.file_bytes = amount
      elseif name == "cpu_seconds" and limits.cpu_seconds == nil then
        limits.cpu_seconds = amount
      elseif name == "processes" and limits.processes == nil then
        limits.processes = amount
      else
        return nil
      end
    else
      return nil
    end
  end
  local policy: Sandbox.Policy = { grants = grants, limits = limits }
  if not rules.check(policy).ok then return nil end
  local merged, _ = rules.merge(policy)
  return merged
end

--- What the start that ran this process named it held to ([`Sandbox.held_text`]), read once as the module loads:
--- the variable stays, so a program this one starts with no policy of its own, which the same hold holds, names it too.
local started_held <const>: Sandbox.Policy? = read_held_text(sys.getenv(HELD_VARIABLE) or "")

--- What [`Sandbox.held`] answers, made again only as a restriction adds a layer: a start asks it each time.
local held_now: Sandbox.Policy? = started_held

--- Makes [`held_now`] again, from the start's claim and every restriction.
local function held_again()
  local layers: mut {Sandbox.Policy} = {}
  if started_held ~= nil then layers[1] = started_held end
  for _, policy in ipairs(restricted) do
    layers[#layers + 1] = policy
  end
  if #layers == 0 then
    held_now = nil
    return
  end
  local held, _ = rules.intersect(table.unpack(layers))
  held_now = held
end

--- Records `merged`, which [`Sandbox.restrict`] just held this process
--- to (its paths, caps, calls and limits), with `extra` grants beside its
--- own, each relative path made absolute against the directory it was
--- opened from.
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
  if held ~= nil then restricted[#restricted + 1] = held end
  held_again()
end

--- What this process is held to: the intersection ([`Sandbox.intersect`]) of what the start that ran it named
--- ([`Sandbox.held_text`]: a [`Child.start`] of a policy names it) and of every policy [`Sandbox.restrict`] held it
--- to, or nil for none of them. Each restriction is recorded with its relative paths made absolute against the
--- directory the call was made in, which is where the kernel opened them, and on macOS with the runtime's own
--- grants the profile adds (the store's files, this program's and its core's). What a start names is its policy's
--- paths, caps, calls and limits, at the names the program sees them by, and not what the start grants beside them
--- (the files the program needs to start, `tmp`'s directory); it is the start's claim, read from the environment
--- (COSMIC_SANDBOX_HELD), so it tells a program what it was put under, to explain a refusal, and is no proof that
--- the kernel holds it: a process a caller named it to falsely is one that caller could leave unheld all the same.
--- A start whose policy writes too long a text names nothing.
---
---     print(Sandbox.held()) -- nil, in a process no start named held and never restricted
function Sandbox.held(): Sandbox.Policy?
  return held_now
end

--- Whether `path` is `within` or beneath it, both absolute.
local function beneath(path: string, within: string): boolean
  return path == within or within == "/" or path:sub(1, #within + 1) == within .. "/"
end

--- The text a start of `policy` names its program held to, in COSMIC_SANDBOX_HELD ([`Sandbox.held`]): its paths
--- and caps, made absolute against `base` (the absolute directory the program starts in) and at the names the
--- program sees them by (a grant's `path`, not its `from`), its calls and its limits, each a line. Where `outer`,
--- what the caller is held to, is given, the text is what both hold: a grant of `from` is told as the policy gives
--- it, since `outer` names the host's path, and a cap of `outer` only where it is beneath a path the policy gives.
--- Paths meet by name, links not followed. "" where nothing can be told: a policy that does not merge, a `base`
--- that is not absolute, a path that holds a newline, or a text past 32 KiB. [`Child.start`] calls it with
--- [`Sandbox.held`].
---
---     print(Sandbox.held_text({ grants = { { path = "data", letters = "r" } } }, "/srv")) -- path r /srv/data
function Sandbox.held_text(policy: Sandbox.Policy, base: string, outer?: Sandbox.Policy): string
  local merged, _ = rules.merge(policy)
  if merged == nil or base:sub(1, 1) ~= "/" then return "" end
  local grants: mut {Sandbox.Grant} = {}
  local mapped: mut {Sandbox.Path} = {}
  local own_paths: mut {string} = {}
  for _, grant in ipairs(rules.paths(merged)) do
    local path = held_path(grant.path, base)
    own_paths[#own_paths + 1] = path
    if grant.from ~= nil then
      mapped[#mapped + 1] = { path = path, letters = grant.letters }
    else
      grants[#grants + 1] = { path = path, letters = grant.letters }
    end
  end
  for _, cap in ipairs(rules.caps(merged)) do
    grants[#grants + 1] = { at_most = held_path(cap.at_most, base), letters = cap.letters }
  end
  for _, promise in ipairs(rules.calls(merged)) do
    grants[#grants + 1] = { calls = promise }
  end
  local seen: Sandbox.Policy? = { grants = grants, limits = merged.limits }
  if outer ~= nil then seen = rules.intersect(outer, assert(seen)) end
  if seen == nil then return "" end
  local lines: mut {string} = {}
  for _, list in ipairs({ rules.paths(seen), mapped }) do
    for _, grant in ipairs(list) do
      lines[#lines + 1] = "path " .. grant.letters .. " " .. grant.path
    end
  end
  for _, cap in ipairs(rules.caps(seen)) do
    for _, path in ipairs(own_paths) do
      if beneath(cap.at_most, path) then
        lines[#lines + 1] = "cap " .. cap.letters .. " " .. cap.at_most
        break
      end
    end
  end
  for _, promise in ipairs(rules.calls(seen)) do
    lines[#lines + 1] = "calls " .. promise
  end
  local limits = seen.limits or {}
  local function limit(name: string, amount?: integer)
    if amount == nil then return end
    local line = "limit " .. name .. " " .. tostring(amount)
    lines[#lines + 1] = line
  end
  limit("open_files", limits.open_files)
  limit("file_bytes", limits.file_bytes)
  limit("cpu_seconds", limits.cpu_seconds)
  limit("processes", limits.processes)
  for _, line in ipairs(lines) do
    if line:find("\n", 1, true) ~= nil then return "" end
  end
  local text = table.concat(lines, "\n")
  if #text > HELD_TEXT_MOST then return "" end
  return text
end

--- The rlimits a policy's `limits` hold each of its processes to, by the
--- names [`Child.start`] and [`Sandbox.restrict`] set them: `nofile` its
--- `open_files`, or 1024 (this process's own hard limit where that is
--- lower), `core` 0, and `fsize` and `cpu` where it gives them.
---
---     print(Sandbox.rlimits({ cpu_seconds = 5 })["cpu"]) -- 5
function Sandbox.rlimits(limits?: Sandbox.Limits): mut {string:integer}
  return rules.rlimits(limits)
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

--- What a start of the program at `path` reads after its own bytes, as
--- the program names it: a script's `#!` interpreter, with the words that
--- follow it, or an ELF's loader. Nil for a file that names neither, or
--- that cannot be read.
---
---     print(Sandbox.interpreter("/cosmic/no/such/program") == nil) -- true
function Sandbox.interpreter(path: string): Sandbox.Interpreter?
  return interpreter_of(path)
end

--- The search path env(1) runs a name on where the environment has no PATH:
--- execvp's own, which is macOS's /usr/bin:/bin and glibc's and musl's
--- /bin:/usr/bin (musl adds /usr/local/bin first, which a start that
--- finds nothing there loses nothing by).
local function default_path(): string
  if rules.on_macos() then return "/usr/bin:/bin" end
  return "/usr/local/bin:/bin:/usr/bin"
end

--- Whether every entry of `search`, a PATH, is absolute: an empty or
--- relative one names a directory relative to where env runs, which a
--- start here cannot search for it.
local function all_absolute(search: string): boolean
  for dir in (search .. ":"):gmatch("([^:]*):") do
    if dir:sub(1, 1) ~= "/" then return false end
  end
  return true
end

--- The program name a `#!/usr/bin/env name` line runs, where `found`, a
--- script's interpreter, is an env and the rest of its line a lone name:
--- nil for any other line (an option, a variable, more words, a path).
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

--- Whether `real`, a program of /usr/bin, is an xcrun shim on macOS (git,
--- python3, make, clang, ...): one that links libxcselect, which finds the
--- tool it runs in the developer directory.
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

--- The developer directory xcrun finds tools in: `env`'s DEVELOPER_DIR,
--- else the one xcode-select chose (/var/db/xcode_select_link), else the
--- Command Line Tools'. Nil for a DEVELOPER_DIR that is no absolute path.
local function developer_dir(env?: {string:string}): string?
  local developer = if env ~= nil then env["DEVELOPER_DIR"] else nil end
  if developer ~= nil then
    if developer:sub(1, 1) == "/" then return developer end
    return nil
  end
  local chosen, _ = sys.realpath("/var/db/xcode_select_link")
  return chosen or "/Library/Developer/CommandLineTools"
end

--- Whether `real`, a real path, and every directory above it are root's,
--- none of them writable by its group or others: a file only root could
--- have put there, as Xcode's and the Command Line Tools' are.
local function root_held(real: string): boolean
  local at = real
  while true do
    local found, _ = sys.stat(at)
    if found == nil or found.uid ~= 0 or found.mode & 18 ~= 0 then return false end
    if at == "/" then return true end
    at = at:match("^(.*)/[^/]*$") or "/"
    if at == "" then at = "/" end
  end
end

--- The tool the xcrun shim `name` runs, as xcrun finds it in the
--- developer directory ([`developer_dir`]): its usr/bin, then its default
--- toolchain's, by real path, where that is a program anyone may run.
--- Nil where none holds it.
local function xcrun_tool(name: string, env?: {string:string}): string?
  local developer = developer_dir(env)
  if developer == nil then return nil end
  for _, at in ipairs({ developer .. "/usr/bin/" .. name,
      developer .. "/Toolchains/XcodeDefault.xctoolchain/usr/bin/" .. name }) do
    local real, _ = sys.realpath(at)
    if real ~= nil then
      local found, _ = sys.stat(real)
      if found ~= nil and found.kind == "file" and found.mode & 73 == 73 then return real end
    end
  end
  return nil
end

--- What the xcrun shim at `real` needs in its place ([`Sandbox.xcrun_start`]),
--- nil where no tool of `env`'s developer directory may stand for it.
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

--- What an xcrun shim needs in its place: given `path`, a program
--- (relative to `cwd`, this process's directory where nil), and `env`,
--- the environment it will run in, the tool the shim would run
--- ([`xcrun_tool`]) and the SDKROOT xcrun would hand it, where `path` is
--- an xcrun shim of macOS's /usr/bin (git, python3, make, clang, ...);
--- nil otherwise. Where `env` names DEVELOPER_DIR the tool must be
--- root's, in directories only root may write ([`root_held`]), as the
--- Command Line Tools' and an App Store Xcode's are, so that the
--- environment cannot steer a start to a file anyone else put there. The
--- developer directory xcode-select chose is root's choice (its link is in
--- /var/db), and trusted whoever owns it: a CI runner's Xcode is the
--- runner user's. The SDK is the developer directory's macOS one (the Command
--- Line Tools' SDKs/MacOSX.sdk or Xcode's platform one), by real path;
--- nil where `env` names SDKROOT already or neither is there.
---
--- A start under a policy starts the tool with that SDKROOT, argv as
--- given, as the shim cannot run under one ([`Sandbox.loaders`]). The
--- start grants the tool alone: what else of the developer directory it
--- reads (git's libexec, python3's framework, clang's SDK) is the
--- policy's to grant. A script whose `#!` line names a shim, or names
--- /usr/bin/env and a name it finds a shim for, starts that shim's tool
--- with the script ([`XcrunStart`]'s `argv`), where env searches an
--- absolute PATH. xcrun itself, TOOLCHAINS, env with flags (`-S`) or
--- with words after the name, and a shim the tool runs in turn are not
--- followed.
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
  if script == nil or script.mode & 73 == 0 then return nil end
  local interpreter_real, _ = sys.realpath(found.path)
  if interpreter_real == nil then return nil end
  local words: mut {string} = {}
  local shim = interpreter_real
  -- TODO: follow env's `-S` and words after the name, which env_name
  -- leaves to env, whose shim then fails under the profile.
  local name = env_name(found)
  if name ~= nil and interpreter_real == "/usr/bin/env" then
    local search = env and env["PATH"] or default_path()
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

--- What the program at `path` needs to start, as real paths with no link
--- left in them: the program itself first, then the interpreter its `#!`
--- line or its ELF header (PT_INTERP) names, then that one's, as far as the
--- kernel follows. The files a policy must grant `r` and `x` for the
--- program to start at all. `path` is relative to `cwd` (this process's
--- directory when nil). Nil and a Failure when the program or an interpreter it
--- names does not exist. On macOS /bin/sh is followed by the shell it
--- runs, the one /private/var/select/sh names, and an xcrun shim of
--- /usr/bin (git, python3, make, ...) fails, naming the tool to start
--- instead where one is found, as no grant of the files a start reads
--- lets it run ([`Sandbox.xcrun_start`] names what a policy start runs
--- in its place). The developer directory is `env`'s DEVELOPER_DIR, the
--- environment the program will run in, where it gives one.
---
--- A script that starts with `#!/usr/bin/env python3` names /usr/bin/env,
--- and the program env then finds is its start too: given `env`, the
--- environment the program will run in, the files name that program, found
--- on `env`'s PATH (/bin:/usr/bin without one) as env finds it, and its
--- interpreters after env's, and a PATH that holds none fails here rather
--- than in the script's run. Without `env` they stop at env's own.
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
      -- An xcrun shim is a stub too, but one that cannot be followed by
      -- granting the tool it runs: it loads libxcrun from the developer
      -- directory, writes a cache in the user's temporary directory and,
      -- missing it, runs xcodebuild to find the tool (seen on a macOS 15
      -- runner, 2026-12-08), none of which a start grants.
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

--- Why this process is not shown to be in a network namespace of its own that holds nothing but loopback, where
--- `addresses` may be used, or "": the start that held it ([`Child.start`], where its policy gave it loopback in a
--- network namespace of its own) named its own namespace and the loopback addresses it gave in
--- COSMIC_SANDBOX_OUTSIDE_NET ("net:[N] 127.0.0.1 ..."), each of `addresses` is among those, and this process's
--- namespace (/proc/self/ns/net) is another, with no interface but `lo` (/proc/self/net/dev). A socket made there
--- reaches only what is in the namespace: the start's hold, which a restriction may then leave sockets to. The claim is
--- the start's: a process a caller named it to falsely is one that caller could leave unheld all the same. Linux only:
--- elsewhere there is no /proc to read.
local function network_isolated(addresses: {string}): string
  local said = sys.getenv("COSMIC_SANDBOX_OUTSIDE_NET") or ""
  local outside = said:match("^(%S+)") or ""
  if outside == "" then return "no start named the network namespace it is not in" end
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

--- Why a merged policy cannot hold the running process, or "": what it
--- names that only a child can have, which is made in a namespace the
--- process is not in, or by a relay it has not.
local function not_in_process(merged: Sandbox.Policy): string
  local setup = merged.setup or {}
  local database = setup.database
  if database ~= nil then
    return "database \"" .. database.path .. "\" is the program a child runs on, which a " ..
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
  local first_loopback = loopback[1]
  if first_loopback ~= nil then
    local isolated = network_isolated(loopback)
    if isolated ~= "" then
      return "loopback \"" .. first_loopback .. "\" needs a network namespace of its own, which this process " ..
        "is not shown to be in (" .. isolated .. "): start a child with Child.start and a policy instead"
    end
  end
  for _, promise in ipairs(rules.calls(merged)) do
    if promise == "nest" then
      return "calls \"nest\" needs isolate file, which only a child can have"
    end
  end
  for _, grant in ipairs(rules.paths(merged)) do
    if grant.from ~= nil then
      return "grant \"" .. grant.path .. "\" has from, which needs isolate file, which only a " ..
        "child can have"
    end
    -- On macOS the profile holds a `u` grant as network-outbound to the
    -- socket's path, as a child's profile does, and refuses every other.
    -- On Linux the filter must let the process make sockets to use one,
    -- inet sockets too, which only a network namespace of its own holds
    -- ([`network_isolated`]); Landlock holds which socket files it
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
    return "env \"" .. first_env .. "\" is the environment of a child, which a running " ..
      "process already has"
  end
  for name, _ in pairs(setup.set_env or {}) do
    return "set_env \"" .. name .. "\" is the environment of a child, which a running " ..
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
  local user = setup.user
  local group = setup.group
  if user ~= nil and (user ~= sys.getuid() or
      (group ~= nil and group ~= sys.getgid())) then
    return "user " .. tostring(user) .. " is who a child runs as; a running process stays the " ..
      "user it is (" .. tostring(sys.getuid()) .. ")"
  end
  return ""
end

--- Why the store keeps a restriction from holding, or "" for nothing: a
--- database of it in WAL mode, or one that cannot be read. SQLite holds a
--- WAL database's write-ahead log open for writing, though it opens the
--- database read-only, and makes the log afresh at a read after the last
--- connection closed it: a restriction can neither keep the program from
--- writing that log, which would change what the store reads, nor let
--- SQLite make it again. Each database is read once first, so that one in
--- WAL mode has its log, which is how it is told (the store's connections
--- may not ask its journal mode, and a database inside this program's own
--- file has its header at no offset a path tells).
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

--- What a process restricted on macOS is granted beside its policy, so
--- that the runtime still reaches its own files by path, which a profile
--- refuses like any other it does not grant (an open descriptor it does
--- not check): each file of the store ([`Store.paths`]) that is there,
--- read, and its shared-memory file read and written, as SQLite opens
--- it; and this program's own file ([`Proc.executable`]), read and run.
--- A write-ahead log is read alone, never written or made: one this
--- process could write would change what the store reads (and the
--- restriction refuses a database in WAL mode, which has one). A portable
--- start runs a core unpacked from its file, which its file's path does not
--- name: that core ([`sys.core_path`], which opens nothing) is read and run
--- too, so the process may start itself again.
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

--- [`Sandbox.restrict`] on macOS: the policy as the profile
--- [`Seatbelt.compile`] makes of it, with [`runtime_grants`] beside its
--- own, applied to this process with its limits. `policy` is the caller's,
--- which [`not_in_process`] passed: the profile resolves "system" to
--- macOS's paths, not the Linux ones [`Sandbox.union`] gives.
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
    limits = policy.limits, setup = { user = setup.user, group = setup.group } }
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

--- Holds the calling process, and everything it starts, for good to the
--- policy's `grants` and `limits`: Landlock holds the paths
--- (a process with no grant reaches no file, its own program and the
--- files it has open aside), a seccomp filter the system calls, and
--- rlimits the resources, set first, since the filter refuses setrlimit
--- to a process that holds CAP_SYS_RESOURCE.
--- Nothing lifts it, and the process cannot start a program its grants
--- do not let run. The policy is merged first ([`Sandbox.union`]), so it
--- may grant profiles, and its limits have a child's defaults: no core
--- dump and 1024 open files (this process's own hard limit where that
--- is lower); a limit is only ever lowered, never
--- raised. `cpu_seconds` is RLIMIT_CPU, which counts the CPU time the
--- process has already spent: lowering it below that on a process that has
--- run long ends it by SIGKILL at once.
---
--- Grants that give `x` nowhere refuse every execve, for good: Landlock
--- refuses every file, and on Linux a seccomp filter derived from the
--- grants refuses execve and execveat first (EPERM, where Landlock
--- fails with EACCES), in every thread, a second layer for what no ruleset
--- reaches, such as a memfd run by its descriptor. It is no refusal of
--- foreign code: a file the process may read it may still map executable,
--- which native code could run with no execve (the cosmic environment
--- has no call that does). The layer looks at the letters alone: one
--- grant of `x`, on a path that is there or not, leaves it out, and
--- Landlock alone refuses the rest.
---
--- Where no grant that gives `x` is this program's own file or above it
--- (or its file cannot be told), the process cannot run its core again: it is made undumpable and hands
--- its artifact's descriptor to no child, so nothing it starts reaches
--- the artifact through its /proc/<pid>/fd.
---
--- A `loopback` grant is held where a policy's start gave the process a
--- network namespace of its own, with nothing but loopback in it
--- ([`network_isolated`] says how that is told): the restriction then
--- leaves sockets to that start's hold, which keeps them in the
--- namespace, so the process listens and connects there as it could
--- before, on the addresses that start gave (each grant's address must be
--- one of them; the restriction narrows no port). Linux only. A `u` grant
--- is held there too: the process makes unix sockets, and connects to
--- the socket files its `u` grants name, which Landlock holds from ABI 9
--- (a kernel below it refuses the grant); it makes no inet socket unless
--- a `loopback` grant gives one.
---
--- Called again, it narrows: the kernel holds the process to every
--- ruleset and every filter made, so what a later call grants beyond
--- an earlier one's has no effect. Its limits narrow likewise, but a
--- limit lower than the process already has needs `setrlimit`, which an
--- earlier call's filter allows only to a process that cannot raise a hard
--- limit (it lacks CAP_SYS_RESOURCE, as a program started under a policy
--- does), so each call of any number may lower a limit there; where the
--- process holds the capability, give every limit in the first call.
---
--- It fails, and holds the process to nothing it was not, for what only
--- a child can be held to -- `isolate`, `connect`, `loopback` and a
--- grant's `u` (but in a network namespace of the process's own, above),
--- a grant's `from`, the `nest` promise, `env`, `set_env`, `tmp`, `database`
--- and `limits.processes`, each failing by its name -- and while the process
--- has another thread (a restriction binds the thread that makes it), a
--- child not yet waited for, or a descriptor above 2 that `fds` does not
--- name, bar the ones the runtime keeps itself: this program's own
--- artifact and the databases of its store. A restriction does not
--- close a descriptor, and what one names is reached whatever the grants
--- say, so a caller names the ones it keeps. The runtime's own descriptors
--- stay open and read-only, so a restricted process still reads the whole
--- store through them, the modules a test's closure leaves out among them.
--- A failure from the kernel's own calls, which come after those checks,
--- can leave the limits it lowered, and its ruleset if the filter is what
--- failed; its message then ends "the process is now partly restricted".
---
--- A cap is refused, as [`Child.start`] refuses it, where it names no
--- path that is there by its real path, or where a grant reached through
--- a link (or `from`) lies beneath or above it by its real path and not
--- by its name and gives a letter the cap leaves out
--- ([`Sandbox.caps_unreached`]).
---
--- Where the kernel has Landlock's signal scope (ABI 6), which the ruleset
--- sets, the filter lets a signal call take any pid and the scope refuses
--- a target outside the process's domain, so a process it starts signals
--- itself and what it started, and nothing outside. Below ABI 6 the
--- filter's rules for signals take this process's pid, so a process
--- started afterwards, which has another, cannot signal itself, and its
--- abort() ends by SIGSEGV.
---
--- A policy with no `jit` holds the process to MDWE too where the kernel
--- has it (Linux 6.3): no mapping of it, or of what it starts, may become
--- executable that was not. That is no boundary: a memfd mapped twice,
--- writable and executable, still runs what was written to it.
---
--- On macOS, Seatbelt holds the process instead: the policy is compiled
--- as [`Child.start`]'s is ([`Seatbelt.compile`], whose refusals it
--- returns, a promise it cannot hold among them) and applied in this
--- process after its limits, and a refused path fails with EPERM. A profile
--- holds every thread, so another thread does not refuse it; a child or a
--- descriptor does, as above. Beside the policy's own grants the profile
--- grants what the runtime reaches by path: the store's files
--- ([`Store.paths`]) to read, its shared-memory file to write, and this
--- program's own file to read and run -- the file it is started by, so
--- a portable start's core, unpacked into a cache, is not granted, and
--- this program cannot be started again from a process so restricted.
--- It fails, on either platform, while a database of the store is in WAL
--- mode, whose log SQLite keeps open for writing.
--- macOS applies one profile to a process: a second call fails, and
--- so does a [`Child.start`] with a policy afterwards, since its child's
--- profile would be a second one; a child started without one is held by
--- this process's. Elsewhere it fails, saying so.
function Sandbox.restrict(policy: Sandbox.Policy, options?: Sandbox.RestrictOptions): (true) | (nil, Failure)
  local merged, why = Sandbox.union(policy)
  if merged == nil then return nil, why end
  local trouble = not_in_process(merged)
  if trouble ~= "" then return denied(trouble) end
  local kept: mut {integer} = {}
  for _, fd in ipairs(options and options.fds or {}) do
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
  -- Merged again with every relative path named beneath this directory,
  -- so a cap and a grant of one path, spelled one relative and one
  -- absolute, meet: as written, the merge leaves the grant its letters
  -- and Landlock gets them (Hold.held_caps does the same for a start).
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
  -- A loopback grant or a `u` grant, allowed only in a network namespace of the process's own
  -- ([`network_isolated`]), leaves sockets to the start's hold: the filter lets the process make them, inet ones
  -- for a loopback grant, which the namespace holds, and unix ones for either, whose socket files Landlock holds.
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

--- Whether one range of `text`, a uid_map or gid_map's lines of the first
--- id inside, the first outside and how many, holds every id from `low`
--- to `high`.
local function mapped_run(text: string, low: integer, high: integer): boolean
  for line in text:gmatch("[^\n]+") do
    local first, _, count = line:match("^%s*(%d+)%s+(%d+)%s+(%d+)")
    if first ~= nil then
      local from, many = math.tointeger(tonumber(first)), math.tointeger(tonumber(count))
      if from ~= nil and many ~= nil and from <= low and from + many - 1 >= high then
        return true
      end
    end
  end
  return false
end

--- Whether `text`, a uid_map or gid_map as /proc/self/uid_map reads,
--- maps `id`, so a process of the namespace can take it.
---
---     print(Sandbox.maps_id("0 0 4294967295\n", 1000)) -- true
---     print(Sandbox.maps_id("0 100000 65536\n", 70000)) -- false
function Sandbox.maps_id(text: string, id: integer): boolean
  return mapped_run(text, id, id)
end

--- The highest id `text`, a uid_map or gid_map, maps, or nil for none.
local function highest_mapped(text: string): integer?
  local top: integer?
  for line in text:gmatch("[^\n]+") do
    local first, _, count = line:match("^%s*(%d+)%s+(%d+)%s+(%d+)")
    if first ~= nil then
      local from, many = math.tointeger(tonumber(first)), math.tointeger(tonumber(count))
      if from ~= nil and many ~= nil and many > 0 and (top == nil or from + many - 1 > top) then
        top = from + many - 1
      end
    end
  end
  return top
end

--- The user and group a root caller's program runs as, which is never
--- root: one id of a pool, `serial` choosing which, from the top of what
--- the caller's user namespace (`uid_map` and `gid_map`, as
--- /proc/self/uid_map and gid_map read) maps. The pool is the 4096 ids
--- below the highest both maps hold, kept clear of the topmost two ids of
--- the host (-1 and -2 as a signed id) and of 65534 and 65535, which
--- every system gives to nobody and to the overflow id: on the host, ids
--- 4294963198 to 4294967293, which no distribution or container runtime
--- assigns to a user (systemd keeps 2147483648 and up unallocated),
--- and in a namespace that maps only 65536 ids, 61438 to 65533. A
--- sandbox is given `serial % 4096` of them, so sandboxes whose serials
--- differ get different users; two with equal serials share one, which
--- costs only what a shared user does -- the files each owns that the
--- other can reach -- since each has a pid namespace and its own user
--- namespace's process count. Nil and a Failure where the namespace maps no
--- such run of ids.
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

--- Whether `id` is one of the pool [`Sandbox.user_id`] takes a root
--- caller's users from, for the maps `uid_map` and `gid_map`, which a
--- policy's `user` may not name: a concurrent sandbox may be given it.
---
---     print(Sandbox.in_pool("0 0 4294967295\n", "0 0 4294967295\n", 4294963198)) -- true
---     print(Sandbox.in_pool("0 0 4294967295\n", "0 0 4294967295\n", 1000)) -- false
function Sandbox.in_pool(uid_map: string, gid_map: string, id: integer): boolean
  local first, _ = Sandbox.user_id(uid_map, gid_map, 0)
  return first ~= nil and id >= first and id < first + USER_POOL
end

--- A new [`Mark`] in a fresh directory below `parent`, which must be
--- there: the run adds `mark.grant` to each policy it starts a program
--- under, and [`Sandbox.end_marked`] ends every process those hold once
--- the run is over. On Linux a run's pid namespace ends them, so a mark
--- is for macOS, where a program that leaves its process group and
--- session (`setsid`, a double fork) outlives the run otherwise. No
--- policy of the run may grant `parent`, or `unmarked` with it, which
--- hides its processes from the mark.
---
---     local mark = assert(Sandbox.mark("/data/agent"))
---     -- ... each policy with mark.grant among its grants ...
---     local ended = assert(Sandbox.end_marked(mark))
---     Sandbox.unmark(mark)
function Sandbox.mark(parent: string): (Sandbox.Mark) | (nil, Failure)
  local made, _, errno = sys.mkdtemp(parent .. "/mark-XXXXXX")
  if made == nil then return nil, Failure.system(errno, parent .. "/mark-XXXXXX") end
  -- Seatbelt matches a path by its real name (macOS's /var is /private/var).
  local dir, real_why = Fs.absolute(made)
  if dir == nil then
    local _, _ = Fs.remove_tree(made)
    return nil, real_why
  end
  local marked, unmarked = dir .. "/marked", dir .. "/unmarked"
  for _, path in ipairs({ marked, unmarked }) do
    local wrote, why = Fs.write(path, "", 0x180)
    if not wrote then
      local _, _ = Fs.remove_tree(dir)
      return nil, why
    end
  end
  return { dir = dir, marked = marked, unmarked = unmarked, grant = { path = marked, letters = "r" } }
end

--- Ends every process `mark` finds, on macOS: each of this user's held by
--- a profile that lets it read `mark.marked` and not `mark.unmarked`, as
--- a policy with `mark.grant` does. All are stopped before any is killed,
--- so none starts another meanwhile, and the search is made again until
--- it finds none. How many it killed; nil and why where they cannot be
--- listed, and on any other system, whose sandboxes end with their run.
function Sandbox.end_marked(mark: Sandbox.Mark): (integer) | (nil, Failure)
  local ended, _, errno = raw.seatbelt_end_marked(mark.marked, mark.unmarked)
  if ended == nil then return nil, Failure.system(errno, mark.dir) end
  return ended
end

--- Removes `mark`'s directory.
function Sandbox.unmark(mark: Sandbox.Mark)
  local _, _ = Fs.remove_tree(mark.dir)
end

--- Whether this host is macOS, which holds a sandboxed process by
--- Seatbelt and has neither Landlock, seccomp nor namespaces.
---
---     print(Sandbox.on_macos()) -- false on Linux
function Sandbox.on_macos(): boolean
  return rules.on_macos()
end

--- Whether a kernel, by its release as `uname` (and /proc/sys/kernel/osrelease) names
--- it, counts the processes of a user namespace apart from the user's in
--- the namespace it was made in, which `limits.processes` needs: Linux
--- 5.17, where the per-namespace counts were fixed. A stable kernel that
--- has the fixes under an older release is not recognized. A release this
--- cannot read is not one.
---
---     print(Sandbox.counts_per_namespace("6.1.0-generic")) -- true
---     print(Sandbox.counts_per_namespace("5.15.0")) -- false
function Sandbox.counts_per_namespace(release: string): boolean
  local major, minor = release:match("^(%d+)%.(%d+)")
  if major == nil then return false end
  local m, n = math.tointeger(tonumber(major)), math.tointeger(tonumber(minor))
  return m ~= nil and n ~= nil and (m > 5 or (m == 5 and n >= 17))
end

--- What the user of a root caller's sandbox, which has no supplementary
--- group, can do at the path `st` describes, to meet the grant letters
--- `letters`. Without `uid` it owns none of the files and is in none of
--- their groups: `"other"` when the mode's bits for everyone else give it
--- all of them, `"owner"` when only the owner's bits do (an idmapped
--- mount makes the sandbox's user the owner), and `""`, with what is
--- missing, when neither does. With `uid` and `gid`, a policy's `user`
--- and `group`, the kernel's own order holds: the owner's bits for the
--- file's owner and the group's for its group, `"user"` when they give it
--- all, the class after them not looked at. Reading needs `r`, and `x`
--- to reach what is in a directory; writing or creating needs `w`, and
--- `x` in a directory; running needs `x`; connecting to a socket needs
--- `w`; `by` names which. Only the mode is read: an access control list, a mount's flags
--- or a file system's own rules can allow or refuse more, and what is
--- beneath a directory has modes of its own.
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
      if need & (1 << (bit - 1)) ~= 0 and bits & (1 << (bit - 1)) == 0 then
        names[#names + 1] = name
      end
    end
    return { by = "", lacks = "its mode " .. string.format("%04o", st.mode & 4095) ..
        " does not give " .. whom .. " the right to " .. table.concat(names, " and ") }
  end
  if uid ~= nil and st.uid == uid then
    if owner & need == need then return { by = "user", lacks = "" } end
    return lacking(owner, "its owner, user " .. tostring(uid) .. ",")
  end
  if gid ~= nil and st.gid == gid then
    if group & need == need then return { by = "user", lacks = "" } end
    if owner & need == need then return { by = "owner", lacks = "" } end
    return lacking(group, "its group, " .. tostring(gid) .. ",")
  end
  if other & need == need then return { by = "other", lacks = "" } end
  if owner & need == need then return { by = "owner", lacks = "" } end
  return lacking(owner, "its owner")
end

return Sandbox
