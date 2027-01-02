--- The policy layer shared by cosmic.sandbox and cosmic.sandbox.seatbelt: policy types, value checks, named profiles,
--- and policy merging. Use [`cosmic.sandbox`], which re-exports and documents all of it. This module is separate from
--- cosmic.sandbox only so cosmic.sandbox.seatbelt (which cosmic.sandbox requires) can require it.

local Failure = require("cosmic.failure")
local FieldPath = require("internal.cosmic.field_path")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Ip = require("cosmic.net.ip")
local Grant = require("cosmic.relay.grant")
local RelayConfig = require("internal.cosmic.relay_config")
local sys = require("cosmic.sys")

-- Taken at load: a test that replaces a member of the library table does not
-- change what a profile holds.
local uname <const> = sys.uname
local stat <const> = sys.stat

local record rules
  --- How far a program is isolated from the host. `file` gives it its own root holding only what is granted. `proc`
  --- gives it its own process space and /proc.
  enum Isolate
    "file"
    "proc"
  end

  --- What a program may do beyond its basics (memory, time, threads, the descriptors it was handed, the files its
  --- grants allow, running programs):
  ---
  --- - `fork` starts processes.
  --- - `jit` maps executable memory that belongs to no file.
  --- - `fattr` changes a file's mode, times, owner and attributes.
  --- - `nest` builds a sandbox of its own.
  --- - `setid` gives a file the setuid or setgid bit where a call that sets a mode is already allowed (creating a
  ---   file, and with `fattr` changing a mode). Without `setid`, the filter refuses those bits on Linux.
  enum Promise
    "fork"
    "jit"
    "fattr"
    "nest"
    "setid"
  end

  --- One path a program may reach, and how: a [`rules.Grant`] that names a `path`.
  record Path
    --- The path as the program sees it, relative to the directory it
    --- runs in. It must exist when the program starts.
    path: string
    --- What the program may do at `path`, using letters from "rwxcu" in that order:
    ---
    --- - `r` reads files and lists directories.
    --- - `w` writes and truncates files. Truncation that opens no descriptor to write, as truncate(2) does, needs
    ---   Landlock ABI 3, and is refused below ABI 3 and under `nest`.
    --- - `x` runs files.
    --- - `c` creates and removes what is in a directory, never the path itself, so on a file it gives nothing. A
    ---   grant of `c` above covers a file's path, and on Linux without `isolate` file a directory's path too.
    --- - `u` connects to the unix socket at the path. This needs Landlock ABI
    ---   9. Below ABI 9 it works only under `isolate` file, and only where no grant is a directory or a socket
    ---      without `u`, since nothing else tells the granted socket from the root's others.
    ---
    --- A grant on a directory reaches what is beneath it, so a grant beneath another takes nothing away. A cap does.
    --- Only under `isolate` file does a grant without `w` or without `x` hold its path so beneath a grant that allows
    --- writing or running (not one shown there `from` elsewhere). The directories between the two grants then cannot
    --- be renamed or removed, and a file renamed out of one is copied (EXDEV), as with directories above a cap.
    letters: string
    --- The host's path, when it differs from `path`: the program sees this
    --- file or directory under another name. Needs `isolate` file.
    from?: string
  end

  --- The most the other grants give at a path and beneath it, as a [`rules.Grant`]:
  --- `{ at_most = ".git", letters = "r" }`. It grants nothing of its own. A grant of the path, a grant beneath it,
  --- and what a grant above it reaches there are all cut to these letters, so a tree granted `rwxc` can hold a part
  --- the program only reads. Its letters are `r` or `rx`. The path must exist when the program starts, as a grant's
  --- path must.
  ---
  --- A cap is "live" ([`rules.live_caps`]) when a grant above it gives more:
  ---
  --- - On Linux, a live cap is held by a read-only mount at its path in the program's own root, so it needs `isolate`
  ---   file. It is refused beneath a grant of `u`, because a read-only mount does not stop a connect.
  --- - On macOS, a live cap is held by Seatbelt rules that deny writes and connects there, and deny runs when `x` is
  ---   not given.
  ---
  --- Because both hold the path by name, no directory between a live cap and the topmost grant above it can be
  --- renamed, removed, or recreated at its name. Linux binds each directory over itself (so renaming a file out of
  --- one crosses mounts), and macOS denies the operation. [`Sandbox.restrict`] refuses a live cap, because Landlock
  --- only adds rights.
  record Cap
    --- The path, as a grant's: relative to the directory the program runs in.
    at_most: string
    --- The letters left there: "r" or "rx".
    letters: string
  end

  --- System calls a program may make beyond its basics, as a [`rules.Grant`]: `{ calls = "fork" }`.
  record Calls
    --- Which ones ([`rules.Promise`]).
    calls: rules.Promise
  end

  --- A host a program may reach through the sandbox's relay, as a [`rules.Grant`]: `{ connect = "github.com:443" }`.
  record Connect
    --- The target, "host:port", where the host or port can be "*" for any. A host is a DNS name, an IPv4 address, or
    --- an IPv6 address in brackets. A DNS name is read in lower case without a final dot. A pattern, an underscore,
    --- and anything else the relay's readers refuse are refused here too ([`cosmic.relay.grant`]).
    ---
    --- A target may name nodes of the machine's tailnet instead, as tailscaled lists them when the sandbox starts
    --- ([`cosmic.sandbox.tailnet`]). For example, `tag:db:5432` grants every address of each peer tagged `tag:db`,
    --- and `user:will@example.com:*` grants every address of each untagged peer that user owns.
    connect: string
  end

  --- A secret from the caller's environment that a program uses at one host and never holds, as a [`rules.Grant`]:
  --- `{ credential = "GH_TOKEN", host = "api.github.com" }`. The program's own variable of that name holds a
  --- placeholder, new for each start. The program sends its requests to `https://api.github.com`, or `http://`,
  --- through the sandbox's relay as its proxy variables direct. The relay reads each request and sends it again over
  --- TLS to that host's port 443, replacing the placeholder with the secret value. It does so only in an
  --- `Authorization`, `X-Api-Key` or `X-Goog-Api-Key` header: as the whole value, after a scheme (`Bearer`), or as the user or password
  --- of a `Basic` header (for a password, the user is at most 16 bytes). No other host receives the value. A redirect
  --- goes back to the program, and the value in a reply is replaced with the placeholder again, including in base64.
  --- A compressed reply is refused, and the program gets no part of a body (a range), so no download resumes. The
  --- host is trusted not to return a part of the value or another form of it. The relay reads all of the program's
  --- requests to that host, whether or not a [`rules.Connect`] grants it.
  ---
  --- To read `https://`, the relay ends the program's own TLS using a certificate made for this start and these hosts
  --- alone. The program trusts it through a file named by `SSL_CERT_FILE`, `CURL_CA_BUNDLE`, `GIT_SSL_CAINFO`,
  --- `NODE_EXTRA_CA_CERTS` and `REQUESTS_CA_BUNDLE`. That file also holds the roots this program carries, the
  --- certificates named by this process's own `SSL_CERT_FILE`, and those named by any other of these variables that
  --- `env` passes on. Any of these variables that `set_env` sets stays as it is. A program that reads its trust from
  --- elsewhere (such as one written in Go on macOS) can send only `http://`.
  record Credential
    --- The variable's name.
    credential: string
    --- The one host that gets its value: a DNS name in lower case, with no port.
    host: string
  end

  --- A named set of grants a program is given, as a [`rules.Grant`]: `{ profile = "system" }`.
  record Profile
    --- The profile's name. [`Sandbox.union`] replaces it with the profile's grants:
    ---
    --- - "system": what a dynamically linked program needs to start.
    --- - "programs": the host's programs, runnable. A shell also needs `{ calls = "fork" }` to start them.
    --- - "proc": read access to the host's /proc.
    profile: string
  end

  --- A variable passed through from the caller's environment, as a [`rules.Grant`]: `{ env = "HOME" }`.
  record Env
    --- Its name.
    env: string
  end

  --- An address of 127/8 a program uses inside its own network, as a [`rules.Grant`]: `{ loopback = "127.0.0.2" }`.
  record Loopback
    --- The address.
    loopback: string
  end

  --- One thing a program may do, identified by the field it alone has:
  ---
  --- - reach a path (`{ path = "data", letters = "r" }`, [`rules.Path`])
  --- - make system calls beyond its basics (`{ calls = "fork" }`, [`rules.Calls`])
  --- - reach a host (`{ connect = "github.com:443" }`, [`rules.Connect`])
  --- - use a secret at a host without holding it (`{ credential = "GH_TOKEN", host = "api.github.com" }`,
  ---   [`rules.Credential`])
  --- - include a profile's grants (`{ profile = "system" }`, [`rules.Profile`])
  --- - read a variable from the caller's environment (`{ env = "HOME" }`, [`rules.Env`])
  --- - use an address of its own network (`{ loopback = "127.0.0.2" }`, [`rules.Loopback`])
  --- - cap what other grants give beneath a path (`{ at_most = ".git", letters = "r" }`, [`rules.Cap`])
  type Grant = Path | Calls | Connect | Credential | Profile | Env | Loopback | Cap

  --- Resource limits on every process the program starts. Nil is the
  --- start's default: 1024 open files, no core dump, and under `isolate`
  --- 4096 processes where the kernel counts them per user namespace;
  --- nothing else.
  record Limits
    --- The most descriptors a process may hold open (at least 1).
    mut open_files?: integer
    --- The most bytes a process may write to one file.
    mut file_bytes?: integer
    --- The CPU seconds a process may spend (at least 1). Soft and hard
    --- limit are the same, so a process past it is ended by SIGKILL, with
    --- no SIGXCPU to catch first.
    mut cpu_seconds?: integer
    --- The most processes and threads of the whole sandbox, counted by the user namespace it runs in (at least 1).
    --- Applies to a child with `isolate` "proc" or "file" on Linux 5.17 or later.
    mut processes?: integer
    --- The size in bytes of the sandbox's own /tmp, which `setup.tmp` makes
    --- under `isolate` "file" (at least 1): 256 MiB when nil. The kernel
    --- holds it in memory, in whole pages.
    mut tmp_bytes?: integer
    --- The most bytes of memory the whole sandbox may use, counting its processes, their page cache and its own /tmp
    --- together (at least 1). Past this limit, every process in the sandbox is ended by SIGKILL. Applies to a child
    --- on Linux, enforced by a cgroup that this process must be allowed to create ([`Child.Options.policy`] says
    --- where it is). If this process cannot create the cgroup, the start fails. While the child starts, before the
    --- start returns, up to 256 MiB is allowed. No sandbox maps the host's reserved huge pages (which a cgroup does
    --- not count), except through a file on a hugetlbfs mount that a grant reaches or a descriptor for such pages
    --- handed to it.
    mut memory_bytes?: integer
    --- Maximum CPU time the whole sandbox may use, as a percentage of one processor (from 1 to 1,000,000). 50 is half
    --- a processor and 200 is two. Past this limit, the sandbox waits. Held the same way as `memory_bytes`.
    mut cpu_percent?: integer
  end

  --- What a program is held to; every field is optional, and what a policy
  --- leaves out it does not have.
  record Policy
    --- What the program may do. Grants cover the paths and hosts it reaches, system calls beyond the basics,
    --- profiles, caller variables it reads, and addresses of its own network.
    grants?: {Grant}
    --- How far the program is isolated from the host. With "file", a writable grant on a tree the program's user does
    --- not own (such as `/etc` as `rwc`) is mounted so the program is the tree's owner there. It can write the
    --- owner's files, including root's, through that mount.
    isolate?: {Isolate}
    --- Setup for the program, separate from rights ([`rules.Setup`]). Covers environment variables to set, the
    --- temporary directory, the user and group to run as, and the database to run on.
    setup?: Setup
    --- The resources it may spend.
    limits?: Limits
  end
  --- Setup for a program ([`rules.Policy`]'s `setup`). Only a policy's grants give rights. [`Sandbox.union`] refuses
  --- two different values for the same field, and [`Sandbox.intersect`] joins fields the same way as a union.
  record Setup
    --- Environment variables to set, by name. Together with `env` grants (and PWD on macOS), these form the program's
    --- entire environment; `set_env` wins if a name is in both. On macOS, if neither names PWD, startup sets it to
    --- the program's directory so a shell finds a directory the profile lets it stat but not read.
    set_env?: {string:string}
    --- Lowercase hex SHA-256 digests that replace `set_env` values in a decoded policy, keyed by variable name.
    --- [`PolicyJson.encode`] writes these so encoded output shows when a value changes without exposing the value. A
    --- policy with a digest but no matching value cannot start a program.
    set_env_digests?: {string:string}
    --- Whether the program gets a fresh, writable temporary directory named by `TMPDIR`. Under `isolate` file, this
    --- is the root's own /tmp. Its default is `rwc`; granting "/tmp" with no `from` and `rwxc` lets the program run
    --- files from it. Under `isolate` file, a `set_env` TMPDIR beneath /tmp is kept for a directory the program
    --- creates there. With or without `isolate` file, a `set_env` TMPDIR inside a directory granted `w` and `c` is
    --- also kept.
    tmp?: boolean
    --- Whether Linux startup must fail if a descriptor handed to the program is a socket that the kernel's Landlock
    --- ABI cannot restrict. That includes:
    --- - a TCP socket below ABI 4 or a UDP socket below ABI 10,
    --- - either TCP or UDP under a network of the program's own,
    --- - an inet socket of another protocol or a socket of another family,
    --- - a unix socket that is not a connected or listening stream below ABI 6, or below ABI 9 when the root shows
    ---   the host's socket files.
    ---
    --- Other restrictions have fallbacks on older kernels (the promises filter handles truncation, device ioctls, and
    --- signals; a `u` grant is refused), so the default (false) starts the program restricted as far as the kernel
    --- allows. A program with the `nest` calls grant gives up Landlock and is refused such a socket regardless of
    --- this field ([`Child.start`]). This check runs only at startup; a socket passed later over a connected unix
    --- socket is not checked. Merging two policies yields true if either is true. On macOS, Seatbelt restricts
    --- sockets by profile, so no extra check runs.
    whole?: boolean
    --- The user ID a child runs as (1 to 4294967294; never root, or the overflow ids 65534 and 65535). For a root
    --- caller, this replaces the user assigned from a pool ([`Sandbox.user_id`]). It stays the same on every start,
    --- may own the files the child works on, and may not be a pool user. Only a root caller can choose another user;
    --- any other caller may name only itself, which changes nothing. On macOS, Seatbelt changes no credentials, so
    --- any user other than the caller is refused, and a root caller is refused.
    ---
    --- Unlike a pool user, a named user is shared with whatever else runs as it on the host. Every process of that
    --- user, sandboxed or not, can read the child's environment (including `set_env` values), reopen its descriptors
    --- through /proc, ptrace it if the host's Yama allows, and use the directory `tmp` creates. If the child holds a
    --- secret, name a user that nothing else runs as.
    ---
    --- Under `isolate` "file", a grant the child can use only as the grant's owner is mounted so the owner's files
    --- appear as the child's own. Any files the child owns beneath that grant then appear as the owner's, stay owned
    --- by the child on the host, and are reached as their mode allows everyone (and the group, if their group is the
    --- grant owner's). Any other user's files there appear as owned by the overflow id: they can be read and run as
    --- their mode allows everyone (or the child's group, if their group is the grant owner's), but never written.
    user?: integer
    --- The group a child runs as, paired with `user`. For a root caller, it defaults to `user`'s own number if
    --- omitted; for any other caller, it is the caller's own group. On macOS, only the caller's own group is allowed,
    --- as with `user`.
    group?: integer
    --- A database the program runs on, by absolute path ([`rules.Database`]). The program runs as this program's core
    --- started on that database (`core --database <path>`), so it can `require` only the modules in that file and
    --- nothing from the tree or this program's own file. The file is written by [`Store.seal`], with `main` naming
    --- what runs. It must be a regular file with no ".." in its path, or [`Sandbox.check`] refuses it.
    ---
    --- [`Child.start`] runs only this program this way, when it is a cosmic core (a host program has no database). It
    --- grants the database file read-only and grants the core, and refuses any grant reaching this program's own file
    --- (which holds modules the database leaves out). For the same reason, the "system" profile cannot be combined
    --- with a database when this program is installed under a directory the profile grants (/usr); startup fails and
    --- names the file. [`Sandbox.restrict`] refuses a database because a running process cannot change its program.
    --- Two different databases do not merge. With a `sha256`, [`Child.start`] runs only on a file with that digest;
    --- [`PolicyJson.encode`] writes the digest so the text records content as well as path, and merging keeps it.
    database?: rules.Database
    --- A name used on macOS to find the program and any processes it starts after the parent run ends
    --- ([`Sandbox.mark`]). The profile lets the program look up the Mach service of that name. Because no one serves
    --- it, the program gains no capability, and no other grant gives that right. Two different marks do not merge.
    --- Ignored on other platforms.
    mark?: string
  end

  --- A database that a policy names: its absolute `path`, and the SHA-256 of its bytes (`sha256`, 64 lowercase hex
  --- digits). `path` and `sha256` travel together through copies, [`Sandbox.union`] and [`PolicyJson.encode`], so a
  --- digest is never apart from the path it was taken at. With `sha256`, the policy runs only on a file with that
  --- digest. Without `sha256`, the policy names a file and not its content. [`Sandbox.database`] takes the digest of
  --- a file now.
  record Database
    --- The file's absolute path, with no "..".
    path: string
    --- The SHA-256 of the file's bytes, in lowercase hex; nil for a path alone.
    sha256?: string
  end

  --- The kernel layers that hold a child: what [`Child.start`] passes to its spawn, reported by [`Child.layers`]
  --- without applying anything.
  record Layers
    --- The paths in the first Landlock ruleset holding the process, each with its letters. For a child, this includes
    --- startup grants: `rx` on the program and its loaders (or on this program's core for a cosmic child), the
    --- directory `tmp` creates, and for an unveiled child its own /proc to read and the /tmp that `tmp` mounts. Empty
    --- under the `nest` calls grant, which gives up Landlock and relies on the root's bind mounts instead.
    landlock: {rules.Path}
    --- The paths in a second Landlock ruleset that a cosmic child's core applies at boot, before any module loads. It
    --- holds the policy's grants without startup's `rx` on the core, so the kernel holds the child to the policy
    --- alone. Under `isolate` file, it uses the paths where the root binds the grants, plus the root's own /proc and
    --- /tmp. Empty for a host program or under `nest`.
    boot: {rules.Path}
    --- The groups of system calls a seccomp filter allows beyond the
    --- basics.
    calls: {rules.Promise}
    --- Whether a dedicated filter refuses execve and execveat, which happens when the last ruleset (`boot` if
    --- present) has no `x`. False for a host program or a `nest` child, since they keep `rx` on their startup files.
    exec_refused: boolean
    --- The socket families the filter lets the process make: "unix" for a
    --- child with a `u` grant, "inet" for one with a loopback or a
    --- connect grant.
    sockets: {rules.Socket}
    --- The namespaces a child creates for itself at startup. An unveiled child (`isolate`, or a root caller's policy
    --- that creates a namespace) gets "user", "pid", "mount", and "ipc". A child with its own network (a loopback,
    --- connect, or `u` grant) gets "user" and "net". A child with both gets all five.
    namespaces: {rules.Namespace}
    --- Whether the child has its own root (`isolate` file), which binds only what is granted.
    root: boolean
    --- The hosts the relay reaches for the child: its connect grants.
    relay: {string}
    --- The secrets the relay puts in for the child, each "NAME@host": its credential grants.
    credentials: {string}
    --- The 127/8 addresses the policy declares for the child's own network (its loopback grants). The relay's own
    --- listeners are not included.
    loopback: {string}
    --- The resource limits, by the names spawn and restriction take
    --- ([`rules.rlimits`]); a child's `nproc` among them.
    rlimits: {string:integer}
    --- Limit shared across all processes in the child's own cgroup, or nil for no cgroup.
    memory_bytes?: integer
    cpu_percent?: integer
  end

  --- A policy's answer to a question about itself ([`rules.check`], [`rules.allows`]): yes, or no and why not. An
  --- answer, not a failure: it never shares the `(T) | (nil, Failure)` shape of a call that went wrong.
  record Verdict
    --- Whether the answer is yes.
    ok: boolean
    --- The reason when `ok` is false, under the module's name ("sandbox: ..."). Empty string when `ok` is true, never
    --- nil.
    why: string
  end

  --- A cap that allows less than a grant above it ([`rules.live_caps`]). The kernel holds it apart because the grant
  --- alone would cover the cap's path.
  record Live
    --- The cap.
    cap: Cap
    --- The letters from grants above the cap that the cap omits, in "rwxcu" order.
    over: string
    --- The deepest grant above the cap. Under `isolate` file, the cap's mount lies on this grant's mount.
    under: Path
  end

  --- A socket family a filter lets a program make ([`rules.Layers`]).
  enum Socket
    "unix"
    "inet"
  end

  --- A namespace a child starts in ([`rules.Layers`]).
  enum Namespace
    "user"
    "pid"
    "mount"
    "ipc"
    "net"
  end
end

--- Returns nil and a Failure for `why` under the name "sandbox", matching [`cosmic.sandbox`].
local refuse <const> = Failure.refuser("sandbox")

local LETTERS <const> = "rwxcu"

--- Caches [`canonical_letters`] results. A policy uses few letter sets, while a start with thousands of grants checks
--- each one. Only strings of "rwxcu" of length at most 8 are kept, so the cache is bounded.
local canonical_of: mut {string: string} = {}

--- Returns `letters` deduplicated in "rwxcu" order, or nil if `letters` is empty or contains another letter.
local function canonical_letters(letters: string): string?
  local known = canonical_of[letters]
  if known ~= nil then return known end
  local seen: mut {string:boolean} = {}
  for i = 1, #letters do
    local letter = letters:sub(i, i)
    if not LETTERS:find(letter, 1, true) then return nil end
    seen[letter] = true
  end
  local out: mut {string} = {}
  for i = 1, #LETTERS do
    local letter = LETTERS:sub(i, i)
    if seen[letter] == true then out[#out + 1] = letter end
  end
  if #out == 0 then return nil end
  local canonical = table.concat(out)
  if #letters <= 8 then canonical_of[letters] = canonical end
  return canonical
end

--- Returns true if `path` has a ".." segment, which the kernel resolves past a link rather than lexically.
local function climbs(path: string): boolean
  if path:find("..", 1, true) == nil then return false end
  for segment in path:gmatch("[^/]+") do
    if segment == ".." then return true end
  end
  return false
end

--- Whether `name` can be an environment variable's name.
local function env_name_ok(name: string): boolean
  return name ~= "" and not name:find("=", 1, true) and not name:find("\0", 1, true)
end

local PROFILES <const>: {string} = { "proc", "programs", "system" }

--- Refusal message for the nonexistent "cosmic" profile, explaining what to write instead.
local NO_COSMIC <const> = "there is no profile \"cosmic\": a start of this program runs its core with no grant, " ..
  "as it runs any program with what it needs to start; a program that runs this program again grants its file by name"

local PROMISES <const>: {string} = { "fattr", "fork", "jit", "nest", "setid" }

local function listed(name: string, names: {string}): boolean
  for _, known in ipairs(names) do
    if known == name then return true end
  end
  return false
end

--- Returns the field path for `steps` from the root. A string names a field; an integer names a list element by its
--- Lua index.
local function path_of(steps: {string | integer}): string
  local path = FieldPath.root
  for _, step in ipairs(steps) do
    path = if step is string then FieldPath.field(path, step) else FieldPath.index(path, step) end
  end
  return path
end

--- Returns a refusal message for limit `name` if `value` is below `least`, or "" if `value` is nil or at least
--- `least`.
local function below(name: string, value: integer?, least: integer): string
  if value == nil or value >= least then return "" end
  return path_of({ "limits", name }) .. ": a limit is at least " .. tostring(least)
end

--- Returns a refusal message if `loopback` and `connect` conflict, or "". A `loopback` address is the program's own
--- network, kept direct by `NO_PROXY`, while a `connect` target on that address names a host service reached through
--- the relay. Because `NO_PROXY` matches by host, the port cannot tell them apart. Uses the loopback grant's path
--- when `places` gives its index; for a merged policy, names `$.grants` and the address.
local function loopback_conflict(loopback: {string}, places: {integer}?, connect: {string}): string
  for i, address in ipairs(loopback) do
    local target = RelayConfig.naming(connect, address)
    if target ~= "" then
      local place = if places ~= nil then places[i] else nil end
      return (if place ~= nil then path_of({ "grants", place, "loopback" }) .. ": " else
        path_of({ "grants" }) .. ": in the merged policy, " end) .. "\"" .. address .. "\" is also the host address that " ..
        "connect \"" .. target .. "\" names, and a proxy client cannot tell the two apart by port: " ..
        "give the sandbox's own services another 127.x address (127.0.0.2, say)"
    end
  end
  return ""
end

--- `path_of(steps)` and `why`, as a refusal says it.
local function refused_at(steps: {string | integer}, why: string): string
  return path_of(steps) .. ": " .. why
end

--- Grants gathered by [`invalid_grant`] for whole-policy checks: `connect` targets, and `loopback` addresses with
--- each grant's index.
local record Gathered
  connects: mut {string}
  loopback: mut {string}
  places: mut {integer}
end

--- Returns the first error in `grant` (at index `i`) in [`invalid`] format, or "". Adds any `connect` or `loopback`
--- grant to `found`.
local function invalid_grant(grant: rules.Grant, i: integer, exact: boolean, found: Gathered): string
  if grant is rules.Profile then
    local name = grant.profile
    if name == "cosmic" then return refused_at({ "grants", i, "profile" }, NO_COSMIC) end
    if not listed(name, PROFILES) then
      return refused_at({ "grants", i, "profile" }, "unknown profile \"" .. name .. "\" (known: " ..
          table.concat(PROFILES, ", ") .. ")")
    end
    return ""
  end
  if grant is rules.Env then
    if not env_name_ok(grant.env) then
      return refused_at({ "grants", i, "env" }, "a variable's name is not empty and holds no '=' or NUL")
    end
    return ""
  end
  if grant is rules.Loopback then
    if not Ip.loopback4(grant.loopback) then
      return refused_at({ "grants", i, "loopback" }, "\"" .. grant.loopback .. "\" is not an address of 127/8")
    end
    found.loopback[#found.loopback + 1] = grant.loopback
    found.places[#found.places + 1] = i
    return ""
  end
  if grant is rules.Connect then
    local target = grant.connect
    local tailnet, wrong = Grant.tailnet(target)
    if tailnet == nil then
      return refused_at({ "grants", i, "connect" }, "\"" .. target .. "\" is not a tailnet target: " .. tostring(wrong) ..
          " (tag:<tag>:<port> or user:<login>:<port>, the port from 1 to 65535 or \"*\" for any)")
    end
    local why = ""
    if tailnet == false then
      local _, wrong_target = Grant.parse(target)
      if wrong_target ~= nil then why = tostring(wrong_target) end
    end
    if why ~= "" then
      return refused_at({ "grants", i, "connect" }, "\"" .. target .. "\" is not a target the relay can use: " ..
          why .. " (host:port, the host a name, an IPv4 address, an IPv6 address in " ..
          "brackets or \"*\" for any name, the port from 1 to 65535 or \"*\" for any)")
    end
    found.connects[#found.connects + 1] = target
    return ""
  end
  if grant is rules.Credential then
    if not env_name_ok(grant.credential) then
      return refused_at({ "grants", i, "credential" }, "a variable's name is not empty and holds no '=' or NUL")
    end
    local name, wrong = Grant.name(grant.host)
    if name ~= grant.host then
      return refused_at({ "grants", i, "host" }, "\"" .. tostring(grant.host) .. "\" is not a host a credential goes to: " ..
          (if name == nil then tostring(wrong) else "it is written \"" .. name .. "\"" end) ..
          " (one DNS name in lower case, with no port: api.github.com)")
    end
    return ""
  end
  if grant is rules.Calls then
    if not listed(grant.calls, PROMISES) then
      return refused_at({ "grants", i, "calls" }, "unknown calls \"" .. tostring(grant.calls) .. "\" (known: " ..
          table.concat(PROMISES, ", ") .. ")")
    end
    return ""
  end
  if grant is rules.Cap then
    local cap_path = grant.at_most
    if cap_path == "" or cap_path:find("\0", 1, true) ~= nil then
      return refused_at({ "grants", i, "at_most" }, "a cap names a path that is not empty and holds no NUL")
    end
    if climbs(cap_path) then
      return refused_at({ "grants", i, "at_most" }, "\"..\" is not allowed; name the directory itself")
    end
    local capped = canonical_letters(grant.letters)
    if capped ~= "r" and capped ~= "rx" then
      return refused_at({ "grants", i, "letters" }, "a cap leaves \"r\" or \"rx\": it holds a path to reading, " ..
          "or to reading and running")
    end
    if exact and capped ~= grant.letters then
      return refused_at({ "grants", i, "letters" }, "\"" .. grant.letters .. "\" is not in the order of \"" ..
          LETTERS .. "\", each letter once: \"" .. tostring(capped) .. "\"")
    end
    return ""
  end
  if grant.path == "" or grant.path:find("\0", 1, true) ~= nil then
    return refused_at({ "grants", i, "path" }, "a grant names a path that is not empty and holds no NUL, or calls")
  end
  if climbs(grant.path) then
    return refused_at({ "grants", i, "path" }, "\"..\" is not allowed; name the directory itself")
  end
  local canonical = canonical_letters(grant.letters)
  if canonical == nil then
    return refused_at({ "grants", i, "letters" }, "letters are of \"" .. LETTERS .. "\", at least one")
  end
  if exact and canonical ~= grant.letters then
    return refused_at({ "grants", i, "letters" }, "\"" .. grant.letters .. "\" is not in the order of \"" ..
        LETTERS .. "\", each letter once: \"" .. canonical .. "\"")
  end
  local from = grant.from
  if from ~= nil and (from == "" or from:find("\0", 1, true) ~= nil) then
    return refused_at({ "grants", i, "from" }, "a host path is not empty and holds no NUL")
  end
  return ""
end

--- Returns true if `name` has the form [`Sandbox.mark`] produces: "cosmic.mark." followed by 32 lowercase hex digits.
--- No other name counts as a mark, because otherwise a policy could reach a real service of that name and
--- [`Sandbox.end_marked`] would end every process allowed to reach it.
function rules.is_mark(name: string): boolean
  return #name == 44 and name:find("^cosmic%.mark%.[0-9a-f]+$") ~= nil
end

--- Returns the first error in `setup` in [`invalid`] format, or "".
local function invalid_setup(setup: rules.Setup): string
  for name, value in pairs(setup.set_env or {}) do
    if not env_name_ok(name) then
      return refused_at({ "setup", "set_env", name }, "\"" .. name .. "\" is not a variable's name: not empty, no '=' or NUL")
    end
    if value:find("\0", 1, true) then
      return refused_at({ "setup", "set_env", name }, "a value holds no NUL")
    end
  end
  for name, digest in pairs(setup.set_env_digests or {}) do
    if not env_name_ok(name) then
      return refused_at({ "setup", "set_env_digests", name }, "\"" .. name .. "\" is not a variable's name: not empty, " ..
          "no '=' or NUL")
    end
    if not digest:match("^%x+$") or #digest ~= 64 or digest:find("%u") ~= nil then
      return refused_at({ "setup", "set_env_digests", name }, "a digest is 64 lowercase hex digits")
    end
  end
  for _, field in ipairs({ "user", "group" }) do
    local id = if field == "user" then setup.user else setup.group end
    if id ~= nil and (math.type(id) ~= "integer" or id < 1 or id > 4294967294) then
      return refused_at({ "setup", field }, "an id is a whole number from 1 to 4294967294: never root")
    end
    if id == 65534 or id == 65535 then
      return refused_at({ "setup", field }, tostring(id) .. " is the overflow id, which the kernel shows for an id " ..
          "a namespace does not map: name another")
    end
  end
  local mark = setup.mark
  if mark ~= nil and not rules.is_mark(mark) then
    return refused_at({ "setup", "mark" }, "a mark is a name Sandbox.mark made")
  end
  if setup.group ~= nil and setup.user == nil then
    return refused_at({ "setup", "group" }, "a group is given with a user")
  end
  local given = setup.database
  if given ~= nil then
    local path = given.path
    if path == "" or path:find("\0", 1, true) ~= nil then
      return refused_at({ "setup", "database", "path" }, "a path is not empty and holds no NUL")
    end
    if path:sub(1, 1) ~= "/" then
      return refused_at({ "setup", "database", "path" }, "\"" .. path .. "\" is relative: the program's directory is not the " ..
          "one this is read from, so name the file by its absolute path")
    end
    if climbs(path) then
      return refused_at({ "setup", "database", "path" }, "\"..\" is not allowed; name the file itself")
    end
    local digest = given.sha256
    if digest ~= nil and not (digest:find("^%x+$") ~= nil and #digest == 64 and digest:lower() == digest) then
      return refused_at({ "setup", "database", "sha256" }, "a digest is 64 lowercase hex digits")
    end
    local found, trouble = sys.stat(path)
    if found == nil then
      return refused_at({ "setup", "database", "path" }, path .. ": " .. trouble)
    end
    if found.kind ~= "file" then
      return refused_at({ "setup", "database", "path" }, path .. " is not a regular file")
    end
  end
  return ""
end

--- Returns the first error in `limits` in [`invalid`] format, or "".
local function invalid_limits(limits: rules.Limits): string
  for _, why in ipairs({
      below("open_files", limits.open_files, 1), below("cpu_seconds", limits.cpu_seconds, 1),
      below("processes", limits.processes, 1), below("file_bytes", limits.file_bytes, 0),
      below("tmp_bytes", limits.tmp_bytes, 1), below("memory_bytes", limits.memory_bytes, 1),
      below("cpu_percent", limits.cpu_percent, 1),
  }) do
    if why ~= "" then return why end
  end
  -- 10,000 processors: more than Linux has, and what the kernel takes.
  if (limits.cpu_percent or 1) > 1000000 then
    return "$.limits.cpu_percent: a limit is at most 1000000"
  end
  return ""
end

--- Returns the first invalid value in `p` (formatted like `$.grants[0].letters: why`), or "" if all values are valid.
--- Teal checks the field types; this checks constraints the types do not express. When `exact` is true, each grant's
--- letters must already be in "rwxcu" order without duplicates, as [`Sandbox.check`] requires.
local function invalid(p: rules.Policy, exact: boolean): string
  local found: Gathered = { connects = {}, loopback = {}, places = {} }
  for i, grant in ipairs(p.grants or {}) do
    local why = invalid_grant(grant, i, exact, found)
    if why ~= "" then return why end
  end
  local conflict = loopback_conflict(found.loopback, found.places, found.connects)
  if conflict ~= "" then return conflict end
  local why = invalid_setup(p.setup or {})
  if why ~= "" then return why end
  return invalid_limits(p.limits or {})
end

--- Returns a Verdict on whether `p`'s values are valid. See [`Sandbox.check`].
function rules.check(p: rules.Policy, exact?: boolean): rules.Verdict
  local bad = invalid(p, exact == true)
  if bad ~= "" then return { ok = false, why = "sandbox: " .. bad } end
  return { ok = true, why = "" }
end

--- Returns `path` without repeated or trailing "/" or "." segments. Does not clean ".." segments, because the kernel
--- resolves them past a link rather than lexically; [`invalid`] refuses them. An empty result becomes "." (relative)
--- or "/".
function rules.clean_path(path: string): string
  -- Fast path: most paths are already clean (no "//", no "." segment, and no trailing "/" except "/").
  if path == "/" or (path ~= "" and path:sub(-1) ~= "/" and path:find("//", 1, true) == nil and
      path ~= "." and path:find("^%./") == nil and path:find("/%./") == nil and path:find("/%.$") == nil) then
    return path
  end
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    if part ~= "." then parts[#parts + 1] = part end
  end
  local joined = table.concat(parts, "/")
  if path:sub(1, 1) == "/" then return "/" .. joined end
  if joined == "" then return "." end
  return joined
end
local clean_path = rules.clean_path

--- Returns true if `inner` is `outer` or beneath it (both cleaned). An absolute path is never beneath a relative one,
--- and a relative path is never beneath an absolute one.
function rules.within(inner: string, outer: string): boolean
  if inner == outer or (outer == "/" and inner:sub(1, 1) == "/") then return true end
  if outer == "." then return inner:sub(1, 1) ~= "/" end
  return inner:sub(1, #outer + 1) == outer .. "/"
end
local within = rules.within

--- Returns the letters of "rwxcu" present in both `a` and `b`, in that order, or "".
local function common_letters(a: string, b: string): string
  local out: mut {string} = {}
  for i = 1, #LETTERS do
    local letter = LETTERS:sub(i, i)
    if a:find(letter, 1, true) and b:find(letter, 1, true) then out[#out + 1] = letter end
  end
  return table.concat(out)
end

--- Returns the unique elements of all given lists, in byte order.
local function sorted_set<T is Key>(...: {T}): {T}
  local seen: mut {T:boolean} = {}
  local out: mut {T} = {}
  for _, list in ipairs({ ... }) do
    for _, item in ipairs(list) do
      if seen[item] ~= true then
        seen[item] = true
        out[#out + 1] = item
      end
    end
  end
  table.sort(out, function(x: T, y: T): boolean return tostring(x) < tostring(y) end)
  return out
end

--- Returns a refusal message if `held` and `incoming` both exist and differ for limit `name`, or "".
local function limit_conflict(name: string, held: integer?, incoming: integer?): string
  if held ~= nil and incoming ~= nil and held ~= incoming then
    return path_of({ "limits", name }) .. ": given two values, " .. tostring(held) .. " and " .. tostring(incoming)
  end
  return ""
end

local record Joined
  path: string
  from?: string
  letters: mut {string:boolean}
end

--- The "system" profile paths and permissions on Linux, before filtering to paths that exist on the host.
local LINUX_SYSTEM_PATHS <const>: {{string}} = {
  -- System programs and libraries, read-only. The loader maps libraries without `x`, and any program a policy runs is
  -- granted by [`Child.start`] or its own grant. Omitting `x` blocks execve, not code run by mapping readable files
  -- (the ELF loader can run any program it can read). Everything under /usr is reachable, including /usr/local; /opt,
  -- /home and /var are not. On a merged-usr host /bin and the /lib directories are links into /usr; they are listed
  -- for hosts where they are separate directories.
  { "/usr", "r" }, { "/bin", "r" }, { "/lib", "r" }, { "/lib32", "r" },
  { "/lib64", "r" }, { "/libx32", "r" },
  -- Files libc reads at program startup: the loader's cache and preload list, name-service switch, accounts (when a
  -- program asks who it runs as), and time zone.
  { "/etc/ld.so.cache", "r" }, { "/etc/ld.so.preload", "r" },
  { "/etc/nsswitch.conf", "r" }, { "/etc/passwd", "r" }, { "/etc/group", "r" },
  { "/etc/localtime", "r" },
  -- The devices every program expects: the bit bucket, zeros and entropy.
  { "/dev/null", "rw" }, { "/dev/zero", "r" }, { "/dev/urandom", "r" }, { "/dev/random", "r" },
}

--- The paths of the "system" profile on macOS. Unlike Linux's this
--- includes the system frameworks and dyld's cryptexes; no Mach service
--- or network permission follows merely from reading system libraries.
local DARWIN_SYSTEM_PATHS <const>: {{string}} = {
  { "/usr", "r" }, { "/bin", "r" }, { "/sbin", "r" },
  { "/System/Library", "r" }, { "/Library/Apple/System/Library", "r" },
  { "/System/Cryptexes/App", "r" }, { "/System/Cryptexes/OS", "r" },
  { "/System/Volumes/Preboot/Cryptexes/App/System", "r" },
  { "/System/Volumes/Preboot/Cryptexes/OS", "r" },
  { "/etc/passwd", "r" }, { "/etc/group", "r" }, { "/etc/localtime", "r" },
  { "/private/var/db/timezone", "r" },
  -- dyld's own state: it reads its closures and shared cache map from here.
  { "/private/var/db/dyld", "r" },
  -- /bin/sh reads its own selection from here.
  { "/private/var/select", "r" },
  -- The system TLS library aborts curl and git over HTTPS if it cannot read /etc/ssl/openssl.cnf, and they trust the
  -- certificates in /etc/ssl/cert.pem. Both files are public.
  { "/etc/ssl/openssl.cnf", "r" }, { "/etc/ssl/cert.pem", "r" },
  -- No /dev/tty: as on Linux, a child cannot open a terminal by name, and starts in a session with no controlling
  -- terminal. A child started with a pty gets its slave device and /dev/tty from the Seatbelt backend's terminal
  -- option.
  { "/dev/null", "rw" }, { "/dev/dtracehelper", "rw" }, { "/dev/zero", "r" },
  { "/dev/random", "r" }, { "/dev/urandom", "r" },
}

--- The "programs" profile paths on Linux: host programs and their loader, with execute permission. "system" grants
--- read; this grants read and execute.
local LINUX_PROGRAM_PATHS <const>: {{string}} = {
  { "/usr", "rx" }, { "/bin", "rx" }, { "/sbin", "rx" }, { "/lib", "rx" }, { "/lib32", "rx" },
  { "/lib64", "rx" }, { "/libx32", "rx" },
}

--- The "programs" profile paths on macOS: host programs, with read and execute permission.
local DARWIN_PROGRAM_PATHS <const>: {{string}} = {
  { "/usr", "rx" }, { "/bin", "rx" }, { "/sbin", "rx" },
}

--- Returns the path entries for profile `name` ("system" or "programs") on `host` ("darwin" or "linux"), regardless
--- of what exists on this host. Returns nil for other profiles whose grants are not a list of host paths.
function rules.profile_paths(name: string, host: string): {{string}}?
  if name == "programs" then
    return if host == "darwin" then DARWIN_PROGRAM_PATHS else LINUX_PROGRAM_PATHS end
  end
  if name == "system" then return rules.system_paths(host) end
  return nil
end

--- Returns the "system" profile path entries for `host` ("darwin" or "linux"), regardless of what exists on this
--- host. Both [`rules.profile`] and the Seatbelt backend read this list so the profile is identical raw, merged, or
--- via JSON.
function rules.system_paths(host: string): {{string}}
  if host == "darwin" then return DARWIN_SYSTEM_PATHS end
  return LINUX_SYSTEM_PATHS
end

--- Returns true if this host is macOS, which sandboxes with Seatbelt and has no Landlock, seccomp, or namespaces.
function rules.on_macos(): boolean
  local names, _ = uname()
  return names ~= nil and names.sysname == "Darwin"
end

--- Returns the "system" profile for `host` ("darwin" or "linux"): the paths a dynamically linked program needs to
--- run. Each path in the host's list is granted only if `exists` returns true, so one profile fits hosts with and
--- without /lib64. Besides [`rules.profile`], only tests for the other host call this directly.
function rules.system_profile(host: string, exists: function(string): boolean, name?: string): rules.Policy
  local grants: mut {rules.Grant} = {}
  for _, entry in ipairs(rules.profile_paths(name or "system", host) or {}) do
    local path = assert(entry[1], "a system path entry names its path")
    local letters = assert(entry[2], "a system path entry names its letters")
    if exists(path) then
      grants[#grants + 1] = { path = path, letters = letters }
    end
  end
  return { grants = grants }
end

--- Whether `path` exists on this host.
local function present(path: string): boolean
  local found, _ = stat(path)
  return found ~= nil
end

--- Returns the "proc" profile: `r` on /proc on Linux (when /proc exists), and an empty policy on macOS (where sysctl
--- reports process information with no file to grant). Like "system", it grants /proc only if it exists on the host.
local function proc_profile(): rules.Policy
  if rules.on_macos() or not present("/proc") then return {} end
  return { grants = { { path = "/proc", letters = "r" } } }
end

--- Returns the policy for profile `name` on this host. See [`Sandbox.profile`].
function rules.profile(name: string): (rules.Policy) | (nil, Failure)
  if name == "proc" then return proc_profile() end
  if name == "system" or name == "programs" then
    return rules.system_profile(if rules.on_macos() then "darwin" else "linux" end, present, name)
  end
  if name == "cosmic" then return refuse(NO_COSMIC) end
  return refuse("unknown profile \"" .. tostring(name) .. "\" (known: " ..
      table.concat(PROFILES, ", ") .. ")")
end

--- Returns the database at `path` with the SHA-256 of its current bytes. See [`Sandbox.database`].
function rules.database(path: string): (rules.Database) | (nil, Failure)
  local bytes, why = Fs.read(path)
  if bytes == nil then return refuse("database " .. tostring(why)) end
  return { path = path, sha256 = Hash.hex_sha256(bytes) }
end

--- Returns the non-nil values returned by `of` for each grant of `p`, in order. Shared helper for the accessors
--- below.
local function picked<T>(p: rules.Policy, of: function(rules.Grant): T?): {T}
  local out: mut {T} = {}
  for _, grant in ipairs(p.grants or {}) do
    local value = of(grant)
    if value ~= nil then out[#out + 1] = value end
  end
  return out
end

--- Returns the path grants of `p`, in `p`'s order.
function rules.paths(p: rules.Policy): {rules.Path}
  return picked(p, function(grant: rules.Grant): rules.Path?
    return if grant is rules.Path then grant else nil end
  end)
end

--- Returns the caps of `p` ([`rules.Cap`]), in `p`'s order.
function rules.caps(p: rules.Policy): {rules.Cap}
  return picked(p, function(grant: rules.Grant): rules.Cap?
    return if grant is rules.Cap then grant else nil end
  end)
end

--- Returns the "host:port" connect targets of `p`, in `p`'s order.
function rules.connects(p: rules.Policy): {string}
  return picked(p, function(grant: rules.Grant): string?
    return if grant is rules.Connect then grant.connect else nil end
  end)
end

--- Returns the credential grants of `p`, in `p`'s order.
function rules.credentials(p: rules.Policy): {rules.Credential}
  return picked(p, function(grant: rules.Grant): rules.Credential?
    return if grant is rules.Credential then grant else nil end
  end)
end

--- Returns true if `p` needs the network relay (has a connect or credential grant).
function rules.relayed(p: rules.Policy): boolean
  return #rules.connects(p) > 0 or #rules.credentials(p) > 0
end

--- Returns the system-call promises granted by `p` beyond the basics, in `p`'s order.
function rules.calls(p: rules.Policy): {rules.Promise}
  return picked(p, function(grant: rules.Grant): rules.Promise?
    return if grant is rules.Calls then grant.calls else nil end
  end)
end

--- Returns true if `p` allows nesting ([`cosmic.sandbox`]'s `nests`).
function rules.nests(p: rules.Policy): boolean
  for _, promise in ipairs(rules.calls(p)) do
    if promise == "nest" then return true end
  end
  return false
end

--- Returns the profile names granted by `p`, in `p`'s order.
function rules.profiles(p: rules.Policy): {string}
  return picked(p, function(grant: rules.Grant): string?
    return if grant is rules.Profile then grant.profile else nil end
  end)
end

--- Returns the caller environment variable names passed through by `p`, in `p`'s order.
function rules.env(p: rules.Policy): {string}
  return picked(p, function(grant: rules.Grant): string?
    return if grant is rules.Env then grant.env else nil end
  end)
end

--- Returns the 127/8 loopback addresses granted by `p` for the child's own network, in `p`'s order.
function rules.loopback(p: rules.Policy): {string}
  return picked(p, function(grant: rules.Grant): string?
    return if grant is rules.Loopback then grant.loopback else nil end
  end)
end

--- The setup fields [`rules.merge`] has joined so far.
local record MergedSetup
  set_env: mut {string:string}
  digests: mut {string:string}
  mut tmp: boolean
  mut whole: boolean
  mut user?: integer
  mut group?: integer
  mut database?: rules.Database
  mut mark?: string
end

--- Joins `setup` into `into`, or returns why the two hold different values of a field.
local function merge_setup(into: MergedSetup, setup: rules.Setup): string
  local named = setup.database
  if named ~= nil then
    local cleaned = clean_path(named.path)
    local digest = named.sha256
    local database = into.database
    if database ~= nil and database.path ~= cleaned then
      return path_of({ "setup", "database", "path" }) .. ": given two values, " .. database.path .. " and " .. cleaned
    end
    local database_sha256 = database and database.sha256
    if database ~= nil and digest ~= nil and database_sha256 ~= nil and database_sha256 ~= digest then
      return path_of({ "setup", "database", "sha256" }) .. ": given two digests for " .. cleaned .. ", " ..
        database_sha256 .. " and " .. digest
    end
    into.database = { path = cleaned, sha256 = digest or (database and database.sha256) }
  end
  for name, value in pairs(setup.set_env or {}) do
    if into.set_env[name] ~= nil and into.set_env[name] ~= value then
      return path_of({ "setup", "set_env", name }) .. ": given two values"
    end
    into.set_env[name] = value
  end
  for name, digest in pairs(setup.set_env_digests or {}) do
    if into.digests[name] ~= nil and into.digests[name] ~= digest then
      return path_of({ "setup", "set_env_digests", name }) .. ": given two digests"
    end
    into.digests[name] = digest
  end
  if setup.tmp == true then into.tmp = true end
  if setup.whole == true then into.whole = true end
  local p_user, user = setup.user, into.user
  if p_user ~= nil and user ~= nil and p_user ~= user then
    return path_of({ "setup", "user" }) .. ": given two values, " .. tostring(user) .. " and " .. tostring(p_user)
  end
  local p_group, group = setup.group, into.group
  if p_group ~= nil and group ~= nil and p_group ~= group then
    return path_of({ "setup", "group" }) .. ": given two values, " .. tostring(group) .. " and " .. tostring(p_group)
  end
  local p_mark, mark = setup.mark, into.mark
  if p_mark ~= nil and mark ~= nil and p_mark ~= mark then
    return path_of({ "setup", "mark" }) .. ": given two values, " .. mark .. " and " .. p_mark
  end
  into.user, into.group, into.mark = p_user or user, p_group or group, p_mark or mark
  return ""
end

--- Joins `own` into `into`, or returns why the two hold different values of a limit.
local function merge_limits(into: rules.Limits, own: rules.Limits): string
  local why = limit_conflict("open_files", into.open_files, own.open_files)
  if why == "" then why = limit_conflict("file_bytes", into.file_bytes, own.file_bytes) end
  if why == "" then why = limit_conflict("cpu_seconds", into.cpu_seconds, own.cpu_seconds) end
  if why == "" then why = limit_conflict("processes", into.processes, own.processes) end
  if why == "" then why = limit_conflict("tmp_bytes", into.tmp_bytes, own.tmp_bytes) end
  if why == "" then why = limit_conflict("memory_bytes", into.memory_bytes, own.memory_bytes) end
  if why == "" then why = limit_conflict("cpu_percent", into.cpu_percent, own.cpu_percent) end
  into.open_files = own.open_files or into.open_files
  into.file_bytes = own.file_bytes or into.file_bytes
  into.cpu_seconds = own.cpu_seconds or into.cpu_seconds
  into.processes = own.processes or into.processes
  into.tmp_bytes = own.tmp_bytes or into.tmp_bytes
  into.memory_bytes = own.memory_bytes or into.memory_bytes
  into.cpu_percent = own.cpu_percent or into.cpu_percent
  return why
end

--- The grants [`rules.merge`] has joined so far. Holds each path's letters in the order first given, each cleaned cap
--- path mapped to the letters every cap on it leaves, and the sets of the other kinds.
local record MergedGrants
  joined: mut {string:Joined}
  order: mut {Joined}
  capped: mut {string:string}
  mut promises: {rules.Promise}
  mut connect: {string}
  --- Each credential grant, by its name and host.
  credentials: mut {string: rules.Credential}
  mut loopback: {string}
  mut env: {string}
end

--- Joins `grants` into `into`. A profile's grants are already joined before this call.
local function merge_grants(into: MergedGrants, grants: {rules.Grant})
  for _, grant in ipairs(grants) do
    if grant is rules.Connect then
      into.connect = sorted_set(into.connect, { grant.connect })
    elseif grant is rules.Credential then
      into.credentials[grant.credential .. "@" .. grant.host] = grant
    elseif grant is rules.Calls then
      into.promises = sorted_set(into.promises, { grant.calls })
    elseif grant is rules.Profile then
      -- Already joined above; no other field of a profile grants anything.
    elseif grant is rules.Env then
      into.env = sorted_set(into.env, { grant.env })
    elseif grant is rules.Loopback then
      into.loopback = sorted_set(into.loopback, { grant.loopback })
    elseif grant is rules.Cap then
      local cap_at = clean_path(grant.at_most)
      local held_cap = into.capped[cap_at]
      into.capped[cap_at] = if held_cap == nil then grant.letters else common_letters(held_cap, grant.letters) end
    elseif grant is rules.Path then
      local cleaned = clean_path(grant.path)
      local key = cleaned .. "\0" .. (grant.from or "")
      local held = into.joined[key]
      if held == nil then
        held = { path = cleaned, from = grant.from, letters = {} }
        into.joined[key] = held
        into.order[#into.order + 1] = held
      end
      for i = 1, #grant.letters do
        held.letters[grant.letters:sub(i, i)] = true
      end
    end
  end
end

--- Returns the grants joined in `m`, as a merged policy lists them: paths in order (each limited by the caps above
--- it), then calls, hosts, variables, addresses and caps in their own order. Fails if a path holds no letter.
local function merged_grants(m: MergedGrants): ({rules.Grant}) | (nil, Failure)
  local paths: mut {rules.Path} = {}
  for _, held in ipairs(m.order) do
    local letters: mut {string} = {}
    for letter in pairs(held.letters) do
      letters[#letters + 1] = letter
    end
    -- Each policy was checked above, so every grant holds a letter of LETTERS.
    local canonical = canonical_letters(table.concat(letters))
    if canonical == nil then
      return refuse(path_of({ "grants" }) .. ": the grant of " .. held.path .. " holds no letter of \"" .. LETTERS .. "\"")
    end
    -- A grant at or beneath a cap keeps only the letters the cap leaves. A grant left with none is dropped.
    for cap_at, cap_letters in pairs(m.capped) do
      if within(held.path, cap_at) then canonical = common_letters(canonical, cap_letters) end
    end
    if canonical ~= "" then
      paths[#paths + 1] = { path = held.path, from = held.from, letters = canonical }
    end
  end
  local caps: mut {rules.Cap} = {}
  -- Each cap leaves at least "r" ([`invalid`]), so their common letters are never empty.
  for cap_at, cap_letters in pairs(m.capped) do
    caps[#caps + 1] = { at_most = cap_at, letters = cap_letters }
  end
  table.sort(caps, function(a: rules.Cap, b: rules.Cap): boolean return a.at_most < b.at_most end)
  table.sort(paths, function(a: rules.Path, b: rules.Path): boolean
    if a.path ~= b.path then return a.path < b.path end
    return (a.from or "") < (b.from or "")
  end)
  local grants: mut {rules.Grant} = {}
  for _, grant in ipairs(paths) do
    grants[#grants + 1] = grant
  end
  for _, promise in ipairs(m.promises) do
    grants[#grants + 1] = { calls = promise }
  end
  for _, target in ipairs(m.connect) do
    grants[#grants + 1] = { connect = target }
  end
  local kept: mut {string} = {}
  for key in pairs(m.credentials) do
    kept[#kept + 1] = key
  end
  table.sort(kept)
  for _, key in ipairs(kept) do
    grants[#grants + 1] = m.credentials[key]!
  end
  for _, name in ipairs(m.env) do
    grants[#grants + 1] = { env = name }
  end
  for _, address in ipairs(m.loopback) do
    grants[#grants + 1] = { loopback = address }
  end
  for _, cap in ipairs(caps) do
    grants[#grants + 1] = cap
  end
  return grants
end

--- Merges the given policies; [`Sandbox.union`] describes the rules.
function rules.merge(...: rules.Policy): (rules.Policy) | (nil, Failure)
  local flat: mut {rules.Policy} = {}
  local given: {rules.Policy} = { ... }
  for _, p in ipairs(given) do
    local bad = invalid(p, false)
    if bad ~= "" then return refuse(bad) end
    for _, name in ipairs(rules.profiles(p)) do
      local profile, why = rules.profile(name)
      if profile == nil then return nil, why end
      flat[#flat + 1] = profile
    end
    flat[#flat + 1] = p
  end
  local joining: MergedGrants = { joined = {}, order = {}, capped = {}, promises = {}, connect = {}, credentials = {},
    loopback = {}, env = {} }
  local setup: MergedSetup = { set_env = {}, digests = {}, tmp = false, whole = false }
  local limits: rules.Limits = {}
  local isolate: {rules.Isolate} = {}
  for _, p in ipairs(flat) do
    local why = merge_setup(setup, p.setup or {})
    if why ~= "" then return refuse(why) end
    merge_grants(joining, p.grants or {})
    isolate = sorted_set(isolate, p.isolate or {})
    why = merge_limits(limits, p.limits or {})
    if why ~= "" then return refuse(why) end
  end
  local grants, trouble = merged_grants(joining)
  if grants == nil then return nil, trouble end
  -- `file` implies `proc`. Writing it out makes both spellings produce the same policy.
  local implied: rules.Isolate = "proc"
  local has_file, has_proc = false, false
  for _, kind in ipairs(isolate) do
    if kind == "file" then has_file = true end
    if kind == "proc" then has_proc = true end
  end
  if has_file and not has_proc then isolate = sorted_set(isolate, { implied }) end
  for name, value in pairs(setup.set_env) do
    if setup.digests[name] ~= nil and setup.digests[name] ~= Hash.hex_sha256(value) then
      return refuse(path_of({ "setup", "set_env_digests", name }) .. ": not the digest of set_env's value")
    end
    setup.digests[name] = nil
  end
  local conflict = loopback_conflict(joining.loopback, nil, joining.connect)
  if conflict ~= "" then return refuse(conflict) end
  local result: rules.Policy = {
    grants = grants, isolate = isolate, limits = limits,
    setup = {
      set_env = setup.set_env, set_env_digests = setup.digests, tmp = setup.tmp,
      whole = if setup.whole then true else nil end,
      user = setup.user, group = setup.group, database = setup.database, mark = setup.mark,
    },
  }
  return result
end

--- The default maximum open files for a process when the policy omits `open_files`.
local DEFAULT_OPEN_FILES <const> = 1024

--- Returns the size in bytes of a sandbox's own /tmp: the policy's `tmp_bytes`, or 256 MiB.
function rules.tmp_bytes(limits?: rules.Limits): integer
  return (limits or {}).tmp_bytes or (256 * 1024 * 1024)
end

--- The members of `a` that `b` holds too, in `a`'s order.
local function common<T is Key>(a: {T}, b: {T}): {T}
  local in_b: mut {T:boolean} = {}
  for _, item in ipairs(b) do
    in_b[item] = true
  end
  local out: mut {T} = {}
  for _, item in ipairs(a) do
    if in_b[item] == true then out[#out + 1] = item end
  end
  return out
end

--- A `connect` target parsed for a meet: its kind ("any", "name", "ipv4", "ipv6", or tailnet "tag" and "user"), its
--- canonical host, and its port (0 for any). Nil for a target neither reader accepts, which [`rules.merge`] has
--- already refused.
local record Reach
  kind: string
  host: string
  port: integer
end

local function reach_of(target: string): Reach?
  local node, _ = Grant.tailnet(target)
  if node ~= nil and node ~= false then
    return { kind = node.kind, host = node.name, port = node.port }
  end
  local read, _ = Grant.parse(target)
  if read == nil then return nil end
  return { kind = read.kind, host = read.host, port = read.port }
end

--- Formats `reach` as a canonical `connect` target.
local function target_of(reach: Reach): string
  local port = if reach.port == 0 then "*" else tostring(reach.port) end
  if reach.kind == "user" then return "user:" .. reach.host .. ":" .. port end
  if reach.kind == "ipv6" then return "[" .. reach.host .. "]:" .. port end
  return reach.host .. ":" .. port
end

--- Returns what two `connect` targets both reach, as the relay reads them, or nil if they do not overlap. A "*" host
--- reaches every name and never an address or tailnet node ([`cosmic.relay.grant`]), so it meets a name and nothing
--- else. Any other host meets only itself in canonical form. A port of 0 (any) meets every port.
local function meet_targets(a: string, b: string): string?
  local ra, rb = reach_of(a), reach_of(b)
  if ra == nil or rb == nil then return nil end
  local host: Reach? = nil
  if ra.kind == "any" and (rb.kind == "any" or rb.kind == "name") then
    host = rb
  elseif rb.kind == "any" and ra.kind == "name" then
    host = ra
  elseif ra.kind == rb.kind and ra.host == rb.host then
    host = ra
  end
  if host == nil then return nil end
  local port = if ra.port == 0 then rb.port elseif rb.port == 0 or ra.port == rb.port then ra.port else -1 end
  if port < 0 then return nil end
  return target_of({ kind = host.kind, host = host.host, port = port })
end

--- The lower of two limits, either nil for none.
local function lower(a: integer?, b: integer?): integer?
  if a == nil then return b end
  if b == nil then return a end
  return math.min(a, b)
end

--- Returns a conflict message if two values of a non-right setup field disagree, or "" if they match or either is
--- nil. A layer's `user`, `group` or `database` is set up at start, so stacked layers must name the same one.
local function setup_conflict(name: string, a: string?, b: string?): string
  if a ~= nil and b ~= nil and a ~= b then
    return path_of({ "setup", name }) .. ": layers give two values, " .. a .. " and " .. b ..
      ", and a layer cannot narrow what the start sets up"
  end
  return ""
end

--- Returns the intersection of two merged policies: what both allow.
local function intersect_two(a: rules.Policy, b: rules.Policy): (rules.Policy) | (nil, Failure)
  local grants: mut {rules.Grant} = {}
  for _, ga in ipairs(rules.paths(a)) do
    for _, gb in ipairs(rules.paths(b)) do
      if ga.from ~= nil or gb.from ~= nil then
        if ga.path == gb.path and ga.from ~= gb.from then
          return refuse(path_of({ "grants" }) .. ": " .. ga.path .. " is mapped from two host paths, " ..
              tostring(ga.from or ga.path) .. " and " .. tostring(gb.from or gb.path))
        end
        if ga.path == gb.path then
          local letters = common_letters(ga.letters, gb.letters)
          if letters ~= "" then
            grants[#grants + 1] = { path = ga.path, from = ga.from, letters = letters }
          end
        elseif within(ga.path, gb.path) or within(gb.path, ga.path) then
          return refuse(path_of({ "grants" }) .. ": " .. ga.path .. " and " .. gb.path .. " nest, and one is mapped " ..
              "by from, which layers cannot intersect: give the mapped path in each layer")
        end
      else
        local deeper = if within(ga.path, gb.path) then ga.path elseif within(gb.path, ga.path) then gb.path else nil end
        if deeper ~= nil then
          local letters = common_letters(ga.letters, gb.letters)
          if letters ~= "" then grants[#grants + 1] = { path = deeper, letters = letters } end
        end
      end
    end
  end
  for _, promise in ipairs(common(rules.calls(a), rules.calls(b))) do
    grants[#grants + 1] = { calls = promise }
  end
  for _, ta in ipairs(rules.connects(a)) do
    for _, tb in ipairs(rules.connects(b)) do
      local met = meet_targets(ta, tb)
      if met ~= nil then grants[#grants + 1] = { connect = met } end
    end
  end
  for _, ca in ipairs(rules.credentials(a)) do
    for _, cb in ipairs(rules.credentials(b)) do
      if ca.credential == cb.credential and ca.host == cb.host then grants[#grants + 1] = ca end
    end
  end
  for _, name in ipairs(common(rules.env(a), rules.env(b))) do
    grants[#grants + 1] = { env = name }
  end
  for _, address in ipairs(common(rules.loopback(a), rules.loopback(b))) do
    grants[#grants + 1] = { loopback = address }
  end
  -- A cap of either layer holds the stack: what both allow is at most what each leaves.
  for _, cap in ipairs(rules.caps(a)) do
    grants[#grants + 1] = cap
  end
  for _, cap in ipairs(rules.caps(b)) do
    grants[#grants + 1] = cap
  end
  local function shown(value: integer?): string?
    if value == nil then return nil end
    return tostring(value)
  end
  local function path_of_database(database: rules.Database?): string?
    if database == nil then return nil end
    return database.path
  end
  local sa, sb = a.setup or {}, b.setup or {}
  local why = setup_conflict("user", shown(sa.user), shown(sb.user))
  if why == "" then why = setup_conflict("group", shown(sa.group), shown(sb.group)) end
  if why == "" then
    why = setup_conflict("database", path_of_database(sa.database), path_of_database(sb.database))
  end
  if why == "" then why = setup_conflict("mark", sa.mark, sb.mark) end
  if why ~= "" then return refuse(why) end
  local tmp = sa.tmp == true and sb.tmp == true
  local la, lb = a.limits or {}, b.limits or {}
  local limits: rules.Limits = {
    -- A layer with no `open_files` uses the default at start, so take the lower of the two against that default.
    open_files = if la.open_files == nil and lb.open_files == nil then nil
      else lower(la.open_files or DEFAULT_OPEN_FILES, lb.open_files or DEFAULT_OPEN_FILES) end, file_bytes = lower(la.file_bytes, lb.file_bytes),
    cpu_seconds = lower(la.cpu_seconds, lb.cpu_seconds), processes = lower(la.processes, lb.processes),
    memory_bytes = lower(la.memory_bytes, lb.memory_bytes), cpu_percent = lower(la.cpu_percent, lb.cpu_percent),
    tmp_bytes = if not tmp or (la.tmp_bytes == nil and lb.tmp_bytes == nil) then nil
      else math.min(rules.tmp_bytes(la), rules.tmp_bytes(lb)) end,
  }
  -- Fields that are not rights join as in a merge: the variables set, plus a single user, group, database and mark
  -- (refused if the two disagree).
  local result: rules.Policy = {
    grants = grants, isolate = sorted_set(a.isolate or {}, b.isolate or {}),
    limits = limits,
    setup = {
      set_env = sa.set_env, set_env_digests = sa.set_env_digests, tmp = tmp,
      whole = if sa.whole == true or sb.whole == true then true else nil end,
      user = sa.user or sb.user, group = sa.group or sb.group, database = sa.database or sb.database,
      mark = sa.mark or sb.mark,
    },
  }
  local other: rules.Policy = {
    setup = { set_env = sb.set_env, set_env_digests = sb.set_env_digests, database = sb.database },
  }
  return rules.merge(result, other)
end

--- [`Sandbox.intersect`]: what the layers given hold stacked, merged.
function rules.intersect(...: rules.Policy): (rules.Policy) | (nil, Failure)
  local layers: {rules.Policy} = { ... }
  if #layers == 0 then return refuse("intersect needs a layer") end
  local held: rules.Policy? = nil
  for _, layer in ipairs(layers) do
    local merged, why = rules.merge(layer)
    if merged == nil then return nil, why end
    if held == nil then
      held = merged
    else
      local joined, joined_why = intersect_two(held, merged)
      if joined == nil then return nil, joined_why end
      held = joined
    end
  end
  local stacked = assert(held, "a layer was merged")
  return stacked
end

--- [`Sandbox.allows`] of a policy already merged.
function rules.allows(p: rules.Policy, path: string, letters: string): rules.Verdict
  if letters == "" or letters:find("[^" .. LETTERS .. "]") ~= nil then
    return { ok = false, why = "sandbox: letters are of \"" .. LETTERS .. "\", at least one: " ..
        string.format("%q", letters) }
  end
  local at = clean_path(path)
  local given = ""
  for _, grant in ipairs(rules.paths(p)) do
    if within(at, clean_path(grant.path)) then given = given .. grant.letters end
  end
  local cut_by: string? = nil
  for _, cap in ipairs(rules.caps(p)) do
    if within(at, clean_path(cap.at_most)) then
      local left = common_letters(given, cap.letters)
      if left ~= common_letters(given, LETTERS) and cut_by == nil then cut_by = cap.at_most end
      given = left
    end
  end
  local wanting: mut {string} = {}
  for i = 1, #letters do
    local letter = letters:sub(i, i)
    if not given:find(letter, 1, true) then wanting[#wanting + 1] = letter end
  end
  local missing = table.concat(wanting)
  if missing == "" then return { ok = true, why = "" } end
  if cut_by ~= nil then
    return { ok = false, why = "sandbox: the cap of " .. cut_by .. " leaves no " .. missing .. " on " .. at }
  end
  return { ok = false, why = "sandbox: no grant gives " .. missing .. " on " .. at }
end

--- Returns `path` cleaned, joined beneath `base` when `path` is relative and `base` is given.
function rules.named_beneath(path: string, base?: string): string
  local at = clean_path(path)
  if base == nil or at:sub(1, 1) == "/" then return at end
  if at == "." then return clean_path(base) end
  return clean_path(base .. "/" .. at)
end
local named_beneath = rules.named_beneath

--- Returns a copy of `p` with each relative grant path, grant `from`, and cap `at_most` joined beneath `base` (the
--- absolute directory the program runs in). Every other field stays unchanged. Because [`rules.merge`] matches paths
--- by name, a relative path and an absolute path for the same directory meet only after both are named beneath
--- `base`. Merged as written, the grant would keep letters the cap removes.
function rules.named(p: rules.Policy, base: string): rules.Policy
  local grants: mut {rules.Grant} = {}
  for _, grant in ipairs(p.grants or {}) do
    if grant is rules.Path then
      grants[#grants + 1] = { path = named_beneath(grant.path, base),
        from = if grant.from ~= nil then named_beneath(grant.from, base) else nil end, letters = grant.letters }
    elseif grant is rules.Cap then
      grants[#grants + 1] = { at_most = named_beneath(grant.at_most, base), letters = grant.letters }
    else
      grants[#grants + 1] = grant
    end
  end
  return { ...p, grants = grants }
end

--- Returns the caps of `merged` where a grant above allows more than the cap, in cap order. Each [`rules.Live`] entry
--- holds the letters the cap removes and the deepest such grant. A cap with no grant above it is already held by the
--- grants alone, which [`rules.merge`] cut. When `base` (the absolute directory the program runs in) is given,
--- relative paths are joined beneath it so a relative cap under an absolute grant is found too.
function rules.live_caps(merged: rules.Policy, base?: string): {rules.Live}
  local function named(path: string): string return named_beneath(path, base) end
  local out: mut {rules.Live} = {}
  for _, cap in ipairs(rules.caps(merged)) do
    local at = named(cap.at_most)
    local above = ""
    local under: rules.Path? = nil
    local under_at = ""
    for _, grant in ipairs(rules.paths(merged)) do
      local path = named(grant.path)
      if path ~= at and within(at, path) then
        above = above .. grant.letters
        if under == nil or #path > #under_at then under, under_at = grant, path end
      end
    end
    local over: mut {string} = {}
    for i = 1, #LETTERS do
      local letter = LETTERS:sub(i, i)
      if above:find(letter, 1, true) and not cap.letters:find(letter, 1, true) then
        over[#over + 1] = letter
      end
    end
    if under ~= nil and #over > 0 then
      out[#out + 1] = { cap = cap, over = table.concat(over), under = under }
    end
  end
  return out
end

--- Returns `p` with `connect` replacing its existing connect grants. [`Child.start`] uses this on a merged policy
--- once its tailnet targets are resolved ([`cosmic.sandbox.tailnet`]).
function rules.with_connect(p: rules.Policy, connect: {string}): rules.Policy
  local grants: mut {rules.Grant} = {}
  for _, grant in ipairs(p.grants or {}) do
    if not grant is rules.Connect then grants[#grants + 1] = grant end
  end
  for _, target in ipairs(connect) do
    grants[#grants + 1] = { connect = target }
  end
  return { ...p, grants = grants }
end

--- Returns the rlimits for `limits` using the names spawn and restriction expect:
---
--- - `nofile`: `open_files`, or 1024 lowered to this process's hard limit (a default is no reason to fail).
--- - `core`: 0, to disable core dumps.
--- - `fsize` and `cpu`: set when `limits` gives them.
---
--- The caller counts `processes`.
function rules.rlimits(limits?: rules.Limits): mut {string:integer}
  local given = limits or {}
  local open_files = given.open_files
  if open_files == nil then
    open_files = DEFAULT_OPEN_FILES
    local held, _ = sys.getrlimit(sys.RLIMIT_NOFILE)
    if held ~= nil and held.hard < open_files then open_files = held.hard end
  end
  local rlimits: mut {string:integer} = { nofile = open_files, core = 0 }
  local file_bytes, cpu_seconds = given.file_bytes, given.cpu_seconds
  if file_bytes ~= nil then rlimits["fsize"] = file_bytes end
  if cpu_seconds ~= nil then rlimits["cpu"] = cpu_seconds end
  return rlimits
end

return rules
