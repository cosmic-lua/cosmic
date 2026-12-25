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
--- A repository in the working directory is the commands' to change, its
--- .git too: they run git, commit, clone and make repositories. So a
--- command may leave a hook, or a setting such as core.fsmonitor, that
--- your next git command there runs outside the sandbox, with your
--- rights. Look at .git/hooks and .git/config after a run you do not
--- trust, or run with --sandbox read. In a git worktree, whose .git is a
--- file ("gitdir: path"), the gitdir it names and the common git dir that
--- gitdir's commondir names are granted as the working directory is, but
--- only as git links them: the gitdir is <common>/worktrees/<name>, and
--- its gitdir file names this .git back; anything else grants nothing.
--- Host.git_push, which the agent's own process serves, refuses a
--- repository that leads elsewhere ([`Policy.foreign`]).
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
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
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
    --- Who the commits of the commands are by: their GIT_AUTHOR_ and GIT_COMMITTER_ NAME and EMAIL, as your own git
    --- config, which they do not read, would say. Nil for the repository's config alone.
    person?: Git.Person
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

--- The first line of `text`, its surrounding space trimmed.
local function first_line(text: string): string
  local line = text:match("^[^\r\n]*") or ""
  return line:match("^%s*(.-)%s*$") or ""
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

--- Whether `path` lies in one of `dirs`.
local function in_any(path: string, dirs: {string}): boolean
  for _, dir in ipairs(dirs) do
    if Fs.within(path, dir) then return true end
  end
  return false
end

--- The refusals a sandbox's read-only hold gives a write: a read-only mount (Linux's own root), Landlock's and
--- Seatbelt's refusals.
local REFUSALS <const>: {string: boolean} = { EROFS = true, EACCES = true, EPERM = true }

--- Why a snippet's write of `path` failed with `why`, where the policy [`Policy.of`] made in --sandbox write for the
--- working directory `root` holds that path read-only (a checkout's launcher, or a source the tool rebuilds itself from): which name holds it, why, and the `--grant` that reopens it,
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

--- `path` as a name from `root`: itself where it is absolute.
local function whole_from(root: string, path: string): string
  return if path:sub(1, 1) == "/" then path else root .. "/" .. path end
end

--- Where the git worktree checked out at `root` keeps its repository:
--- the gitdir its .git file names and the common git dir that gitdir's
--- commondir names, each as its real name. Both are trusted only as git
--- links them, since the sandbox can write `root/.git` and the gitdir:
--- the gitdir is <common>/worktrees/<name>, and its own gitdir file
--- names `root/.git` back; or it has no commondir, and its core.worktree
--- names `root`, as a submodule's does. Empty otherwise, and where .git
--- is a directory (a plain checkout's, in `root` already).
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
  if common_text == nil then
    local config, _ = Git.config_paths({ gitdir .. "/config", gitdir .. "/config.worktree" })
    local top, _ = sys.realpath(root)
    for _, tree in ipairs(if config ~= nil then config.worktrees else none end) do
      local named_back, _ = sys.realpath(whole_from(gitdir, tree))
      if top ~= nil and named_back == top then return { gitdir, gitdir } end
    end
    return none
  end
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

--- The variables by which git, and [`cosmic.git`], commit as `person`.
function Policy.commits_as(person: Git.Person): {string: string}
  return { GIT_AUTHOR_NAME = person.name, GIT_AUTHOR_EMAIL = person.email, GIT_COMMITTER_NAME = person.name,
    GIT_COMMITTER_EMAIL = person.email }
end

--- What the sandbox's commands are given, past the variables passed on:
--- a home of their own, not the user's (the kept `home`, else on Linux
--- its fresh /tmp), and on Linux a name, so user lookups
--- (getpass.getuser) work; and `path`, PATH as its directories' real
--- names, which the sandbox shows where a link to one (/opt/maven) is
--- not there; and `seed`, the user's cosmic cache ([`Policy.Config`]).
local function env_of(linux: boolean, home?: string, path?: string, cert?: string, seed?: string,
                      person?: Git.Person): {string: string}?
  local out: mut {string: string} = {}
  if path ~= nil then out["PATH"] = path end
  if cert ~= nil then out["SSL_CERT_FILE"] = cert end
  if seed ~= nil then out["COSMIC_CACHE_SEED"] = seed end
  if linux then out["HOME"], out["USER"], out["LOGNAME"] = "/tmp", "agent", "agent" end
  if home ~= nil then out["HOME"], out["XDG_CACHE_HOME"] = home, home .. "/.cache" end
  if person ~= nil then
    for name, value in pairs(Policy.commits_as(person)) do
      out[name] = value
    end
  end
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

--- What in the git directory `dir` may lead elsewhere, or nil: a link (a name in it but `hooks`, one in its `objects`, any
--- beneath its `refs` and `logs`), a directory of those that cannot be listed, or another repository's objects.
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
  if is_file(dir .. "/objects/info/alternates") then
    return dir .. "/objects/info/alternates names another repository's objects: run git repack -a -d there, then remove it"
  end
  return nil
end

--- Why the agent's own process does not push from `repo`, and how a person mends it; nil where it does. A command may
--- change the repository, and this process sees more than a command does, so it reads no other through it. It takes one git
--- set up for its worktree: the worktree's `.git` directory, or one outside the worktree that names it back, a linked
--- worktree's by its gitdir file ([`worktree_dirs`]), any other's (a submodule's) by core.worktree. Nor may it hold
--- what leads elsewhere ([`leads_out`]). It judges the directories `repo` uses, not what `.git` reads as here.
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
    local named = worktree_dirs(root)
    if named[1] ~= gitdir or named[2] ~= common then
      if common ~= gitdir then
        return dotgit .. " names " .. gitdir .. ", a linked worktree's directory whose gitdir file does not name " ..
          root .. ": run git worktree repair in " .. root
      end
      return dotgit .. " names " .. gitdir .. ", whose core.worktree does not name " .. root ..
        ": where it is this directory's repository, run git config core.worktree " .. root .. " there"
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
  if config.mode == "off" then return nil, Failure.new("--sandbox off has no policy") end
  -- Each by its real name, which Seatbelt matches (macOS's /etc is /private/etc).
  local root, root_why = Fs.absolute(cwd)
  if root == nil then return nil, root_why end
  local roots = planting_roots(root, config)
  local opened, opened_why = opened_by(root, config, roots)
  if opened == nil then return nil, opened_why end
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
  for _, dir in ipairs(worktree_dirs(root)) do
    grants[#grants + 1] = { path = dir, letters = letters }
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
    setup = { tmp = true, set_env = env_of(linux, home, if config.path ~= nil then real_path(config.path) else nil end, cert, seed, config.person),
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
---     local p = assert(Policy.session(tools, { keeps = {}, reads = {},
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
  -- What a cap holds the tools to holds the agent and its servers too: it has no cause to write it.
  for _, cap in ipairs(Sandbox.caps(tools)) do
    grants[#grants + 1] = cap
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
