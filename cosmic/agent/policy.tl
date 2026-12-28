--- @public
--- Builds the [`cosmic.sandbox`] policy for `cosmic agent`'s tools from the working directory and the user's flags.
--- run's worker runs under this policy as this program and needs no grant for it (`cosmic docs cosmic.agent.worker`).
--- Commands started by Host.bash with --commands run under it too.
---
---     local p = assert(Policy.of("/work", { mode = "write", network = false, grants = {} }))
---     assert(Sandbox.permits(p, "/work/a.txt", "write"))
---
--- The tools run in a sandbox (cosmic.sandbox) unless --sandbox off is given. `cosmic agent policy` prints the policy
--- for the current directory, path by path, with the same flags:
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
--- Host programs are granted read and execute access. They include the system directories (/usr, /bin, /lib, and
--- files libc reads) and each directory on PATH. A bin or sbin directory also grants its parent prefix (/usr/local,
--- /opt/homebrew, /opt/node22) so its programs can find their libraries, if the prefix is at least two levels deep,
--- outside your home, and does not contain the working directory. Otherwise, only the bin directory is granted
--- (~/.local/bin).
---
--- Regardless of PATH, a directory is not granted if it is or contains the working directory or your home (/, $HOME),
--- or lies in the agent's own data or cache. A Nix profile also grants /nix/store. Files a program needs in your home
--- outside its bin directory (~/.rustup for rustup's cargo) require --grant.
---
--- A command gets your PATH with each directory resolved to its real path, because a symlink to a directory
--- (/opt/maven) is not granted. Any entry reached through a symlink leading out of the working directory, the home,
--- or a --grant is skipped, because a command may have created the link. `cosmic agent` warns about this on startup.
--- Put the real path in PATH to include it. Programs may map executable memory (the jit promise), as node, java, and
--- other JIT compilers do.
---
--- Snippets run under this policy. On Linux, they run in their own root (where ungranted paths do not exist) and PID
--- namespace, limited to 512 processes. On macOS, they run under Seatbelt. Each process can open at most 4096 files.
---
--- TMPDIR is a fresh temporary directory. With --commands, it lives inside the commands' home (below) so programs
--- written there can run. The environment passes only PATH, LANG, LC_ALL, and TERM (not JAVA_HOME or similar
--- variables), so none of your keys reach a command. With --network, SSL_CERT_FILE is also passed and the file it
--- names is granted read access. On Linux, USER and LOGNAME are set to agent.
---
--- Commands have their own home directory, kept across sessions ($XDG_CACHE_HOME/cosmic/agent/home, or
--- ~/.cache/cosmic/agent/home). It serves as HOME, and its .cache serves as XDG_CACHE_HOME, so tool state outlives a
--- command (cosmic's binary, pip, go, npm, and cargo caches and modules). The directory is mode 0700 for your user,
--- and is read and execute only under --sandbox read. The first download needs --network, and later runs reuse the
--- cached files.
---
--- Every session in every directory shares this home. What one session's commands leave there, another session's
--- commands may run, including dotfiles (a ~/.gitconfig alias, a .bashrc, an .npmrc), even under --sandbox read. Keep
--- no secrets in it, and trust it no more than the least trusted repository the agent writes in. Run
--- `cosmic agent policy clear-home` to start clean. `cosmic agent policy` creates the home if it does not exist. If
--- no cache directory exists, HOME is the sandbox's fresh /tmp on Linux, and unset on macOS.
---
--- In a cosmic checkout under --sandbox write, the pinned release and zig in your own cosmic cache (its bootstrap and
--- zig directories) are granted read access, and COSMIC_CACHE_SEED points to that cache. bin/cosmic then copies them
--- into the commands' home and builds without --network.
---
--- With --commands under --sandbox write, TMPDIR is a directory in the commands' home (agent-tmp.XXXXXX/tmp), created
--- for the session's run worker and removed with it ([`cosmic.agent.worker`]). This lets a test or build write and
--- run a program in its temporary directory, since /tmp does not allow executing files. Like the rest of the home, it
--- is visible to other sessions running at the same time.
---
--- A command cannot create a nested sandbox. On Linux, Landlock restricts the command alongside its own root, and a
--- process under Landlock cannot create a new root. `cosmic test` notes this and runs its tests unsandboxed inside
--- the command's existing sandbox. A command also cannot create a unix socket.
---
--- On Linux, a command gets its own loopback interface (127.0.0.1), so it can start and call a local server during
--- tests. Host services are not reachable on it unless --connect names them by address (127.0.0.1:PORT), which goes
--- through the relay. A program that honors the proxy variables then sends every 127.0.0.1 port to the relay,
--- including its own server.
---
--- Commands can modify a repository in the working directory, including .git, so they can run git, commit, clone, and
--- create repositories. A command can therefore leave a hook or a setting such as core.fsmonitor that your next git
--- command runs outside the sandbox with your rights. The same applies to any script or source file the command
--- changed when you next run or build the project: in a cosmic checkout, bin/cosmic rebuilds itself from those
--- sources. After an untrusted run, inspect .git/hooks, .git/config, and the changed files, or use --sandbox read.
---
--- In a git worktree (where .git is a "gitdir: path" file) or a submodule, the referenced git directories get the
--- same access as the working directory if they use standard git names (.git, name.git, .bare, or inside one) and
--- point back to the worktree. Any other name requires --grant.
---
--- The binary running the agent is granted read and execute access. If it lives in the working directory
--- (./bin/cosmic), its parent directory (./bin) is capped to rx. A running program loads modules from its own file on
--- demand, so a snippet that modified the binary would run code as the agent.
---
--- A command's process group ends when the command exits, times out, or the turn stops. On Linux, processes started
--- outside the group end too, and nothing outlives the command in its own root.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local PlantedLink = require("internal.cosmic.planted_link")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")

local record Policy
  --- Policy configuration requested by the user.
  record Config
    --- Sandbox mode: "write" (default) allows reading and writing the working directory, "read" allows reading only,
    --- and "off" disables the sandbox.
    mode: string
    --- Whether snippets may reach the network (grants `*:*`).
    network: boolean
    --- Additional `connect` targets as `host:port` ([`Sandbox.Policy`]). An explicit IP address (including loopback
    --- or private addresses, such as `--connect 127.0.0.1:8123` for a local server) is reachable. A hostname reaches
    --- public addresses only.
    connect?: {string}
    --- Whether the user is prompted for targets not granted above ([`cosmic.child`]'s `ask_connect`). When true,
    --- tools also receive `cert_file`, as with `network`.
    asks?: boolean
    --- Additional path grants, each with permission letters from "rwxc", relative to the working directory or
    --- absolute. Each is granted by its real path. A path is refused if it passes through a symlink that an earlier
    --- snippet may have planted beneath the working directory, the kept home, or another grant and that leads outside
    --- it.
    grants: {Sandbox.Path}
    --- On macOS, the mark that finds the processes of the run's commands
    --- at its end ([`Sandbox.mark`]).
    mark?: string
    --- The author and committer for commits made by commands (sets GIT_AUTHOR_ and GIT_COMMITTER_ NAME and EMAIL,
    --- since commands do not read your git config). Nil uses the repository's config alone.
    person?: Git.Person
    --- A persistent home directory for the sandbox. Commands get it as HOME and its .cache as XDG_CACHE_HOME, so tool
    --- downloads and builds (cosmic, pip, go, npm) outlive a command. It is granted read, write and execute (read and
    --- execute only in read mode), created if missing, and restricted to its owner (0700). If nil, HOME is the
    --- sandbox's fresh /tmp on Linux.
    home?: string
    --- The user's cosmic cache directory (~/.cache/cosmic). In a cosmic checkout in write mode with a `home`, its
    --- `bootstrap` and `zig` directories are granted read-only and COSMIC_CACHE_SEED is set to it. That lets
    --- bin/cosmic copy the pinned release and zig instead of downloading them. Nothing else in it is granted.
    seed?: string
    --- The PATH given to commands. Each absolute directory in it is granted read and execute, so host programs
    --- (/usr/local, /opt/homebrew, a Nix profile) run alongside system ones.
    path?: string
    --- The user's home directory. Inside it, only the directories in PATH are granted, not their parent directories.
    user_home?: string
    --- Directories that no PATH entry or grant may reach, and that the working directory may not contain: the agent's
    --- data, cache and MCP config directories.
    kept_out?: {string}
    --- The user's $SSL_CERT_FILE. With `network`, tools receive it and can read it, so requests through a proxy that
    --- signs with its own root are trusted. It must be an existing file outside `kept_out`. A missing path, or one
    --- reached through a link that leads out of the working directory, the home or a grant (as with `path`), is
    --- omitted.
    cert_file?: string
    --- The program that runs the agent (Proc.executable). If a writable grant contains it, the entry beneath that
    --- grant holding it is capped to rx so a snippet cannot patch the running agent (see the module's notes). If no
    --- grant contains it, it is granted rx so commands can run `cosmic` by its path.
    executable?: string
  end

  --- What the agent's own process needs beside what it starts, for
  --- [`Policy.session`].
  record Session
    --- Directories the agent reads, writes and creates in: its sessions database directory and its cache directory.
    --- Each must exist.
    keeps: {string}
    --- Files the agent reads: instructions files above the working directory, the MCP config, the identity token file
    --- and certificates.
    reads: {string}
    --- Hosts and ports the agent connects to: the API host and port, and MCP servers with a URL.
    connect: {string}
    --- The variables passed on to it, by name.
    env: {string}
    --- More variables set for it, beside `COSMIC_AGENT_HELD`.
    set_env?: {string: string}
    --- The sandbox policy for each stdio MCP server the agent starts.
    servers: {Sandbox.Policy}
  end

end

--- The modes, as --sandbox names them.
local MODES <const>: {string: boolean} = { write = true, read = true, off = true }
--- The most processes and threads one snippet's worker may run at once.
local PROCESSES <const> = 512
--- The most open file descriptors each sandboxed process may hold, up to this process's limit. The default policy
--- limit of 1024 is too low for a cold zig build, including cosmic's own.
local OPEN_FILES <const> = 4096

-- What most programs read beyond the system profile, where the host has it.
local READS <const>: {string} = { "/etc/ssl", "/etc/ca-certificates", "/etc/pki", "/etc/resolv.conf", "/etc/hosts",
  "/etc/gitconfig", "/usr/share/zoneinfo" }

local darwin <const> = Sandbox.on_macos

--- Subdirectories of COSMIC_CACHE_SEED that bin/cosmic copies: pinned releases (bin/cosmic-bootstrap) and pinned zigs
--- (internal/build/zig_fetch.tl).
local SEEDS <const>: {string} = { "bootstrap", "zig" }

--- Returns whether a file exists at `path`; false if missing or inaccessible.
local function is_file(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists and not status.is_dir
end

--- Returns whether a directory exists at `path`; false if missing or inaccessible.
local function is_dir(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.is_dir
end

--- Returns `path` as an absolute path with links resolved as far as it exists: the longest existing prefix is
--- resolved, and the remaining segments are appended as written (with no "." or "..").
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

--- Returns `path` resolved relative to `root`, or `path` itself if it is absolute.
local function whole_from(root: string, path: string): string
  return if path:sub(1, 1) == "/" then path else root .. "/" .. path end
end

--- Returns whether `dir` is named like a git repository (`.git`, `project.git` or `.bare`) or lies inside one (such
--- as a submodule). A command with write access in one run could disguise another directory as the working
--- directory's repository, which every later run is granted. A directory with another name may hold unrelated user
--- files, so it is granted only when explicitly named.
local function named_as_git(dir: string): boolean
  for name in dir:lower():gmatch("[^/]+") do
    if name:sub(-4) == ".git" or name == ".bare" then return true end
  end
  return false
end

--- Returns the repository directories for a git worktree at `root`, when they lie outside `root` ([`Git.outside`])
--- and have a git repository name.
local function worktree_dirs(root: string): {string}
  local dirs = Git.outside(root)
  return if named_as_git(dirs[#dirs] or "") then dirs else {} end
end

--- Returns [`OPEN_FILES`], or this process's soft limit if lower. Using the existing soft limit avoids macOS refusing
--- a higher limit that its hard limit allows (kern.maxfilesperproc), which would prevent any command from starting.
local function open_files(): integer
  local held, _ = sys.getrlimit(sys.RLIMIT_NOFILE)
  return if held ~= nil then math.min(held.soft, OPEN_FILES) else OPEN_FILES end
end

--- The variables by which git, and [`cosmic.git`], commit as `person`.
function Policy.commits_as(person: Git.Person): {string: string}
  return { GIT_AUTHOR_NAME = person.name, GIT_AUTHOR_EMAIL = person.email, GIT_COMMITTER_NAME = person.name,
    GIT_COMMITTER_EMAIL = person.email }
end

--- Returns the extra environment variables set for sandbox commands beyond those passed through. Sets a dedicated
--- home instead of the user's (the persistent `home`, or the fresh /tmp on Linux), and sets a user name on Linux so
--- user lookups (getpass.getuser) work. Also sets `path` (real directory names for PATH, which the sandbox shows when
--- a link like /opt/maven is absent) and `seed` (the user's cosmic cache, [`Policy.Config`]).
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

--- Returns `path` with each absolute directory replaced by its real path.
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

--- Returns the roots used to check links for granted paths ([`PlantedLink.walk`]): the working directory `root`, the
--- persistent home (which an earlier run may have written regardless of this run's mode), and each grant in `config`.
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

--- Returns the unique real directories for programs in `path`. A bin or sbin directory brings its parent prefix
--- (/usr/local, /opt/homebrew, /opt/node22) so programs find their libraries and symlink targets. The prefix is used
--- only when `user_home` is known and the prefix is at least two levels deep, outside `user_home`, and holds nothing
--- in `guarded`. Otherwise only the directory itself is used. Any directory that matches or holds an entry in
--- `guarded` (the working directory, the user's home), or overlaps `kept_out` (the agent's data and cache), is
--- skipped. A PATH of / or $HOME therefore grants nothing. A Nix profile's links lead into /nix/store, which is
--- included with it. An entry reached through a link leading out of `roots` ([`PlantedLink.walk`]) is skipped. An
--- entry that is itself a root brings its prefix only by its own name.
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
  -- Skip directories already granted by the system or contained in another granted directory.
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

--- Returns the grants of `config` in `root` by their real paths, or nil and a failure if one is refused. Starting a
--- sandbox also refuses planted links, which a resolved path would hide, so each grant is walked here by its given
--- name against `roots`.
local function opened_by(root: string, config: Policy.Config, roots: {PlantedLink.Root}): ({Sandbox.Path}) | (nil, Failure)
  local out: mut {Sandbox.Path} = {}
  for _, g in ipairs(config.grants) do
    local walked = PlantedLink.walk(whole_from(root, g.path), roots)
    if walked.refused ~= "" then
      return nil, Failure.new("--grant " .. g.path .. ": " .. walked.refused .. "; grant the real path")
    end
    -- A missing path keeps its given name so sandbox startup refuses it.
    out[#out + 1] = { path = walked.real or whole_from(root, g.path), letters = g.letters }
  end
  return out
end

--- Returns the real path of `path` (resolved from `cwd`) for the agent to read. Returns nil and ENOENT if the file
--- does not exist. Returns nil and a failure with errno 0 if `path` is reached through a link a command may have
--- planted, matching how `config` grants are refused.
function Policy.reach(cwd: string, config: Policy.Config, path: string): (string) | (nil, Failure)
  local root, root_why = Fs.absolute(cwd)
  if root == nil then return nil, root_why end
  local walked = PlantedLink.walk(whole_from(root, path), planting_roots(root, config))
  if walked.refused ~= "" then return nil, Failure.new(walked.refused, path) end
  if walked.real == nil then return nil, Failure.system(sys.ENOENT, path) end
  return walked.real
end

--- Returns warnings for items [`Policy.of`] omits from `config` in `cwd` even though the environment names them,
--- because a command may have planted a link there. Includes one line for each omitted PATH entry, SSL_CERT_FILE, or
--- worktree repository, stating the reason and what to do. Omits any directory that is still granted through a grant
--- or another entry.
function Policy.left_out(cwd: string, config: Policy.Config): {string}
  local out: mut {string} = {}
  local root, _ = Fs.absolute(cwd)
  if root == nil or config.mode == "off" then return out end
  local roots = planting_roots(root, config)
  local function look(name: string, path: string): string
    local why = PlantedLink.walk(path, roots).refused
    return if why ~= "" then name .. " " .. path .. " is left out: " .. why .. "; name its real path there" else "" end
  end
  -- A directory covered by an executable grant or another valid entry is still available.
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
      -- Report each path once.
      there[#there + 1] = real
    end
  end
  local outside = Git.outside(root)
  local shared = outside[#outside]
  if shared ~= nil and not named_as_git(shared) then
    local granted = false
    for _, g in ipairs(config.grants) do
      if Fs.within(shared, reached(whole_from(root, g.path))) then granted = true end
    end
    if not granted then
      out[#out + 1] = "the repository of this worktree is left out: " .. shared .. " is not named as git names one " ..
        "(.git, name.git or .bare); if that directory is this project's git repository, add --grant " .. shared ..
        (if config.mode == "read" then ":rx" else ":rwxc" end)
    end
  end
  local cert_file = config.cert_file or ""
  if cert_file ~= "" then
    local line = look("SSL_CERT_FILE", whole_from(root, cert_file))
    if line ~= "" then out[#out + 1] = line end
  end
  return out
end

--- Returns the sandbox policy for `config` in `cwd`, or nil and a failure if it cannot be built. Mode off has no
--- policy and fails.
function Policy.of(cwd: string, config: Policy.Config): (Sandbox.Policy) | (nil, Failure)
  if MODES[config.mode] ~= true then return nil, Failure.new("--sandbox is write, read or off") end
  if config.mode == "off" then return nil, Failure.new("--sandbox off has no policy") end
  -- Each by its real name, which Seatbelt matches (macOS's /etc is /private/etc).
  local root, root_why = Fs.absolute(cwd)
  if root == nil then return nil, root_why end
  local roots = planting_roots(root, config)
  local opened, opened_why = opened_by(root, config, roots)
  if opened == nil then return nil, opened_why end
  -- The working directory is granted whole, so one containing a kept-out directory would expose all saved sessions
  -- and the commands' home to tools.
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
      -- Cap the entry directly beneath the grant, not just the file: renaming a parent directory away would let a new
      -- file be created at the old path.
      local entry = real
      while Fs.dirname(entry) ~= held.path and Fs.dirname(entry) ~= entry do
        entry = Fs.dirname(entry)
      end
      if entry ~= held.path then grants[#grants + 1] = { at_most = entry, letters = "rx" } end
    end
  end
  local guarded: mut {string} = { root }
  for _, dir in ipairs(program_dirs(config.path or "", config.user_home, guarded, config.kept_out or {}, roots)) do
    grants[#grants + 1] = { path = dir, letters = "rx" }
  end
  local cert: string? = nil
  local cert_file = config.cert_file
  -- Skip a cert file that is missing, is not a regular file, or is reached through a link leading out of a grant, so
  -- a stale variable does not block every run.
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
    -- Fails if another user owns it; restricts permissions to the owner if it was open to others.
    local held, held_why = Fs.chmod(home, 0x1c0)
    if not held then return nil, Failure.within(held_why, "the sandbox's home") end
    local real, real_why = Fs.absolute(home)
    if real == nil then return nil, Failure.within(real_why, "the sandbox's home") end
    home = real
    grants[#grants + 1] = { path = real, letters = letters }
  end
  -- Only grant seed directories when bin/cosmic would fetch them and has a dedicated home to copy them into. Skip any
  -- directory that is a symlink elsewhere, since it is not at that path in the sandbox.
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
  -- Linux 5.17 and later count processes per sandbox. `uname` reports the release even inside a sandbox with its own
  -- /proc (no /proc/sys).
  local names, _ = sys.uname()
  local counts = linux and names ~= nil and Sandbox.counts_per_namespace(names.release)
  -- Omit nest. Allowing cosmic test to sandbox its tests here gives up Landlock, so files are restricted by the root
  -- alone.
  local calls: {Sandbox.Promise} = { "fork", "fattr", "jit" }
  for _, promise in ipairs(calls) do
    grants[#grants + 1] = { calls = promise }
  end
  local targets = connect_of(config)
  for _, target in ipairs(targets) do
    grants[#grants + 1] = { connect = target }
  end
  -- Give the command its own loopback-only network so server tests can run. A command with connect targets already
  -- has its own network, where a target may name 127.0.0.1. macOS uses only the host network.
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
    -- On Linux, give the sandbox its own root: ungranted paths do not exist, and the sandbox owns granted paths
    -- regardless of who runs the agent. macOS has no namespaces for this.
    isolate = if linux then { "file" } else nil end,
    limits = { processes = if counts then PROCESSES else nil end, open_files = open_files() },
  }
  local merged, why = Sandbox.union(own)
  if merged == nil then return nil, why end
  return merged
end

--- Returns the Linux sandbox policy for the agent's own process, wrapping `tools`. It gives the agent its own root
--- containing everything granted to `tools` and the MCP servers it starts (a child inherits its parent's
--- restrictions). It also grants what the agent keeps and reads, the system calls that the tools and servers may
--- make, and nest so it can build child roots. It allows connections to the API and to what the tools and servers
--- reach. It sets `COSMIC_AGENT_HELD` so the agent does not sandbox itself again.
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
      -- A grant with `from` exposes the host path `from`, so the agent's root keeps it at that path.
      grants[#grants + 1] = { path = g.from or g.path, letters = g.letters }
    end
    for _, promise in ipairs(Sandbox.calls(policy)) do
      grants[#grants + 1] = { calls = promise }
    end
    for _, target in ipairs(Sandbox.connects(policy)) do
      grants[#grants + 1] = { connect = target }
    end
    -- The server sandbox's relay sends credential requests through the session sandbox's relay. The agent starts that
    -- relay and holds the credential value.
    for _, held_back in ipairs(Sandbox.credentials(policy)) do
      grants[#grants + 1] = { connect = held_back.host .. ":443" }
    end
    for _, profile in ipairs(Sandbox.profiles(policy)) do
      grants[#grants + 1] = { profile = profile }
    end
  end
  -- Caps on `tools` apply to the agent and its servers too, because the agent has no reason to write those paths.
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

--- Returns the total size in bytes of files under `dir`, without following links.
local function size_of(dir: string): integer
  local files, _ = Fs.walk(dir)
  local total = 0
  for _, f in ipairs(files or {}) do
    local st, _ = Fs.stat(dir .. "/" .. f)
    if st ~= nil then total = total + st.size end
  end
  return total
end

--- Formats `n` bytes as a human-readable string.
local function bytes(n: integer): string
  if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
  if n < 1024 * 1024 * 1024 then return string.format("%.1f MB", n / (1024 * 1024)) end
  return string.format("%.1f GB", n / (1024 * 1024 * 1024))
end

--- Returns lines describing what the merged policy `p` lets tools reach, for `cosmic agent policy`. If `home` is the
--- sandbox's kept home directory, includes it with its size.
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
