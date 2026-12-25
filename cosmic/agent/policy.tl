--- @public
--- What `cosmic agent`'s tools are held to: a [`cosmic.sandbox`] policy, made
--- from the working directory and the user's flags. run's worker runs under
--- it, as this program, needing no grant of it (`cosmic docs
--- cosmic.agent.worker`); so does what Host.bash runs, with --commands.
---
---     local p = assert(Policy.of("/work", { mode = "write", network = false, grants = {} }))
---     assert(Sandbox.permits(p, "/work/a.txt", "write"))
---
--- The tools run in a sandbox (cosmic.sandbox), unless --sandbox off.
--- `cosmic agent policy` prints the one they would run under here, path by
--- path, with the same flags:
---
---     --sandbox write   the default: the working directory and the
---                       sandbox's home (below) are read, written and run
---                       in; the host's programs are read and run;
---                       nothing else is there
---     --sandbox read    the working directory and the home are read and
---                       run in alone
---     --sandbox off     no sandbox: the tools have your user's rights,
---                       and --network, --connect and --grant are refused
---     --network         snippets may reach the network (none by
---                       default): public addresses alone
---     --connect host:port   one more target, given again for each: an
---                       address written out may be loopback or private
---                       (`127.0.0.1:8123`), a name reaches public
---                       addresses alone, and a port of `*` opens every
---                       port. `cosmic agent chat` on a terminal asks
---                       the person about any other target, once for each
---     --grant path[:rwxc]   one more path, read alone unless the letters
---                       say more: w writes, x runs, c creates and removes;
---                       given again for each path
---
--- The host's programs are the system's (/usr, /bin, /lib and the
--- files a libc reads) and those of each directory on PATH, read and
--- run in. A bin or sbin brings the prefix that holds it (/usr/local,
--- /opt/homebrew, /opt/node22), where its programs find their
--- libraries, if the prefix is two levels deep or more, outside your
--- home, and does not hold the working directory; else the bin comes
--- alone (~/.local/bin). A directory that is or holds the working
--- directory or your home (/, $HOME), or lies in the agent's own data or
--- cache, is not granted, whatever PATH says. A Nix profile brings
--- /nix/store. What a program needs beside its bin in your home
--- (~/.rustup for rustup's cargo) takes a --grant. A command's PATH is
--- yours with each directory by its real name, since a link to one
--- (/opt/maven) is not there. An entry reached through a link that leads
--- out of the working directory, the home or a --grant is left out, as a
--- command may have made the link: `cosmic agent` says so when it starts.
--- Name its real path in PATH to have it. Programs may map memory to run
--- (the jit promise), as node, java and other JIT compilers do.
---
--- Snippets run under the policy: on Linux in a root of its own, where
--- what was not granted is not there, in its own pid namespace, with at
--- most 512 processes; on macOS under Seatbelt. A process holds at
--- most 4096 files open. TMPDIR is a fresh
--- temporary directory (with --commands, one in the commands' home,
--- below, where a program written to it runs), and the environment holds PATH, LANG, LC_ALL
--- and TERM alone (JAVA_HOME and the like are not passed), so no key
--- of yours reaches a command; with --network, SSL_CERT_FILE too, and
--- the file it names is read; on Linux USER
--- and LOGNAME are agent.
---
--- The commands have a home of their own, not yours, kept from one
--- session to the next ($XDG_CACHE_HOME/cosmic/agent/home,
--- or ~/.cache/cosmic/agent/home). It is their HOME, and its .cache their
--- XDG_CACHE_HOME, so what tools keep under a home outlives a command:
--- cosmic's binary, pip's and go's caches and modules, npm's, cargo's.
--- It is held to your user (0700), and read and run in alone under
--- --sandbox read. The first download needs --network; later runs find
--- it there. Every session in every directory shares the home, and
--- what one session's commands leave there another's may run, its
--- dotfiles too (a ~/.gitconfig alias, a .bashrc, an .npmrc), even
--- under --sandbox read: keep nothing secret in it, trust it no more
--- than the least trusted repository the agent writes in, and `cosmic agent
--- policy clear-home` to start clean. `cosmic agent policy` makes the home
--- where it is not there. Where there is no cache directory, HOME is the
--- sandbox's fresh /tmp on Linux, and unset on macOS.
---
--- In a checkout of cosmic under --sandbox write, the pinned release and
--- zig that your own cosmic cache holds (its bootstrap and zig
--- directories) are read there, and COSMIC_CACHE_SEED names the cache, so
--- bin/cosmic copies them into the commands' home and builds with no
--- --network.
---
--- With --commands under --sandbox write, TMPDIR is a directory in that
--- home (agent-tmp.XXXXXX/tmp), made for the session's run worker and removed
--- with it ([`cosmic.agent.worker`]), so a test or a build that writes a
--- program to its temporary directory runs it. /tmp itself runs no file.
--- As the rest of the home, it is there for the commands of the other
--- sessions live meanwhile.
---
--- A command may not sandbox what it runs again: Landlock holds it,
--- beside the root of its own on Linux, and no program under Landlock
--- makes a root. `cosmic test` says so and runs its tests unsandboxed,
--- held as the command is. Nor may a command make a unix socket.
---
--- On Linux, a command has a loopback of its own (127.0.0.1): it can
--- start a server and call it, so the tests of one run. No service of
--- the host is on it but one that --connect names by its address
--- (127.0.0.1:PORT), which the relay reaches; a program that heeds the
--- proxy variables then asks the relay for every port of 127.0.0.1, its
--- own server's too.
---
--- The repository is read alone: under --sandbox write, the working
--- directory's .git is capped to r, so no command or snippet writes a
--- hook, a filter or a core.fsmonitor that would run when you next run
--- git. So is each repository below it (a nested checkout's .git, a
--- directory laid out as a bare repository), up to 64 of them. One a
--- command makes is renamed aside once that command ends
--- ([`Policy.sweeper`]), and one made or swapped otherwise at the run's
--- end ([`Policy.release_git`]). On Linux a directory that holds a held
--- repository cannot be removed or renamed by a command (EBUSY).
--- `--uncap build` holds and renames none in ./build or below it: a
--- command may then make, change and remove repositories there, whose
--- hooks and config git run there obeys, so run no git there that you
--- would not trust the command with (nor a git status above one that is
--- a submodule). It holds for each other agent live in the same tree
--- too, until that one ends. A link a command makes to such a directory
--- from elsewhere is renamed aside. Host.git's add and commit write the
--- working directory's, served by the agent's own process. In a git
--- worktree, whose .git is a file ("gitdir: path"), the gitdir it names
--- and the common git dir that gitdir's commondir names are granted and
--- capped as .git is, so git status and diff work as in a plain
--- checkout. Each is granted only as git links them: the gitdir is
--- <common>/worktrees/<name>, and its gitdir file names this .git back;
--- anything else grants nothing, and Host.git's add, commit and push
--- refuse a repository that does not name this directory back
--- ([`Policy.foreign`]).
---
--- What git runs or reads beyond a .git is read alone too, where the
--- working directory holds it: the directory `core.hooksPath` names
--- (.githooks; .husky for husky's .husky/_), each file the config
--- includes, and what a link in a hooks directory leads to
--- (.git/hooks/pre-commit -> ../../ci/check). That is so for the
--- repository there, those below it and those above it, and for your own
--- config. `--grant .githooks:rwc` reopens one. A command that makes one
--- that was not there, or points a link on its way elsewhere, has it
--- renamed aside as a repository is. A program of the
--- tree that the config names in a command (core.fsmonitor, a filter, an
--- alias) or that a hook goes on to run (npm test) is not held, as a
--- Makefile is not: read what changed before you run git.
---
--- Where there is no .git, an empty one is made, so the same cap holds the
--- name: a snippet cannot make one with a config or a hook of its own.
--- (git ignores an empty .git; a `git init` of your own finds it there; one
--- run by a command under --sandbox write is refused, as any write of .git
--- is.) The run removes it at its end, where it is still empty and no
--- other run in the directory still holds it, and so does `cosmic agent
--- policy`; a .git that was there before is never removed. Where the
--- directory cannot be written, none is made.
---
--- The program that runs the agent is read and run: where the working
--- directory holds it (./bin/cosmic), what holds it there (./bin) is
--- capped to rx, so a snippet cannot change what the next run runs. In a
--- checkout of cosmic (bin/cosmic-bootstrap is there) the launcher is
--- held too: ./bin and the file that names what the next run starts; and
--- so are the release pin and file list bin/cosmic-bootstrap reads
--- (ci/cosmic-driver.pin, ci/bootstrap-files.txt), and the sources the
--- tool rebuilds itself from (build, cmd, core, cosmic, lang, patch,
--- vendor and build.zig), read and run alone, since the next
--- [`bin/cosmic`] compiles them and runs them outside the sandbox. The rest
--- of the tree (doc, test, ci, eval) is as writable as ever. `--grant cosmic:rwc` (any w or c) reopens one source, and
--- `--grant .:rwxc` all of them, for an agent working on cosmic itself;
--- a grant beneath a source (cosmic/agent) is refused. The launcher
--- stays held either way.
---
--- A command's process group ends when it ends, times out, or the turn
--- is stopped; on Linux, so does what it started outside the group,
--- and in a root of its own nothing outlives it.

local Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local PlantedLink = require("internal.cosmic.planted_link")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")

local record Policy
  --- What the user asked for.
  record Config
    --- "write" (the default): the working directory read and written;
    --- "read": read alone; "off": no sandbox.
    mode: string
    --- Whether snippets may reach the network: every name, by the grant `*:*`.
    network: boolean
    --- More `connect` targets, `host:port` ([`Sandbox.Policy`]): an
    --- address written out here, loopback or private too, may be reached,
    --- as `--connect 127.0.0.1:8123` lets a local server be; a name
    --- reaches public addresses alone.
    connect?: {string}
    --- Whether a person is asked about each target that nothing above grants
    --- ([`cosmic.child`]'s `ask_connect`): the tools are then given
    --- `cert_file`, as with `network`.
    asks?: boolean
    --- More paths, each with its letters of "rwxc", relative to the working
    --- directory or absolute. Each is granted by its real path, and refused
    --- where it is reached through a link a snippet of an earlier run may
    --- have planted: one beneath the working directory, the kept home or
    --- another of these that leads out of it.
    grants: {Sandbox.Path}
    --- On macOS, the mark that finds the processes of the run's commands
    --- at its end ([`Sandbox.mark`]).
    mark?: string
    --- Directories below the working directory, there or not yet, each
    --- absolute or relative to it: a repository at one or below it is not
    --- held read-only, in mode write, so a command may make and change
    --- one. Not the working directory itself, whose .git stays held.
    uncapped?: {string}
    --- A home of the sandbox's own, kept from one session to the next:
    --- the commands' HOME, its .cache their XDG_CACHE_HOME, so a tool's
    --- downloads and builds (cosmic's, pip's, go's, npm's) outlive a
    --- command. Read, written and run in (read and run in alone in mode
    --- read); made where it is not there, and held to its owner (0700).
    --- Nil for none: then HOME is the sandbox's fresh /tmp on Linux.
    home?: string
    --- The user's own cosmic cache directory (~/.cache/cosmic). In a
    --- checkout of cosmic in mode write, with a `home`, its `bootstrap`
    --- and `zig` directories are read alone and the commands' environment
    --- names it as COSMIC_CACHE_SEED, so bin/cosmic copies the pinned
    --- release and zig from there rather than download them. Nothing else
    --- in it is granted.
    seed?: string
    --- The PATH the commands are given: each absolute directory of it is
    --- read and run in, so the host's programs run where they were put
    --- (/usr/local, /opt/homebrew, a Nix profile), not only the system's.
    path?: string
    --- The user's own home, of which only PATH's own directories are
    --- granted, not what holds them.
    user_home?: string
    --- Directories no PATH entry and no grant may reach, and the working
    --- directory may not hold: the agent's data and cache, and its MCP
    --- config's.
    kept_out?: {string}
    --- The user's $SSL_CERT_FILE: with `network`, the tools read it and
    --- are given it, so a request through a proxy that signs with its
    --- own root (as a company's does) is trusted as the user's are. It
    --- must be a file, outside `kept_out`; one not there is not given, nor
    --- one reached through a link that leads out of the working directory,
    --- the home or a grant, as with an entry of `path`.
    cert_file?: string
    --- The program that runs the agent (Proc.executable). Where a
    --- writable grant holds it, the entry beneath that grant which holds
    --- it is capped to rx, so a snippet cannot patch what the next run
    --- runs; where no grant holds it, it is granted rx, so the commands
    --- can run `cosmic` by its path. In a checkout of cosmic, what starts
    --- it is held too, whatever this is: the launcher and the sources the
    --- tool rebuilds itself from (see the module's notes).
    executable?: string
  end

  --- What the agent's own process needs beside what it starts, for
  --- [`Policy.session`].
  record Session
    --- The working directory: the agent writes its repository, which the
    --- tools only read, for Host.git's add and commit.
    work: string
    --- Directories it keeps in, read, written and made in: its sessions
    --- database's and its cache's. Each must be there.
    keeps: {string}
    --- Files it reads: the instructions files over the working directory,
    --- the MCP config, the identity token's file, the certificates.
    reads: {string}
    --- What it reaches: the API's host and port, and the MCP servers'
    --- at a url.
    connect: {string}
    --- The variables passed on to it, by name.
    env: {string}
    --- More variables set for it, beside `COSMIC_AGENT_HELD`.
    set_env?: {string: string}
    --- What each MCP server it starts over stdio is held to.
    servers: {Sandbox.Policy}
  end

  --- What git takes for a repository's own below a directory
  --- ([`Policy.git_dirs`]).
  record Repositories
    --- Each `.git`, and the `HEAD` of each bare layout, relative to the directory, sorted.
    found: {string}
    --- What each of `found` is, by its path: its kind, device and inode
    --- (a link's target too) for a `.git`; for a `HEAD`, which of the
    --- names git reads of a bare repository are beside it; and for each,
    --- what is at the gitdir and common dir it names. Two that differ are
    --- not the same repository.
    identity: {string: string}
    --- The directories below it this process could not list, sorted.
    unlisted: {string}
    --- Each link below it to a directory outside it, sorted: git run
    --- through one finds whatever repository is there.
    out: {string}
    --- Each link below it to a directory inside it, by its path, and the
    --- real name it leads to, or "" where it leads nowhere.
    within: {string: string}
  end

  --- What git took for a repository's own below a working directory as the
  --- first run there still live began, before its commands ran. It is kept
  --- in a file, so a later run holds to it too ([`Policy.hold_git`]).
  record Snapshot
    --- What tells it from another of the same directory: `list` is named by it.
    id: string
    --- The file beside it that runs add to while it lasts: directories in
    --- which a command may make repositories, and those that a later run
    --- took over ([`Policy.hold_git`]).
    list: string
    --- The working directory, by its real name.
    root: string
    --- Its kind, device and inode.
    root_identity: string
    --- The kind, device and inode of its own `.git`.
    own: string
    --- What git took for a repository's own below `root`
    --- ([`Policy.git_dirs`]): each one's identity, by its path.
    git_dirs: {string: string}
    --- The directories below `root` this process could not list.
    closed: {string: boolean}
    --- What git ran or read by a name a command could make or point
    --- elsewhere, and where each led: "" for nowhere.
    names: {string: string}
  end

  --- The empty `.git` a run holds in a working directory that had none
  --- ([`Policy.hold_git`]), until [`Policy.release_git`].
  record Held
    --- The descriptor of the lock that runs in one directory share
    --- while each lasts.
    lock: integer
    --- The `.git` held, by its real name.
    path: string
    --- The file that says a run made that `.git`, beside the lock.
    marker: string
    --- What was there when the first run here still live began.
    before: Snapshot
    --- What was found as the run began of a run that ended without letting
    --- go (killed, or out of memory) ([`Policy.hold_git`]): a line for
    --- each repository made or changed since it began, and for each
    --- directory made unlisted; and of a run still live, what its commands
    --- made so far.
    left: {string}
  end
end

--- The modes, as --sandbox names them.
local MODES <const>: {string: boolean} = { write = true, read = true, off = true }
--- The most processes and threads one snippet's worker may run at once.
local PROCESSES <const> = 512
--- The most descriptors each may hold open, where this process holds as many: a policy that says nothing is given
--- 1024, which a cold zig build, cosmic's own among them, runs past.
local OPEN_FILES <const> = 4096

-- What most programs read beyond the system profile, where the host has it.
local READS <const>: {string} = { "/etc/ssl", "/etc/ca-certificates", "/etc/pki", "/etc/resolv.conf", "/etc/hosts",
  "/etc/gitconfig", "/usr/share/zoneinfo" }

local darwin <const> = Sandbox.on_macos

--- What a checkout's launcher is, beneath its root: its `bin`, the file naming what to run, and what
--- bin/cosmic-bootstrap reads: the pin of the release it downloads and runs, and the list of files that
--- release may run.
local LAUNCHER <const>: {string} = { "bin", "internal/build/paths.tl", "ci/cosmic-driver.pin", "ci/bootstrap-files.txt" }
--- What of a cosmic cache directory bin/cosmic copies where COSMIC_CACHE_SEED names one: the pinned releases
--- (bin/cosmic-bootstrap) and the pinned zigs (internal/build/zig_fetch.tl).
local SEEDS <const>: {string} = { "bootstrap", "zig" }
--- What a checkout's tool rebuilds itself from, beneath its root: every
--- directory that holds the tree's modules, mains, C or vendored code,
--- and the build's own files. The rest is not what the next [`bin/cosmic`]
--- runs: ci/ is not carried by the tool (its launcher files are held
--- apart, [`LAUNCHER`]), and the modules of test/ and eval/, which a
--- rebuild compiles but nothing it carries requires, run when a person
--- runs them, as any project's tests do.
local SOURCES <const>: {string} = { "internal", "build.zig", "build.zig.zon", "cmd", "core", "cosmic", "lang", "patch",
  "vendor" }

--- Whether a file is at `path`; false where nothing is, or it cannot be looked at.
local function is_file(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists and not status.is_dir
end

--- Whether a directory is at `path`; false where nothing is, or it cannot be looked at.
local function is_dir(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.is_dir
end

--- The names git reads of a bare repository, beside its `HEAD`.
local BARE <const>: {string} = { "HEAD", "commondir", "config", "config.worktree", "hooks", "info", "objects",
  "refs" }

--- `path`'s kind, device and inode, as lstat reads it; "gone" where it cannot.
local function identity_of(path: string): string
  local st, _ = sys.lstat(path)
  if st == nil then return "gone" end
  return st.kind .. " " .. tostring(st.dev) .. ":" .. tostring(st.ino)
end

--- The first line of `text`, its surrounding space trimmed.
local function first_line(text: string): string
  local line = text:match("^[^\r\n]*") or ""
  return line:match("^%s*(.-)%s*$") or ""
end

--- The most of a `.git` file or a `commondir` read: git takes no `.git`
--- file past it, and reads a `commondir` whole, so one past it refuses
--- the run.
local MOST_GIT_FILE <const> = 1024 * 1024

--- The text git takes of the file at `path`, as it reads a `.git` file or
--- a `commondir`: links followed, up to a NUL, the line ends at its end
--- dropped (git keeps any other space). Nil where no regular file is
--- there (a FIFO or a device is not opened). The second result is false
--- where it holds more than [`MOST_GIT_FILE`].
local function git_file_text(path: string): string?, boolean
  local real, _ = sys.realpath(path)
  if real == nil then return nil, true end
  local st, _ = sys.lstat(real)
  if st == nil or st.kind ~= "file" then return nil, true end
  local fd, _ = sys.open(real, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOFOLLOW)
  if fd == nil then return nil, true end
  local opened, _ = sys.fstat(fd)
  local parts: mut {string} = {}
  local size = 0
  local file = opened ~= nil and opened.kind == "file"
  while file and size <= MOST_GIT_FILE do
    local chunk, _ = sys.read(fd, 65536)
    if chunk == nil or #chunk == 0 then break end
    parts[#parts + 1] = chunk
    size = size + #chunk
  end
  local _, _ = sys.close(fd)
  if not file then return nil, true end
  if size > MOST_GIT_FILE then return nil, false end
  local text = table.concat(parts)
  local nul = text:find("\0", 1, true)
  local last = if nul ~= nil then nul - 1 else #text end
  -- From the end, byte by byte: a pattern anchored at the end tries each line end afresh.
  while last > 0 do
    local byte = text:byte(last)
    if byte ~= 10 and byte ~= 13 then break end
    last = last - 1
  end
  return text:sub(1, last), true
end

--- The path `named`, read from the file `file`, names, as git takes it:
--- a relative one is relative to the directory `file` is named in, not
--- where a link to it leads; runs of "/" are one. Nil where it names none.
local function named_in(file: string, named: string): string?
  if named == "" then return nil end
  local path = if named:sub(1, 1) == "/" then named else Fs.dirname(file) .. "/" .. named end
  return (path:gsub("//+", "/"))
end

--- What git reads a repository's config and hooks from past `path`, a
--- `.git` or a bare layout's directory (absolute).
local record Linked
  --- The gitdir a `.git` file names ("gitdir: path"), and the common git
  --- dir the `commondir` in `path`, or in that gitdir, names: each as
  --- named, absolute, whether it is there or not.
  dirs: {string}
  --- The `commondir` read, where it is a link: git reads what it leads to.
  commondir: string?
  --- A file or a name this process could not read as git does (past
  --- [`MOST_GIT_FILE`], a name too long to resolve), or "".
  unread: string
end

--- The real name of `path`: nil where nothing is there; nil and false
--- where it cannot be resolved for another reason (a name too long).
local function resolved(path: string): string?, boolean
  local real, _, errno = sys.realpath(path)
  if real ~= nil then return real, true end
  return nil, errno == sys.ENOENT or errno == sys.ENOTDIR
end

--- What git reads past `path` ([`Linked`]).
local function linked_of(path: string): Linked
  local dirs: mut {string} = {}
  local dir = path
  if not is_dir(path) then
    -- git takes no .git file past MOST_GIT_FILE.
    local text, _ = git_file_text(path)
    local gitdir = if text ~= nil and text:sub(1, 8) == "gitdir: " then named_in(path, text:sub(9)) else nil end
    if gitdir == nil then return { dirs = dirs, commondir = nil, unread = "" } end
    dirs[#dirs + 1] = gitdir
    dir = gitdir
  end
  local file = dir .. "/commondir"
  local text, whole = git_file_text(file)
  if not whole then return { dirs = dirs, commondir = nil, unread = file } end
  local common = if text ~= nil then named_in(file, text) else nil end
  if common ~= nil then dirs[#dirs + 1] = common end
  local link, _ = sys.readlink(file)
  local unread = ""
  for _, named in ipairs(dirs) do
    local _, ok = resolved(named)
    if not ok then unread = named end
  end
  return { dirs = dirs, commondir = if link ~= nil then file else nil end, unread = unread }
end

--- Whether a name is at `path`, a link that leads nowhere too.
local function named_there(path: string): boolean
  local st, _ = sys.lstat(path)
  return st ~= nil
end

--- Whether git takes the directory `dir` for a git directory or a common
--- one: a HEAD in it, or objects and refs. A name counts whatever it is
--- (a link that leads nowhere yet), as a command could make it lead.
local function takes(dir: string): boolean
  return named_there(dir .. "/HEAD") or (named_there(dir .. "/objects") and named_there(dir .. "/refs"))
end

--- What git would find at the directory `dir`, which a `.git` file or a
--- `commondir` names: which one is there, if any, and which of the names
--- git reads of a repository it holds, and where each that is a link
--- leads. One made there, put in its place or added to is not the same.
local function linked_identity(dir: string): string
  local real, _ = sys.realpath(dir)
  if real == nil or not is_dir(real) then return "none " .. dir end
  local present: mut {string} = { real, identity_of(real) }
  for _, name in ipairs(BARE) do
    local st, _ = sys.lstat(real .. "/" .. name)
    if st ~= nil then
      local leads, _ = sys.realpath(real .. "/" .. name)
      present[#present + 1] = name .. (if st.kind == "link" then "->" .. tostring(leads) else "" end)
    end
  end
  return table.concat(present, " ")
end

--- The identities ([`linked_identity`]) of the directories git reads past
--- `path` ([`linked_of`]), each after " | ", and where a `commondir` is a
--- link, what it leads to.
local function linked_identities(path: string): string
  local linked = linked_of(path)
  local out: mut {string} = {}
  for _, dir in ipairs(linked.dirs) do
    out[#out + 1] = " | " .. linked_identity(dir)
  end
  if linked.commondir ~= nil then
    local real, _ = sys.realpath(linked.commondir)
    out[#out + 1] = " | commondir " .. tostring(real) .. " " .. (if real ~= nil then identity_of(real) else "" end)
  end
  if linked.unread ~= "" then out[#out + 1] = " | unread " .. linked.unread end
  return table.concat(out)
end

--- What [`Policy.of`] caps of what git reads past `path` ([`linked_of`]),
--- each by its real name, added to `caps`: each directory named that is
--- there and that git takes ([`takes`]), and a `commondir` link's target.
--- A directory that holds the working directory `root` is not capped
--- whole, which would hold every write of the run: the names git reads
--- of it ([`BARE`]) are, each that is there; one a command adds there
--- changes the identity ([`linked_identity`]). Returns the directories
--- named that are not there, or that git does not take yet, and what
--- could not be read ([`Linked`] `unread`).
local function linked_caps(path: string, root: string, caps: mut {string}): {string}, string
  local linked = linked_of(path)
  local unheld: mut {string} = {}
  for _, dir in ipairs(linked.dirs) do
    local real, _ = sys.realpath(dir)
    if real ~= nil and is_dir(real) and takes(real) then
      if not Fs.within(root, real) then
        caps[#caps + 1] = real
      else
        for _, name in ipairs(BARE) do
          local at = real .. "/" .. name
          local there, _ = sys.realpath(at)
          if there ~= nil and not Fs.within(root, there) then caps[#caps + 1] = there end
        end
      end
    else
      unheld[#unheld + 1] = dir
    end
  end
  if linked.commondir ~= nil then
    local real, _ = sys.realpath(linked.commondir)
    if real ~= nil then caps[#caps + 1] = real end
  end
  return unheld, linked.unread
end

--- What git takes for a repository's own below `root`, root included,
--- as paths relative to it, sorted: each `.git` there (a directory, a
--- file or a link) but root's own, and the `HEAD` of each directory git
--- would take for a bare repository, which it does where it finds no
--- `.git` first: a file or link HEAD beside `commondir` (which names
--- where objects, refs and config are), or beside `objects` and `refs`
--- of any kind (git asks only that it may search them). Names are
--- matched whatever their case, as macOS opens them. git run there
--- obeys its config and runs its hooks. A `.git` is not walked into, nor
--- is a link: one that leads to a directory outside `root`, where git
--- run through it finds whatever is there, is named apart, as is a
--- directory this process cannot list ("." for root). Given `kept`, a
--- directory of this user's own that it cannot list, and that `kept`
--- does not name, is opened to it (u+rx) and walked. Given `from`, a
--- directory relative to `root`, only what lies there is looked at, its
--- own `.git` included, and the repository of each directory between the
--- two, in which git run at `from` finds itself.
function Policy.git_dirs(root: string, kept?: {string: boolean}, from?: string): Policy.Repositories
  local found: mut {string} = {}
  local identity: mut {string: string} = {}
  local closed: mut {string} = {}
  local out: mut {string} = {}
  -- Depth first, by an explicit stack: relative paths, "." for root.
  local stack: mut {string} = { from or "." }
  local within: mut {string: string} = {}
  -- The directories on the way to `from`: not walked into.
  local between: mut {string: boolean} = {}
  local up = if from ~= nil then Fs.dirname(from) else "." end
  while up ~= "." and up ~= "" do
    between[up] = true
    stack[#stack + 1] = up
    up = Fs.dirname(up)
  end
  while #stack > 0 do
    local rel = assert(table.remove(stack))
    local at = if rel == "." then root else root .. "/" .. rel end
    local entries, _ = sys.readdir(at)
    if entries == nil and kept ~= nil and kept[rel] == nil then
      local st, _ = sys.lstat(at)
      if st ~= nil and st.kind == "dir" and st.uid == sys.geteuid() then
        local _, _ = sys.chmod(at, (st.mode & 0xfff) | 0x140)
        entries, _ = sys.readdir(at)
      end
    end
    if entries == nil then
      closed[#closed + 1] = rel
    else
      local function below(name: string): string
        return if rel == "." then name else rel .. "/" .. name end
      end
      local heads: mut {string} = {}
      -- The names of each lower case, as a case-blind file system opens them; where case tells names apart there may
      -- be several.
      local folded: mut {string: mut {string}} = {}
      for name, kind in pairs(entries) do
        local low = name:lower()
        local spelled: mut {string} = folded[low] or {}
        spelled[#spelled + 1] = name
        folded[low] = spelled
        if low == ".git" then
          if rel ~= "." then
            local path = below(name)
            found[#found + 1] = path
            local id = identity_of(at .. "/" .. name)
            if kind == "link" then
              local target, _ = sys.readlink(at .. "/" .. name)
              id = id .. " -> " .. tostring(target)
            end
            -- And what it names: a gitdir, a common dir, made or changed.
            identity[path] = id .. linked_identities(at .. "/" .. name)
          end
        elseif between[rel] == true then
          -- What else lies beside the way is not git's to find from below.
        elseif kind == "dir" then
          stack[#stack + 1] = below(name)
        elseif kind == "link" then
          local real, _ = sys.realpath(at .. "/" .. name)
          local path = below(name)
          if real ~= nil and is_dir(real) and not Fs.within(real, root) then
            out[#out + 1] = path
            identity[path] = identity_of(at .. "/" .. name) .. " -> " .. real
          elseif real == nil or is_dir(real) then
            within[path] = real or ""
            -- By what it says: where that leads in turn, a command may change where it may make repositories.
            local says, _ = sys.readlink(at .. "/" .. name)
            identity[path] = identity_of(at .. "/" .. name) .. " -> " .. tostring(says)
          end
        end
      end
      local function there(low: string): boolean
        return folded[low] ~= nil
      end
      if there("commondir") or (there("objects") and there("refs")) then
        for _, name in ipairs(folded["head"] or {}) do
          if entries[name] == "file" or entries[name] == "link" then heads[#heads + 1] = name end
        end
      end
      for _, head in ipairs(heads) do
        local path = below(head)
        found[#found + 1] = path
        -- The directory itself, so one put in its place is not the same;
        -- and the names beside HEAD, so one added (a commondir) is not.
        local present: mut {string} = { identity_of(at) }
        for _, name in ipairs(BARE) do
          if there(name:lower()) then present[#present + 1] = name end
        end
        identity[path] = table.concat(present, " ") .. linked_identities(at)
      end
    end
  end
  table.sort(found)
  table.sort(closed)
  table.sort(out)
  return { found = found, identity = identity, unlisted = closed, out = out, within = within }
end

--- `path`, absolute and through its links, as far as it is there: the longest leading part that is there, resolved,
--- and the rest after it as written (with no "." or "..").
local function reached(path: string): string
  local rest: mut {string} = {}
  local at = path
  for _ = 1, 64 do
    local real, _ = Fs.absolute(at)
    if real ~= nil then
      for i = #rest, 1, -1 do
        real = real .. "/" .. rest[i]!
      end
      return real
    end
    local base = Fs.basename(at)
    if base == ".." or Fs.dirname(at) == at then break end
    if base ~= "." and base ~= "" then rest[#rest + 1] = base end
    at = Fs.dirname(at)
  end
  return path
end

--- How the kernel follows a path ([`walk`]).
local record Walk
  --- What it leads to, by its real name, or "" for nowhere.
  real: string
  --- Each name looked up on the way, the last included, in a directory given by its real name.
  names: {string}
  --- Each of `names` that is a link, and by name what each says.
  links: {string}
  targets: {string: string}
end

--- Follows `path` (absolute) as the kernel does; past where it leads nowhere, the names it would look up as written.
local function walk(path: string): Walk
  local rest: mut {string} = {}
  local function push(text: string)
    local parts: mut {string} = {}
    for part in text:gmatch("[^/]+") do
      parts[#parts + 1] = part
    end
    for i = #parts, 1, -1 do
      local part = parts[i]!
      rest[#rest + 1] = part
    end
  end
  push(path)
  local names: mut {string} = {}
  local links: mut {string} = {}
  local targets: mut {string: string} = {}
  local at, there = "/", true
  while #rest > 0 do
    local part = assert(table.remove(rest))
    if part == ".." then
      at = Fs.dirname(at)
    elseif part ~= "." then
      local name = (if at == "/" then "" else at end) .. "/" .. part
      local target, _ = sys.readlink(name)
      if target == nil then
        -- By its own spelling, where a file system that folds case (macOS's) opens it by another.
        local spelled, _ = sys.realpath(name)
        at = spelled or name
        names[#names + 1] = at
        there = there and named_there(name)
      else
        names[#names + 1] = name
        links[#links + 1] = name
        targets[name] = target
        -- The kernel follows no more: the name leads nowhere.
        if #links > 40 then
          return { real = "", names = names, links = links, targets = targets }
        end
        if target:sub(1, 1) == "/" then at = "/" end
        push(target)
      end
    end
  end
  return { real = if there then at else "" end, names = names, links = links, targets = targets }
end

--- The directories `given` ([`Policy.Config`] `uncapped`) of the working directory `root` by their real names; nil
--- and why for one that is not below it.
local function uncapped_in(root: string, given: {string}?): ({string}) | (nil, Failure)
  local out: mut {string} = {}
  for _, dir in ipairs(given or {}) do
    local at = reached(if dir:sub(1, 1) == "/" then dir else root .. "/" .. dir end)
    -- Through a link of the tree it would open what the person did not name.
    for _, link in ipairs(walk(if dir:sub(1, 1) == "/" then dir else root .. "/" .. dir end).links) do
      if link ~= root and Fs.within(link, root) then
        return nil, Failure.new("--uncap " .. dir .. " goes through the link " .. link .. "; name the directory it leads to")
      end
    end
    if at == root or not Fs.within(at, root) or ("/" .. at .. "/"):find("/../", 1, true) ~= nil then
      return nil, Failure.new("--uncap " .. dir .. " names no directory below the working directory " .. root ..
          "; it lets commands change the repositories in one, and the working directory's own .git stays read-only")
    end
    out[#out + 1] = at
  end
  return out
end

--- Whether `path` lies in one of `dirs`.
local function in_any(path: string, dirs: {string}): boolean
  for _, dir in ipairs(dirs) do
    if Fs.within(path, dir) then return true end
  end
  return false
end

--- The option that stops the hold of the repositories in the directory `dir`, as a message names it: its path only
--- where a shell reads that as one plain word, since a checkout chose the name and a person may paste it.
local function uncap_of(dir: string): string
  return "--uncap " .. (if dir:find("^/[%w%._/@+-]*$") ~= nil then dir else "<its directory>" end)
end

--- The directories under `dir` (a repository's `modules`) that hold a HEAD, each a submodule's own repository, by
--- their path in it; none is looked into. A submodule's name may hold a "/".
local function modules_in(dir: string): {string}
  local out: mut {string} = {}
  local stack: mut {string} = { "" }
  while #stack > 0 do
    local rel = assert(table.remove(stack))
    local entries, _ = sys.readdir(dir .. "/" .. rel)
    if rel ~= "" and entries ~= nil and entries["HEAD"] ~= nil then
      out[#out + 1] = rel
    else
      for name, kind in pairs(entries or {}) do
        if kind == "dir" then
          local below = if rel == "" then name else rel .. "/" .. name end
          stack[#stack + 1] = below
        end
      end
    end
  end
  table.sort(out)
  return out
end

--- What git runs or reads beyond the `.git` directories themselves, by the
--- names it finds each by (absolute), where a command that writes `root`
--- could make it or change where it leads: the hooks directories and config
--- files that the user's config names, and those of the repository at
--- `root`, each of `nested` below it ([`Policy.git_dirs`]), each above it,
--- and the linked worktrees and submodules of each; and each link in a hooks
--- directory. Nil and why where a config cannot be read ([`Git.config_paths`]).
local function git_names(root: string, nested: {string}): ({string}) | (nil, Failure)
  -- The repositories' own directories, by their real names: what lies in one is held with it.
  local held: mut {string} = {}
  local holding: mut {string: boolean} = {}
  local asked: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local function add(path: string)
    if seen[path] == nil then
      seen[path] = true
      asked[#asked + 1] = path
    end
  end
  local user, user_why = Git.config_paths()
  if user == nil then return nil, user_why end
  for _, file in ipairs(user.files) do
    if file:sub(1, 1) == "/" then add(file) end
  end
  local read: mut {string: boolean} = {}
  -- The common directories whose linked worktrees were read.
  local listed: mut {string: boolean} = {}
  local function hold(dir: string)
    if holding[dir] == nil then held[#held + 1] = dir end
    holding[dir] = true
  end
  --- Adds what the repository of `dirs` names: its own directory, then the common one where it is another. `top` is
  --- where its worktree is, but for a `core.worktree`. `linked` is whether the repository it is a worktree of named it,
  --- and names the others.
  local function repository(named_dirs: {string}, top: string, linked?: boolean): (true) | (nil, Failure)
    local dirs: mut {string} = {}
    for _, dir in ipairs(named_dirs) do
      dirs[#dirs + 1] = reached(dir)
    end
    local own = dirs[1]
    -- Read again for another worktree: one that was moved is not where its repository says it is.
    if own == nil or read[own .. "\0" .. top] == true then return true end
    read[own .. "\0" .. top] = true
    local files: mut {string} = {}
    for _, dir in ipairs(dirs) do
      hold(dir)
      files[#files + 1] = dir .. "/config"
      files[#files + 1] = dir .. "/config.worktree"
    end
    local config, why = Git.config_paths(files)
    if config == nil then return nil, why end
    for _, file in ipairs(config.files) do
      add(file)
    end
    local tops: mut {string} = { top }
    local hooks: mut {string} = {}
    for _, dir in ipairs(dirs) do
      hooks[#hooks + 1] = dir .. "/hooks"
      for _, named in ipairs(config.worktrees) do
        tops[#tops + 1] = if named:sub(1, 1) == "/" then named else dir .. "/" .. named end
      end
    end
    for _, list in ipairs({ config.hooks, user.hooks }) do
      for _, named in ipairs(list) do
        for _, from in ipairs(tops) do
          local dir = if named:sub(1, 1) == "/" then named else from .. "/" .. named end
          hooks[#hooks + 1] = dir
          -- husky's hooks in .husky/_ run the file of their name in .husky.
          local up = Fs.dirname(dir)
          if Fs.basename(dir) == "_" and reached(up) ~= root then hooks[#hooks + 1] = up end
        end
      end
    end
    for _, dir in ipairs(hooks) do
      add(dir)
      -- One not there, or not to be listed, holds no link this process can follow.
      local entries, _ = sys.readdir(dir)
      for name, kind in pairs(entries or {}) do
        if kind == "link" then add(dir .. "/" .. name) end
      end
    end
    local common = dirs[#dirs]!
    local trees: {string: string}? = nil
    if linked ~= true and listed[common] == nil then
      listed[common] = true
      local entries, _ = sys.readdir(common .. "/worktrees")
      trees = entries
    end
    for name, _ in pairs(trees or {}) do
      local dir = common .. "/worktrees/" .. name
      local back, _ = git_file_text(dir .. "/gitdir")
      local at = if back ~= nil then named_in(dir .. "/gitdir", back) else nil end
      local ok, trouble = repository({ dir, common }, if at ~= nil then Fs.dirname(at) else dir end, true)
      if ok == nil then return nil, trouble end
    end
    for i, dir in ipairs(dirs) do
      -- The main worktree of a linked one's common directory holds it.
      local above = if i > 1 then Fs.dirname(dir) else top end
      local none: {string} = {}
      for _, name in ipairs(if i > 1 and linked == true then none else modules_in(dir .. "/modules") end) do
        -- A submodule not checked out has no core.worktree; its name is its path unless it was moved.
        local ok, trouble = repository({ dir .. "/modules/" .. name }, above .. "/" .. name)
        if ok == nil then return nil, trouble end
      end
    end
    return true
  end
  --- The directories of the repository at `path`, a `.git` or a bare layout's directory.
  local function dirs_of(path: string): {string}
    local dirs: mut {string} = {}
    if is_dir(path) then dirs[1] = path end
    for _, dir in ipairs(linked_of(path).dirs) do
      dirs[#dirs + 1] = dir
    end
    return dirs
  end
  local at = root
  while true do
    local path = (if at == "/" then "" else at end) .. "/.git"
    hold(path)
    local ok, why = repository(dirs_of(path), at)
    if ok == nil then return nil, why end
    if at == "/" then break end
    at = Fs.dirname(at)
  end
  for _, path in ipairs(nested) do
    local top = Fs.dirname(root .. "/" .. path)
    local own = if Fs.basename(path):lower() == ".git" then root .. "/" .. path else top end
    hold(own)
    local ok, why = repository(dirs_of(own), top)
    if ok == nil then return nil, why end
  end
  --- Whether a command could change where `path` leads, or what is there.
  local function open_to_commands(path: string): boolean
    local way = walk(path)
    if way.real == root then return true end
    for _, name in ipairs(way.names) do
      if name ~= root and Fs.within(name, root) then
        local kept = false
        for _, dir in ipairs(held) do
          -- One that holds the working directory is not held whole ([`linked_caps`]).
          if Fs.within(name, dir) and not Fs.within(root, dir) then
            kept = true
            break
          end
        end
        if not kept then return true end
      end
    end
    return false
  end
  local out: mut {string} = {}
  for _, path in ipairs(asked) do
    if open_to_commands(path) then out[#out + 1] = path end
  end
  table.sort(out)
  return out
end

--- Where the name `path` ([`git_names`]) leads, as a snapshot keeps it: its
--- real name, "" for nowhere, then each link on its way and what that says,
--- apart by NULs. For the working directory's own `.git`, where each
--- directory it names ([`Linked`]) leads.
local function leads_of(root: string, path: string): string
  if path ~= root .. "/.git" then
    local way = walk(path)
    local parts: mut {string} = { way.real }
    for _, link in ipairs(way.links) do
      parts[#parts + 1] = link
      parts[#parts + 1] = way.targets[link]!
    end
    return table.concat(parts, "\0")
  end
  local linked = linked_of(path)
  local leads: mut {string} = {}
  for _, dir in ipairs(linked.dirs) do
    leads[#leads + 1] = resolved(dir) or ""
  end
  local commondir = linked.commondir
  if commondir ~= nil then leads[#leads + 1] = resolved(commondir) or "" end
  return table.concat(leads, "\0")
end

--- What to rename so that the name `path` no longer leads to what a
--- command made or changed, where it led as `before` says ([`leads_of`]):
--- the first link on its way that was not there or said something else, or
--- where each is as it was, what it leads to. Never through a link a command
--- made, since that may lead to what the command could not write itself. Nil
--- where it leads nowhere or as before, or where the change is outside
--- `root`, which no command made.
local function changed_at(root: string, path: string, before: string): string?
  if path == root .. "/.git" then
    if not named_there(path) then return nil end
    return if leads_of(root, path) ~= before then path else nil end
  end
  local way = walk(path)
  if way.real == "" then return nil end
  local parts: mut {string} = {}
  for part in (before .. "\0"):gmatch("([^\0]*)\0") do
    parts[#parts + 1] = part
  end
  if parts[1] == way.real then return nil end
  local was: mut {string: string} = {}
  for i = 2, #parts - 1, 2 do
    was[parts[i]!] = parts[i + 1]!
  end
  for _, link in ipairs(way.links) do
    if was[link] ~= way.targets[link] then
      return if link ~= root and Fs.within(link, root) then link else nil end
    end
  end
  return if way.real ~= root and Fs.within(way.real, root) then way.real else nil end
end

--- The most repositories below the working directory a policy caps:
--- each is a few caps (with what it names, a cap for each name git reads
--- of one that holds the working directory), and a start holds a bounded
--- number.
local MOST_NESTED <const> = 64

--- The refusals a sandbox's read-only hold gives a write: a read-only mount (Linux's own root), Landlock's and
--- Seatbelt's refusals.
local REFUSALS <const>: {string: boolean} = { EROFS = true, EACCES = true, EPERM = true }

--- Why a snippet's write of `path` failed with `why`, where the policy [`Policy.of`] made in --sandbox write for the
--- working directory `root` holds that path read-only (a hook or a config file its repository names, a checkout's
--- launcher, or a source the tool rebuilds itself from): which name holds it, why, and the `--grant` that reopens it,
--- where one does. nil where the failure is not a refusal (EROFS, EACCES or EPERM), or nothing told here holds the
--- path. `held` is what the sandbox holds read-only, each cap's `at_most` ([`Sandbox.caps`]): where given, a name is
--- told as held only where one of those holds it, so a source a --grant reopened is not. Where nil, every name is told
--- as held.
function Policy.held_why(root: string, path: string, why: Failure, held?: {string}): string?
  if why.errno == 0 or REFUSALS[sys.errno_name(why.errno) or ""] == nil then return nil end
  local real_root, _ = Fs.absolute(root)
  if real_root == nil then return nil end
  local at = reached(if path:sub(1, 1) == "/" then path else real_root .. "/" .. path end)
  -- Whether the sandbox holds `name` read-only: a cap at it or above it.
  local function holds(name: string): boolean
    if held == nil then return true end
    for _, cap in ipairs(held) do
      if Fs.within(real_root .. "/" .. name, reached(cap)) then return true end
    end
    return false
  end
  local names, _ = git_names(real_root, {})
  for _, named in ipairs(names or {}) do
    local real = walk(named).real
    if real ~= real_root and Fs.within(real, real_root) and Fs.within(at, real) then
      local name = real:sub(#real_root + 2)
      if name ~= "" and holds(name) then
        return name .. " is read-only to snippets, since git runs or reads it outside the sandbox (a hook, or a " ..
          "file its config includes); the person reopens it by running the agent with --grant " .. name .. ":rwc"
      end
    end
  end
  -- A repository below the working directory: the first `.git` on the way, but the working directory's own.
  local rel = if at ~= real_root and Fs.within(at, real_root) then at:sub(#real_root + 2) else "" end
  local dir, dotgit = (rel .. "/"):match("^(.-)/(%.[gG][iI][tT])/")
  if dir ~= nil and dotgit ~= nil and rel:sub(1, 5):lower() ~= ".git/" and holds(dir .. "/" .. dotgit) then
    return dir .. "/" .. dotgit .. " is read-only to snippets, since git run there outside the sandbox obeys its " ..
      "config and hooks; the person reopens it by running the agent with " .. uncap_of(real_root .. "/" .. dir)
  end
  if not is_file(real_root .. "/bin/cosmic-bootstrap") then return nil end
  for _, name in ipairs(LAUNCHER) do
    if Fs.within(at, real_root .. "/" .. name) and holds(name) then
      return name .. " is the checkout's launcher, which the next bin/cosmic runs outside the sandbox, so a snippet " ..
        "never writes it, and no --grant reopens it"
    end
  end
  for _, name in ipairs(SOURCES) do
    if Fs.within(at, real_root .. "/" .. name) and holds(name) then
      return name .. " is read-only to snippets in a checkout of cosmic, since the next bin/cosmic rebuilds itself " ..
        "from it; the person reopens it by running the agent with --grant " .. name .. ":rwc (or every source with " ..
        "--grant .:rwxc)"
    end
  end
  return nil
end

--- The real name of the git directory `named` in the file `file`: a
--- relative name is relative to the directory holding the file. Nil
--- where it is not a directory that is there and holds a HEAD, as git
--- asks of one, so a stray name ("/", a home) is not granted.
local function directory_in(file: string, named: string): string?
  if named == "" or named:find("\0", 1, true) ~= nil then return nil end
  local path = if named:sub(1, 1) == "/" then named else Fs.dirname(file) .. "/" .. named end
  local real, _ = Fs.absolute(path)
  if real == nil then return nil end
  if not is_dir(real) then return nil end
  local head, _ = Fs.status(real .. "/HEAD")
  if head == nil or not head.exists then return nil end
  return real
end

--- Where the git worktree checked out at `root` keeps its repository:
--- the gitdir its .git file names and the common git dir that gitdir's
--- commondir names, each as its real name. Both are trusted only as git
--- links them, since the sandbox can write `root/.git` and the gitdir:
--- the gitdir is <common>/worktrees/<name>, and its own gitdir file
--- names `root/.git` back. Empty otherwise, and where .git is a
--- directory (a plain checkout's, in `root` already).
local function worktree_dirs(root: string): {string}
  local none: {string} = {}
  local dotgit = root .. "/.git"
  if is_dir(dotgit) then return none end
  local text, _ = Fs.read(dotgit)
  if text == nil then return none end
  local named = first_line(text):match("^gitdir:%s*(.-)$")
  if named == nil then return none end
  local gitdir = directory_in(dotgit, named)
  if gitdir == nil then return none end
  local common_text, _ = Fs.read(gitdir .. "/commondir")
  if common_text == nil then return none end
  local common = directory_in(gitdir .. "/commondir", first_line(common_text))
  if common == nil or Fs.dirname(gitdir) ~= common .. "/worktrees" then return none end
  local back_text, _ = Fs.read(gitdir .. "/gitdir")
  if back_text == nil then return none end
  local back = first_line(back_text)
  if back == "" then return none end
  local back_real, _ = Fs.absolute(if back:sub(1, 1) == "/" then back else gitdir .. "/" .. back end)
  local here, _ = Fs.absolute(dotgit)
  if back_real == nil or back_real ~= here then return none end
  return { gitdir, common }
end

--- [`OPEN_FILES`], or this process's own soft limit where that is lower: one the system has taken, where macOS may
--- refuse a limit its hard one allows (kern.maxfilesperproc), and no command would start.
local function open_files(): integer
  local held, _ = sys.getrlimit(sys.RLIMIT_NOFILE)
  return if held ~= nil then math.min(held.soft, OPEN_FILES) else OPEN_FILES end
end

--- What the sandbox's commands are given, past the variables passed on:
--- a home of their own, not the user's (the kept `home`, else on Linux
--- its fresh /tmp), and on Linux a name, so user lookups
--- (getpass.getuser) work; and `path`, PATH as its directories' real
--- names, which the sandbox shows where a link to one (/opt/maven) is
--- not there; and `seed`, the user's cosmic cache ([`Policy.Config`]).
local function env_of(linux: boolean, home?: string, path?: string, cert?: string, seed?: string): {string: string}?
  local out: mut {string: string} = {}
  if path ~= nil then out["PATH"] = path end
  if cert ~= nil then out["SSL_CERT_FILE"] = cert end
  if seed ~= nil then out["COSMIC_CACHE_SEED"] = seed end
  if linux then out["HOME"], out["USER"], out["LOGNAME"] = "/tmp", "agent", "agent" end
  if home ~= nil then out["HOME"], out["XDG_CACHE_HOME"] = home, home .. "/.cache" end
  if next(out) == nil then return nil end
  return out
end

--- `path`, each absolute directory of it by its real name.
local function real_path(path: string): string
  local out: mut {string} = {}
  for entry in path:gmatch("[^:]+") do
    local real: string? = nil
    if entry:sub(1, 1) == "/" then
      local found, _ = Fs.absolute(entry)
      real = found
    end
    out[#out + 1] = real or entry
  end
  return table.concat(out, ":")
end

--- `path` as a name from `root`: itself where it is absolute.
local function whole_from(root: string, path: string): string
  return if path:sub(1, 1) == "/" then path else root .. "/" .. path end
end

--- What in the git directory `dir` may lead a write elsewhere, or nil: a link git would write through (a name in it but
--- `hooks`, one in its `objects`, any beneath its `refs` and `logs`), or a directory of those that cannot be listed.
local function leads_out(dir: string): string?
  local stack: mut {string} = { "" }
  while #stack > 0 do
    local at = assert(table.remove(stack))
    local entries, why, errno = sys.readdir(dir .. at)
    if entries == nil and errno ~= sys.ENOENT then
      return dir .. at .. " cannot be listed (" .. tostring(why) .. "): make it readable"
    end
    for name, kind in pairs(entries or {}) do
      local path = at .. "/" .. name
      if kind == "link" and path ~= "/hooks" then
        return dir .. path .. " is a symbolic link, which may lead to another repository: put what it leads to in its place"
      end
      if kind == "dir" and (path == "/objects" or path == "/refs" or path == "/logs" or at:find("^/refs") ~= nil or
          at:find("^/logs") ~= nil) then
        stack[#stack + 1] = path
      end
    end
  end
  return nil
end

--- Why the agent's own process does not write `repo`, and how a person mends it; nil where it does. It writes one git
--- set up for its worktree: the worktree's `.git` directory, or one outside the worktree that names it back, a linked
--- worktree's by its gitdir file ([`worktree_dirs`]), any other's (a submodule's) by core.worktree. Nor may it hold
--- what leads a write elsewhere ([`leads_out`]). It judges the directories `repo` uses, not what `.git` reads as here.
function Policy.foreign(repo: Git.Repo): string?
  local root, dotgit = repo.worktree, repo.worktree .. "/.git"
  local st, _ = sys.lstat(dotgit)
  if st ~= nil and st.kind == "link" then
    return dotgit .. " is a symbolic link: replace it with a .git file that holds \"gitdir: \" and the path it leads to"
  end
  local here, _ = sys.realpath(root)
  local gitdir, _ = sys.realpath(repo.gitdir)
  local common, _ = sys.realpath(repo.commondir)
  -- [`Git.open`] gives both by their real names: another now means that one was changed since.
  if here == nil or gitdir == nil or common == nil or gitdir ~= repo.gitdir or common ~= repo.commondir then
    return repo.gitdir .. " was moved or replaced: try again"
  end
  local plain = gitdir == here .. "/.git"
  if plain and common ~= gitdir then
    return dotgit .. "/commondir names another repository's directory, as git writes it in a linked worktree alone: " ..
      "remove it, or make the worktree with git worktree add"
  end
  if not plain then
    if Fs.within(gitdir, here) then
      return dotgit .. " names " .. gitdir .. ", which the commands run here may change: move it out of " .. root
    end
    if common ~= gitdir then
      local named = worktree_dirs(root)
      if named[1] ~= gitdir or named[2] ~= common then
        return dotgit .. " names " .. gitdir .. ", a linked worktree's directory whose gitdir file does not name " ..
          root .. ": run git worktree repair in " .. root
      end
    else
      -- [`Git.open`] has held the value git reads to the worktree; either file is the repository's own.
      local config, _ = Git.config_paths({ gitdir .. "/config", gitdir .. "/config.worktree" })
      local trees: {string} = if config ~= nil then config.worktrees else {} end
      local named = false
      for _, tree in ipairs(trees) do
        local back, _ = sys.realpath(whole_from(gitdir, tree))
        if back == here then named = true end
      end
      if not named then
        return dotgit .. " names " .. gitdir .. ", whose core.worktree does not name " .. root ..
          ": where it is this directory's repository, run git config core.worktree " .. root .. " there"
      end
    end
  end
  return leads_out(gitdir) or leads_out(common)
end

--- What a link that leads to a path to grant is held to
--- ([`PlantedLink.walk`]): the working directory `root` and the kept home,
--- which an earlier run may have written whatever this one's mode is, and
--- each grant `config` asks for.
local function planting_roots(root: string, config: Policy.Config): {PlantedLink.Root}
  local roots: mut {PlantedLink.Root} = { { real = root, writes = true } }
  if config.home ~= nil then
    roots[#roots + 1] = { real = reached(config.home), writes = true }
  end
  for _, g in ipairs(config.grants) do
    local real, _ = Fs.absolute(whole_from(root, g.path))
    if real ~= nil then
      roots[#roots + 1] = { real = real, writes = g.letters:find("[wc]") ~= nil }
    end
  end
  return roots
end

--- Where the programs of the PATH `path` live, each by its real name,
--- once. A directory named bin or sbin brings its prefix (/usr/local,
--- /opt/homebrew, /opt/node22), where programs find their libraries and
--- links lead, where the prefix is two levels deep or more, outside
--- `user_home`, and holds nothing `guarded`; else the directory alone.
--- A directory that is or holds one of `guarded` (the working
--- directory, the user's home), or that lies in one of `kept_out` (the
--- agent's data and cache) or holds one, is not granted at all, so a PATH of / or $HOME
--- grants nothing. A Nix profile's links lead into /nix/store, which
--- comes with it. Where the user's home is not known, no prefix comes.
--- An entry reached through a link that leads out of one of `roots`
--- ([`PlantedLink.walk`]) is left out too, and one that is a root brings
--- its prefix only by its own name.
local function program_dirs(path: string, user_home: string?, guarded: {string}, kept_out: {string},
                            roots: {PlantedLink.Root}): {string}
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local function add(dir: string)
    if seen[dir] == true then return end
    seen[dir] = true
    out[#out + 1] = dir
  end
  local home: string? = nil
  if user_home ~= nil and user_home ~= "" then
    local real, _ = Fs.absolute(user_home)
    home = real
  end
  local held: mut {string} = {}
  for _, g in ipairs(guarded) do
    held[#held + 1] = g
  end
  if home ~= nil then held[#held + 1] = home end
  local out_of: mut {string} = {}
  for _, k in ipairs(kept_out) do
    local real, _ = Fs.absolute(k)
    out_of[#out_of + 1] = real or k
  end
  --- Whether `dir` may be granted: it holds nothing held or kept out, and lies in nothing kept out.
  local function grantable(dir: string): boolean
    for _, g in ipairs(held) do
      if Fs.within(g, dir) then return false end
    end
    for _, k in ipairs(out_of) do
      if Fs.within(dir, k) or Fs.within(k, dir) then return false end
    end
    return true
  end
  for entry in path:gmatch("[^:]+") do
    local real = if entry:sub(1, 1) == "/" then PlantedLink.walk(entry, roots).real else nil end
    if real ~= nil and is_dir(real) and grantable(real) then
      local dir = real
      local name, prefix = Fs.basename(real), Fs.dirname(real)
      local deep = prefix:match("^/[^/]+/.") ~= nil
      local plain = entry:gsub("//+", "/"):gsub("(.)/$", "%1")
      for _, held_root in ipairs(roots) do
        if real == held_root.real and plain ~= real then deep = false end
      end
      if (name == "bin" or name == "sbin") and deep and home ~= nil and not Fs.within(prefix, home) and
          grantable(prefix) then
        dir = prefix
      end
      add(dir)
      if Fs.within(real, "/nix") or Fs.within(entry, "/nix") then
        local store, _ = Fs.absolute("/nix/store")
        if store ~= nil then add(store) end
      end
    end
  end
  -- What the system grants already, or another of these holds, is left out.
  local kept: mut {string} = {}
  for _, dir in ipairs(out) do
    local inside = Fs.within(dir, "/usr") or Fs.within(dir, "/bin")
    for _, other in ipairs(out) do
      if other ~= dir and Fs.within(dir, other) then inside = true end
    end
    if not inside then kept[#kept + 1] = dir end
  end
  return kept
end

--- The `connect` targets `config` grants: `*:*` for network, then its
--- own.
local function connect_of(config: Policy.Config): {string}
  local out: mut {string} = {}
  if config.network then out[#out + 1] = "*:*" end
  for _, target in ipairs(config.connect or {}) do
    out[#out + 1] = target
  end
  return out
end

--- The grants of `config` in the working directory `root`, each by its real
--- path, or nil and why one is refused. The start of a sandbox refuses a
--- planted link too, and would meet none in a real path: so each is walked
--- here, by the name it was given, past `roots`.
local function opened_by(root: string, config: Policy.Config, roots: {PlantedLink.Root}): ({Sandbox.Path}) | (nil, Failure)
  local out: mut {Sandbox.Path} = {}
  for _, g in ipairs(config.grants) do
    local walked = PlantedLink.walk(whole_from(root, g.path), roots)
    if walked.refused ~= "" then
      return nil, Failure.new("--grant " .. g.path .. ": " .. walked.refused .. "; grant the real path")
    end
    -- One that is not there keeps its name, which the start refuses.
    out[#out + 1] = { path = walked.real or whole_from(root, g.path), letters = g.letters }
  end
  return out
end

--- The real path of the file `path`, named from `cwd`, for the agent
--- itself to read: nil and ENOENT where it is not there, nil and why, with
--- the errno 0, where it is reached through a link that a command may have
--- planted, as a grant of `config` would be refused.
function Policy.reach(cwd: string, config: Policy.Config, path: string): (string) | (nil, Failure)
  local root, root_why = Fs.absolute(cwd)
  if root == nil then return nil, root_why end
  local walked = PlantedLink.walk(whole_from(root, path), planting_roots(root, config))
  if walked.refused ~= "" then return nil, Failure.new(walked.refused, path) end
  if walked.real == nil then return nil, Failure.system(sys.ENOENT, path) end
  return walked.real
end

--- What [`Policy.of`] leaves out of the policy `config` asks for in `cwd`
--- though the person's environment names it, since a command may have
--- planted a link that leads there: a line for each entry of PATH, and for
--- SSL_CERT_FILE, saying why and what to do. A directory that is there all
--- the same, by a grant or by another entry, is not told of.
function Policy.left_out(cwd: string, config: Policy.Config): {string}
  local out: mut {string} = {}
  local root, _ = Fs.absolute(cwd)
  if root == nil or config.mode == "off" then return out end
  local roots = planting_roots(root, config)
  local function look(name: string, path: string): string
    local why = PlantedLink.walk(path, roots).refused
    return if why ~= "" then name .. " " .. path .. " is left out: " .. why .. "; name its real path there" else "" end
  end
  -- A directory that a grant with x holds, or that another entry names well, is there all the same.
  local there: mut {string} = { root }
  if config.home ~= nil then there[#there + 1] = reached(config.home) end
  for _, g in ipairs(config.grants) do
    if g.letters:find("x", 1, true) ~= nil then
      there[#there + 1] = reached(whole_from(root, g.path))
    end
  end
  local entries: mut {string} = {}
  for entry in (config.path or ""):gmatch("[^:]+") do
    if entry:sub(1, 1) == "/" then
      entries[#entries + 1] = entry
      if look("PATH's", entry) == "" then there[#there + 1] = reached(entry) end
    end
  end
  for _, entry in ipairs(entries) do
    local line, real = look("PATH's", entry), reached(entry)
    if line ~= "" and not in_any(real, there) then
      out[#out + 1] = line
      -- Told of once.
      there[#there + 1] = real
    end
  end
  local cert_file = config.cert_file or ""
  if cert_file ~= "" then
    local line = look("SSL_CERT_FILE", whole_from(root, cert_file))
    if line ~= "" then out[#out + 1] = line end
  end
  return out
end

--- The policy `config` asks for in `cwd`, or nil and why where it cannot
--- be made. Mode off has none, and is refused.
function Policy.of(cwd: string, config: Policy.Config): (Sandbox.Policy) | (nil, Failure)
  if MODES[config.mode] ~= true then return nil, Failure.new("--sandbox is write, read or off") end
  if config.mode ~= "write" and #(config.uncapped or {}) > 0 then
    return nil, Failure.new("--uncap lets commands change the repositories in a directory, which only --sandbox write holds")
  end
  if config.mode == "off" then return nil, Failure.new("--sandbox off has no policy") end
  -- Each by its real name, which Seatbelt matches (macOS's /etc is /private/etc).
  local root, root_why = Fs.absolute(cwd)
  if root == nil then return nil, root_why end
  local roots = planting_roots(root, config)
  local opened, opened_why = opened_by(root, config, roots)
  if opened == nil then return nil, opened_why end
  local uncapped, uncapped_why = uncapped_in(root, config.uncapped)
  if uncapped == nil then return nil, uncapped_why end
  -- The working directory is granted whole, so one that holds what is kept
  -- out would hand the tools every session kept and the commands' home.
  for _, kept in ipairs(config.kept_out or {}) do
    local real, _ = Fs.absolute(kept)
    local held = real or kept
    if held == root or held:sub(1, #root + 1) == root .. "/" or root == "/" then
      return nil, Failure.new("the working directory " .. root .. " holds " .. held ..
          ", where the agent keeps its sessions, its MCP config or its keys; run it in a project's directory, or with --sandbox off")
    end
  end
  local letters = if config.mode == "write" then "rwxc" else "rx" end
  local grants: mut {Sandbox.Grant} = { { path = root, letters = letters } }
  -- A worktree reaches its repository as a plain checkout reaches its .git.
  local repository: mut {string} = {}
  for _, dir in ipairs(worktree_dirs(root)) do
    grants[#grants + 1] = { path = dir, letters = letters }
    repository[#repository + 1] = dir
  end
  -- The repository is read alone: a hook, a filter or core.fsmonitor
  -- written there would run when a person next runs git. Host.git's add
  -- and commit are served by the agent's own process, outside this.
  local dotgit, _ = Fs.status(root .. "/.git")
  if config.mode == "write" and (dotgit == nil or not dotgit.exists) then
    -- A cap needs a path that is there, and a snippet that makes `.git`
    -- (a config with core.fsmonitor, a hook) sets what the next git
    -- run obeys. Where there is none, an empty directory holds the name:
    -- git ignores an empty .git, and a `git init` of the person's own
    -- finds it there. A run holds it first ([`Policy.hold_git`]), so its
    -- end can take it away; one made here alone, for a caller that held
    -- none, stays.
    -- Where this process cannot make it (a read-only directory, a link
    -- that leads nowhere), a snippet, which is this user too, cannot either.
    local _made, _ = Fs.mkdirs(root .. "/.git", 0x1ed)
    dotgit, _ = Fs.status(root .. "/.git")
  end
  if dotgit ~= nil and dotgit.exists then table.insert(repository, 1, root .. "/.git") end
  -- What a .git file or a commondir names is where git reads config and
  -- hooks from: read alone too. The working directory's own is checked
  -- at the run's end for where that leads alone ([`leads_of`]), so one
  -- that names what git does not take yet, which a command could make, is
  -- refused.
  if config.mode == "write" then
    -- Where a command may write: the working directory, its kept home and what a grant opens to writes.
    local writable: mut {string} = { root }
    if config.home ~= nil then writable[#writable + 1] = reached(config.home) end
    for _, g in ipairs(opened) do
      if g.letters:find("[wc]") ~= nil then writable[#writable + 1] = reached(g.path) end
    end
    local unheld, unread = linked_caps(root .. "/.git", root, repository)
    if unread ~= "" then
      return nil, Failure.new(root .. "/.git leads git to " .. unread .. ", which cannot be read as git reads it, so a sandbox " ..
          "cannot hold what it names; repair or remove " .. root .. "/.git, or run with --sandbox read")
    end
    for _, dir in ipairs(unheld) do
      local at = reached(dir)
      for _, open in ipairs(writable) do
        if Fs.within(at, open) then
          return nil, Failure.new(root .. "/.git names " .. dir .. ", which is not a git directory, where a command could " ..
              "make one, so a sandbox cannot hold it; repair or remove " .. root .. "/.git, or run with --sandbox read")
        end
      end
    end
    for _, dir in ipairs(linked_of(root .. "/.git").dirs) do
      local real, _ = sys.realpath(dir)
      if real ~= nil and Fs.within(root, real) and takes(real) then
        return nil, Failure.new(root .. "/.git names " .. dir .. ", which holds the working directory, so a sandbox cannot " ..
            "hold it; run in a worktree that lies outside " .. dir .. ", or with --sandbox read")
      end
    end
  end
  -- What to do about the nested repository `path`, which cannot be held.
  local function instead(path: string): string
    local dir = Fs.dirname(root .. "/" .. path)
    if dir == root then return "remove it, or run with --sandbox read" end
    return "remove it, or let commands change the repositories there with " .. uncap_of(dir)
  end
  local function unreadable(path: string, unread: string): string
    return root .. "/" .. path .. " leads git to " .. unread .. ", which cannot be read as git reads it, so a " ..
      "sandbox cannot hold what it names; " .. instead(path)
  end
  -- A repository below the working directory (a nested checkout, a bare
  -- one) is read alone as .git is: git run there obeys its config and
  -- hooks. One a command makes is taken aside ([`Policy.sweeper`],
  -- [`Policy.release_git`]). One in `uncapped` is the commands' to change.
  local nested: mut {string} = {}
  if config.mode == "write" then
    for _, path in ipairs(Policy.git_dirs(root).found) do
      if not in_any(root .. "/" .. path, uncapped) then nested[#nested + 1] = path end
    end
  end
  if config.mode == "write" then
    if #nested > MOST_NESTED then
      return nil, Failure.new("the repositories below the working directory " .. root .. ", " .. tostring(#nested) .. ", are past the most " ..
          "a sandbox caps, " .. tostring(MOST_NESTED) .. "; run in a directory that holds fewer, or name each directory " ..
          "whose repositories commands may change with --uncap <directory>")
    end
    for _, path in ipairs(nested) do
      if Fs.basename(path):lower() == ".git" then
        -- A cap names a real path: a .git that is a link is capped where it
        -- leads. One that leads nowhere cannot be capped, and a command
        -- could make what it names.
        local real, _ = sys.realpath(root .. "/" .. path)
        if real == nil then
          return nil, Failure.new(root .. "/" .. path .. " leads nowhere, so a sandbox cannot hold it; " .. instead(path))
        end
        repository[#repository + 1] = real
        -- What it names that git does not take yet, a command could make:
        -- the run's end takes the .git aside then ([`Policy.git_dirs`]).
        local _, unread = linked_caps(root .. "/" .. path, root, repository)
        if unread ~= "" then return nil, Failure.new(unreadable(path, unread)) end
      else
        local dir = Fs.dirname(path)
        local _, unread = linked_caps(if dir ~= "." and dir ~= "" then root .. "/" .. dir else root end, root,
          repository)
        if unread ~= "" then return nil, Failure.new(unreadable(path, unread)) end
        if dir ~= "." and dir ~= "" then
          repository[#repository + 1] = root .. "/" .. dir
        else
          -- The working directory is itself laid out as a bare repository:
          -- what git runs of it is read alone.
          -- One a command adds (a commondir, a config) changes what is
          -- beside HEAD, so its end takes HEAD aside.
          for _, name in ipairs(BARE) do
            local at = root .. "/" .. name
            local there, _ = Fs.status(at)
            if there ~= nil and there.exists then repository[#repository + 1] = at end
          end
        end
      end
    end
  end
  if config.mode == "write" then
    for _, dir in ipairs(repository) do
      grants[#grants + 1] = { at_most = dir, letters = "r" }
    end
    local names, names_why = git_names(root, nested)
    if names == nil then
      return nil, Failure.within(names_why, "git's config cannot be read, so a sandbox cannot hold the hooks and files it names")
    end
    local capped: mut {string: boolean} = {}
    for _, name in ipairs(names) do
      -- One not there, or that leads out of the working directory, is checked at the run's end ([`Policy.release_git`]).
      local real = walk(name).real
      local held = real == "" or not Fs.within(real, root) or capped[real] == true
      for _, dir in ipairs(repository) do
        if Fs.within(real, reached(dir)) then held = true end
      end
      for _, g in ipairs(opened) do
        local at = reached(g.path)
        if g.letters:find("[wc]") ~= nil and not held then
          if Fs.within(real, at) then
            held = true
          elseif Fs.within(at, real) then
            return nil, Failure.new("--grant " .. g.path .. " lies beneath " .. real .. ", which is read-only to snippets, since " ..
                "git runs or reads it outside the sandbox; grant " .. real .. " itself to reopen it")
          end
        end
      end
      if not held then
        if real == root then
          return nil, Failure.new("git runs hooks from the working directory " .. root .. " itself (" .. name .. "), so a sandbox " ..
              "cannot hold them; name a directory of their own as core.hooksPath, or reopen them with --grant " ..
              root .. ":rwxc")
        end
        capped[real] = true
        -- "rx": the agent's own process has no cause to write it either ([`Policy.session`]).
        grants[#grants + 1] = { at_most = real, letters = "rx" }
      end
    end
  end
  for _, path in ipairs(READS) do
    local real, _ = Fs.absolute(path)
    if real ~= nil then grants[#grants + 1] = { path = real, letters = "r" } end
  end
  for _, g in ipairs(opened) do
    for _, kept in ipairs(config.kept_out or {}) do
      local real, _ = Fs.absolute(kept)
      local held = real or kept
      if Fs.within(held, g.path) or Fs.within(g.path, held) then
        return nil, Failure.new("--grant " .. g.path .. " reaches " .. held .. ", where the agent keeps its sessions, its MCP " ..
            "config or its keys, which no tool may change")
      end
    end
    grants[#grants + 1] = g
  end
  local executable = config.executable
  if executable ~= nil then
    local real, _ = Fs.absolute(executable)
    local held: Sandbox.Path? = nil
    for _, g in ipairs(grants) do
      if g is Sandbox.Path and Fs.within(real or executable, g.path) and
          (held == nil or #g.path > #held.path) then held = g end
    end
    if real == nil then
      -- Not there by its name: nothing to grant or cap.
    elseif held == nil then
      grants[#grants + 1] = { path = real, letters = "rx" }
    elseif held.letters:find("[wc]") ~= nil then
      -- The entry beneath the grant, not the file alone: a directory
      -- renamed away with the file in it leaves its name to be made anew.
      local entry = real
      while Fs.dirname(entry) ~= held.path and Fs.dirname(entry) ~= entry do
        entry = Fs.dirname(entry)
      end
      if entry ~= held.path then grants[#grants + 1] = { at_most = entry, letters = "rx" } end
    end
  end
  -- A checkout's launcher, and the sources the tool rebuilds itself
  -- from, run outside the sandbox when the person next runs the tool:
  -- bin/cosmic, the bootstrap it starts and internal/build/paths.tl that names
  -- what to run, and the tree the next [`bin/cosmic`] compiles itself
  -- from. A snippet changes none of them. A --grant of a source with w
  -- or c (`--grant cosmic:rwc`), or of what holds it, reopens that
  -- source, so an agent works on cosmic when the person says so; the
  -- launcher stays held. A grant beneath a source is refused, as its cap
  -- would cut it.
  if config.mode == "write" and is_file(root .. "/bin/cosmic-bootstrap") then
    local function capped(at: string): boolean
      for _, g in ipairs(grants) do
        if g is Sandbox.Cap and Fs.within(at, g.at_most) then return true end
      end
      return false
    end
    for _, name in ipairs(SOURCES) do
      local at = root .. "/" .. name
      local status, _ = Fs.status(at)
      local writes: mut {string} = {}
      for _, g in ipairs(opened) do
        local real, _ = Fs.absolute(g.path)
        if g.letters:find("[wc]") ~= nil then writes[#writes + 1] = real or g.path end
      end
      local reopened = false
      for _, path in ipairs(writes) do
        if Fs.within(at, path) then reopened = true end
      end
      if status ~= nil and status.exists and not reopened then
        for _, path in ipairs(writes) do
          if Fs.within(path, at) then
            return nil, Failure.new("--grant " .. path .. " lies beneath " .. at .. ", which a checkout holds read-only to " ..
                "snippets, since the next bin/cosmic rebuilds itself from it; grant " .. at .. " itself to reopen " ..
                "it, or the checkout (--grant .:rwxc) to reopen every source")
          end
        end
        if not capped(at) then grants[#grants + 1] = { at_most = at, letters = "rx" } end
      end
    end
    for _, name in ipairs(LAUNCHER) do
      local at = root .. "/" .. name
      local status, _ = Fs.status(at)
      if status ~= nil and status.exists and not capped(at) then
        grants[#grants + 1] = { at_most = at, letters = "rx" }
      end
    end
  end
  local guarded: mut {string} = { root }
  for _, dir in ipairs(program_dirs(config.path or "", config.user_home, guarded, config.kept_out or {}, roots)) do
    grants[#grants + 1] = { path = dir, letters = "rx" }
  end
  local cert: string? = nil
  local cert_file = config.cert_file
  -- One that is not there, is not a file, or is reached through a link that leads out of a grant, is given as none:
  -- a stale variable does not refuse each run.
  local real_cert: string? = nil
  if (config.network or config.asks == true or #(config.connect or {}) > 0) and cert_file ~= nil and cert_file ~= "" then
    real_cert = PlantedLink.walk(whole_from(root, cert_file), roots).real
  end
  if cert_file ~= nil and real_cert ~= nil then
    local status, _ = Fs.status(real_cert)
    local st = status and status.stat
    if st == nil or st.kind ~= "file" then real_cert = nil end
  end
  if cert_file ~= nil and real_cert ~= nil then
    for _, kept in ipairs(config.kept_out or {}) do
      local real_kept, _ = Fs.absolute(kept)
      if Fs.within(real_cert, real_kept or kept) then
        return nil, Failure.new("SSL_CERT_FILE " .. cert_file .. " is where the agent keeps its sessions, its MCP config or its keys, " ..
            "which no tool may read")
      end
    end
    cert = real_cert
    grants[#grants + 1] = { path = real_cert, letters = "r" }
  end
  local home = config.home
  if home ~= nil then
    local made, made_why = Fs.mkdirs(home .. "/.cache", 0x1c0)
    if not made then return nil, Failure.within(made_why, "the sandbox's home") end
    -- Refused where another user owns it; closed to others where it was open.
    local held, held_why = Fs.chmod(home, 0x1c0)
    if not held then return nil, Failure.within(held_why, "the sandbox's home") end
    local real, real_why = Fs.absolute(home)
    if real == nil then return nil, Failure.within(real_why, "the sandbox's home") end
    home = real
    grants[#grants + 1] = { path = real, letters = letters }
  end
  -- Only where bin/cosmic would fetch them and has a home of its own to
  -- copy them into. A directory that is a link elsewhere is left: it is
  -- not there by its name in the sandbox.
  local seed: string? = nil
  if config.seed ~= nil and home ~= nil and config.mode == "write" and is_file(root .. "/bin/cosmic-bootstrap") then
    local real, _ = Fs.absolute(config.seed)
    for _, name in ipairs(SEEDS) do
      local at = (real or config.seed) .. "/" .. name
      local there, _ = Fs.absolute(at)
      if there == at and is_dir(at) then
        grants[#grants + 1] = { path = at, letters = "r" }
        seed = real
      end
    end
  end
  local linux = not darwin()
  -- The kernel counts a sandbox's processes from Linux 5.17 on. Its release is `uname`'s, which a sandbox whose
  -- /proc is its own (no /proc/sys) reads too.
  local names, _ = sys.uname()
  local counts = linux and names ~= nil and Sandbox.counts_per_namespace(names.release)
  -- No nest, with which cosmic test would sandbox its tests here too: it gives up Landlock, and files are then held by the
  -- root alone.
  local calls: {Sandbox.Promise} = { "fork", "fattr", "jit" }
  for _, promise in ipairs(calls) do
    grants[#grants + 1] = { calls = promise }
  end
  local targets = connect_of(config)
  for _, target in ipairs(targets) do
    grants[#grants + 1] = { connect = target }
  end
  -- A network of the command's own, with nothing in it but loopback: a test of a server runs. One that reaches a host has
  -- such a network already, whose 127.0.0.1 a target may name. macOS has no network but the host's.
  if linux and #targets == 0 then grants[#grants + 1] = { loopback = "127.0.0.1" } end
  for _, name in ipairs({ "system", "programs", "proc" }) do
    grants[#grants + 1] = { profile = name }
  end
  local passed: {string} = if config.path ~= nil then { "LANG", "LC_ALL", "TERM" } else { "PATH", "LANG", "LC_ALL", "TERM" } end
  for _, name in ipairs(passed) do
    grants[#grants + 1] = { env = name }
  end
  local own: Sandbox.Policy = {
    grants = grants,
    setup = { tmp = true, set_env = env_of(linux, home, if config.path ~= nil then real_path(config.path) else nil end, cert, seed),
      mark = config.mark },
    -- On Linux a root of its own: what it was not granted is not there,
    -- and it owns what it was, whoever runs the agent. macOS has no
    -- namespaces to give it one.
    isolate = if linux then { "file" } else nil end,
    limits = { processes = if counts then PROCESSES else nil end, open_files = open_files() },
  }
  local merged, why = Sandbox.union(own)
  if merged == nil then return nil, why end
  return merged
end

--- What the agent's own process is held to on Linux, around `tools`,
--- the policy its tools run under: a root of its own holding what the
--- tools and the MCP servers it starts are granted (a child is held to
--- what holds its parent too), what it keeps and reads, the calls they
--- may make, and nest, so it builds their roots; it reaches the API and
--- what they reach. `COSMIC_AGENT_HELD` is set, so it does not hold
--- itself again.
---
---     local tools = assert(Policy.of("/work", { mode = "write", network = false, grants = {} }))
---     local p = assert(Policy.session(tools, { work = "/work", keeps = {}, reads = {},
---       connect = { "api.anthropic.com:443" }, env = { "HOME" }, servers = {} }))
---     assert(Sandbox.permits(p, "/work/a.txt", "write"))
function Policy.session(tools: Sandbox.Policy, session: Policy.Session): (Sandbox.Policy) | (nil, Failure)
  local held: {Sandbox.Policy} = { tools, table.unpack(session.servers) }
  local grants: mut {Sandbox.Grant} = { { profile = "system" }, { profile = "proc" } }
  for _, policy in ipairs(held) do
    for _, g in ipairs(Sandbox.paths(policy)) do
      -- What a grant with `from` shows is the host's `from`, which the
      -- agent's root holds at its own name.
      grants[#grants + 1] = { path = g.from or g.path, letters = g.letters }
    end
    for _, promise in ipairs(Sandbox.calls(policy)) do
      grants[#grants + 1] = { calls = promise }
    end
    for _, target in ipairs(Sandbox.connects(policy)) do
      grants[#grants + 1] = { connect = target }
    end
    -- The relay of the server's own sandbox makes a credential's requests, through the session's; the agent, which
    -- starts it, holds the value.
    for _, held_back in ipairs(Sandbox.credentials(policy)) do
      grants[#grants + 1] = { connect = held_back.host .. ":443" }
    end
    for _, profile in ipairs(Sandbox.profiles(policy)) do
      grants[#grants + 1] = { profile = profile }
    end
  end
  -- The working directory's own repository, which a cap holds the tools
  -- to read, the agent itself still writes: it serves Host.git's add and
  -- commit there, unless it is another directory's ([`Policy.foreign`]).
  -- Of one below it, the agent has what the grants above say, and reads
  -- it where none reaches (its .git may name a directory anywhere), since
  -- the tools' policy, made again in here, holds it by its name. A cap of rx (the agent's program, a hooks
  -- directory) holds the agent and its servers too: it has no cause to
  -- write those, and from inside its own root it may not see the config
  -- that names one.
  local dotgit = reached(session.work) .. "/.git"
  local own: mut {string: boolean} = {}
  local repo, _ = Git.open(session.work, { plain = true })
  if repo ~= nil and repo.worktree .. "/.git" == dotgit and Policy.foreign(repo) == nil then
    own[dotgit], own[reached(repo.gitdir)], own[reached(repo.commondir)] = true, true, true
  end
  local given: mut {string} = {}
  for _, g in ipairs(grants) do
    if g is Sandbox.Path then given[#given + 1] = g.path end
  end
  for _, cap in ipairs(Sandbox.caps(tools)) do
    if cap.letters ~= "r" then
      grants[#grants + 1] = cap
    elseif own[cap.at_most] == true then
      grants[#grants + 1] = { path = cap.at_most, letters = "rwc" }
    elseif not in_any(cap.at_most, given) then
      grants[#grants + 1] = { path = cap.at_most, letters = "r" }
    end
  end
  for _, dir in ipairs(session.keeps) do
    grants[#grants + 1] = { path = dir, letters = "rwc" }
  end
  for _, file in ipairs(session.reads) do
    grants[#grants + 1] = { path = file, letters = "r" }
  end
  for _, target in ipairs(session.connect) do
    grants[#grants + 1] = { connect = target }
  end
  grants[#grants + 1] = { calls = "fork" }
  grants[#grants + 1] = { calls = "nest" }
  for _, name in ipairs(session.env) do
    grants[#grants + 1] = { env = name }
  end
  local set_env: mut {string: string} = { COSMIC_AGENT_HELD = "1" }
  for name, value in pairs(session.set_env or {}) do
    set_env[name] = value
  end
  local session_policy, why = Sandbox.union({ grants = grants, isolate = { "file" },
    limits = { open_files = open_files() }, setup = { tmp = true, set_env = set_env } })
  if session_policy == nil then return nil, why end
  return session_policy
end

-- How long a run waits for another run in the same directory to let its .git go, in ms.
local GIT_WAIT_MS <const> = 10000

--- The `format` of the JSON file a run keeps what git took for a repository's own in ([`Policy.hold_git`]).
local SNAPSHOT <const> = "cosmic agent git snapshot 4"

--- The [`Policy.Snapshot`] `list` of the snapshot `id` whose file's name begins with `base`.
local function list_at(base: string, id: string): string
  return base .. "-" .. id .. ".list"
end

--- What a [`Policy.Snapshot`] `list` names: the directories in which a command may make repositories, and those a
--- later run took over.
local record Listed
  uncapped: {string}
  settled: {string}
end

--- What the list file at `path` names; a line that is not whole names nothing.
local function read_list(path: string): Listed
  local uncapped: mut {string} = {}
  local settled: mut {string} = {}
  local text, _ = Fs.read(path)
  for kind, hex in (text or ""):gmatch("(%l+) (%x+)\n") do
    local dir, _ = Codec.unhex(hex)
    if dir ~= nil and kind == "uncap" then uncapped[#uncapped + 1] = dir end
    if dir ~= nil and kind == "settled" then settled[#settled + 1] = dir end
  end
  return { uncapped = uncapped, settled = settled }
end

--- Adds `dirs` to the list file at `path` as `kind`.
local function add_to_list(path: string, kind: "uncap" | "settled", dirs: {string}): (true) | (nil, Failure)
  if #dirs == 0 then return true end
  local lines: mut {string} = {}
  for i, dir in ipairs(dirs) do
    lines[i] = kind .. " " .. Codec.hex(dir) .. "\n"
  end
  return Fs.append(path, table.concat(lines), 0x180)
end

--- Removes the snapshot whose files' names begin with `base`, its list last.
local function remove_snapshot(base: string, list: string): (true) | (nil, Failure)
  local removed, why = Fs.remove(base .. ".dirs")
  if not removed then return nil, why end
  local _, _ = Fs.remove(list)
  return true
end

--- The snapshot file at `path`: false where there is none, nil and
--- why where it cannot be read or is not one. Paths and identities are
--- held as lowercase hex, so bytes that are not UTF-8 fit JSON.
local function read_snapshot(path: string): (Policy.Snapshot | false) | (nil, Failure)
  local text, why = Fs.read(path)
  if text == nil then
    if why.errno == sys.ENOENT then return false end
    return nil, why
  end
  local function refused(): (nil, Failure)
    return nil, Failure.new("not a whole snapshot of " .. SNAPSHOT .. " (another cosmic's, or one cut short or changed)", path)
  end
  local function bytes(hex: Json.Value): string?
    if not hex is string then return nil end
    local got, _ = Codec.unhex(hex)
    if got == nil or Codec.hex(got) ~= hex then return nil end
    return got
  end
  local top, _ = Json.decode_object(text, { null_value = Json.null })
  if top == nil or top["format"] ~= SNAPSHOT then return refused() end
  local function table_of(field: string): {string: string}?
    local pairs_of = Json.object_of(top[field])
    if pairs_of == nil then return nil end
    local out: mut {string: string} = {}
    for hex, held in pairs(pairs_of) do
      local key, value = bytes(hex), bytes(held)
      if key == nil or value == nil then return nil end
      out[key] = value
    end
    return out
  end
  local function list_of(field: string): {string}?
    local list = Json.array_of(top[field])
    if list == nil then return nil end
    local out: mut {string} = {}
    for _, hex in ipairs(list) do
      local value = bytes(hex)
      if value == nil then return nil end
      out[#out + 1] = value
    end
    return out
  end
  local function text_of(field: string): string?
    local hex = top[field]
    return if hex ~= nil then bytes(hex) else nil end
  end
  local dirs, names, list = table_of("git_dirs"), table_of("names"), list_of("closed")
  local id, root, root_identity, own = text_of("id"), text_of("root"), text_of("root_identity"), text_of("own")
  if dirs == nil or names == nil or list == nil or id == nil or root == nil or root_identity == nil or own == nil or
      id:find("^%x+$") == nil then
    return refused()
  end
  local closed: mut {string: boolean} = {}
  for _, dir in ipairs(list) do
    closed[dir] = true
  end
  return { id = id, list = list_at((path:gsub("%.dirs$", "")), id), root = root, root_identity = root_identity,
    own = own, git_dirs = dirs, closed = closed, names = names }
end

--- Writes `snapshot` to a new file at `path`, whole or not at all: nil and
--- a [`Failure`] with errno EEXIST where one is there.
local function write_snapshot(path: string, snapshot: Policy.Snapshot): (true) | (nil, Failure)
  local function hexed(held: {string: string}): {string: string}
    local out: mut {string: string} = {}
    for key, value in pairs(held) do
      out[Codec.hex(key)] = Codec.hex(value)
    end
    return out
  end
  local closed: mut {string} = {}
  for dir, _ in pairs(snapshot.closed) do
    closed[#closed + 1] = Codec.hex(dir)
  end
  table.sort(closed)
  local text, why = Json.encode({ format = SNAPSHOT, id = Codec.hex(snapshot.id), root = Codec.hex(snapshot.root),
    root_identity = Codec.hex(snapshot.root_identity), own = Codec.hex(snapshot.own),
    git_dirs = hexed(snapshot.git_dirs), names = hexed(snapshot.names), closed = Json.array(closed) })
  if text == nil then return nil, why end
  return Fs.write_new(path, text .. "\n", 0x180)
end

--- What git takes for a repository's own below `root` now ([`Policy.git_dirs`]), and where what it runs and reads by
--- name leads, but in what is `opened`, as a snapshot; nil and why where a config cannot be read. What the config of
--- a repository in one of `uncapped` names is not among it.
local function snapshot_of(root: string, base: string, opened: {string}, uncapped: {string}): (Policy.Snapshot) | (nil, Failure)
  local now = Policy.git_dirs(root)
  local dirs: mut {string: string} = {}
  for _, list in ipairs({ now.found, now.out }) do
    for _, dir in ipairs(list) do
      dirs[dir] = now.identity[dir]!
    end
  end
  for link, _ in pairs(now.within) do
    dirs[link] = now.identity[link]!
  end
  local closed: mut {string: boolean} = {}
  for _, dir in ipairs(now.unlisted) do
    closed[dir] = true
  end
  local held: mut {string} = {}
  for _, path in ipairs(now.found) do
    if not in_any(root .. "/" .. path, uncapped) then held[#held + 1] = path end
  end
  local listed, why = git_names(root, held)
  if listed == nil then return nil, Failure.within(why, "git's config") end
  local names: mut {string: string} = {}
  for _, name in ipairs(listed) do
    if not in_any(reached(name), opened) then names[name] = leads_of(root, name) end
  end
  local own = root .. "/.git"
  if #linked_of(own).dirs > 0 then names[own] = leads_of(root, own) end
  local id = Hash.hex_sha256(tostring(Clock.now_ns()) .. " " .. tostring(sys.getpid()) .. " " .. root):sub(1, 32)
  return { id = id, list = list_at(base, id), root = root, root_identity = identity_of(root), own = identity_of(own),
    git_dirs = dirs, closed = closed, names = names }
end

--- `path` for a line of [`Policy.release_git`], each control byte as `\xHH`: a command that names a directory with a
--- newline does not write a line of its own.
local function plain(path: string): string
  return (path:gsub("%c", function(c: string): string return string.format("\\x%02X", c:byte()!) end))
end

--- The first of `<name>.refused`, `<name>.refused-2` ... that is not in the directory `dir` holds.
local function free_name(dir: integer, name: string): string
  local n = 1
  local to = name .. ".refused"
  while true do
    local there, _ = sys.fstatat(dir, to)
    if there == nil then return to end
    n = n + 1
    to = name .. ".refused-" .. tostring(n)
  end
end

--- Renames `path` (absolute, its directory by its real name) aside, to the first of `<path>.refused`,
--- `<path>.refused-2` ... that is not there: that name, or nil and why. Its directory is opened through no link and the
--- rename made in it, so a command still running that puts a link on the way moves nothing the link leads to. A link
--- (`link`) is made anew there with "refused:" before what it says, so it leads nowhere by that name either.
function Policy.put_aside(path: string, link?: boolean): (string) | (nil, Failure)
  local dir, dir_why = sys.open_dir(Fs.dirname(path))
  if dir == nil then return nil, Failure.new(tostring(dir_why)) end
  local from = Fs.basename(path)
  local to = free_name(dir, from)
  local moved = false
  local why: string? = nil
  if link == true then
    local target, target_why = sys.readlink(path)
    if target == nil then
      why = target_why
    else
      -- What it says may leave no room for more in a link: then its start is kept.
      moved, why = sys.symlinkat("refused:" .. target, dir, to)
      if not moved then moved, why = sys.symlinkat("refused:" .. target:sub(1, 1000), dir, to) end
      if moved then
        moved, why = sys.unlinkat(dir, from)
        if not moved then local _, _ = sys.unlinkat(dir, to) end
      end
    end
  else
    moved, why = sys.renameat(dir, from, to)
    -- Taken aside, a .git directory is still laid out as a bare
    -- repository; without its HEAD git takes it for none. Not through a
    -- link, which may lead to a repository no command could write.
    if moved then
      local inside, _ = sys.open_dir_at(dir, to)
      if inside ~= nil then
        local head, _ = sys.fstatat(inside, "HEAD")
        if head ~= nil then
          local headed, head_why = sys.renameat(inside, "HEAD", free_name(inside, "HEAD"))
          if not headed then
            moved, why = false, "it is now " .. plain(to) .. ", whose HEAD stays: " .. tostring(head_why)
          end
        end
        local _, _ = sys.close(inside)
      end
    end
  end
  local _, _ = sys.close(dir)
  if not moved then return nil, Failure.new(tostring(why)) end
  return Fs.dirname(path) .. "/" .. to
end

--- `identity` ([`identity_of`]) with no device numbers: a file system's
--- may change between mounts (btrfs), and a reboot after a run was killed
--- would otherwise make every repository look changed.
local function without_devices(identity: string): string
  return (identity:gsub("(%a+) %-?%d+:(%d+)", "%1 %2"))
end

--- Whether `path` is an empty directory: as a `.git` git ignores it, and a run holds the name with one.
local function is_empty_dir(path: string): boolean
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "dir" then return false end
  local entries, _ = sys.readdir(path)
  return entries ~= nil and next(entries) == nil
end

--- Whether two identities of [`Policy.git_dirs`] are of one entry: its kind, device and inode.
local function same_entry(a: string, b: string): boolean
  return a:match("^%S+ %S+") == b:match("^%S+ %S+")
end

--- Takes aside each repository below the working directory of `before`
--- that `before` does not hold as it is now, and each name of `before`
--- that leads elsewhere now ([`Policy.release_git`]): a line for each, and
--- one for a directory that `before` could list and this process cannot,
--- each begun with `who` ("a command"). What the snapshot's list lets a
--- command make is left, and so is an empty `.git`; what `freed` lets the
--- run that asks make is left too, and said. Given `scope`, a directory
--- there, only what lies in it is looked at, and the repositories git run
--- there finds on the way up. `state` is
--- "ended" for a snapshot of a run that ended without letting go: a
--- mount may have come and gone since, so identities are compared
--- without device numbers. It is "live" where a run still holds to
--- `before`: an entry that its sandbox holds by its name, which only
--- leads elsewhere now, is left to the run's end, since renamed it would
--- leave the name to a command; and a directory closed to listing stays
--- closed, since a command could put a link in its place meanwhile. The
--- second result is false where something was left in place.
local function take_aside(before: Policy.Snapshot, who: string, freed: {string}, state?: "ended" | "live", scope?: string): {string}, boolean
  local root = before.root
  local live = state == "live"
  local listed = read_list(before.list)
  local all = true
  local said: mut {string} = {}
  local function free(path: string): boolean
    return in_any(path, listed.uncapped) or in_any(path, listed.settled)
  end
  -- A directory a command closed to listing is opened, so what it holds
  -- is checked too: git needs only to search it.
  local from = if scope ~= nil and scope ~= root then scope:sub(#root + 2) else nil end
  local seen = Policy.git_dirs(root, if live then nil else before.closed end, from)
  -- A command may hide a repository in a directory it then closes to its
  -- own user; git, which needs only to search it, would still find one.
  for _, dir in ipairs(seen.unlisted) do
    if before.closed[dir] == nil and not free(root .. "/" .. dir) then
      local line = who .. " made " .. plain(root .. "/" .. dir) .. " unlisted, so no repository it holds was " ..
        "checked for; look before you run git there"
      said[#said + 1] = line
      if live then all = false end
    end
  end
  local taken: mut {string} = {}
  for _, path in ipairs(seen.found) do
    taken[#taken + 1] = path
  end
  local outward: mut {string: string} = {}
  for _, path in ipairs(seen.out) do
    taken[#taken + 1] = path
    outward[path] = "a link out of the working directory, through which git finds whatever repository is there"
  end
  for path, real in pairs(seen.within) do
    if in_any(real, listed.uncapped) or in_any(real, freed) then
      taken[#taken + 1] = path
      outward[path] = "a link to a directory in which a command may make repositories"
    end
  end
  table.sort(taken)
  local function set_aside(path: string, what: string, keep: string, link?: boolean)
    local to, why = Policy.put_aside(path, link)
    local line = who .. " made or changed " .. plain(path) .. ", " .. what .. (if to ~= nil then "; it is renamed " ..
        plain(to) .. ". " .. keep else ", and it could not be renamed: " .. tostring(why) .. "; remove it before you run git there" end)
    said[#said + 1] = line
    if to == nil then all = false end
    -- What lay in it was not walked, and is by its new name; so is what lies in a `.git` there.
    local inside: mut {string} = {}
    if to ~= nil and link ~= true then inside[1] = to end
    while #inside > 0 do
      local dir = assert(table.remove(inside))
      local found: {string} = if is_dir(dir) then
        Policy.git_dirs(root, if live then nil else {} end, dir:sub(#root + 2)).found else {} end
      for _, name in ipairs(found) do
        local inner = root .. "/" .. name
        if Fs.within(inner, dir) then
          local put, inner_why = Policy.put_aside(inner)
          if put ~= nil then
            inside[#inside + 1] = put
          else
            local inner_line = plain(inner) .. " could not be renamed: " .. tostring(inner_why) ..
              "; remove it before you run git there"
            said[#said + 1] = inner_line
            all = false
          end
        end
      end
    end
  end
  for _, path in ipairs(taken) do
    local at = root .. "/" .. path
    local was, now = before.git_dirs[path], seen.identity[path]
    if state == "ended" and was ~= nil and now ~= nil then
      was, now = without_devices(was), without_devices(now)
    end
    local out = outward[path]
    local held = live and out == nil and was ~= nil and now ~= nil and same_entry(was, now)
    if was ~= now and not held and not free(at) and not (Fs.basename(path):lower() == ".git" and is_empty_dir(at)) then
      if in_any(at, freed) then
        local line = who .. " made or changed " .. plain(at) .. "; it is left, as --uncap names its directory"
        said[#said + 1] = line
      elseif out ~= nil then
        set_aside(at, out, "If you trust it, make the link again: the renamed one says where it led, after \"refused:\"", true)
      else
        set_aside(at, "which git there would obey outside the sandbox",
          "If you trust it, rename it back, and each HEAD.refused in it to HEAD; a run with --uncap and its " ..
            "directory leaves it")
      end
    end
  end
  local own = root .. "/.git"
  -- Its name is held for the run, so another entry there was made once the
  -- one held was moved away. After a run that ended, a person may have
  -- cloned it anew.
  if state ~= "ended" and identity_of(own) ~= before.own and named_there(own) and
      not is_empty_dir(own) then
    set_aside(own, "which is not the one that was there as the run began", "If you trust it, rename it back, and " ..
        "each HEAD.refused in it to HEAD")
  end
  local names: mut {string} = {}
  for name, _ in pairs(before.names) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    -- Each is looked at anew: one rename may settle several.
    local at = if name == own and live then nil else changed_at(root, name, before.names[name]!) end
    if at ~= nil and (scope == nil or Fs.within(at, scope)) and not in_any(at, listed.settled) then
      set_aside(at, "by which git, outside the sandbox, " .. (if name == own then "finds the repository"
        else "runs a hook or reads its config" end), "If you trust it, rename it back")
    end
  end
  return said, all
end

--- Who made what a run that never let go, or one still live, left.
local ENDED <const> = "a command of a run that ended without letting go"
local LIVE <const> = "a command of another run, still live,"
--- Why a run is refused where one of those cannot be renamed.
local STUCK <const> = "a repository a command made could not be taken aside"

--- What the names of the lock, marker and snapshot of runs in `root` begin with.
local function base_of(locks: string, root: string): string
  return locks .. "/git-" .. Hash.hex_sha256(root)
end

--- Another directory's runs' snapshot, and what its files' names begin with.
local record Other
  base: string
  snapshot: Policy.Snapshot
end

--- The snapshots in `locks` of runs in a directory above `root` or below it, sorted by directory, and a line for each
--- file that cannot be read as one; nil and why where that is one of a directory above. `own`, what `root`'s files
--- begin with, is passed over.
local function related(locks: string, root: string, own: string): {Other}?, {string}, string
  local above: mut {string: string} = {}
  local at = root
  while Fs.dirname(at) ~= at do
    at = Fs.dirname(at)
    above[base_of(locks, at)] = at
  end
  local said: mut {string} = {}
  local names, list_why = Fs.list(locks)
  if names == nil then return nil, said, tostring(list_why) end
  local out: mut {Other} = {}
  for _, name in ipairs(names) do
    local base = locks .. "/" .. (name:match("^(git%-%x+)%.dirs$") or "")
    if base ~= locks .. "/" and base ~= own then
      local snapshot, why = read_snapshot(base .. ".dirs")
      if snapshot == nil then
        if above[base] ~= nil then
          return nil, said, tostring(why) .. "; remove it, and look below " .. above[base]! ..
            " for a repository before you run git there"
        end
        said[#said + 1] = tostring(why) .. ", so what the commands of its run made is not known; remove it"
      elseif snapshot ~= false then
        if Fs.within(root, snapshot.root) or Fs.within(snapshot.root, root) then
          out[#out + 1] = { base = base, snapshot = snapshot }
        end
      end
    end
  end
  table.sort(out, function(a: Other, b: Other): boolean return a.snapshot.root < b.snapshot.root end)
  return out, said, ""
end

--- Whether the working directory of `snapshot` is still the one it was, by its own name.
local function still_there(snapshot: Policy.Snapshot): boolean
  local real, _ = sys.realpath(snapshot.root)
  return real == snapshot.root and
    without_devices(identity_of(snapshot.root)) == without_devices(snapshot.root_identity)
end

--- Settles `snapshot`, a file of a run that ended without letting go, before a run in `root`, with the lock of its
--- directory held alone: a line for each thing its commands made, and why the run is refused, or "". Where `root` lies
--- below its directory, only what lies in `root` and on the way to it is taken aside, and is the new run's to keep from
--- then on; what lies beside it waits for a run there. Else the snapshot goes. `freed` is what the new run's commands
--- may make.
local function settle_ended(base: string, snapshot: Policy.Snapshot, root: string, freed: {string}): {string}, string
  if not still_there(snapshot) then
    local removed, why = remove_snapshot(base, snapshot.list)
    return { plain(snapshot.root) .. " was moved, removed or made anew since a run in it ended without letting go, so " ..
        "what that run's commands made was not looked for; look before you run git in it" },
      if removed then "" else tostring(why) end
  end
  local below = root ~= snapshot.root and Fs.within(root, snapshot.root)
  if below and in_any(root, read_list(snapshot.list).settled) then return {}, "" end
  local said, all = take_aside(snapshot, ENDED, freed, "ended", if below then root else nil end)
  if not all then return said, STUCK end
  if below then
    local settled: mut {string} = { root }
    local up = Fs.dirname(root)
    while up ~= snapshot.root do
      for _, name in ipairs({ ".git", "HEAD" }) do
        settled[#settled + 1] = up .. "/" .. name
      end
      up = Fs.dirname(up)
    end
    local added, add_why = add_to_list(snapshot.list, "settled", settled)
    return said, if added then "" else tostring(add_why) end
  end
  local removed, remove_why = remove_snapshot(base, snapshot.list)
  return said, if removed then "" else tostring(remove_why) end
end

--- Settles `other` before a run in `root` whose commands may make repositories in `freed`: where no run holds to it,
--- as [`settle_ended`] does; else what its commands made so far is taken aside, that in `root` and on the way to it
--- alone where `root` lies below. A line for each thing, why the run is refused or "", and the [`Policy.Snapshot`]
--- `list` of a run still live.
local function settle(other: Other, root: string, freed: {string}): {string}, string, string?
  local path = other.base .. ".lock"
  local fd, open_why = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then return {}, path .. ": " .. tostring(open_why), nil end
  local alone, _ = sys.flock(fd, "exclusive", 0)
  local said: {string} = {}
  local why = ""
  local list: string? = nil
  -- Read again: the last of its runs may have let go since, and taken aside what there was.
  local snapshot, _ = read_snapshot(other.base .. ".dirs")
  if snapshot == nil or snapshot == false then
    -- Gone, or not to be read: there is nothing to settle by.
  elseif alone then
    said, why = settle_ended(other.base, snapshot, root, freed)
  elseif still_there(snapshot) then
    local all = true
    said, all = take_aside(snapshot, LIVE, freed, "live", if Fs.within(root, snapshot.root) then root else nil end)
    list = snapshot.list
    why = if all then "" else STUCK end
  end
  local _, _ = sys.close(fd)
  return said, why, list
end

--- Holds the name `.git` in `cwd` for one run under --sandbox write, as
--- [`Policy.of`] does, but so that the run can take it away again: where
--- there is none, an empty one is made, and [`Policy.release_git`] removes
--- it at the run's end, when no other run in `cwd` still holds it and it
--- is still empty. Runs in one directory share a lock in `locks` (a
--- directory of the agent's own, which must be there), named by `cwd`'s
--- real name, and a marker beside it says a run made the `.git`, so the
--- last run to end removes it whichever run made it. A `.git` that was
--- there before (a repository's, or an empty one of the person's own) is
--- never removed. Nil and why where the lock cannot be had, or the
--- snapshot below cannot be kept; the caller refuses the run.
---
--- What git takes for a repository's own below `cwd` as the first of
--- them began ([`Policy.git_dirs`]) is kept beside the lock until the
--- last of them lets go, so a later run holds to it too. One left there
--- with no run holding the lock is a run's that ended without letting go
--- (killed, or out of memory): what was made or changed below `cwd` since
--- is taken aside now, before this run starts any command, and `left`
--- says what. That includes a repository the person made in the meantime,
--- which they rename back. One that cannot be renamed refuses the run, and
--- the snapshot stays. So is the snapshot of a run in a directory above
--- `cwd` or below it, which holds a lock of its own there: what its
--- commands made in `cwd` is not taken for the person's, and what they
--- made beside `cwd` waits for a run there. Of a run that is still live,
--- here, above or below, what its commands made so far is taken aside
--- too, and each run is told the directories in which the other's
--- commands may make repositories: `uncapped` holds for every run live in
--- the tree, until each ends. Where what was taken aside is the
--- repository `cwd` is in, the run is refused, so the person can look at
--- it first.
---
--- `opened` are the paths the person granted to be written (--grant with
--- w or c), by their real names: what git's config names in one is theirs
--- to let a command make, and is not taken aside. `uncapped` is
--- [`Policy.Config`]'s: a repository in one is left. `idle` is whether
--- the run starts no command, so the others are not told of `uncapped`.
---
---     local held = assert(Policy.hold_git("/work", "/data/agent"))
---     -- ... the run, under Policy.of("/work", ...) ...
---     Policy.release_git(held)
function Policy.hold_git(cwd: string, locks: string, opened?: {string}, uncapped?: {string},
                         idle?: boolean): (Policy.Held) | (nil, Failure)
  local root, root_why = Fs.absolute(cwd)
  if root == nil then return nil, root_why end
  local freed, freed_why = uncapped_in(root, uncapped)
  if freed == nil then return nil, freed_why end
  local base = base_of(locks, root)
  local lock_path, marker, kept = base .. ".lock", base .. ".made", base .. ".dirs"
  local fd, open_why = sys.open(lock_path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then return nil, Failure.new(tostring(open_why), lock_path) end
  local left: mut {string} = {}
  local function refuse(why: string): (nil, Failure)
    local _, _ = sys.close(fd)
    -- What was taken aside already is still said, after why.
    local lines: mut {string} = { why }
    for _, line in ipairs(left) do
      lines[#lines + 1] = line
    end
    return nil, Failure.new(table.concat(lines, "\n"))
  end
  local function unreadable(why: string): (nil, Failure)
    return refuse(why .. "; remove it, and look below " .. root .. " for a repository before you run git there")
  end
  local function say(lines: {string})
    for _, line in ipairs(lines) do
      left[#left + 1] = line
    end
  end
  local own = root .. "/.git"
  -- The repositories git run here finds, on the way up.
  local had: mut {string} = {}
  local up = root
  while true do
    for _, name in ipairs({ "/.git", "/HEAD" }) do
      local at = (if up == "/" then "" else up end) .. name
      if named_there(at) then had[#had + 1] = at end
    end
    if up == "/" then break end
    up = Fs.dirname(up)
  end
  -- Alone: no other run here is live (a run's lock goes with its
  -- process), so a snapshot there is a run's that never let go. It is
  -- taken up alone, which is rare; the walk of a first run is shared, so
  -- a run that starts meanwhile does not wait on it.
  local alone, _ = sys.flock(fd, "exclusive", 0)
  if alone then
    local stale, stale_why = read_snapshot(kept)
    if stale == nil then return unreadable(tostring(stale_why)) end
    if stale ~= false then
      -- One left in place would be this run's own once the snapshot went:
      -- the snapshot stays until the person removes it.
      local said, why = settle_ended(base, stale, root, freed)
      say(said)
      if why ~= "" then return refuse(why) end
    end
  end
  local others, others_said, others_why = related(locks, root, base)
  if others == nil then return refuse(others_why) end
  say(others_said)
  local lists: mut {string} = {}
  for _, other in ipairs(others) do
    local said, why, list = settle(other, root, freed)
    say(said)
    if why ~= "" then return refuse(why) end
    if list ~= nil then lists[#lists + 1] = list end
  end
  for _, at in ipairs(had) do
    if not named_there(at) then
      return refuse("the repository " .. plain(at) .. " was made by a command of another run, so it is renamed; look at it, and " ..
          "where you trust it, rename it back and run this again")
    end
  end
  -- Shared: other runs here go on; a run letting the .git go takes it alone, briefly.
  local locked, lock_why = sys.flock(fd, "shared", GIT_WAIT_MS)
  if not locked then return refuse(lock_path .. ": " .. tostring(lock_why)) end
  local path = root .. "/.git"
  local status, _ = Fs.status(path)
  if status ~= nil and not status.exists then
    -- Where this process cannot make it (a read-only directory, a link
    -- that leads nowhere), a snippet, which is this user too, cannot either.
    local made, _ = Fs.mkdirs(path, 0x1ed)
    if made then
      local marked, mark_why = Fs.write(marker, root .. "\n")
      if not marked then
        -- Without the marker no run would remove it: take it back now.
        local _, _ = sys.rmdir(path)
        return refuse(marker .. ": " .. tostring(mark_why))
      end
    end
  end
  -- The first run here to keep what it found, before its commands run,
  -- is the one every later run holds to: the snapshot is made new or
  -- not at all, so one taken after another run's commands began is
  -- dropped for the one taken before.
  local held, held_why = read_snapshot(kept)
  if held == nil then return unreadable(tostring(held_why)) end
  local joined = held ~= false
  local before: Policy.Snapshot
  if held ~= false then
    before = held
  else
    local found, found_why = snapshot_of(root, base, opened or {}, freed)
    if found == nil then return refuse(tostring(found_why)) end
    local wrote, write_why = write_snapshot(kept, found)
    if wrote then
      before = found
    elseif write_why.errno ~= sys.EEXIST then
      return refuse(tostring(write_why))
    else
      local other, other_why = read_snapshot(kept)
      if other == nil then return unreadable(tostring(other_why)) end
      if other == false then return unreadable(kept .. ": gone") end
      before, joined = other, true
    end
  end
  -- What the commands of a run still live here made so far is not this
  -- run's to start over: git's config would be read from it.
  if joined then
    local leads = before.names[own]
    if (leads ~= nil and changed_at(root, own, leads) ~= nil) or
        (named_there(own) and not is_empty_dir(own) and identity_of(own) ~= before.own) then
      return refuse("a command of another run here changed where " .. own .. " leads; end that run first")
    end
    local said, all = take_aside(before, LIVE, freed, "live")
    say(said)
    if not all then return refuse(STUCK) end
  end
  -- Each run is told what the others' commands may make, once this one is not refused.
  local uncaps: mut {string} = if idle == true then {} else { table.unpack(freed) } end
  for _, list in ipairs(lists) do
    for _, dir in ipairs(read_list(list).uncapped) do
      uncaps[#uncaps + 1] = dir
    end
    local told, told_why = add_to_list(list, "uncap", if idle == true then {} else freed end)
    if not told then return refuse(tostring(told_why)) end
  end
  local told, told_why = add_to_list(before.list, "uncap", uncaps)
  if not told then return refuse(tostring(told_why)) end
  return { lock = fd, path = path, marker = marker, before = before, left = left }
end

--- Lets go of the `.git` `held` holds ([`Policy.hold_git`]): where no
--- other run in its directory holds it, a run made it and it is still
--- empty, it is removed; one that now holds anything (a `git init` of the
--- person's own) stays. The lock is let go either way. Nothing a run's
--- sandbox started outlives the name: on Linux its root and pid namespace
--- end with the run (and with the agent, by PR_SET_PDEATHSIG); on macOS
--- the caller first ends what the run's mark finds
--- ([`Sandbox.end_marked`]), and does not call this where that fails, so
--- the next run here takes aside what such a process made; Seatbelt holds
--- the cap by the path, which a removed `.git` keeps.
---
--- A repository below the working directory that was not there when the
--- first live run here began, or is not the one that was
--- ([`Policy.git_dirs`]: a `.git` link swapped for a directory, a
--- `commondir` added beside a `HEAD`),
--- is taken aside, not removed: its `.git`, or the `HEAD` of a bare
--- layout, is renamed `<name>.refused`, so git run there neither obeys
--- its config nor runs its hooks (a command under --sandbox write cannot
--- write .git, and could otherwise make one beside it). Returns a line
--- for each, saying what was moved where, one for a directory a command
--- closed to listing. So is a hooks directory or a config file that
--- git's config names ([`Policy.Held`] `names`), where a command made it
--- or changed where it leads (the link it made, where it is one), and the
--- working directory's own `.git` file where the gitdir or the common dir
--- it names is now another. A session takes aside what is new after each
--- command ([`Policy.sweeper`]); until then git run there by anyone else
--- (a person, an editor) obeys what a command made. The agent's own
--- Host.git runs no git program. The last run to let go removes the
--- snapshot it held to, unless a repository could not be renamed: the
--- next run here then tries again, and is refused until it can.
function Policy.release_git(held: Policy.Held): {string}
  local said, all = take_aside(held.before, "a command", {})
  -- Alone, or not at all: another run here still needs the name held.
  local alone, _ = sys.flock(held.lock, "exclusive", 0)
  if alone then
    -- Kept where one could not be renamed, so the next run here holds to
    -- it and does not take that repository for one that was there.
    if all then
      local base = held.marker:sub(1, #held.marker - #".made")
      local _, _ = remove_snapshot(base, held.before.list)
    end
    if is_file(held.marker) then
      -- rmdir refuses one that holds anything, so nothing of the person's goes.
      local _, _ = sys.rmdir(held.path)
      -- The marker stays only while an empty .git it names is still there.
      local left, _ = Fs.list(held.path)
      if left == nil or #left > 0 then local _, _ = Fs.remove(held.marker) end
    end
  end
  local _, _ = sys.close(held.lock)
  return said
end

--- What a session under a run that holds `cwd` ([`Policy.hold_git`], with the same `locks`) calls after each command: it
--- takes aside each repository, and each hooks directory or config file git's config names, that was not there when the
--- run began, as [`Policy.release_git`] does at the end, so a person's git or an editor's meets it for no longer than
--- the command ran. It returns a line for each; what could not be taken aside is said once. An entry that was there and
--- leads elsewhere now is left to the run's end. Make it before the session starts a command: what this process sees
--- then of what was there (a root of its own may not show where a link leads) is what it compares with. It does
--- nothing where no run holds `cwd`.
---
---     local sweep = Policy.sweeper("/work", "/data/agent")
---     for _, line in ipairs(sweep()) do print(line) end
function Policy.sweeper(cwd: string, locks: string): function(): {string}
  local none: {string} = {}
  local function nothing(): {string} return none end
  local root, _ = Fs.absolute(cwd)
  if root == nil then return nothing end
  local kept, _ = read_snapshot(base_of(locks, root) .. ".dirs")
  if kept == nil or kept == false then return nothing end
  local now = Policy.git_dirs(root)
  local dirs: mut {string: string} = {}
  for path, identity in pairs(kept.git_dirs) do
    dirs[path] = now.identity[path] or identity
  end
  local closed: mut {string: boolean} = {}
  for dir, _ in pairs(kept.closed) do
    closed[dir] = true
  end
  for _, dir in ipairs(now.unlisted) do
    closed[dir] = true
  end
  local names: mut {string: string} = {}
  for name, _ in pairs(kept.names) do
    names[name] = leads_of(root, name)
  end
  local before: Policy.Snapshot = { ...kept, own = identity_of(root .. "/.git"), git_dirs = dirs, closed = closed,
    names = names }
  local stuck: mut {string: boolean} = {}
  return function(): {string}
    local said, all = take_aside(before, "a command", {}, "live")
    if all then return said end
    local fresh: mut {string} = {}
    for _, line in ipairs(said) do
      if stuck[line] == nil then fresh[#fresh + 1] = line end
      stuck[line] = true
    end
    return fresh
  end
end

--- The bytes the files under `dir` hold, links not followed.
local function size_of(dir: string): integer
  local files, _ = Fs.walk(dir)
  local total = 0
  for _, f in ipairs(files or {}) do
    local st, _ = Fs.stat(dir .. "/" .. f)
    if st ~= nil then total = total + st.size end
  end
  return total
end

--- `n` bytes, as a person reads them.
local function bytes(n: integer): string
  if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
  if n < 1024 * 1024 * 1024 then return string.format("%.1f MB", n / (1024 * 1024)) end
  return string.format("%.1f GB", n / (1024 * 1024 * 1024))
end

--- What the merged policy `p` lets the tools reach, a line each, for
--- `cosmic agent policy`; `home` is the sandbox's kept home, shown with
--- what it holds.
function Policy.describe(p: Sandbox.Policy, home?: string): {string}
  local out: mut {string} = {}
  local setup = p.setup or {}
  local set = setup.set_env or {}
  local kept = set["HOME"]
  if home ~= nil and kept ~= nil then
    local real, _ = Fs.absolute(home)
    if real == kept then
      out[#out + 1] = string.format("home: %s, kept between sessions, %s (cosmic agent policy clear-home empties it)", kept,
        bytes(size_of(kept)))
    end
  end
  local connect = Sandbox.connects(p)
  local alone = if #Sandbox.loopback(p) > 0 then "none but a loopback of the command's own" else "none" end
  out[#out + 1] = "network: " .. (if #connect > 0 then table.concat(connect, " ") else alone end)
  out[#out + 1] = "grants (r reads, w writes, x runs, c creates and removes):"
  local grants: mut {Sandbox.Path} = {}
  for _, g in ipairs(Sandbox.paths(p)) do
    grants[#grants + 1] = g
  end
  table.sort(grants, function(a: Sandbox.Path, b: Sandbox.Path): boolean
    return a.path < b.path
  end)
  for _, g in ipairs(grants) do
    out[#out + 1] = string.format("  %-5s %s", g.letters, g.path)
  end
  local caps = Sandbox.caps(p)
  if #caps > 0 then
    out[#out + 1] = "caps (no more than these letters, there and beneath):"
    for _, cap in ipairs(caps) do
      out[#out + 1] = string.format("  %-5s %s", cap.letters, cap.at_most)
    end
  end
  local profiles = Sandbox.profiles(p)
  if #profiles > 0 then out[#out + 1] = "profiles: " .. table.concat(profiles, " ") end
  if setup.tmp == true then
    local runs = false
    for _, g in ipairs(grants) do
      if g.path == kept and g.letters == "rwxc" then runs = true end
    end
    out[#out + 1] = "tmp: a fresh /tmp for each command, removed after it" ..
      (if runs then "; with --commands, TMPDIR is a fresh directory in the home, where programs run" else "" end)
  end
  out[#out + 1] = "calls: " .. table.concat(Sandbox.calls(p), " ")
  out[#out + 1] = "isolate: " .. (if p.isolate ~= nil then table.concat(p.isolate, " ") else "none" end)
  local limits = p.limits
  if limits ~= nil and limits.processes ~= nil then
    out[#out + 1] = "processes: at most " .. tostring(limits.processes)
  end
  if limits ~= nil and limits.open_files ~= nil then
    out[#out + 1] = "open files: at most " .. tostring(limits.open_files) .. " in each process"
  end
  out[#out + 1] = "env passed on: " .. table.concat(Sandbox.env(p), " ")
  local names: mut {string} = {}
  for k, _ in pairs(set) do
    names[#names + 1] = k
  end
  table.sort(names)
  for _, k in ipairs(names) do
    out[#out + 1] = string.format("env set: %s=%s", k, set[k])
  end
  return out
end

return Policy
