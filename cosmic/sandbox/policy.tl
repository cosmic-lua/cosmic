--- The policy layer cosmic.sandbox and cosmic.sandbox.seatbelt share: the types
--- of a policy, the check of its values, the profiles it names and the
--- merge of policies into one. Use [`cosmic.sandbox`], which offers all of
--- it under its own name and documents it there. Apart from cosmic.sandbox
--- only so that cosmic.sandbox.seatbelt, which cosmic.sandbox requires, can require
--- this.

local Failure = require("cosmic.failure")
local FieldPath = require("internal.cosmic.field_path")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Ip = require("internal.cosmic.ip")
local Grant = require("cosmic.relay.grant")
local RelayConfig = require("internal.cosmic.relay_config")
local sys = require("cosmic.sys")

-- Taken at load: a test that replaces a member of the library table does not
-- change what a profile holds.
local uname <const> = sys.uname
local stat <const> = sys.stat

local record rules
  --- How far a program is isolated from the host: `file` gives it a root
  --- of its own holding only what is granted, `proc` a process space and a
  --- /proc of its own.
  enum Isolate
    "file"
    "proc"
  end

  --- A part of what a program may do beyond its basics (memory, time,
  --- threads, the descriptors it was handed, the files its grants allow,
  --- running programs): `fork` starts processes, `jit` maps executable
  --- memory that is no file's, `fattr` changes a file's mode, times,
  --- owner and attributes, `nest` builds a sandbox of its own, `setid`
  --- gives a file the setuid or setgid bit where a call that sets a mode
  --- is allowed already (creating a file, and with `fattr` changing a
  --- mode): without it the filter refuses those bits on Linux.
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
    --- What the program may do there, letters of "rwxcu" in that order: `r`
    --- reads files and lists directories, `w` writes and truncates files
    --- (a truncation that opens no descriptor to write, as truncate(2)
    --- does, needs Landlock ABI 3, and is refused below it and under
    --- `nest`), `x` runs files, `c` creates and removes what is in a
    --- directory, never the path itself, so on a file it gives nothing
    --- (another grant of `c` above gives it a file's path, and on Linux
    --- without `isolate` file a directory's too), `u` connects to
    --- the unix socket at the path (Landlock ABI 9; below it only under
    --- `isolate` file, and only where no grant is a directory or a socket
    --- not granted `u`, since nothing else tells the granted socket from
    --- the root's others). A grant on a directory reaches what is beneath
    --- it, so a grant beneath another takes nothing away: a cap does. Only
    --- under `isolate` file does one that may not be written, or not run,
    --- hold its path so beneath one that may (not one shown there `from`
    --- elsewhere), and the directories between
    --- the two may then not be renamed or removed, and a file renamed out
    --- of one is copied (EXDEV), as with those above a cap.
    letters: string
    --- The host's path, when it differs from `path`: the program sees this
    --- file or directory under another name. Needs `isolate` file.
    from?: string
  end

  --- The most the other grants give at a path and beneath it, as a [`rules.Grant`]:
  --- `{ at_most = ".git", letters = "r" }`. It grants nothing of its own: a grant of the
  --- path or of one beneath it is cut to these letters, and so is what a grant of a
  --- directory above it reaches there, so a tree granted `rwxc` may hold a part it
  --- only reads. Its letters are `r` or `rx`. The path must exist when the program
  --- starts, as a grant's must. Where a grant above it gives more (it is "live",
  --- [`rules.live_caps`]), Linux holds it by a read-only mount at its path in a root
  --- of the program's own, so it needs `isolate` file there, and it is refused beneath
  --- a grant of `u`, since a read-only mount does not stop a connect; macOS holds it
  --- by Seatbelt rules that deny writes and connects, and runs where `x` is not given, there.
  --- Since either holds the path by name, no directory between a live cap and the
  --- topmost grant above it may be renamed or removed, nor made anew at its name: Linux
  --- binds each over itself (a rename of a file out of one is then across mounts), and
  --- macOS denies it. [`Sandbox.restrict`] refuses a live one: Landlock only adds rights.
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
    --- The target, "host:port", where the host or the port is "*" for any. A host is a DNS name, an IPv4 address or
    --- an IPv6 address in brackets, and a name is read lower-case without a final dot; a pattern, an underscore and
    --- anything else the relay's readers refuse is refused here too ([`cosmic.relay.grant`]). A target may name nodes
    --- of the machine's tailnet instead: `tag:db:5432` grants every address of each peer tagged `tag:db`, and
    --- `user:will@example.com:*` of each untagged peer that user owns, as tailscaled lists them when the sandbox
    --- starts ([`cosmic.sandbox.tailnet`]).
    connect: string
  end

  --- A secret of the caller's environment that a program uses at one host and never holds, as a [`rules.Grant`]:
  --- `{ credential = "GH_TOKEN", host = "api.github.com" }`. The program's own variable of that name is a
  --- placeholder, new for each start. The program sends its requests to `https://api.github.com`, or `http://`, through
  --- the sandbox's relay as its proxy variables say; the relay reads each request and makes it again, over TLS to that
  --- host's port 443, with the value in the placeholder's place. It does so only in an `Authorization` or `X-Api-Key`
  --- header, whole or after a scheme (`Bearer`), or as the user or the password of a `Basic` one (a password beside a
  --- user of at most 16 bytes). No other host is sent the value: a redirect goes back to the program, and the value in
  --- a reply is put as the placeholder again, in base64 too. A compressed reply is refused, and the program gets no
  --- part of a body (a range), so no download resumes. The host is trusted not to show a part of the value, or another
  --- form of it. The relay reads all of the program's requests to such a host, a [`rules.Connect`] to it or not.
  ---
  --- To read `https://`, the relay ends the program's own TLS, with a certificate made for this start and these hosts
  --- alone. The program trusts it by a file that `SSL_CERT_FILE`, `CURL_CA_BUNDLE`, `GIT_SSL_CAINFO`,
  --- `NODE_EXTRA_CA_CERTS` and `REQUESTS_CA_BUNDLE` name, which also holds the roots this program carries and the
  --- certificates that this process's own `SSL_CERT_FILE` names, and each other of these that `env` passes on. One of these that `set_env` sets stays as it is. A program that reads its
  --- trust from elsewhere (one written in Go, on macOS) can send `http://` alone.
  record Credential
    --- The variable's name.
    credential: string
    --- The one host that gets its value: a DNS name in lower case, with no port.
    host: string
  end

  --- A named set of grants a program is given, as a [`rules.Grant`]: `{ profile = "system" }`.
  record Profile
    --- Its name: "system" (what a dynamically linked program needs to start), "programs" (the host's programs,
    --- run; a shell needs `{ calls = "fork" }` beside it to start them) or "proc" (the host's
    --- /proc, read). [`Sandbox.union`] puts its grants in its place.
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

  --- One thing a program may do: reach a path (`{ path = "data", letters = "r" }`, [`rules.Path`]), make system
  --- calls beyond its basics (`{ calls = "fork" }`, [`rules.Calls`]), reach a host (`{ connect = "github.com:443" }`,
  --- [`rules.Connect`]), use a secret at a host without holding it
  --- (`{ credential = "GH_TOKEN", host = "api.github.com" }`, [`rules.Credential`]), have a profile's grants (`{ profile = "system" }`, [`rules.Profile`]), read a variable of the
  --- caller's (`{ env = "HOME" }`, [`rules.Env`]) or use an address of its own network
  --- (`{ loopback = "127.0.0.2" }`, [`rules.Loopback`]), or cut what the others give beneath a path
  --- (`{ at_most = ".git", letters = "r" }`, [`rules.Cap`]). Each is told by the field it alone has.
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
    --- The most processes and threads of the whole sandbox, counted by
    --- the user namespace it runs in (at least 1): a child's, with
    --- `isolate` "proc" or "file", on a Linux kernel from 5.17.
    mut processes?: integer
    --- The size in bytes of the sandbox's own /tmp, which `setup.tmp` makes
    --- under `isolate` "file" (at least 1): 256 MiB when nil. The kernel
    --- holds it in memory, in whole pages.
    mut tmp_bytes?: integer
    --- The most bytes of memory the whole sandbox may use, its processes, their
    --- page cache and its own /tmp together (at least 1): past it, every
    --- process of the sandbox is ended by SIGKILL. A child's, on Linux, held
    --- by a cgroup, which this process must be allowed to make
    --- ([`Child.Options.policy`] says where it is); a start that cannot fails.
    --- While it starts, before the start returns, up to 256 MiB is allowed.
    --- No sandbox maps the host's reserved huge pages, which a cgroup does
    --- not count, but for a file of a hugetlbfs mount that a grant reaches,
    --- or a descriptor of such pages it is handed.
    mut memory_bytes?: integer
    --- The most CPU time the whole sandbox may use, as a percentage of one
    --- processor's (from 1 to 1,000,000): 50 is half of one, 200 is two whole. Past
    --- it the sandbox waits. Held as `memory_bytes` is.
    mut cpu_percent?: integer
  end

  --- What a program is held to; every field is optional, and what a policy
  --- leaves out it does not have.
  record Policy
    --- What the program may do: the paths it reaches, the system calls it may make beyond its basics, the hosts it
    --- reaches, the profiles it has, the variables it reads of the caller's and the addresses of its own network.
    grants?: {Grant}
    --- How far it is isolated from the host. With "file", a writable grant on a tree that user does not own (`/etc`
    --- as `rwc`, say) is mounted so that it is the tree's owner there: it
    --- writes the owner's files, root's included, through that mount.
    isolate?: {Isolate}
    --- What the start sets up for the program, which is not a right: the
    --- variables it sets, its temporary directory, the user and group it
    --- runs as, and the database it runs on ([`rules.Setup`]).
    setup?: Setup
    --- The resources it may spend.
    limits?: Limits
  end
  --- What a start sets up for a program, which is not a right
  --- ([`rules.Policy`]'s `setup`): a policy's grants alone give rights.
  --- [`Sandbox.union`] refuses two different values of a field, and
  --- [`Sandbox.intersect`] joins them as a union does.
  record Setup
    --- The variables set, by name. With `env` grants, the program's whole
    --- environment, plus PWD on macOS; a name in both is set. On macOS a
    --- start sets PWD to the program's directory where neither names it, so
    --- a shell finds the directory the profile lets it stat but not read.
    set_env?: {string:string}
    --- What a decoded, encoded policy holds in place of `set_env`'s
    --- values: for each name, the SHA-256 of its value in lowercase
    --- hex. [`PolicyJson.encode`] writes these, so the text shows a value
    --- changed without showing it; a policy that holds one, and no value
    --- for the name, cannot start a program.
    set_env_digests?: {string:string}
    --- Whether the program has a fresh temporary directory of its own,
    --- named by `TMPDIR`, that it may write. Under `isolate` file it is
    --- the root's own /tmp, which a grant of "/tmp" with no `from` and the
    --- letters `rwxc` lets the program run files from (`rwc`, the default,
    --- does not), and a `set_env` TMPDIR beneath /tmp is kept, for a
    --- directory the program makes there. So is one, with `isolate`
    --- file or not, in a directory granted `w` and `c`.
    tmp?: boolean
    --- Whether the start must be held whole on Linux: refused where a
    --- descriptor handed to the program is a socket that this kernel's
    --- Landlock ABI does not let the hold govern -- a TCP socket below
    --- ABI 4, a UDP one below ABI 10, either under a network of the
    --- program's own, an inet socket of another protocol, a socket of
    --- another family, and a unix one that is not a connected or
    --- listening stream below ABI 6, or below ABI 9 where the root shows
    --- the host's socket files. The rest of a hold has a stand-in on an
    --- older kernel (the promises filter holds truncation, device ioctls
    --- and signals; a `u` grant is refused), so the default, false, starts
    --- the program held as well as the kernel can. A program with the `nest`
    --- calls grant, which gives Landlock up, is refused such a socket
    --- whatever this says ([`Child.start`]). It is checked at the
    --- start: a socket a connected unix socket passes in later is not.
    --- Two policies join to true where either is. Seatbelt holds a socket
    --- by its profile, so macOS checks nothing more.
    whole?: boolean
    --- The user a child runs as (1 to 4294967294, never root, nor the
    --- overflow ids 65534 and 65535), in place of the one of its own a root
    --- caller's child is given from a pool ([`Sandbox.user_id`]): the same
    --- one every start, which may own the files it works on, and which
    --- may not be one of that pool's. Only a root caller chooses one; any
    --- other may name only itself, which changes nothing. On macOS no caller
    --- chooses one, since Seatbelt changes no credentials: a user other
    --- than the caller's is refused, and so is a root caller.
    ---
    --- A user named so is shared with whatever else runs as it on the
    --- host, which a pool's user never is: every process of that user,
    --- sandboxed or not, may read the child's environment (`set_env`'s
    --- values among it) and reopen its descriptors through /proc, ptrace
    --- it where the host's Yama allows, and use the directory `tmp` makes.
    --- Name a user nothing else runs as where the child holds a secret.
    ---
    --- Under `isolate` "file", a grant it cannot use but as the grant's
    --- owner is mounted so the owner's files are its own; its own files
    --- beneath, if any, then show as the owner's, reached as their mode
    --- lets everyone (and the group too where their group is the grant
    --- owner's), and stay its own on the host. Any other user's there
    --- show as owned by the overflow id: read and run as their mode lets
    --- everyone (or its group, where theirs is the owner's), never written.
    user?: integer
    --- The group a child runs as, with `user`: for a root caller, `user`'s
    --- own number where it is left out; for any other, its own group. On
    --- macOS only the caller's own group is met, as for `user`.
    group?: integer
    --- A database the program runs on, by its absolute path ([`rules.Database`]): the program
    --- is this program's core started on that database
    --- (`core --database <path>`), so what it can `require` is the
    --- modules the file holds and nothing of the tree or of this
    --- program's own file. A file [`Store.seal`] wrote, whose `main` names what runs. It
    --- is a regular file with no ".." in its path, which
    --- [`Sandbox.check`] refuses otherwise. [`Child.start`] runs
    --- only this program so, where it is a cosmic core (a host program has none), grants the
    --- file read-only and the core, and refuses a grant that reaches this
    --- program's own file, which holds modules the database leaves out.
    --- [`Sandbox.restrict`] refuses it: a running process cannot change
    --- its program. Two different databases do not
    --- merge. The "system" profile cannot be joined with it where this
    --- program is installed under a directory the profile grants (/usr):
    --- the grant reaches the program's own file, and the start fails, naming
    --- it. With a `sha256`, [`Child.start`] runs the program only on a
    --- file of that digest, and [`PolicyJson.encode`] writes it, so the
    --- text holds what the database is and not only where; merging keeps
    --- it.
    database?: rules.Database
    --- The name that finds the program and all it starts on macOS once the
    --- run that started them is over ([`Sandbox.mark`]): its profile lets
    --- it look up the Mach service of that name, which no one serves, so
    --- it gains nothing, and no other grant gives that right. Two
    --- different marks do not merge. Elsewhere it does nothing.
    mark?: string
  end

  --- A database a policy names: its absolute `path`, and the SHA-256 of
  --- its bytes (`sha256`, 64 lowercase hex digits) where the policy is to
  --- run only on a file of that digest. The two travel together through
  --- copies, [`Sandbox.union`] and [`PolicyJson.encode`], so a digest is never
  --- apart from the path it was taken at. With no `sha256` the policy
  --- names a file and not its content: [`Sandbox.database`] takes the
  --- digest of one now.
  record Database
    --- The file's absolute path, with no "..".
    path: string
    --- The SHA-256 of the file's bytes, in lowercase hex; nil for a path alone.
    sha256?: string
  end

  --- The kernel layers a child is held by: what [`Child.start`] hands
  --- its spawn ([`Child.layers`]), told with nothing applied.
  record Layers
    --- The paths of the Landlock ruleset the process is held by first,
    --- each with its letters. A child's holds the start's own grants too:
    --- `rx` on the program and its loaders, or on this program's core for a
    --- cosmic child; the directory `tmp` makes; and, for one unveiled, its
    --- own /proc to read and the /tmp `tmp` mounts. Empty under the `nest`
    --- calls grant, which gives Landlock up: the root's binds hold the
    --- paths then.
    landlock: {rules.Path}
    --- The paths of a second ruleset a cosmic child's core applies to
    --- itself at boot, before any module loads: the policy's grants
    --- without the start's `rx` on that core, so the kernel holds the
    --- child to the policy alone; under `isolate` file by the names the
    --- root binds the grants at, with the root's own /proc and /tmp. Empty
    --- where there is none: a host program and `nest`.
    boot: {rules.Path}
    --- The groups of system calls a seccomp filter allows beyond the
    --- basics.
    calls: {rules.Promise}
    --- Whether a filter of its own refuses execve and execveat: no `x`
    --- in the last ruleset (`boot` where there is one). A host program
    --- and a child of `nest` keep `rx` on their start files, so it is
    --- false for them.
    exec_refused: boolean
    --- The socket families the filter lets the process make: "unix" for a
    --- child with a `u` grant, "inet" for one with a loopback or a
    --- connect grant.
    sockets: {rules.Socket}
    --- The namespaces a child starts in, of its own: "user", "pid",
    --- "mount" and "ipc" for one unveiled (`isolate`, or a root caller's
    --- policy that makes a namespace), "user" and "net" for one with a
    --- network of its own (a loopback, connect or `u` grant), all
    --- five for both.
    namespaces: {rules.Namespace}
    --- Whether the child's files are a root of its own (`isolate` file),
    --- which binds only what is granted.
    root: boolean
    --- The hosts the relay reaches for the child: its connect grants.
    relay: {string}
    --- The secrets the relay puts in for the child, each "NAME@host": its credential grants.
    credentials: {string}
    --- The addresses of 127/8 the policy declares for the child's own
    --- network (its loopback grants); the relay's own listeners there are not among
    --- them.
    loopback: {string}
    --- The resource limits, by the names spawn and restriction take
    --- ([`rules.rlimits`]); a child's `nproc` among them.
    rlimits: {string:integer}
    --- What a cgroup of the child's own holds all its processes to
    --- together; nil for no cgroup.
    memory_bytes?: integer
    cpu_percent?: integer
  end

  --- A policy's answer to a question about itself ([`rules.check`], [`rules.allows`]): yes, or no and why not. An
  --- answer, not a failure: it never shares the `(T) | (nil, Failure)` shape of a call that went wrong.
  record Verdict
    --- Whether the answer is yes.
    ok: boolean
    --- Why not, under the module's name ("sandbox: ..."); "" where `ok`, never nil.
    why: string
  end

  --- A cap that a grant above it gives more than ([`rules.live_caps`]): what a
  --- kernel holds apart, since the grant alone would reach the cap's path whole.
  record Live
    --- The cap.
    cap: Cap
    --- The letters the grants above it give that it leaves out, in the order of "rwxcu".
    over: string
    --- The deepest grant above it: the one whose mount the cap's lies on, under `isolate` file.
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

--- What a function returns for a failure of this module: nil and `why`
--- under the name "sandbox", as [`cosmic.sandbox`]'s own failures are.
local refuse <const> = Failure.refuser("sandbox")

local LETTERS <const> = "rwxcu"

--- [`canonical_letters`] of each string of letters it took: a policy names
--- few sets of letters, and a start with thousands of grants asks for each.
--- Only strings of "rwxcu", 8 at most, are kept, so it is bounded.
local canonical_of: mut {string: string} = {}

--- `letters` as a set in the order of "rwxcu", each letter once; nil for
--- none or a letter outside it.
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

--- Whether `path` has a ".." segment, which the kernel reads past a link
--- and not lexically.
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

--- Why "cosmic", a profile no more, is none: what to write in its place.
local NO_COSMIC <const> = "there is no profile \"cosmic\": a start of this program runs its core with no grant, " ..
  "as it runs any program with what it needs to start; a program that runs this program again grants its file by name"

local PROMISES <const>: {string} = { "fattr", "fork", "jit", "nest", "setid" }

local function listed(name: string, names: {string}): boolean
  for _, known in ipairs(names) do
    if known == name then return true end
  end
  return false
end

--- The path of the value `steps` name from the root: a string is a member, an
--- integer a list element by its Lua index.
local function path_of(steps: {string | integer}): string
  local path = FieldPath.root
  for _, step in ipairs(steps) do
    path = if step is string then FieldPath.field(path, step) else FieldPath.index(path, step) end
  end
  return path
end

--- Why the limit `name`, nil for none, is below `least`, or "".
local function below(name: string, value: integer?, least: integer): string
  if value == nil or value >= least then return "" end
  return path_of({ "limits", name }) .. ": a limit is at least " .. tostring(least)
end

--- Why `loopback` and `connect` may not be held together, or "": a
--- `loopback` address is the program's own network, which `NO_PROXY` keeps
--- direct, while a `connect` target of it names the host's service, which
--- the program reaches through the relay. `NO_PROXY` is by host, so the
--- port does not tell them apart. Names the loopback grant's path where `places` gives its index; a merged
--- policy's addresses come from many grants, so its failure names `$.grants` and the address.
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

--- What [`invalid_grant`] gathers across a policy's grants for the
--- checks that take them all: its `connect` targets, and its `loopback`
--- addresses with the index of the grant of each.
local record Gathered
  connects: mut {string}
  loopback: mut {string}
  places: mut {integer}
end

--- The first thing wrong in grant `i` of a policy, `grant`, or "", as
--- [`invalid`] says it; a `connect` or `loopback` grant is added to
--- `found`.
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
  if grant.path == nil or grant.path == "" or grant.path:find("\0", 1, true) ~= nil then -- checked: compare_disjoint
    return refused_at({ "grants", i, "path" }, "a grant names a path that is not empty and holds no NUL, or calls")
  end
  if climbs(grant.path) then
    return refused_at({ "grants", i, "path" }, "\"..\" is not allowed; name the directory itself")
  end
  local canonical = if grant.letters ~= nil then canonical_letters(grant.letters) else nil end -- checked: compare_disjoint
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

--- Whether `name` is of the form [`Sandbox.mark`] makes, "cosmic.mark." and
--- 32 lowercase hex digits. No other name is a mark: a policy would let
--- its program reach a real service of that name, and
--- [`Sandbox.end_marked`] would end every process that may.
function rules.is_mark(name: string): boolean
  return #name == 44 and name:find("^cosmic%.mark%.[0-9a-f]+$") ~= nil
end

--- The first thing wrong in a policy's `setup`, or "", as [`invalid`]
--- says it.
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

--- The first thing wrong in a policy's `limits`, or "", as [`invalid`]
--- says it.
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

--- The first thing wrong in a policy's values, as `$.grants[0].letters:
--- why`, or "" when none is: the field's types are Teal's, and these are the
--- values a type does not hold. With `exact`, a grant's letters must be
--- already in the order of "rwxcu", each once, as [`Sandbox.check`] with
--- `exact` takes them.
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

--- Whether the values of `p` are ones a policy may hold: [`Sandbox.check`],
--- which says how.
function rules.check(p: rules.Policy, exact?: boolean): rules.Verdict
  local bad = invalid(p, exact == true)
  if bad ~= "" then return { ok = false, why = "sandbox: " .. bad } end
  return { ok = true, why = "" }
end

--- `path` written once: no repeated or trailing "/" and no "." segment.
--- A ".." segment is not cleaned, since lexically it is not what the
--- kernel reads after a link; [`invalid`] refuses it. An empty result
--- is "." (relative) or "/".
local function clean_path(path: string): string
  -- Most paths are written once already: no "//", no "." segment, and no
  -- trailing "/" but the root's.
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

--- Whether `inner` is `outer` or a path beneath it, both cleaned: an
--- absolute path is never beneath a relative one, nor one beneath the
--- other.
function rules.within(inner: string, outer: string): boolean
  if inner == outer or (outer == "/" and inner:sub(1, 1) == "/") then return true end
  if outer == "." then return inner:sub(1, 1) ~= "/" end
  return inner:sub(1, #outer + 1) == outer .. "/"
end
local within = rules.within

--- The letters of "rwxcu" both `a` and `b` hold, in that order; "" for none.
local function common_letters(a: string, b: string): string
  local out: mut {string} = {}
  for i = 1, #LETTERS do
    local letter = LETTERS:sub(i, i)
    if a:find(letter, 1, true) and b:find(letter, 1, true) then out[#out + 1] = letter end
  end
  return table.concat(out)
end

--- The members of every list given, each once, in byte order.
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

--- Why `held` and `incoming`, two values for the limit `name` (either nil
--- for none), disagree, or "" when they do not.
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

--- The paths of the "system" profile on Linux and what each is for, read and
--- run, or read, or written, before the host's are filtered to those that exist.
local LINUX_SYSTEM_PATHS <const>: {{string}} = {
  -- The programs and libraries of the system, read: a library is mapped
  -- by the loader, which needs no `x`, and a program a policy runs is
  -- granted by the start ([`Child.start`]) or by a grant naming it. No
  -- `x` stops an execve, not code run by mapping what is read (the ELF
  -- loader runs any program it can read).
  -- Everything installed under /usr is reachable, /usr/local included;
  -- /opt, /home and /var are not. /bin and the /lib directories are links into /usr on
  -- a merged-usr host, and are granted where they are directories of their own.
  { "/usr", "r" }, { "/bin", "r" }, { "/lib", "r" }, { "/lib32", "r" },
  { "/lib64", "r" }, { "/libx32", "r" },
  -- What a libc reads as a program starts: the loader's cache and preload
  -- list, the name-service switch, the accounts (a program asking who it is
  -- runs as), and the time zone.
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
  -- The system's TLS library ends curl and git over https where it may not read its
  -- configuration, and they trust the certificates of the other. Both are public.
  { "/etc/ssl/openssl.cnf", "r" }, { "/etc/ssl/cert.pem", "r" },
  -- No /dev/tty: as on Linux, a child opens no terminal by name, and the
  -- start gives it a session with none besides. One started with a pty
  -- is granted its slave and /dev/tty by the terminal option of the Seatbelt backend.
  { "/dev/null", "rw" }, { "/dev/dtracehelper", "rw" }, { "/dev/zero", "r" },
  { "/dev/random", "r" }, { "/dev/urandom", "r" },
}

--- The paths of the "programs" profile on Linux: the host's programs and
--- the loader they start by, run. "system" reads them; this runs them.
local LINUX_PROGRAM_PATHS <const>: {{string}} = {
  { "/usr", "rx" }, { "/bin", "rx" }, { "/sbin", "rx" }, { "/lib", "rx" }, { "/lib32", "rx" },
  { "/lib64", "rx" }, { "/libx32", "rx" },
}

--- The paths of the "programs" profile on macOS: the host's programs, run.
local DARWIN_PROGRAM_PATHS <const>: {{string}} = {
  { "/usr", "rx" }, { "/bin", "rx" }, { "/sbin", "rx" },
}

--- The paths of the profile `name`, "system" or "programs", for `host`,
--- "darwin" or "linux", whether or not this host has them; nil for
--- another name, whose grants are not a list of host paths.
function rules.profile_paths(name: string, host: string): {{string}}?
  if name == "programs" then
    return if host == "darwin" then DARWIN_PROGRAM_PATHS else LINUX_PROGRAM_PATHS end
  end
  if name == "system" then return rules.system_paths(host) end
  return nil
end

--- The paths of the "system" profile for `host`, "darwin" or "linux",
--- whether or not this host has them: the one list [`rules.profile`] and
--- the Seatbelt backend both read, so a profile means the same raw, merged
--- or through JSON.
function rules.system_paths(host: string): {{string}}
  if host == "darwin" then return DARWIN_SYSTEM_PATHS end
  return LINUX_SYSTEM_PATHS
end

--- Whether this host is macOS, which holds a process by Seatbelt and
--- has neither Landlock, seccomp nor namespaces.
function rules.on_macos(): boolean
  local names, _ = uname()
  return names ~= nil and names.sysname == "Darwin"
end

--- The "system" profile of `host` ("darwin" or "linux"): what the host
--- gives a dynamically linked program to run. A path of that host's list is
--- granted when `exists` finds it, so the same profile fits a host with and
--- without a /lib64. Apart from [`rules.profile`], which asks this host, only
--- a test of the other host's list calls it.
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

--- The "proc" profile: `r` on the host's /proc where there is one (Linux),
--- the kernel's process information, and nothing on macOS, where sysctl
--- reports it with no file to grant. As the "system" profile does, it grants
--- only a path the host has, so a Linux host with no /proc mounted gets none.
local function proc_profile(): rules.Policy
  if rules.on_macos() or not present("/proc") then return {} end
  return { grants = { { path = "/proc", letters = "r" } } }
end

--- What the profile `name` holds on this host: [`Sandbox.profile`], which
--- says how.
function rules.profile(name: string): (rules.Policy) | (nil, Failure)
  if name == "proc" then return proc_profile() end
  if name == "system" or name == "programs" then
    return rules.system_profile(if rules.on_macos() then "darwin" else "linux" end, present, name)
  end
  if name == "cosmic" then return refuse(NO_COSMIC) end
  return refuse("unknown profile \"" .. tostring(name) .. "\" (known: " ..
      table.concat(PROFILES, ", ") .. ")")
end

--- The database at `path`, with the SHA-256 of its bytes now:
--- [`Sandbox.database`], which says how.
function rules.database(path: string): (rules.Database) | (nil, Failure)
  local bytes, why = Fs.read(path)
  if bytes == nil then return refuse("database " .. tostring(why)) end
  return { path = path, sha256 = Hash.hex_sha256(bytes) }
end

--- What `of` picks of each grant of `p`, in its order: the one loop the
--- accessors below share.
local function picked<T>(p: rules.Policy, of: function(rules.Grant): T?): {T}
  local out: mut {T} = {}
  for _, grant in ipairs(p.grants or {}) do
    local value = of(grant)
    if value ~= nil then out[#out + 1] = value end
  end
  return out
end

--- The grants of `p` that name a path, in its order.
function rules.paths(p: rules.Policy): {rules.Path}
  return picked(p, function(grant: rules.Grant): rules.Path?
    return if grant is rules.Path then grant else nil end
  end)
end

--- The caps of `p` ([`rules.Cap`]), in its order.
function rules.caps(p: rules.Policy): {rules.Cap}
  return picked(p, function(grant: rules.Grant): rules.Cap?
    return if grant is rules.Cap then grant else nil end
  end)
end

--- The hosts the grants of `p` reach, "host:port", in its order.
function rules.connects(p: rules.Policy): {string}
  return picked(p, function(grant: rules.Grant): string?
    return if grant is rules.Connect then grant.connect else nil end
  end)
end

--- The credential grants of `p`, in its order.
function rules.credentials(p: rules.Policy): {rules.Credential}
  return picked(p, function(grant: rules.Grant): rules.Credential?
    return if grant is rules.Credential then grant else nil end
  end)
end

--- Whether a program of `p` needs the network relay: a connect or a credential grant.
function rules.relayed(p: rules.Policy): boolean
  return #rules.connects(p) > 0 or #rules.credentials(p) > 0
end

--- The system calls the grants of `p` give beyond a program's basics, in its order.
function rules.calls(p: rules.Policy): {rules.Promise}
  return picked(p, function(grant: rules.Grant): rules.Promise?
    return if grant is rules.Calls then grant.calls else nil end
  end)
end

--- [`cosmic.sandbox`]'s `nests`.
function rules.nests(p: rules.Policy): boolean
  for _, promise in ipairs(rules.calls(p)) do
    if promise == "nest" then return true end
  end
  return false
end

--- The profiles the grants of `p` name, in its order.
function rules.profiles(p: rules.Policy): {string}
  return picked(p, function(grant: rules.Grant): string?
    return if grant is rules.Profile then grant.profile else nil end
  end)
end

--- The variables of the caller's environment the grants of `p` pass through, in its order.
function rules.env(p: rules.Policy): {string}
  return picked(p, function(grant: rules.Grant): string?
    return if grant is rules.Env then grant.env else nil end
  end)
end

--- The addresses of 127/8 the grants of `p` give its own network, in its order.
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

--- Joins `setup` into `into`, or why the two hold different values of
--- a field.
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

--- Joins `own` into `into`, or why the two hold different values of a
--- limit.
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

--- The grants [`rules.merge`] has joined so far: each path's letters, in
--- the order first given, each cap's path (cleaned) to the letters every
--- cap of it leaves, and the sets of the other kinds.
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

--- Joins `grants` into `into`. A profile's grants were joined in its
--- place before.
local function merge_grants(into: MergedGrants, grants: {rules.Grant})
  for _, grant in ipairs(grants) do
    if grant is rules.Connect then
      into.connect = sorted_set(into.connect, { grant.connect })
    elseif grant is rules.Credential then
      into.credentials[grant.credential .. "@" .. grant.host] = grant
    elseif grant is rules.Calls then
      into.promises = sorted_set(into.promises, { grant.calls })
    elseif grant is rules.Profile then
      -- Joined in its place, above: no other field of it grants anything.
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

--- The grants `m` joined, as a merged policy lists them: the paths in
--- order, each held to the caps above it, then the calls, the hosts, the
--- variables, the addresses and the caps in theirs; or why one path holds
--- no letter.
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
    -- A grant at a cap or beneath one keeps what the cap leaves; one left nothing grants nothing.
    for cap_at, cap_letters in pairs(m.capped) do
      if within(held.path, cap_at) then canonical = common_letters(canonical, cap_letters) end
    end
    if canonical ~= "" then
      paths[#paths + 1] = { path = held.path, from = held.from, letters = canonical }
    end
  end
  local caps: mut {rules.Cap} = {}
  -- Each cap leaves "r" at least ([`invalid`]), so their common letters are never none.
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

--- What the policies given hold together: [`Sandbox.union`], which says
--- how.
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
  -- `file` implies `proc`: written out, so the two spellings are one policy.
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

--- The most open files a process under a policy may hold unless its
--- `open_files` says.
local DEFAULT_OPEN_FILES <const> = 1024

--- The size in bytes of the /tmp of a sandbox's own: the policy's, or 256 MiB.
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

--- A `connect` target read for a meet: its kind ("any", "name", "ipv4",
--- "ipv6", or "tag" and "user" for the tailnet's), its host in canonical
--- form, and its port, 0 for any. Nil for a target neither reader takes,
--- which [`rules.merge`] has already refused.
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

--- `reach` written as a `connect` target again, canonical.
local function target_of(reach: Reach): string
  local port = if reach.port == 0 then "*" else tostring(reach.port) end
  if reach.kind == "user" then return "user:" .. reach.host .. ":" .. port end
  if reach.kind == "ipv6" then return "[" .. reach.host .. "]:" .. port end
  return reach.host .. ":" .. port
end

--- What two `connect` targets both reach, as the relay reads them, or nil
--- for nothing: a "*" host reaches every name and never an address or a
--- tailnet's node ([`cosmic.relay.grant`]), so it meets a name and leaves
--- the rest; any other host meets only itself, compared canonical; a port
--- of 0 (any) meets every port.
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

--- Why two values of a field that is not a right, either nil, disagree,
--- or "": a layer's `user`, `group` or `database` is what the start sets
--- up, so stacked layers must name the same one.
local function setup_conflict(name: string, a: string?, b: string?): string
  if a ~= nil and b ~= nil and a ~= b then
    return path_of({ "setup", name }) .. ": layers give two values, " .. a .. " and " .. b ..
      ", and a layer cannot narrow what the start sets up"
  end
  return ""
end

--- What two merged policies hold stacked: what both allow.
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
    -- A start holds a layer with no `open_files` to the default, so the
    -- lower of the two is taken against it.
    open_files = if la.open_files == nil and lb.open_files == nil then nil
      else lower(la.open_files or DEFAULT_OPEN_FILES, lb.open_files or DEFAULT_OPEN_FILES) end, file_bytes = lower(la.file_bytes, lb.file_bytes),
    cpu_seconds = lower(la.cpu_seconds, lb.cpu_seconds), processes = lower(la.processes, lb.processes),
    memory_bytes = lower(la.memory_bytes, lb.memory_bytes), cpu_percent = lower(la.cpu_percent, lb.cpu_percent),
    tmp_bytes = if not tmp or (la.tmp_bytes == nil and lb.tmp_bytes == nil) then nil
      else math.min(rules.tmp_bytes(la), rules.tmp_bytes(lb)) end,
  }
  -- What is not a right joins as a merge joins it: the variables set, and
  -- one user, group, database and mark, refused where the two disagree.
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

--- `path` cleaned, and named beneath `base` where it is relative and a
--- `base` is given.
local function named_beneath(path: string, base?: string): string
  local at = clean_path(path)
  if base == nil or at:sub(1, 1) == "/" then return at end
  if at == "." then return clean_path(base) end
  return clean_path(base .. "/" .. at)
end

--- `p` with each relative path of its grants, the `from` of a grant and
--- the `at_most` of a cap, named beneath `base`, the absolute directory
--- the program runs in; every other field as it is. The merge meets
--- paths by name ([`rules.merge`]), so a cap and a grant of one
--- directory, one named relative and one absolute, meet only once both
--- are named so: merged as written, the grant keeps letters the cap
--- takes away.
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

--- The caps of the merged policy `merged` that a grant above gives more than, each with
--- the letters it cuts and the deepest such grant ([`rules.Live`]), in its order. A
--- cap with none above it is held by the grants alone, which [`rules.merge`] has cut.
--- With `base`, the absolute directory the program runs in, a relative path is named
--- beneath it, so a relative cap under an absolute grant is found too.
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

--- A mount of /proc/self/mountinfo: its id and its parent's, its device
--- (`major:minor`), the directory of that device it shows (`root`), and
--- where (`point`); and the host paths whose files it shows besides its
--- device's (`sources`): an overlay's lower, upper and data directories, a
--- FUSE mount's source where it names a path (bindfs) or several apart at
--- each `:` (a union of branches), the directory an ecryptfs or shiftfs
--- mount shows, a loop device's backing file. Each source is its real path
--- where it is there to read. `kind` is its file system's type, `readonly`
--- whether this mount takes no write, and `written` those of its sources a
--- write there changes in place: an overlay's upper directory (a file of a
--- lower one is copied up first), and each that is no overlay's or loop
--- device's. `beneath` is the mounts that this one's file system alone
--- hides, with what lies on it, and, for a hidden one, those beneath the
--- one that hides it: they were there as it was mounted, so its sources may
--- lie on them. `over` is the devices of the file systems that hide it, or
--- hide one that does: they may not have been there yet, so a source may lie
--- on what they hide as well.
local record Mount
  id: string
  parent: string
  dev: string
  root: string
  point: string
  kind: string
  readonly: boolean
  mut sources: {string}
  mut written: {string}
  mut beneath: {Mount}
  mut over: {string:boolean}
end

-- TODO: a source named relative to the directory it was mounted from,
-- through a link that a mount hides now, or renamed, removed or hidden by
-- another's mount since, is no path here, and
-- what it shows is not told (a container's root overlay names its
-- layers in the runtime's namespace, so failing closed on one would
-- refuse every grant); nor are the sources of aufs (branches in
-- /sys/fs/aufs), NFS of this host, and a FUSE mount whose source is no
-- path (fuse-overlayfs, mergerfs, which shortens its branches' names);
-- nor is the plain name of a file an encrypting mount shows from a
-- capped one, a capped file that is a hard link of a loop mount's backing file, a source of a mount
-- hidden by a later one, though an overlay may be made of it (where its
-- path leads elsewhere now, that is taken for it), or the name in an
-- overlay's lower directory of a directory renamed in it (`redirect_dir`).
-- Waits on a way to ask the kernel which directory a mount shows
-- (overlayfs and FUSE show theirs only by name).

--- `text`, a mountinfo field, with its octal escapes (`\040` a space,
--- `\134` a backslash, `\054` a comma in an option) read.
local function mount_field(text: string): string
  return (text:gsub("\\(%d%d%d)", function(octal: string): string
    return string.char(tonumber(octal, 8)!)
  end))
end

--- The directories an overlay's super options name, as mountinfo shows
--- them: options apart at each comma (one within a value shows as
--- `\054`); `upperdir=`, `lowerdir+=` and `datadir+=` each name one
--- directory as given, and `lowerdir=` names several apart at each `:`,
--- where a `\` keeps the character after it.
local function overlay_dirs(options: string): mut {string}
  local out: mut {string} = {}
  for option in options:gmatch("[^,]+") do
    local key, value = mount_field(option):match("^([%a+]+)=(.*)$")
    if key == "upperdir" or key == "lowerdir+" or key == "datadir+" then
      out[#out + 1] = value!
    elseif key == "lowerdir" then
      local name: mut {string} = {}
      local i = 1
      while i <= #value! + 1 do
        local c = value!:sub(i, i)
        if c == "\\" and i < #value! then
          local kept = value!:sub(i + 1, i + 1)
          name[#name + 1] = kept
          i = i + 1
        elseif c == ":" or c == "" then
          if #name > 0 then out[#out + 1] = table.concat(name) end
          name = {}
        else
          name[#name + 1] = c
        end
        i = i + 1
      end
    end
  end
  return out
end

--- The files behind the block device whose directory in /sys is `block`,
--- as the kernel names them: a loop device's, a partition of one's, and
--- those of the devices it is made of (a device-mapper target's or an
--- array's `slaves`), whatever they are made of in turn.
function rules.backing_files(block: string): mut {string}
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local pending: mut {string} = { block }
  while #pending > 0 do
    local named = assert(table.remove(pending), "pending is not empty inside the loop")
    local at, _ = sys.realpath(named)
    if at ~= nil and seen[at] == nil then
      seen[at] = true
      -- A partition's directory lies in its device's.
      for _, dir in ipairs({ at, Fs.dirname(at) }) do
        local backing, _ = Fs.read(dir .. "/loop/backing_file")
        if backing ~= nil then
          local file = backing:gsub("\n$", "")
          out[#out + 1] = file
        end
        local slaves, _ = sys.readdir(dir .. "/slaves")
        for name in pairs(slaves or {}) do
          pending[#pending + 1] = dir .. "/slaves/" .. name
        end
      end
    end
  end
  return out
end

--- The host paths a mount of type `kind` from `source` (mountinfo's field)
--- of device `dev` with super options `options` shows besides its device's
--- ([`Mount`]). A block device is told by its number, whatever name it was
--- mounted by, and by its name where the file system has a number of its
--- own (btrfs). The second list is the mount's `written`, and the others are
--- the two as the mount names them, whether or not a name leads anywhere now.
local function sources_of(kind: string, source: string, dev: string, options: string): ({string}, {string}, {string}, {string})
  local named: mut {string} = {}
  local in_place = true
  local upper: string? = nil
  local upper_named: {string} = {}
  if kind == "overlay" then
    named = overlay_dirs(options)
    in_place = false
    local value = ("," .. options):match(",upperdir=([^,]*)")
    if value ~= nil then
      upper_named = { mount_field(value) }
      local real, _ = sys.realpath(mount_field(value))
      upper = real
    end
  elseif kind == "ecryptfs" or kind == "shiftfs" then
    named = { mount_field(source) }
  elseif kind == "fuse" or kind:sub(1, 5) == "fuse." then
    -- Whole, since a name may hold a `:`, and apart at each where it starts as a path: `host:/dir` is another host's.
    -- A union names a branch's mode past its path (`/dir=RW`), which a directory's own name may hold as well.
    local whole = mount_field(source)
    named = { whole }
    if whole:sub(1, 1) == "/" then
      for branch in whole:gmatch("[^:]+") do
        named[#named + 1] = branch
        local plain = branch:match("^(.*)=[^/=]*$")
        if plain ~= nil then named[#named + 1] = plain end
      end
    end
  else
    in_place = false
    local block = "/sys/dev/block/" .. dev
    if dev:sub(1, 2) == "0:" then
      local name = mount_field(source)
      local device, _ = sys.realpath(if name:sub(1, 5) == "/dev/" then name else "" end)
      if device ~= nil then block = "/sys/class/block/" .. Fs.basename(device) end
    end
    named = rules.backing_files(block)
  end
  local out: mut {string} = {}
  for _, path in ipairs(named) do
    if path:sub(1, 1) == "/" then
      local real, _ = sys.realpath(path)
      if real ~= nil then out[#out + 1] = real end
    end
  end
  return out, if in_place then out elseif upper ~= nil then { upper } else {} end, named,
    if in_place then named else upper_named end
end

-- TODO: a loop device whose backing file /sys cannot tell (no /sys in this
-- root, or a directory of it that cannot be read), or one that btrfs
-- joins to the device it was mounted by, is not told; waits on a caller
-- that needs caps where /sys is not mounted.

--- The ids of the mounts of `all` that no other hides: one is hidden by a
--- mount made on it at its own point, and by one made at a directory above
--- its point on the mount it lies on; and so is each that lies on a hidden
--- one, but for the mount that hides it. Of the mounts that lie on another,
--- wherever that is, it hides none. Those of the device `without`, and what
--- lies on them, are taken not to be there.
local function shown_ids(all: {Mount}, by_id: {string:Mount}, without?: string): {string:boolean}
  -- The points of the mounts that lie on each mount, by its id.
  local on: mut {string:mut {string:boolean}} = {}
  for _, mount in ipairs(all) do
    -- The first mount of all may name itself as its parent.
    if mount.parent ~= mount.id and mount.dev ~= without then
      local siblings: mut {string:boolean} = on[mount.parent] or {}
      siblings[mount.point] = true
      on[mount.parent] = siblings
    end
  end
  -- Whether a directory above the point of `mount` has a mount of its own on the one `mount` lies on.
  local function covered(mount: Mount): boolean
    local siblings = on[mount.parent] or {}
    local at = mount.point
    while at ~= "/" and at:sub(1, 1) == "/" do
      at = Fs.dirname(at)
      if siblings[at] == true then return true end
    end
    return false
  end
  local is_covered: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    is_covered[mount.id] = mount.dev == without or covered(mount)
  end
  local out: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    local lying = on[mount.id]
    local hidden = lying ~= nil and lying[mount.point] == true
    local seen: mut {string:boolean} = {}
    local at: Mount? = mount
    while at ~= nil and seen[at.id] == nil do
      seen[at.id] = true
      if is_covered[at.id] == true then hidden = true end
      at = by_id[at.parent]
    end
    if not hidden then out[mount.id] = true end
  end
  return out
end

--- The mount of `beneath` ([`Mount`]) that holds `path` nearest, or nil.
local function hidden_holder(path: string, beneath: {Mount}): Mount?
  local out: Mount? = nil
  for _, mount in ipairs(beneath) do
    if within(path, mount.point) and (out == nil or #mount.point > #out.point) then out = mount end
  end
  return out
end

--- `path`, which may lead nowhere now, cleaned and with each `..` taken by
--- name, as though it went through no link.
local function plain_path(path: string): string
  local at = clean_path(path)
  if path:sub(1, 1) ~= "/" or at:find("/..", 1, true) == nil then return at end
  local parts: mut {string} = {}
  for part in at:gmatch("[^/]+") do
    if part == ".." then
      parts[#parts] = nil
    else
      parts[#parts + 1] = part
    end
  end
  return "/" .. table.concat(parts, "/")
end

--- This process's mounts, but for those another hides ([`shown_ids`]),
--- which show nothing. Nil where /proc cannot tell.
local function mounts_of(): {Mount}?
  local text, _ = Fs.read("/proc/self/mountinfo")
  if text == nil then return nil end
  local all: mut {Mount} = {}
  local by_id: mut {string:Mount} = {}
  -- By its device, what a mount with sources names them, and those it writes.
  local named: mut {string:{string}} = {}
  local named_written: mut {string:{string}} = {}
  for line in text:gmatch("[^\n]+") do
    local id, parent, dev, root, point, flags = line:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%S+)")
    local kind, source, options = line:match(" %- (%S+) (%S*) (%S*)$")
    if id ~= nil and parent ~= nil and dev ~= nil and root ~= nil and point ~= nil then
      local sources: {string} = {}
      local written: {string} = {}
      if kind ~= nil then
        local names: {string}
        local names_written: {string}
        sources, written, names, names_written = sources_of(kind, source!, dev, options!)
        if #names > 0 then
          named[dev], named_written[dev] = names, names_written
        end
      end
      local readonly = ("," .. (flags or "") .. ","):find(",ro,", 1, true) ~= nil
      local mount: Mount = { id = id, parent = parent, dev = dev, root = mount_field(root), point = mount_field(point),
        kind = kind or "", readonly = readonly, sources = sources, written = written, beneath = {}, over = {} }
      all[#all + 1] = mount
      by_id[id] = mount
    end
  end
  local shown = shown_ids(all, by_id)
  -- Where a mount hides another ([`shown_ids`]): the mount it lies on, and its point.
  local taken: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    taken[mount.parent .. " " .. mount.point] = true
  end
  local hiding: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    if shown[mount.id] == nil then
      local at = mount.point
      hiding[mount.id .. " " .. at] = true
      while at ~= "/" and at:sub(1, 1) == "/" do
        at = Fs.dirname(at)
        local key = mount.parent .. " " .. at
        if taken[key] == true then hiding[key] = true end
      end
    end
  end
  local beneath: mut {string:mut {Mount}} = {}
  for _, mount in ipairs(all) do
    if hiding[mount.parent .. " " .. mount.point] == true and named[mount.dev] ~= nil and beneath[mount.dev] == nil then
      local without = shown_ids(all, by_id, mount.dev)
      local only: mut {Mount} = {}
      for _, each in ipairs(all) do
        if without[each.id] == true and shown[each.id] == nil then only[#only + 1] = each end
      end
      beneath[mount.dev] = only
    end
  end
  -- What is beneath a mount was there as one it hides was mounted, so the sources of that one may lie there too.
  local pending: mut {string} = {}
  for dev in pairs(beneath) do
    pending[#pending + 1] = dev
  end
  while #pending > 0 do
    local under = beneath[assert(table.remove(pending), "pending is not empty inside the loop")] or {}
    for _, hidden in ipairs(under) do
      if named[hidden.dev] ~= nil then
        local of_hidden: mut {Mount} = beneath[hidden.dev] or {}
        beneath[hidden.dev] = of_hidden
        local has: mut {string:boolean} = {}
        for _, each in ipairs(of_hidden) do
          has[each.id] = true
        end
        local before = #of_hidden
        for _, each in ipairs(under) do
          if each.dev ~= hidden.dev and has[each.id] == nil then
            of_hidden[#of_hidden + 1] = each
          end
        end
        if #of_hidden > before then pending[#pending + 1] = hidden.dev end
      end
    end
  end
  -- By its device, those of the file systems that hide it, and then those that hide them too (`over`).
  local hiders: mut {string:mut {string:boolean}} = {}
  for dev, under in pairs(beneath) do
    for _, hidden in ipairs(under) do
      if named[hidden.dev] ~= nil and hidden.dev ~= dev then
        local of_hidden: mut {string:boolean} = hiders[hidden.dev] or {}
        of_hidden[dev] = true
        hiders[hidden.dev] = of_hidden
      end
    end
  end
  local over_of: mut {string:{string:boolean}} = {}
  for dev in pairs(hiders) do
    local all_over: mut {string:boolean} = {}
    local left: mut {string} = { dev }
    while #left > 0 do
      for above in pairs(hiders[assert(table.remove(left), "left is not empty inside the loop")] or {}) do
        if all_over[above] == nil and above ~= dev then
          all_over[above] = true
          left[#left + 1] = above
        end
      end
    end
    over_of[dev] = all_over
  end
  -- By its device, the mounts of a file system that names sources, but for one at /, and where one of them is whole: a
  -- container's root names those of the host, and so does a bind of a part of it.
  local own: mut {string:mut {Mount}} = {}
  local whole: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    if named[mount.dev] ~= nil and mount.root == "/" and mount.point ~= "/" then
      whole[mount.dev] = true
    end
  end
  for _, mount in ipairs(all) do
    if whole[mount.dev] == true and mount.point ~= "/" then
      local same: mut {Mount} = own[mount.dev] or {}
      same[#same + 1] = mount
      own[mount.dev] = same
    end
  end
  -- `paths` and those of `names` that the mounts of `dev` hide, being above them or above what holds them, which lead
  -- elsewhere now, or nowhere.
  local function with_hidden(paths: {string}, names: {string}, dev: string): {string}
    local out: mut {string} = {}
    local has: mut {string:boolean} = {}
    for _, path in ipairs(paths) do
      out[#out + 1] = path
      has[path] = true
    end
    for _, given in ipairs(names) do
      local path = plain_path(given)
      if path:sub(1, 1) == "/" and has[path] == nil then
        has[path] = true
        local is_hidden = hidden_holder(path, own[dev] or {}) ~= nil or hidden_holder(path, beneath[dev] or {}) ~= nil
        for above in pairs(over_of[dev] or {}) do
          is_hidden = is_hidden or hidden_holder(path, own[above] or {}) ~= nil
        end
        if is_hidden then out[#out + 1] = path end
      end
    end
    return out
  end
  local out: mut {Mount} = {}
  for _, mount in ipairs(all) do
    if named[mount.dev] ~= nil then
      mount.beneath = beneath[mount.dev] or {}
      mount.over = over_of[mount.dev] or {}
      mount.sources = with_hidden(mount.sources, named[mount.dev]!, mount.dev)
      mount.written = with_hidden(mount.written, named_written[mount.dev]!, mount.dev)
    end
    if shown[mount.id] == true then out[#out + 1] = mount end
  end
  return out
end

--- `path`, which is `within` `outer`, past it: "" for `outer` itself.
local function tail_of(path: string, outer: string): string
  if path == outer then return "" end
  if outer == "/" then return path end
  return path:sub(#outer + 1)
end

--- `outer` and `rest` ("" or a path from /) as one path.
local function joined(outer: string, rest: string): string
  if rest == "" then return outer end
  if outer == "/" then return rest end
  return outer .. rest
end

--- A directory or file of a file system: the device it is on and its path
--- there. Mounts nested in each other, or shown twice, name one place.
local record Place
  dev: string
  file: string
end

--- A place that holds files of a cap ([`cap_aliases`]): the file systems
--- passed on the way to it (`through`), so that none is passed twice;
--- whether it is behind the cap (a source of what the cap shows);
--- whether a write there leaves the cap's files as they are (`copied`);
--- whether a FUSE mount led to it by a name (`crossed`); and, for a source,
--- whether it is where the cap's files are rather than all that may hold
--- them (`exact`).
local record Holding
  place: Place
  through: {string:boolean}
  behind: boolean
  copied: boolean
  crossed: boolean
  exact?: boolean
end

--- A place that a source of a cap's files may be ([`cap_aliases`]): whose
--- source it is, by the device of the mount that names it and its path as
--- that names it (`source`); and `exact` ([`Holding`]) and `nearest`
--- ([`Source`]).
local record Sought
  source: string
  path: string
  place: Place
  exact: boolean
  nearest: boolean
end

--- Another name of a cap ([`cap_aliases`]); whether a write there is
--- copied, and so leaves the cap's files as they are; and whether the files
--- there are those the cap's are made of (an overlay's directory), which
--- have other names of their own: those alone, or others too (`exact`).
local record Alias
  path: string
  copied: boolean
  made_of: boolean
  exact: boolean
end

--- A directory that a cap's files are made of and no name shows whole now:
--- the path its mount names it by, and its device.
local record Unseen
  path: string
  dev: string
end

--- A host path the file system `dev` of type `kind` shows ([`Mount`]'s
--- `sources`), a place it may be, whether that is one its name leads to
--- but for the file system's own mounts (`nearest`), rather than one another
--- mount hides, whether it is a file (a loop device's), and whether a write to the file system changes it in place.
local record Source
  dev: string
  kind: string
  path: string
  place: Place
  nearest: boolean
  is_file: boolean
  written: boolean
end

--- The mounts as [`cap_aliases`] asks them: by device and by point; what
--- each file system shows, by its device; and all of that by the place it
--- is ([`place_key`]), and by each directory that holds it.
local record Shown
  by_dev: {string:mut {Mount}}
  by_point: {string:mut {Mount}}
  sources: {string:mut {Source}}
  at_place: {string:mut {Source}}
  beneath: {string:mut {Source}}
end

local function place_key(dev: string, file: string): string return dev .. " " .. file end

--- The place `path` is, or nil where no mount shows it.
local function place_of(path: string, by_point: {string:mut {Mount}}): Place?
  local at = path
  while true do
    local here = by_point[at]
    if here ~= nil then
      local mount = here[#here]!
      return { dev = mount.dev, file = joined(mount.root, tail_of(path, mount.point)) }
    end
    if at == "/" or at == "." then return nil end
    at = Fs.dirname(at)
  end
end

--- The places `path`, a source of the file system `mount` is of, may have
--- been as that was mounted, each with whether it is `nearest` ([`Source`]):
--- there in each mount that holds it, since a mount made later, its own
--- among them, may hide the one it was read from. Those its own hides
--- ([`Mount`]'s `beneath`) are told, so what lies above them is not nearest.
local function source_places(path: string, mount: Mount, by_point: {string:mut {Mount}}): {{place: Place, nearest: boolean}}
  local out: mut {{place: Place, nearest: boolean}} = {}
  local hidden = hidden_holder(path, mount.beneath)
  local nearest = true
  local function add(holder: Mount, is_nearest: boolean)
    local file = joined(holder.root, tail_of(path, holder.point))
    out[#out + 1] = { place = { dev = holder.dev, file = file }, nearest = is_nearest }
  end
  if hidden ~= nil then add(hidden, true) end
  local at = path
  while true do
    if hidden ~= nil and #at < #hidden.point then nearest = false end
    for _, each in ipairs(by_point[at] or {}) do
      if each.dev ~= mount.dev then
        add(each, nearest)
        if mount.over[each.dev] == nil then nearest = false end
      end
    end
    if at == "/" or at == "." then return out end
    at = Fs.dirname(at)
  end
end

--- `mounts` as [`cap_aliases`] asks them.
local function shown_by(mounts: {Mount}): Shown
  local by_dev: mut {string:mut {Mount}} = {}
  local by_point: mut {string:mut {Mount}} = {}
  for _, mount in ipairs(mounts) do
    local same: mut {Mount} = by_dev[mount.dev] or {}
    same[#same + 1] = mount
    by_dev[mount.dev] = same
    local here: mut {Mount} = by_point[mount.point] or {}
    here[#here + 1] = mount
    by_point[mount.point] = here
  end
  local sources: mut {string:mut {Source}} = {}
  local at_place: mut {string:mut {Source}} = {}
  local beneath: mut {string:mut {Source}} = {}
  local function put(into: mut {string:mut {Source}}, key: string, source: Source)
    local list: mut {Source} = into[key] or {}
    list[#list + 1] = source
    into[key] = list
  end
  -- One mount of each file system, which shows the same sources as its others: those of a hidden one that another is
  -- made of too.
  local firsts: mut {string:Mount} = {}
  local pending: mut {Mount} = {}
  for _, mount in ipairs(mounts) do
    pending[#pending + 1] = mount
  end
  while #pending > 0 do
    local mount = assert(table.remove(pending), "pending is not empty inside the loop")
    if firsts[mount.dev] == nil then
      firsts[mount.dev] = mount
      for _, under in ipairs(mount.beneath) do
        pending[#pending + 1] = under
      end
    end
  end
  for dev, first in pairs(firsts) do
    local kind = first.kind
    for _, path in ipairs(first.sources) do
      local is_file = false
      if kind ~= "overlay" then
        local st, _ = sys.lstat(path)
        is_file = st ~= nil and st.kind ~= "dir"
      end
      local written = kind ~= "overlay"
      for _, one in ipairs(first.written) do
        written = written or one == path
      end
      for _, found in ipairs(source_places(path, first, by_point)) do
        local place = found.place
        local source: Source = { dev = dev, kind = kind, path = path, place = place, nearest = found.nearest,
          is_file = is_file, written = written }
        put(sources, dev, source)
        put(at_place, place_key(place.dev, place.file), source)
        local above = place.file
        while true do
          put(beneath, place_key(place.dev, above), source)
          if above:sub(1, 1) ~= "/" or above == "/" then break end
          above = Fs.dirname(above)
        end
      end
    end
  end
  return { by_dev = by_dev, by_point = by_point, sources = sources, at_place = at_place, beneath = beneath }
end

--- The other names, as absolute paths, by which the mounts `shown` reach
--- the files the cap at `at` (a real path) holds, or some of them:
---
--- - Each mount of the device the cap's directory is on, or a mount
---   beneath it, whose root holds what the cap does there, or lies beneath
---   it, shows it at its point (a bind of the cap, of one above it, or of
---   what it holds).
--- - A cap on a mount that shows host paths ([`Mount`]'s `sources`) holds
---   what they hold at its place: an overlay's directories, a loop
---   device's file. Such a place is `behind` the cap.
--- - A mount that shows a host path beneath the cap, or holding it, shows
---   the cap's files at its point: an overlay whose upper directory lies
---   beneath it, a bindfs of it, a loop mount of a file beneath it. An
---   overlay that shares a directory behind the cap shows the same files,
---   but copies one written there, unless the directory is its upper one.
---
--- Each place found is followed in turn, by the file it is; a FUSE mount
--- shows what its source's names lead to, mounts beneath it too, so it is
--- followed by name as well, once on a way.
local function cap_aliases(at: string, shown: Shown): ({Alias}, {Unseen})
  if at == "/" then return {}, {} end
  local found: mut {Holding} = {}
  local known: mut {string:boolean} = {}
  local fuse: mut {Source} = {}
  for _, sources in pairs(shown.sources) do
    for _, source in ipairs(sources) do
      if source.kind:sub(1, 4) == "fuse" then fuse[#fuse + 1] = source end
    end
  end
  local function add(more: Holding)
    local key = place_key(more.place.dev, more.place.file)
    -- A place whose writes are copied on one way may be written on another.
    if known[key] == false or (known[key] == true and more.copied) then return end
    known[key] = more.copied
    found[#found + 1] = more
  end
  local function passed(from: Holding, dev: string): {string:boolean}
    local through: mut {string:boolean} = { [dev] = true }
    for each in pairs(from.through) do
      through[each] = true
    end
    return through
  end
  -- The names of `place`, those a mount hides among them: what is hidden may be an overlay's own directory.
  local function names(place: Place): {string}
    local out: mut {string} = {}
    for _, mount in ipairs(shown.by_dev[place.dev] or {}) do
      if within(place.file, mount.root) then
        local name = joined(mount.point, tail_of(place.file, mount.root))
        out[#out + 1] = name
      elseif within(mount.root, place.file) then
        out[#out + 1] = mount.point
      end
    end
    return out
  end
  local sought: mut {Sought} = {}
  -- Where a cap's place is on its way: a source of the file system it is on.
  local function behind(from: Holding, dev: string, file: string, source: string, exact: boolean, nearest: boolean)
    if from.through[dev] ~= nil then return end
    local place: Place = { dev = dev, file = file }
    -- Kept for each file system that names it: one may lead to the place where another's name leads elsewhere now.
    local named = place_key(from.place.dev, source)
    sought[#sought + 1] = { source = named, path = source, place = place, exact = exact, nearest = nearest }
    add({ place = place, through = passed(from, from.place.dev), behind = true, copied = false, crossed = false,
      exact = exact })
  end
  -- What shows a cap's place: `file` of the file system `source` is of.
  local function shows(from: Holding, source: Source, file: string, by_name: boolean)
    if source.dev == from.place.dev or from.through[source.dev] ~= nil then return end
    add({ place = { dev = source.dev, file = file }, through = passed(from, source.dev), behind = from.behind,
      copied = from.copied or (from.behind and not source.written), crossed = from.crossed or by_name })
  end
  -- What a cap holds, it holds in the mounts beneath it as well, but for what hides a file or directory of it: a
  -- device, such as /dev/null, and the empty ones systemd keeps for that.
  local own = place_of(at, shown.by_point)
  if own ~= nil then
    add({ place = own, through = {}, behind = false, copied = false, crossed = false })
  end
  for point, here in pairs(shown.by_point) do
    if point ~= at and within(point, at) then
      local st, _ = sys.lstat(point)
      local mount = here[#here]!
      local empty = mount.root:find("/systemd/inaccessible/", 1, true) ~= nil
      if not empty and (st == nil or (st.kind ~= "char" and st.kind ~= "block")) then
        add({ place = { dev = mount.dev, file = mount.root }, through = {}, behind = false, copied = false,
          crossed = false })
      end
    end
  end
  local i = 1
  while i <= #found do
    local from = found[i]!
    local tail = tail_of(from.place.file, "/")
    local sources = shown.sources[from.place.dev] or {}
    -- A file system that keeps a file by another name than it shows (an encrypted one) holds it somewhere in its source.
    local kept = false
    for _, source in ipairs(sources) do
      if not kept and source.kind ~= "overlay" then
        local st, _ = sys.lstat(joined(source.path, tail))
        kept = st ~= nil
      else
        kept = true
      end
    end
    for _, source in ipairs(sources) do
      if source.is_file or not kept then
        behind(from, source.place.dev, source.place.file, source.path, source.is_file, source.nearest)
      else
        behind(from, source.place.dev, joined(source.place.file, tail), joined(source.path, tail), true, source.nearest)
        if source.kind ~= "overlay" then
          local place = place_of(joined(source.path, tail), shown.by_point)
          if place ~= nil then
            behind(from, place.dev, place.file, joined(source.path, tail), true, true)
          end
        end
      end
    end
    i = i + 1
  end
  i = 1
  while i <= #found do
    local from = found[i]!
    local place = from.place
    for _, source in ipairs(shown.beneath[place_key(place.dev, place.file)] or {}) do
      shows(from, source, "/", false)
    end
    local above = place.file
    while above:sub(1, 1) == "/" and above ~= "/" do
      above = Fs.dirname(above)
      for _, source in ipairs(shown.at_place[place_key(place.dev, above)] or {}) do
        shows(from, source, joined("/", tail_of(place.file, above)), false)
      end
    end
    if fuse[1] ~= nil and not from.crossed then
      for _, name in ipairs(names(place)) do
        for _, source in ipairs(fuse) do
          if within(source.path, name) then
            shows(from, source, "/", true)
          elseif within(name, source.path) then
            shows(from, source, joined("/", tail_of(name, source.path)), true)
          end
        end
      end
    end
    i = i + 1
  end
  local out: mut {Alias} = {}
  -- The places whose files are read by some name: a mount that shows what is hidden there shows another directory.
  local is_read: mut {string:boolean} = {}
  for _, each in ipairs(found) do
    -- The cap's own are read with it.
    if not each.behind then is_read[place_key(each.place.dev, each.place.file)] = true end
    for _, name in ipairs(names(each.place)) do
      if not within(name, at) then
        -- A mount made later may show something else by the name.
        local here = place_of(name, shown.by_point)
        local shows_it = here ~= nil and here.dev == each.place.dev and within(here.file, each.place.file)
        local made_of = each.behind and not each.copied and shows_it
        out[#out + 1] = { path = name, copied = each.copied, made_of = made_of,
          exact = each.exact ~= false }
        -- A bind of a part of it shows that part alone.
        if made_of and here!.file == each.place.file then
          is_read[place_key(each.place.dev, each.place.file)] = true
        end
      end
    end
  end
  -- The sources that may be where no name reads them.
  local lost: mut {string:boolean} = {}
  for _, each in ipairs(sought) do
    if each.nearest and is_read[place_key(each.place.dev, each.place.file)] == nil then
      lost[each.source] = true
    end
  end
  local unseen: mut {Unseen} = {}
  for _, each in ipairs(sought) do
    if each.exact and lost[each.source] == true and is_read[place_key(each.place.dev, each.place.file)] == nil then
      unseen[#unseen + 1] = { path = each.path, dev = each.place.dev }
    end
  end
  return out, unseen
end

--- Whether `grant` gives a letter `cap` leaves out, but for `w` and `c`
--- where what is written is `copied` ([`Alias`]).
local function gives_more(grant: rules.Path, cap: rules.Cap, copied: boolean): boolean
  for letter in grant.letters:gmatch(".") do
    if not cap.letters:find(letter, 1, true) and not (copied and (letter == "w" or letter == "c")) then
      return true
    end
  end
  return false
end

--- A name of a file that has more than one ([`names_beneath`]): its path,
--- the file it names (`key`, its device and inode), how many names the
--- file has, the file system it is on (`on`: the mount's device, or the
--- file's own where the mounts are not known), and where the name is there
--- (`place`), which two mounts of one directory show alike.
local record LinkedName
  path: string
  key: string
  nlink: integer
  on: string
  place: string
end

--- A directory [`names_beneath`] could not read, the file system it is on
--- and its place there, as a name's are, and whether this process may still
--- reach what it holds by name, or may make it readable, being its owner.
local record Unread
  path: string
  on: string
  place: string
  open: boolean
end

--- What [`names_beneath`] read: the names of files that have more than
--- one, and the directories that may hold more of them.
local record LinkedNames
  names: mut {LinkedName}
  unread: mut {Unread}
end

--- File systems the kernel makes up, whose files have one name each, and
--- which hold too many to read for nothing.
local ONE_NAME: {string:boolean} = { proc = true, sysfs = true, cgroup = true, cgroup2 = true, devpts = true,
  tracefs = true, debugfs = true, securityfs = true, bpf = true }

--- The mount of `by_point` (each by its point) that shows the absolute
--- path `path`, or nil.
local function mount_at(path: string, by_point: {string:Mount}): Mount?
  local at = path
  while true do
    local mount = by_point[at]
    if mount ~= nil or at == "/" or at == "." then return mount end
    at = Fs.dirname(at)
  end
end

--- The mounts beneath each of `tops` (absolute paths), not at it, by the
--- top. Each mount climbs its own path once, so many tops cost no more.
local function mounts_beneath(tops: {string}, mounts: {Mount}): {string:mut {Mount}}
  local out: mut {string:mut {Mount}} = {}
  for _, top in ipairs(tops) do
    out[top] = {}
  end
  for _, mount in ipairs(mounts) do
    local at = mount.point
    while at ~= "/" do
      at = Fs.dirname(at)
      local under = out[at]
      if under ~= nil then under[#under + 1] = mount end
    end
  end
  return out
end

--- What a walk leaves out ([`names_beneath`]), as the names in each
--- directory: the points of the mounts `by_point`, and the absolute paths
--- `capped`. A mount's own files are read with it, and a file one is
--- mounted on is not to be asked at all: its server may not answer.
local function skipped_names(by_point: {string:Mount}, capped: {string}): {string:{string:boolean}}
  local out: mut {string:mut {string:boolean}} = {}
  local function add(path: string)
    if path == "/" then return end
    local dir = Fs.dirname(path)
    local names: mut {string:boolean} = out[dir] or {}
    names[Fs.basename(path)] = true
    out[dir] = names
  end
  for point in pairs(by_point) do
    add(point)
  end
  for _, path in ipairs(capped) do
    add(path)
  end
  return out
end

--- The names at and beneath `root` of files with more than one, but for
--- those at or beneath a path of `skip` ([`skipped_names`]; `root` itself
--- is read), and the directories that cannot be read. No link is followed.
--- `mount` is the mount `root` is on, or nil where the mounts are not
--- known (macOS).
local function names_beneath(root: string, mount: Mount?, skip: {string:{string:boolean}}): LinkedNames
  local out: LinkedNames = { names = {}, unread = {} }
  local function place_on(path: string, on: string): string
    local place = path
    if mount ~= nil then
      place = joined(mount.root, tail_of(path, mount.point))
    elseif place:sub(1, 21) == "/System/Volumes/Data/" then
      -- macOS shows its data volume's directories at / too.
      place = place:sub(21)
    end
    return on .. " " .. place
  end
  local function unread(dir: string, errno: integer)
    if errno == sys.ENOENT or errno == sys.ENOTDIR then return end
    local st, _, st_errno = sys.lstat(dir)
    -- One that cannot be asked of lies in one that lists its names but is not entered: that one is told.
    if st == nil and (st_errno == sys.EACCES or st_errno == sys.EPERM) and dir ~= "/" then
      return unread(Fs.dirname(dir), st_errno)
    end
    local enters, _ = sys.access(dir, sys.X_OK)
    local on = if mount ~= nil then mount.dev elseif st ~= nil then tostring(st.dev) else "" end
    local open = (errno ~= sys.EACCES and errno ~= sys.EPERM) or enters or (st ~= nil and st.uid == sys.geteuid())
    local place = place_on(dir, on)
    out.unread[#out.unread + 1] = { path = dir, on = on, place = place, open = open }
  end
  local function seen(path: string, file: sys.LinkedName)
    local on = if mount ~= nil then mount.dev else tostring(file.dev) end
    local key = tostring(file.dev) .. ":" .. tostring(file.ino)
    local place = place_on(path, on)
    out.names[#out.names + 1] = { path = path, key = key, nlink = file.nlink, on = on, place = place }
  end
  local pending: mut {string} = { root }
  while #pending > 0 do
    local dir = assert(table.remove(pending), "pending is not empty inside the loop")
    local found, _, errno = sys.linked_names(dir, skip[dir])
    if found ~= nil then
      for _, name in ipairs(found.dirs) do
        pending[#pending + 1] = joined(dir, "/" .. name)
      end
      for _, file in ipairs(found.files) do
        seen(joined(dir, "/" .. file.name), file)
      end
      if found.untold ~= 0 then unread(dir, found.untold) end
    elseif errno == sys.ENOTDIR and dir == root then
      local st, _, file_errno = sys.lstat(dir)
      if st == nil then
        unread(Fs.dirname(dir), file_errno)
      elseif st.kind ~= "dir" and st.kind ~= "link" and st.nlink > 1 then
        seen(dir, { name = Fs.basename(dir), dev = st.dev, ino = st.ino, nlink = st.nlink })
      end
    else
      unread(dir, errno)
    end
  end
  return out
end

--- A directory or file a grant writes: its path, the mount that is on, the
--- path the grant shows it by (`shown`), and the mount that writes it there
--- where it is one's source (`by`), with the points of the mounts that hide it,
--- or a part of it, from every name but those `by` shows (`hidden_at`).
local record Root
  path: string
  mount: Mount?
  shown: string
  by?: Mount
  hidden_at?: {string}
end

--- Where a write at `path`, on `mount`, changes the mount's sources in
--- place: at the same place in each, or, where none has it (an encrypting
--- mount names it otherwise), somewhere in them.
local function written_at(path: string, mount: Mount): {string}
  local tail = tail_of(joined(mount.root, tail_of(path, mount.point)), "/")
  local out: mut {string} = {}
  local kept = mount.kind == "overlay"
  for _, written in ipairs(mount.written) do
    local at = joined(written, tail)
    out[#out + 1] = at
    if not kept then
      local st, _ = sys.lstat(at)
      kept = st ~= nil
    end
  end
  return if kept then out else mount.written end
end

--- What `mount` writes in place where it writes `source` ([`written_at`]),
--- shown at `shown`. A FUSE server follows names, so its source is what the
--- name leads to now. Any other mount writes the directory it was mounted
--- from, whatever a mount beneath that, or its own, now shows by the name:
--- the source is then on the mount that holds that directory, and
--- `hidden_at` names what hides it or a part of it. That mount may be one
--- `mount`'s own file system hides whole ([`Mount`]'s `beneath`). A mount of
--- the very directory it lies on hides nothing, and is read as well.
local function roots_of(source: string, shown: string, mount: Mount, by_point: {string:Mount}, mounts: {Mount}): {Root}
  if mount.kind:sub(1, 4) == "fuse" then
    return { { path = source, mount = mount_at(source, by_point), shown = shown, by = mount } }
  end
  local top = source
  for _, written in ipairs(mount.written) do
    if within(source, written) then top = written end
  end
  local out: mut {Root} = {}
  -- What shows by the source's name now, which hides a `beneath` one.
  local over = mount_at(top, by_point)
  local function add(holds: Mount, is_hidden: boolean)
    local hidden_at: mut {string} = {}
    for _, each in ipairs(mounts) do
      -- One above the directory is told to hide it where it is the mount's own, and not where what holds it lies within,
      -- unless it hides that.
      local at = within(each.point, top) or (each.dev == mount.dev and
        within(each.point, holds.point)) or (is_hidden and each == over)
      if at and each ~= holds and (within(each.point, source) or within(source, each.point)) then
        if each.dev ~= holds.dev or each.root ~= joined(holds.root, tail_of(each.point, holds.point)) then
          hidden_at[#hidden_at + 1] = each.point
        elseif each.point ~= source and within(each.point, source) then
          out[#out + 1] = { path = each.point, mount = each, shown = shown, by = mount }
        end
      end
    end
    out[#out + 1] = { path = source, mount = holds, shown = shown, by = mount, hidden_at = hidden_at }
  end
  local hidden = hidden_holder(top, mount.beneath)
  if hidden ~= nil then add(hidden, true) end
  local holds = mount_at(top, by_point)
  while holds ~= nil and (holds.dev == mount.dev or mount.over[holds.dev] == true) and holds.point ~= "/" do
    -- One that hides the mount now may have held the source as it was mounted, where it was there first.
    if holds.dev ~= mount.dev and (hidden == nil or #holds.point >= #hidden.point) then
      add(holds, false)
    end
    holds = mount_at(Fs.dirname(holds.point), by_point)
  end
  -- One above what the mount hides did not hold the source.
  if holds ~= nil and (hidden == nil or #holds.point >= #hidden.point) then add(holds, false) end
  return out
end

--- Why a grant that writes files (`w`, which every cap leaves out) reaches
--- a file a cap holds by another of the file's names (a hard link), or nil.
--- `names` and `reals` are each of `grants`' paths, as named and real.
--- `mounts` is empty where the mounts are not known (macOS), and a walk
--- then crosses them. `made_of` is where the files are that the capped ones
--- are made of ([`Alias`]), and `unseen` those of them that cannot be read.
---
--- The files beneath the caps are read first, on the file systems a grant
--- writes: only where one has more names than the caps hold, or a
--- directory there cannot be read, are the grants' directories read for the
--- rest. So the common policy costs a stat of each file it caps.
---
--- A name made after this looks, by a program no sandbox holds, is not
--- met; one a sandbox holds cannot link a file its own caps hold.
local function linked_name_meets_cap(grants: {rules.Path}, names: {string}, reals: {string}, caps: {rules.Cap},
                                     mounts: {Mount}, made_of: {Alias}, unseen: {Unseen},
                                     named: function(string): string): string?
  local plain: mut {string:boolean} = {}
  for i, grant in ipairs(grants) do
    if grant.letters:find("w", 1, true) ~= nil and names[i] == reals[i] then
      plain[reals[i]!] = true
    end
  end
  local over: mut {integer} = {}
  local over_reals: mut {string} = {}
  for i, grant in ipairs(grants) do
    -- One beneath another that shows the same directory by the same name is read with it.
    local covered = false
    local at = names[i]!
    while at ~= "/" and at ~= "." and names[i] == reals[i] and not covered do
      at = Fs.dirname(at)
      covered = plain[at] == true
    end
    if grant.letters:find("w", 1, true) ~= nil and not covered then
      over[#over + 1] = i
      over_reals[#over_reals + 1] = reals[i]!
    end
  end
  if #over == 0 then return nil end
  local by_point: mut {string:Mount} = {}
  for _, mount in ipairs(mounts) do
    by_point[mount.point] = mount
  end
  local points = skipped_names(by_point, {})
  -- The directories each such grant writes, each with the mount it is on: its own, the mounts beneath it, and the
  -- host's paths those write in place. The file systems they are on are the only ones that matter.
  local under_grants = mounts_beneath(over_reals, mounts)
  local roots: mut {mut {Root}} = {}
  local written_on: mut {string:boolean} = {}
  for _, real in ipairs(over_reals) do
    local own: mut {Root} = {}
    local function add(path: string, mount: Mount?)
      if mount == nil then
        own[#own + 1] = { path = path, mount = nil, shown = path }
        return
      end
      if mount.readonly or ONE_NAME[mount.kind] ~= nil then return end
      own[#own + 1] = { path = path, mount = mount, shown = path }
      written_on[mount.dev] = true
      for _, source in ipairs(written_at(path, mount)) do
        for _, root in ipairs(roots_of(source, path, mount, by_point, mounts)) do
          local on = root.mount
          if on ~= nil then
            own[#own + 1] = root
            written_on[on.dev] = true
          end
        end
      end
    end
    add(real, mount_at(real, by_point))
    for _, mount in ipairs(under_grants[real] or {}) do
      add(mount.point, mount)
    end
    roots[#roots + 1] = own
  end
  -- Where each cap's files are: at its own path, and where a grant shows another directory there (`from`).
  local cap_paths: mut {string} = {}
  local held: mut {string} = {}
  for _, cap in ipairs(caps) do
    local at = named(cap.at_most)
    cap_paths[#cap_paths + 1] = at
    held[#held + 1] = at
  end
  for i, path in ipairs(names) do
    if reals[i] ~= path then
      for _, at in ipairs(cap_paths) do
        if within(at, path) then
          held[#held + 1] = joined(reals[i]!, tail_of(at, path))
        elseif within(path, at) then
          held[#held + 1] = reals[i]!
        end
      end
    end
  end
  local places: mut {string:boolean} = {}
  local counts: mut {string:integer} = {}
  local function count(name: LinkedName)
    if places[name.place] == nil then
      places[name.place] = true
      counts[name.key] = (counts[name.key] or 0) + 1
    end
  end
  -- The places at the caps' own paths: a name there is held. One a cap's files are made of is held only where a grant
  -- shows it by a capped name, which the walks of the grants leave out.
  local held_places: mut {string:boolean} = {}
  local inside: mut {string:LinkedName} = {}
  local shut_on: mut {string:string} = {}
  local function read_cap(root: string, mount: Mount?, own: boolean)
    if mount ~= nil and written_on[mount.dev] == nil then return end
    local found = names_beneath(root, mount, points)
    for _, name in ipairs(found.names) do
      count(name)
      if own then
        held_places[name.place] = true
        inside[name.key] = name
      elseif inside[name.key] == nil then
        inside[name.key] = { path = name.path .. " (which a mount shows at a cap)", key = name.key, nlink = name.nlink,
          on = name.on, place = name.place }
      end
    end
    for _, dir in ipairs(found.unread) do
      shut_on[dir.on] = shut_on[dir.on] or dir.path
      if own and within(dir.path, root) then held_places[dir.place] = true end
    end
  end
  local under_caps = mounts_beneath(held, mounts)
  local read: mut {string:boolean} = {}
  for _, path in ipairs(held) do
    if read[path] == nil then
      read[path] = true
      read_cap(path, mount_at(path, by_point), true)
      for _, mount in ipairs(under_caps[path] or {}) do
        read_cap(mount.point, mount, true)
      end
    end
  end
  local source_paths: mut {string} = {}
  for _, each in ipairs(made_of) do
    source_paths[#source_paths + 1] = each.path
  end
  local under_sources = mounts_beneath(source_paths, mounts)
  for _, path in ipairs(source_paths) do
    local mount = mount_at(path, by_point)
    if read[path] == nil then
      read[path] = true
      read_cap(path, mount, false)
    end
    -- What a mount beneath it hides is read by no name.
    local under = (under_sources[path] or {})[1]
    if under ~= nil and mount ~= nil then
      shut_on[mount.dev] = shut_on[mount.dev] or (path .. " with a part beneath the mount at " .. under.point)
    end
  end
  for _, each in ipairs(unseen) do
    shut_on[each.dev] = shut_on[each.dev] or ("files of " .. each.path .. " by another mount")
  end
  -- The file systems another name may be on, each with a capped file that has one.
  local outside: mut {string:LinkedName} = {}
  for key, name in pairs(inside) do
    if counts[key]! >= name.nlink then
      inside[key] = nil
    else
      local first = outside[name.on]
      if first == nil or name.path < first.path then outside[name.on] = name end
    end
  end
  if next(outside) == nil and next(shut_on) == nil and #made_of == 0 then return nil end
  -- On a file system with a capped directory that cannot be read, the grants' other names, each with its grant.
  local loose: mut {{name: LinkedName, grant: string}} = {}
  for at, i in ipairs(over) do
    local grant, path, real = grants[i]!, names[i]!, over_reals[at]!
    -- A cap named beneath the grant holds what the grant shows there.
    local capped: mut {string} = {}
    for _, cap_path in ipairs(cap_paths) do
      if within(cap_path, path) then
        local shown = joined(real, tail_of(cap_path, path))
        capped[#capped + 1] = shown
      end
    end
    local function reach(at_root: Root): string?
      local root, mount, by = at_root.path, at_root.mount, at_root.by
      for _, shown in ipairs(capped) do
        if within(at_root.shown, shown) then return nil end
      end
      local hidden = capped
      if by ~= nil then
        -- What is capped where the grant shows it, where it is written.
        local at_source: mut {string} = {}
        for _, shown in ipairs(capped) do
          if mount_at(shown, by_point) == by then
            for _, source in ipairs(written_at(shown, by)) do
              at_source[#at_source + 1] = source
            end
          end
        end
        hidden = at_source
        for _, each in ipairs(made_of) do
          local path_there = each.path
          local left_out = not each.exact
          for _, held_there in ipairs(hidden) do
            if within(path_there, held_there) then left_out = true end
          end
          if not left_out and (within(path_there, root) or within(root, path_there)) then
            return "grant \"" .. grant.path .. "\" writes " .. root .. ", which holds files that a mount shows at a " ..
              "cap, in " .. path_there .. ": a cap meets a grant by name; cap those files where the grant shows them " ..
              "too, or give the grant no w"
          end
        end
      end
      if mount ~= nil and outside[mount.dev] == nil and shut_on[mount.dev] == nil then
        return nil
      end
      local hiding: string? = nil
      for _, point in ipairs(at_root.hidden_at or {}) do
        local left_out = false
        for _, held_there in ipairs(hidden) do
          if within(point, held_there) or within(root, held_there) then left_out = true end
        end
        if not left_out then hiding = point end
      end
      local first_there = if mount ~= nil then outside[mount.dev] else nil end
      if hiding ~= nil and first_there ~= nil then
        return "grant \"" .. grant.path .. "\" writes " .. root .. ", which the mount at " .. hiding ..
          " hides, or a part of it, so it cannot be read, and " .. first_there.path .. ", which a cap holds with " ..
          "fewer letters, has another name that may lie there: a cap meets a grant by name, not by file; unmount " ..
          hiding .. ", make the capped file a copy, or give the grant no w"
      end
      local found: LinkedNames
      if hiding ~= nil and mount ~= nil and by ~= nil then
        -- Which file a name is there `by` need not tell, but it shows each, with how many names it has.
        local seen = names_beneath(at_root.shown, by, skipped_names(by_point, capped))
        found = { names = {}, unread = {} }
        for _, name in ipairs(seen.names) do
          found.names[#found.names + 1] = { ...name, on = mount.dev }
        end
        for _, dir in ipairs(seen.unread) do
          found.unread[#found.unread + 1] = { ...dir, on = mount.dev }
        end
      else
        found = names_beneath(root, mount, if #hidden == 0 then points else skipped_names(by_point, hidden) end)
      end
      for _, name in ipairs(found.names) do
        local other = inside[name.key]
        -- A name in a place a cap holds is the capped name itself, shown by another mount, which is judged as one.
        if other ~= nil and held_places[name.place] == nil then
          return "grant \"" .. grant.path .. "\" reaches " .. name.path .. ", another name of " .. other.path ..
            ", which a cap holds with fewer letters: a cap meets a grant by name, not by file; make one of the " ..
            "two a copy, cap " .. name.path .. " too, or give the grant no w"
        end
        -- Whether this process may enter the capped directory or not, a file there may have this name too.
        -- One in a place a cap holds is no other name.
        if shut_on[name.on] ~= nil and held_places[name.place] == nil then
          loose[#loose + 1] = { name = name, grant = grant.path }
        end
      end
      for _, dir in ipairs(found.unread) do
        local first = outside[dir.on]
        -- One in a place a cap holds is held there.
        local reached = dir.open and held_places[dir.place] == nil
        if reached and first ~= nil then
          return "grant \"" .. grant.path .. "\" holds " .. dir.path .. ", which cannot be read, and " ..
            first.path .. ", which a cap holds with fewer letters, has another name that may lie there: a cap " ..
            "meets a grant by name, not by file; make the directory readable, or the capped file a copy"
        end
        local shut = shut_on[dir.on]
        if reached and shut ~= nil then
          return "grant \"" .. grant.path .. "\" holds " .. dir.path .. ", and a cap holds " .. shut ..
            ": neither can be read, and a file in both may be written by its name in the first: a cap meets a grant " ..
            "by name, not by file; make one of the two readable, or give the grant no w"
        end
      end
      return nil
    end
    for _, root in ipairs(roots[at]!) do
      local why = reach(root)
      if why ~= nil then return why end
    end
  end
  for _, each in ipairs(loose) do
    count(each.name)
  end
  for _, each in ipairs(loose) do
    local name = each.name
    if counts[name.key]! < name.nlink then
      return "grant \"" .. each.grant .. "\" reaches " .. name.path .. ", a file with " .. tostring(name.nlink) ..
        " names, and a cap holds " .. shut_on[name.on]! .. ", which cannot be read and may hold another of " ..
        "them: a cap meets a grant by name, not by file; make the file a copy, make the cap's directory readable " ..
        "or cap only what can be read, or give the grant no w"
    end
  end
  return nil
end

--- Why another grant that gives more than a cap reaches the directory a
--- grant shows from elsewhere (`from`) at the cap's name or beneath it, by
--- its own name or another mount's (`shown`), or nil: the cap holds that
--- directory only where the first grant shows it. A cap of the name reached
--- that gives no more holds it there too.
local function shown_source_meets_cap(grants: {rules.Path}, names: {string}, reals: {string}, caps: {rules.Cap},
                                      shown: Shown, named: function(string): string): string?
  for i, path in ipairs(names) do
    if reals[i] ~= path then
      for _, cap in ipairs(caps) do
        local at = named(cap.at_most)
        local source: string? = nil
        if within(at, path) then
          source = joined(reals[i]!, tail_of(at, path))
        elseif within(path, at) then
          source = reals[i]
        end
        if source ~= nil then
          local places: mut {Alias} = { { path = source, copied = false, made_of = false, exact = true } }
          local aliases, _ = cap_aliases(source, shown)
          for _, alias in ipairs(aliases) do
            places[#places + 1] = alias
          end
          for _, alias in ipairs(places) do
            local place = alias.path
            local covered = false
            for _, other in ipairs(caps) do
              if within(place, named(other.at_most)) and not gives_more({ path = place, letters = other.letters }, cap, alias.copied) then
                covered = true
              end
            end
            for k, grant in ipairs(grants) do
              local meets = within(place, reals[k]!) or within(reals[k]!, place)
              -- A grant that shows it at the cap's name too is cut there, by the merge or by the cap's bind.
              local cut = within(names[k]!, at) or
                (within(at, names[k]!) and joined(reals[k]!, tail_of(at, names[k]!)) == place)
              if meets and not covered and not cut and gives_more(grant, cap, alias.copied) then
                return "grant \"" .. grant.path .. "\" reaches " .. place .. ", which grant \"" .. grants[i]!.path ..
                  "\" shows where cap \"" .. cap.at_most .. "\" holds it: a cap meets a grant by name; cap " .. place ..
                  " too, or give the grant no letter the cap leaves out"
              end
            end
          end
        end
      end
    end
  end
  return nil
end

--- Why the merged policy `merged`'s caps cannot be held by what its grants
--- reach, or nil where they can. A cap must name a directory or file that
--- is there by its real path, no link on the way: a bind and a rule hold
--- the file a name reaches, not the name. The caps meet the grants by name
--- (the merge, [`rules.live_caps`]), but a Landlock rule or a bind holds
--- the file a grant reaches: through a link, or from `from`. One whose
--- real path lies beneath a cap, or above one, where its name does not,
--- and that gives a letter the cap leaves out, would give what the cap
--- takes back. So would a grant of another mount of a capped directory
--- (a bind of it, of one above it, or of what it holds: the cap's device
--- and directory read from /proc/self/mountinfo; or an overlay, FUSE or
--- loop mount that shows a path beneath it), or of another name of a
--- capped file (a hard link), itself or in a directory granted, or of the
--- directory another grant shows at a cap's name (`from`). Seatbelt
--- holds grants and caps by their real paths, so macOS refuses none of
--- those but the hard link. A relative path is named beneath `base`, the
--- absolute directory the program runs in: this process's own where
--- it is not given.
function rules.caps_unreached(merged: rules.Policy, base?: string): string?
  local here = base
  if here == nil then
    local real, trouble = sys.realpath(".")
    if real == nil then return "the working directory: " .. trouble end
    here = real
  end
  local function named(path: string): string return named_beneath(path, here) end
  local caps = rules.caps(merged)
  for _, cap in ipairs(caps) do
    local at = named(cap.at_most)
    local real, trouble = sys.realpath(at)
    if real == nil then
      return "cap \"" .. cap.at_most .. "\": " .. trouble .. "; a cap names what is there"
    end
    if real ~= at then
      return "cap \"" .. cap.at_most .. "\" is reached through a link, to " .. real ..
        "; name the real path, which is what a bind holds"
    end
  end
  if #caps == 0 then return nil end
  local grants = rules.paths(merged)
  local names: mut {string} = {}
  local reals: mut {string} = {}
  for _, grant in ipairs(grants) do
    local name = named(grant.path)
    local found, _ = sys.realpath(named(grant.from or grant.path))
    names[#names + 1] = name
    reals[#reals + 1] = found or name
  end
  if rules.on_macos() then
    return linked_name_meets_cap(grants, names, reals, caps, {}, {}, {}, named)
  end
  -- A bind of the cap, of one above it or of what it holds, or a mount from a path beneath it, shows the capped
  -- files at another name, which the merge does not meet; a grant of that name, or of one above it, reaches them
  -- with its own letters, unless a cap of that name, giving no more, holds it there too. Where the mounts cannot
  -- be read nothing is told of them, so the caps are not taken as held.
  local mounts = mounts_of()
  if mounts == nil then
    return "cap \"" .. caps[1]!.at_most .. "\": /proc/self/mountinfo cannot be read, so whether another mount " ..
      "shows what the cap holds at a name it does not meet cannot be told; mount /proc"
  end
  local shown = shown_by(mounts)
  local made_of: mut {Alias} = {}
  local unseen: mut {Unseen} = {}
  for _, cap in ipairs(caps) do
    local at = named(cap.at_most)
    local aliases, hidden = cap_aliases(at, shown)
    for _, each in ipairs(hidden) do
      unseen[#unseen + 1] = each
    end
    for _, other_name in ipairs(aliases) do
      local alias, copied = other_name.path, other_name.copied
      if other_name.made_of then made_of[#made_of + 1] = other_name end
      local covered = false
      for _, other in ipairs(caps) do
        if within(alias, named(other.at_most)) and not gives_more({ path = alias, letters = other.letters }, cap, copied) then
          covered = true
        end
      end
      for i, grant in ipairs(grants) do
        local path, real = names[i]!, reals[i]!
        if not covered and gives_more(grant, cap, copied) and (within(alias, path) or within(path, alias) or
            within(alias, real) or within(real, alias)) then
          return "grant \"" .. grant.path .. "\" reaches " .. alias .. ", which a mount makes another name of cap \"" ..
            cap.at_most .. "\" or of what it holds, and which the cap does not meet: a cap meets " ..
            "a grant by name; cap " .. alias .. " too, grant no path that holds or lies beneath it, or give the " ..
            "grant no letter the cap leaves out"
        end
      end
    end
  end
  for _, grant in ipairs(rules.paths(merged)) do
    local path = named(grant.path)
    local real, _ = sys.realpath(named(grant.from or grant.path))
    if real ~= nil and real ~= path then
      for _, cap in ipairs(caps) do
        local at = named(cap.at_most)
        local past = (within(at, real) and not within(at, path)) or (within(real, at) and not within(path, at))
        local more = false
        for letter in grant.letters:gmatch(".") do
          if not cap.letters:find(letter, 1, true) then more = true end
        end
        if past and more then
          return "grant \"" .. grant.path .. "\" is reached through a link, or from " .. real ..
            ", and cap \"" .. cap.at_most .. "\" holds that path but not the grant's name: a cap meets " ..
            "a grant by name; name the grant's real path"
        end
      end
    end
  end
  local shown_why = shown_source_meets_cap(grants, names, reals, caps, shown, named)
  if shown_why ~= nil then return shown_why end
  return linked_name_meets_cap(grants, names, reals, caps, mounts, made_of, unseen, named)
end

--- `p` with `connect` in place of its own: what [`Child.start`] runs a
--- merged policy as once its tailnet targets are resolved
--- ([`cosmic.sandbox.tailnet`]).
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

--- The rlimits `limits` hold a process to, by the names spawn and
--- restriction take: `nofile` its `open_files`, or 1024 -- lowered to this
--- process's own hard limit, since a default is no reason to fail -- `core`
--- 0, so no core is dumped, and `fsize` and `cpu` where it gives them.
--- `processes` is the caller's to count.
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
