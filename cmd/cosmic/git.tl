--- `cosmic git`: from clone to pull request without git installed. [`cosmic.git`] reads and writes the repository,
--- [`cosmic.github`] opens the pull request, and this module parses the command line and prints the result. The
--- commands and their arguments match git's.
---
--- A repository on github.com is reached over git's protocol, except in a browser (the wasm build), where
--- [`cosmic.github_carrier`] uses the API. The token (`GITHUB_TOKEN`, or `GH_TOKEN`) is sent only to GitHub and never
--- appears in any message.
---
--- Before each step that waits for the remote, `push` and `pr` name it on standard error, so that a run which is cut
--- off tells how far it came.
---
--- Names, messages and changes are untrusted text. On a terminal, bytes the terminal would act on are escaped. To a
--- pipe, a diff goes as is.
---
--- Exits 0 on success, 2 on a refused command line, and 5 when the operation fails. Complaints go to standard error
--- as `cosmic: git: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Verb = require("cmd.cosmic.help.git")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Github = require("cosmic.github")
local GithubCarrier = require("cosmic.github_carrier")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Proc = require("cosmic.proc")
local TerminalText = require("cosmic.terminal_text")
local Time = require("cosmic.time")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic git` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads, writes and sends: what a test stands in for.
  record Io is bare.Io
    --- The directory it runs in.
    cwd: string
    --- The token for GitHub, "" for none.
    token: string
    --- Whether github.com is reached by its API alone, as from a browser.
    api: boolean
    --- Whether standard output is a terminal.
    terminal: boolean
    --- Shows how many parts of a fetch or push over GitHub's API are done ([`GithubCarrier.Options.progress`]).
    progress: function(done: integer, of: integer, part: GithubCarrier.Part)
    --- Sends a request to GitHub's API: [`Http.request`].
    request: Github.Request
    --- The file `config --global` writes: `~/.gitconfig`.
    global_config: string
  end
end

--- How long one request may take.
local TIMEOUT <const> = Clock.minutes(5)
--- The least time between two lines of progress where standard error is no terminal.
local TOLD_EVERY <const> = Clock.seconds(5)

local type Say = function(line: string)

--- One run: where it writes, and what it complains and refuses through.
local record Run
  to: verb.Io
  complain: Say
  --- Refuses the line of the command named.
  misused: function(line: string): integer
  line: Flags.Parsed
end

--- `text` on one line, safe on a terminal.
local function plain(text: string): string
  return TerminalText.escape(text, { strict_utf8 = true })
end

--- Returns `path`, resolved against the run's directory if it is relative.
local function from(to: verb.Io, path: string): string
  return if path:sub(1, 1) == "/" then path else to.cwd .. "/" .. path end
end

--- Reports `why` and returns the exit code.
local function undone(run: Run, why: Failure): integer
  run.complain((why.message:gsub("^git: ", ""):gsub("^github: ", "")))
  -- What a sign-in in the browser may lack.
  if run.to.api and run.to.token ~= "" then
    if why.code == 401 then
      run.complain("you are not signed in to GitHub, or the sign-in has ended")
    elseif why.code == 403 or why.code == 404 then
      run.complain("you may not be signed in to GitHub; if you are, the App may not be on this " ..
          "repository: choose it at " .. require("cosmic.factotum.srv").GITHUB.install)
    end
  end
  return bare.undone
end

--- Tells on standard error that `step` begins.
local function begins(run: Run, step: string)
  run.to.err("git: " .. plain(step))
end

local function say(run: Run, line: string): integer
  return bare.written(run.complain, run.to.out(line .. "\n"))
end

--- The repository the run's directory is in, or nil after a complaint.
local function here(run: Run): Git.Repo?
  local repo, why = Git.open(run.to.cwd)
  if repo ~= nil then return repo end
  local _ = undone(run, why)
  return nil
end

--- The branch HEAD is on, or nil after a complaint.
local function branch_of(run: Run, repo: Git.Repo): string?
  local ref, why = repo:head_ref()
  if ref == nil then
    local _ = undone(run, why)
    return nil
  end
  local name = if ref ~= false then ref:match("^refs/heads/(.+)$") else nil end
  if name == nil then
    run.complain("HEAD is on no branch: `git switch -c <branch>` makes one here")
  end
  return name
end

--- A remote and the way to it.
local record Remote
  --- The URL to ask.
  url: string
  --- Where it is on GitHub, nil for another host.
  github?: Github.Repository
  headers?: {string:string}
  carrier?: Git.Carrier
end

--- Returns how to reach `url`. Uses the API when github.com can be reached no other way, and sends the token only to
--- github.com.
local function remote_at(to: verb.Io, url: string): Remote
  local github, _ = Github.repository(url)
  if github == nil then return { url = url } end
  if not to.api then
    return { url = github.url, github = github,
      headers = if to.token ~= "" then Github.push_headers(to.token) else nil end }
  end
  return { url = github.url, github = github, carrier = GithubCarrier.new(to.token, github, {
    timeout_ns = TIMEOUT, request = to.request, progress = function(done: integer, of: integer, part: GithubCarrier.Part)
      if done % math.max(1, of // 20) == 0 or done == of then to.progress(done, of, part) end
    end,
  }) }
end

--- Returns the remote for `repo`'s `origin` (for pushing if `pushes` is true), or nil after a complaint.
local function origin(run: Run, repo: Git.Repo, pushes: boolean): Remote?
  local url = if pushes then repo:remote_url("origin") else repo:fetch_url("origin") end
  if url == nil then
    run.complain("the repository has no remote named origin")
    return nil
  end
  local remote = remote_at(run.to, url)
  if pushes and remote.github ~= nil and run.to.token == "" then
    run.complain("GitHub requires a token to push: set GITHUB_TOKEN (`cosmic help git` says which token)")
    return nil
  end
  return remote
end

local function push_options(remote: Remote): Git.PushOptions
  return { headers = remote.headers, timeout_ns = TIMEOUT, carrier = remote.carrier, classical = remote.github ~= nil }
end

--- The words after `[origin [branch...]]`'s `origin`, or nil after a refusal: no other remote is known.
local function after_origin(run: Run): {string}?
  local words = run.line.words
  if #words == 0 then return {} end
  if words[1] ~= "origin" then
    local _ = run.misused("the remote is origin, not " .. bare.shown(assert(words[1])))
    return nil
  end
  return { table.unpack(words, 2) }
end

local function clone(run: Run): integer
  local words = run.line.words
  if #words < 1 or #words > 2 then
    return run.misused("clone takes a URL and at most one directory")
  end
  local remote = remote_at(run.to, assert(words[1]))
  local name = words[2] or remote.url:gsub("/+$", ""):gsub("%.git$", ""):match("([^/:]+)$") or ""
  if name == "" or name == "." or name == ".." then
    return run.misused("name the directory to clone into")
  end
  local depth = run.line.integers["--depth"]
  -- Over the API each commit is a request, and GitHub allows 60 per hour without a token.
  if depth == nil and remote.carrier ~= nil then depth = 1 end
  local repo, why = Git.clone(remote.url, from(run.to, name), {
    headers = remote.headers, timeout_ns = TIMEOUT, carrier = remote.carrier, classical = remote.github ~= nil,
    branch = run.line.values["--branch"], depth = depth,
  })
  if repo == nil then return undone(run, why) end
  local cut = if repo:shallow() then ", with its newest " ..
      (if depth == 1 then "commit" else tostring(depth) .. " commits" end) .. " only" else "" end
  return say(run, "cloned " .. plain(remote.url) .. " into " .. plain(name) .. cut)
end

local function init(run: Run): integer
  if #run.line.words > 1 then return run.misused("init takes one directory at most") end
  local repo, why = Git.init(from(run.to, run.line.words[1] or "."), run.line.values["--initial-branch"])
  if repo == nil then return undone(run, why) end
  return say(run, "made an empty repository in " .. plain(repo.worktree))
end

--- Describes where HEAD stands relative to the commit last seen on origin's `branch`, or returns "" if none was seen.
local function beside(repo: Git.Repo, branch: string, head: string): string
  local seen, _ = repo:ref_value("refs/remotes/origin/" .. branch)
  if seen == nil or seen == false then return "" end
  local where = "origin/" .. branch
  if seen == head then return ", level with " .. where end
  local base, _ = repo:merge_base(seen, head)
  if base == seen then return ", ahead of " .. where .. " (`git push` sends it)" end
  if base == head then return ", behind " .. where .. " (`git pull` brings it)" end
  return ", apart from " .. where .. " (`git pull` merges it)"
end

local WORDS <const>: {Git.ChangeKind: string} = { added = "new", modified = "changed", deleted = "deleted",
  typechange = "other kind" }

local function status(run: Run): integer
  if #run.line.words > 0 then return run.misused("status takes no words") end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local now, why = repo:status()
  if now == nil then return undone(run, why) end
  local branch, head = now.branch, now.head
  local lines: mut {string} = { (if branch ~= nil then "on branch " .. plain(branch) else "on no branch" end) ..
      (if head == nil then ", with no commit yet" elseif branch ~= nil then plain(beside(repo, branch, head)) else "" end) }
  local function list(title: string, changes: {Git.Change})
    if #changes == 0 then return end
    lines[#lines + 1] = title
    for _, change in ipairs(changes) do
      local line = ("  %-10s %s"):format(WORDS[change.kind] or change.kind, plain(change.path))
      lines[#lines + 1] = line
    end
  end
  list("to be committed:", now.staged)
  list("changed, not staged (`git add`):", now.unstaged)
  if #now.unmerged > 0 then lines[#lines + 1] = "in conflict:" end
  for _, path in ipairs(now.unmerged) do
    local line = "  " .. plain(path)
    lines[#lines + 1] = line
  end
  if #now.untracked > 0 then lines[#lines + 1] = "not tracked (`git add`):" end
  for _, path in ipairs(now.untracked) do
    local line = "  " .. plain(path)
    lines[#lines + 1] = line
  end
  if #lines == 1 then lines[#lines + 1] = "nothing changed" end
  return say(run, table.concat(lines, "\n"))
end

--- The words of the line as paths from the top of `repo`'s worktree, `""` for the top itself, or nil after a complaint.
local function paths_of(run: Run, repo: Git.Repo): {string}?
  local top, why = Fs.absolute(repo.worktree)
  if top == nil then
    local _ = undone(run, why)
    return nil
  end
  local cwd, cwhy = Fs.absolute(run.to.cwd)
  if cwd == nil then
    local _ = undone(run, cwhy)
    return nil
  end
  local out: mut {string} = {}
  for _, word in ipairs(run.line.words) do
    if word == "" then
      local _ = run.misused(bare.empty_file)
      return nil
    end
    local parts: mut {string} = {}
    for part in (if word:sub(1, 1) == "/" then word else cwd .. "/" .. word end):gmatch("[^/]+") do
      if part == ".." then
        parts[#parts] = nil
      elseif part ~= "." then
        parts[#parts + 1] = part
      end
    end
    local full = "/" .. table.concat(parts, "/")
    local path, _ = Fs.relative(full, top)
    if path == nil then
      run.complain(word .. " is outside the repository")
      return nil
    end
    out[#out + 1] = if path == "." then "" else path end
  end
  return out
end

local function diff(run: Run): integer
  local repo = here(run)
  if repo == nil then return bare.undone end
  local paths = paths_of(run, repo)
  if paths == nil then return bare.undone end
  for _, path in ipairs(paths) do
    if path == "" then paths = {} end
  end
  local text, why = repo:diff(if #paths > 0 then paths else nil end)
  if text == nil then return undone(run, why) end
  if not run.to.terminal then return bare.written(run.complain, run.to.out(text)) end
  local shown = TerminalText.lines(text):gsub("([^\n]*)(\n?)", function(line: string, ending: string): string
    local first = line:sub(1, 1)
    local color = if line:sub(1, 2) == "@@" then "36" elseif line:find("^%+%+%+ ") ~= nil or line:find("^%-%-%- ") ~= nil or
        line:sub(1, 5) == "diff " then "1" elseif first == "+" then "32" elseif first == "-" then "31" else nil end
    return if color ~= nil then "\27[" .. color .. "m" .. line .. "\27[0m" .. ending else line .. ending end
  end)
  return bare.written(run.complain, run.to.out(shown))
end

local function log(run: Run): integer
  if #run.line.words > 0 then return run.misused("log takes no words") end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local head, hwhy = repo:head()
  if head == nil then return undone(run, hwhy) end
  if head == false then
    run.complain("there is no commit yet")
    return bare.undone
  end
  local commits, why = repo:log({ limit = run.line.integers["-n"] })
  if commits == nil then return undone(run, why) end
  local out: mut {string} = {}
  for _, c in ipairs(commits) do
    if run.line.set["--oneline"] == true then
      out[#out + 1] = c.oid:sub(1, 8) .. " " .. plain(c.message:match("^[^\n]*") or "")
    else
      if #out > 0 then out[#out + 1] = "" end
      out[#out + 1] = "commit " .. c.oid
      out[#out + 1] = "Author: " .. plain(c.author.name .. " <" .. c.author.email .. ">")
      out[#out + 1] = "Date:   " .. Time.format_rfc3339(c.author.time * Clock.seconds(1))
      out[#out + 1] = ""
      out[#out + 1] = TerminalText.lines("    " .. c.message:gsub("\n+$", ""):gsub("\n", "\n    "))
    end
  end
  return say(run, table.concat(out, "\n"))
end

--- Stages each path in `now` for which `takes` returns true, or returns false after a complaint. A nested repository
--- is skipped and reported.
local function stage(run: Run, repo: Git.Repo, now: Git.Status, takes: function(path: string, tracked: boolean): boolean): boolean
  local paths: mut {string} = {}
  for _, change in ipairs(now.unstaged) do
    if takes(change.path, true) then paths[#paths + 1] = change.path end
  end
  for _, path in ipairs(now.unmerged) do
    if takes(path, true) then paths[#paths + 1] = path end
  end
  for _, path in ipairs(now.untracked) do
    if takes(path, false) then
      if path:sub(-1) == "/" then
        run.complain(path .. " is a repository of its own, and is left out")
      else
        paths[#paths + 1] = path
      end
    end
  end
  if #paths == 0 then return true end
  local added, why = repo:add(paths)
  if added then return true end
  local _ = undone(run, why)
  return false
end

--- Whether git keeps the file at `path`: it is in HEAD's commit, or staged.
local function tracked(repo: Git.Repo, now: Git.Status, path: string): boolean
  for _, change in ipairs(now.staged) do
    if change.path == path then return true end
  end
  if now.head == nil then return false end
  local files, _ = repo:files("HEAD")
  return files == nil or files[path] ~= nil
end

local function add(run: Run): integer
  if #run.line.words == 0 then
    return run.misused("add takes the paths to stage, `.` for all that changed here")
  end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local paths = paths_of(run, repo)
  if paths == nil then return bare.undone end
  local now, why = repo:status()
  if now == nil then return undone(run, why) end
  local changed: mut {string} = { table.unpack(now.unmerged) }
  for _, change in ipairs(now.unstaged) do
    changed[#changed + 1] = change.path
  end
  for _, path in ipairs(now.untracked) do
    changed[#changed + 1] = path
  end
  for i, path in ipairs(paths) do
    -- A path that names nothing is an error. One that names only what is already staged is done.
    local found = path == ""
    for _, other in ipairs(changed) do
      found = found or Fs.within(other, path)
      if other == path .. "/" then
        run.complain(assert(run.line.words[i]) .. " is a repository of its own, and cannot be added to this one")
        return bare.undone
      end
    end
    if not found then
      local there, _ = sys.lstat(repo.worktree .. "/" .. path)
      if there == nil then
        run.complain(assert(run.line.words[i]) .. ": no such file")
        return bare.undone
      end
      local above = path:match("^(.*)/[^/]+$")
      while above ~= nil do
        local inner, _ = sys.lstat(repo.worktree .. "/" .. above .. "/.git")
        if inner ~= nil then
          run.complain(assert(run.line.words[i]) .. " is in a repository of its own, " .. above)
          return bare.undone
        end
        above = above:match("^(.*)/[^/]+$")
      end
      if there.kind ~= "dir" and not tracked(repo, now, path) then
        run.complain(assert(run.line.words[i]) .. " is ignored by .gitignore or another git ignore file")
        return bare.undone
      end
    end
  end
  local done = stage(run, repo, now, function(changed_path: string, _: boolean): boolean
    for _, path in ipairs(paths) do
      if path == "" or Fs.within(changed_path, path) then return true end
    end
    return false
  end)
  return if done then bare.ok else bare.undone end
end

local function commit(run: Run): integer
  if #run.line.words > 0 then
    return run.misused("commit takes no words: run `git add` to stage files")
  end
  local message = table.concat(run.line.all["-m"] or {}, "\n\n")
  if message:match("%S") == nil then return run.misused("commit takes the message as -m <text>") end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local now, swhy = repo:status()
  if now == nil then return undone(run, swhy) end
  if #now.unmerged > 0 then
    run.complain(assert(now.unmerged[1]) .. " is in conflict: resolve it, then run `git add`")
    return bare.undone
  end
  if run.line.set["-a"] == true then
    if not stage(run, repo, now, function(_: string, known: boolean): boolean return known end) then
      return bare.undone
    end
    now, swhy = repo:status()
    if now == nil then return undone(run, swhy!) end
  end
  if #now.staged == 0 then
    run.complain("nothing is staged: run `git add <path>` to stage a file, or `git commit -a` to commit all changed tracked files")
    return bare.undone
  end
  local oid, why = repo:commit({ message = message })
  if oid == nil then return undone(run, why) end
  return say(run, "committed " .. oid:sub(1, 8) .. " " .. plain(message:match("^[^\n]*") or ""))
end

local function switch(run: Run): integer
  local name = run.line.words[1]
  if name == nil or #run.line.words > 1 then return run.misused("switch takes one branch") end
  local repo = here(run)
  if repo == nil then return bare.undone end
  if run.line.set["-c"] == true then
    local made, why = repo:branch(name)
    if not made then return undone(run, why) end
    return say(run, "on the new branch " .. plain(name))
  end
  if repo:ref_value("refs/heads/" .. name) == false and repo:ref_value("refs/remotes/origin/" .. name) == false then
    run.complain("no branch " .. name .. ": run `git switch -c` to create one, or `git fetch origin <branch>` to fetch one from origin")
    return bare.undone
  end
  local moved, why = repo:switch(name)
  if not moved then return undone(run, why) end
  return say(run, "on branch " .. plain(name))
end

--- Returns the refspec a fetch with no branch arguments fetches. For a full repository, returns all branches. For a
--- shallow clone, returns HEAD's branch if origin is known to have it, otherwise the branch originally cloned.
--- Returns nil if neither is known.
local function followed(repo: Git.Repo): string?
  if not repo:shallow() then return "refs/heads/*" end
  local ref, _ = repo:head_ref()
  if ref ~= nil and ref ~= false then
    local seen, _ = repo:ref_value((ref:gsub("^refs/heads/", "refs/remotes/origin/")))
    if seen ~= nil and seen ~= false then return ref end
  end
  local head, _ = repo:ref_value("refs/remotes/origin/HEAD")
  local name = if head ~= nil and head ~= false then head:match("^ref: refs/remotes/origin/(.+)$") else nil end
  return if name ~= nil then "refs/heads/" .. name else nil end
end

--- Fetches `refs` from origin (or [`followed`] if `refs` is empty), and returns nil after a complaint.
local function bring(run: Run, repo: Git.Repo, refs: {string}, depth?: integer): Git.Fetched?
  local remote = origin(run, repo, false)
  if remote == nil then return nil end
  if #refs == 0 then
    local branch = followed(repo)
    if branch == nil then
      run.complain("origin is not known to have this branch: run `git fetch origin <branch>` to specify which branch to fetch")
      return nil
    end
    refs = { branch }
  end
  local got, why = repo:fetch(remote.url, refs, { headers = remote.headers, timeout_ns = TIMEOUT, remote = "origin",
    carrier = remote.carrier, classical = remote.github ~= nil, depth = depth })
  if got == nil then
    local _ = undone(run, why)
    return nil
  end
  return got
end

local function fetch(run: Run): integer
  local names = after_origin(run)
  if names == nil then return bare.refused end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local refs: mut {string} = {}
  for _, name in ipairs(names) do
    refs[#refs + 1] = "refs/heads/" .. name
  end
  local got = bring(run, repo, refs, run.line.integers["--depth"])
  if got == nil then return bare.undone end
  local lines: mut {string} = {}
  for ref, oid in pairs(got.refs) do
    lines[#lines + 1] = "origin/" .. plain((ref:gsub("^refs/heads/", ""))) .. " is at " .. oid:sub(1, 8)
  end
  table.sort(lines)
  return say(run, table.concat(lines, "\n"))
end

local function pull(run: Run): integer
  local names = after_origin(run)
  if names == nil then return bare.refused end
  if #names > 1 then return run.misused("pull takes one branch") end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local branch = names[1] or branch_of(run, repo)
  if branch == nil then return bare.undone end
  if bring(run, repo, { "refs/heads/" .. branch }, run.line.integers["--depth"]) == nil then
    return bare.undone
  end
  local rev = "refs/remotes/origin/" .. branch
  local function done(oid: string, how: string): integer
    local on, _ = repo:head_ref()
    local name = if on ~= nil and on ~= false then on:gsub("^refs/heads/", "") else "HEAD" end
    return say(run, how .. ": " .. plain(name) .. " is at " .. oid:sub(1, 8))
  end
  if run.line.set["--rebase"] == true then
    local oid, how = repo:rebase(rev)
    if oid == nil then return undone(run, how) end
    return done(oid, how)
  end
  local oid, how = repo:merge(rev)
  if oid == nil then
    if repo:shallow() and repo:merge_base("HEAD", rev) == false then
      run.complain("the history here is cut before the commit that " .. plain(branch) ..
          " and yours share: run `git pull --depth <n>` with a larger n to fetch more")
      return bare.undone
    end
    return undone(run, how)
  end
  return done(oid, how)
end

--- Pushes `branch` to the branch of the same name on origin. Returns true if the remote already had the commit, false
--- otherwise, or nil after a complaint.
local function send(run: Run, repo: Git.Repo, remote: Remote, branch: string): boolean?
  local ref = "refs/heads/" .. branch
  local new, nwhy = repo:rev(ref)
  if new == nil then
    local _ = undone(run, nwhy)
    return nil
  end
  local opts = push_options(remote)
  begins(run, "asking " .. remote.url .. " for its branches")
  local there, twhy = Git.remote_refs(remote.url, opts)
  if there == nil then
    local _ = undone(run, twhy)
    return nil
  end
  local old = there[ref]
  if old ~= nil and old ~= new and (not repo:has(old) or repo:merge_base(old, new) ~= old) then
    run.complain("origin's " .. branch .. " has commits yours lacks: run `git pull`, then push again")
    return nil
  end
  if old ~= new then
    begins(run, "sending the commits of " .. branch)
    local sent, why = repo:push(remote.url, { { ref = ref, new = new, old = old } }, opts)
    if not sent then
      local _ = undone(run, why)
      return nil
    end
  end
  -- Updates the tracking ref, as git does after the remote accepts the push.
  begins(run, "updating origin/" .. branch .. " here")
  local kept, kwhy = repo:fetch(remote.url, { ref }, { headers = remote.headers, timeout_ns = TIMEOUT, remote = "origin",
    carrier = remote.carrier, classical = remote.github ~= nil })
  if kept == nil then
    run.complain("pushed, but origin/" .. branch .. " was not updated here: " .. kwhy.message)
  end
  return old == new
end

local function push(run: Run): integer
  local names = after_origin(run)
  if names == nil then return bare.refused end
  if #names > 1 then return run.misused("push takes one branch") end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local branch = if names[1] == nil or names[1] == "HEAD" then branch_of(run, repo) else names[1] end
  if branch == nil then return bare.undone end
  local remote = origin(run, repo, true)
  if remote == nil then return bare.undone end
  local had = send(run, repo, remote, branch)
  if had == nil then return bare.undone end
  return say(run, if had then "origin has all of " .. plain(branch) .. " already" else
    "pushed " .. plain(branch) .. " to " .. plain(remote.url) end)
end

local function pr(run: Run): integer
  if #run.line.words > 0 then
    return run.misused("pr takes no words: use --title and --body to describe it")
  end
  local repo = here(run)
  if repo == nil then return bare.undone end
  local branch = branch_of(run, repo)
  if branch == nil then return bare.undone end
  local remote = origin(run, repo, true)
  if remote == nil then return bare.undone end
  local github = remote.github
  if github == nil then
    run.complain("pull requests require github.com, but origin is " .. remote.url)
    return bare.undone
  end
  local default, _ = repo:ref_value("refs/remotes/origin/HEAD")
  local base = run.line.values["--base"] or
    (if default ~= nil and default ~= false then default:match("^ref: refs/remotes/origin/(.+)$") else nil end)
  if base == nil then
    begins(run, "asking GitHub for the default branch")
    local about, awhy = Github.get(run.to.token, github, "", { timeout_ns = TIMEOUT, request = run.to.request })
    if about == nil then return undone(run, awhy) end
    base = Json.string_of((Json.object_of(about) or {})["default_branch"])
  end
  if base == nil then
    run.complain("GitHub does not say the repository's default branch: name one with --base")
    return bare.undone
  end
  if base == branch then
    run.complain("you are on " .. branch .. ", the branch to merge into: run `git switch -c <branch>` to move your commits to a new branch")
    return bare.undone
  end
  local tip, twhy = repo:rev("HEAD")
  if tip == nil then return undone(run, twhy) end
  local head, hwhy = repo:commit_info(tip)
  if head == nil then return undone(run, hwhy) end
  local subject, rest = head.message:match("^([^\n]*)\n*(.-)%s*$")
  if send(run, repo, remote, branch) == nil then return bare.undone end
  begins(run, "opening the pull request")
  local made, why = Github.create_pull(run.to.token, github, { title = run.line.values["--title"] or subject or branch,
    body = run.line.values["--body"] or rest or "", head = branch, base = base, draft = run.line.set["--draft"] == true },
    { timeout_ns = TIMEOUT, request = run.to.request })
  if made == nil then return undone(run, why) end
  return say(run, plain(made.url))
end

local function config(run: Run): integer
  local name, value = run.line.words[1], run.line.words[2]
  if name == nil or value == nil or #run.line.words > 2 then
    return run.misused("config takes a name and a value")
  end
  if name ~= "user.name" and name ~= "user.email" then
    return run.misused("config sets user.name and user.email, not " .. bare.shown(name))
  end
  local file = run.to.global_config
  if run.line.set["--global"] ~= true then
    local repo = here(run)
    if repo == nil then return bare.undone end
    file = repo.commondir .. "/config"
  elseif file == "" then
    run.complain("HOME names no directory for the global config")
    return bare.undone
  end
  local set, why = Git.set_config(file, name, value)
  if not set then return undone(run, why) end
  return bare.ok
end

local COMMANDS <const>: {string: function(run: Run): integer} = {
  clone = clone, init = init, status = status, diff = diff, log = log, add = add, commit = commit, switch = switch,
  fetch = fetch, pull = pull, push = push, pr = pr, config = config,
}

--- Runs the command that Flags.dispatch parsed into `read`, reading and writing through `to`, as [`verb.run`]
--- describes.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("git", to.err)
  local name = assert(read.path[1], "git runs a command")
  local refuser = Flags.refuser(Verb, "cosmic git", complain)
  return assert(COMMANDS[name])({ to = to, complain = complain, line = read.line,
    misused = function(line: string): integer return refuser(line, name) end })
end

--- What this process gives a run.
local function standard(): verb.Io
  local home = Env.get("HOME")
  local noisy = Proc.tty(2)
  local told = Clock.monotonic_ns()
  local cwd, _ = Fs.absolute(".")
  return {
    out = bare.out, err = bare.err, cwd = cwd or ".",
    token = Env.get("GITHUB_TOKEN") or Env.get("GH_TOKEN") or "",
    api = Wasm.here, terminal = Proc.tty(1),
    progress = function(done: integer, of: integer, part: GithubCarrier.Part)
      local line = ("%d of %d %ss"):format(done, of, part)
      if noisy then
        local _, _ = Fs.stderr:write("\r" .. line .. (if done == of then "\n" else "" end))
      elseif Clock.monotonic_ns() - told >= TOLD_EVERY then
        told = Clock.monotonic_ns()
        local _, _ = Fs.stderr:write("git: " .. line .. "\n")
      end
    end,
    request = Http.request, global_config = if home ~= nil and home ~= "" then home .. "/.gitconfig" else "" end,
  }
end

--- Runs `cosmic git <command> ...` and returns the exit code (0 on success, 2 on a refused command line, 5 when the
--- operation fails). `argv` is the command line with `git` at slot 1. `io` is where it reads, writes and sends, using
--- the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard()
  return verb_spec.run("git", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `git` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree of cosmic's, so it is never stale-checked.
verb.spec = {
  name = "git",
  guide = "change a repository",
  tests = { "cmd.cosmic.git_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard()) end,
  bare = true,
  exits = "`git` prints what its command did or found. It exits 0 on success, 2 when it refuses its command line, and 5 when the repository, remote, or a file stops it.",
  passthrough = "each command needs a repository of its own (cmd/cosmic/git_test.tl)",
}

return verb
