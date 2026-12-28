--- @public
--- Lets cosmic agent push a branch to GitHub and open a pull request from the agent's own process. The credential is
--- read from the agent's environment and never reaches a snippet or the model. A snippet requests these actions
--- through [`Host.git_push`] and [`Host.github_pr`]. The target repository is the worktree's `origin` at the start of
--- the session ([`AgentGithub.fixed`]). A command can change `origin` in `.git/config`; git commands obey that change
--- immediately, and cosmic agent uses it starting in the next session. The credential is sent only to github.com.
---
--- This process does not read the repository. Commands can write anywhere in it and could lead a reader with broader
--- access to files they may not see. Instead, [`AgentGithub.Reads`] runs in a process restricted like the commands
--- and returns the pack to push.
---
--- Set one of two credential kinds:
---
---     GITHUB_TOKEN           a fine-grained token: Contents and Pull requests to write
---     GITHUB_APP_CLIENT_ID   a GitHub App's client ID, with
---     GITHUB_APP_KEY_FILE    the App's private key (the PEM GitHub gives)
---
--- Alternatively, you can sign in with an App code ([`cosmic.agent.github_sign_in`]). `cosmic agent` uses that token
--- like GITHUB_TOKEN; its access covers repositories where the App is installed and you have write permission.
---
--- An App installation token is scoped to the origin repository with write access to Contents and Pull requests, and
--- is refreshed before its one-hour lifetime ends. Every pushed branch starts with COSMIC_AGENT_BRANCH_PREFIX
--- (`agent/` if unset), which ends with `/`, and cannot be the origin's default branch. A push either creates a new
--- branch or fast-forwards from what this session pushed to it (in this run, or an earlier one when the session is
--- resumed or forked). Force pushes are never allowed.
---
---     local forge = AgentGithub.from(Env.get)!
---     if forge ~= false then
---       local held = AgentGithub.fixed(forge, ".")
---       local reads = function(asked: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure)
---         return AgentGithub.read(assert(Git.open(".")), asked)
---       end
---       local pushed = assert(AgentGithub.push(held, reads, "agent/trim"))
---       print(assert(AgentGithub.pull(held, reads, { branch = pushed.branch, title = "Trim lines" })).url)
---     end

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Github = require("cosmic.github")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local String = require("cosmic.string")

local record AgentGithub
  --- What a push of HEAD would send ([`AgentGithub.carried`]).
  record Carried
    --- The commit that HEAD is at.
    head: string
    --- What the origin lacks, as JSON: `commits` lists the commit messages, and `files` lists every file path changed
    --- by those commits (even if a later commit reverted it). Nil if unknown or too large.
    given?: string
    --- Why `given` is nil.
    unread?: string
    --- The objects that the origin said it holds.
    haves: {string}
  end

  --- What is asked of the repository ([`AgentGithub.read`]).
  record Asked
    --- The commit that HEAD must still be at.
    head?: string
    --- A commit that HEAD must descend from: what the session pushed to the branch before.
    old?: string
    --- The objects the origin holds, used when `tells` or `packs` is set.
    haves?: {string}
    --- Whether to compute `given` or `unread`.
    tells?: boolean
    --- Whether to build `pack`.
    packs?: boolean
  end

  --- The result of reading the repository.
  record Found
    --- The commit that HEAD is at.
    head: string
    --- The origin's default branch as recorded by the clone, or nil if none was recorded.
    default?: string
    --- Same as [`AgentGithub.Carried`] `given`, when requested.
    given?: string
    --- Why `given` is nil, when requested.
    unread?: string
    --- A pack of objects reachable from HEAD that the origin lacks.
    pack?: string
  end

  --- Reads the repository via [`AgentGithub.read`] in a restricted context where commands cannot mislead it.
  type Reads = function(asked: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure)

  --- Session state for pushing branches and opening pull requests, keeping credentials behind `token`.
  record Forge
    --- Prefix required on every pushed branch (default `agent/`).
    prefix: string
    --- Returns a token for pushing to `repo` and opening pull requests on it.
    token: function(repo: Github.Repository): (string) | (nil, Failure)
    --- How each call reaches GitHub's API.
    github: Github.Options
    --- Timeout in nanoseconds for each push request.
    timeout_ns: integer
    --- Returns the target repository, fixed by [`AgentGithub.fixed`]. A forge with none refuses all pushes.
    origin?: function(): (Github.Repository) | (nil, Failure)
    --- For tests: the remote's replies to a push, as [`Git.PushOptions`] `script`.
    script?: {string}
    --- For tests with a `script`: what each push request wrote.
    sent?: mut {string}
    --- For tests with a `script`: an `http://` URL used instead of the origin URL, since a script cannot serve TLS.
    url?: string
    --- Maps each repository (`owner/name` in lower case, per [`AgentGithub.key`]) to a map of branch names to the
    --- commit this session pushed there. Includes pushes from earlier runs when a session is resumed or forked
    --- (stored by cosmic.agent.sessions).
    pushed: mut {string: mut {string: string}}
    --- The only state a push may carry for each branch once judged ([`AgentGithub.carried`]).
    mut judged?: {string: AgentGithub.Carried}
    --- Persists a push beyond this run so a resumed session can fast-forward the branch. Takes the repository key (as
    --- in `pushed`), branch name, and commit OID.
    keep?: function(repo: string, branch: string, oid: string): (true) | (nil, Failure)
  end

  --- A branch [`AgentGithub.push`] pushed.
  record Pushed
    --- The branch: `agent/trim`.
    branch: string
    --- The commit it is at now.
    oid: string
  end

  --- Parameters for opening a pull request from a pushed branch.
  record NewPull
    --- The branch containing the changes; must start with the branch prefix.
    branch: string
    --- Its title.
    title: string
    --- Its description, in Markdown.
    body?: string
    --- The target branch to merge into, or the origin's default (`refs/remotes/origin/HEAD`) if nil.
    base?: string
    --- Whether to open as a draft (defaults to true).
    draft?: boolean
  end
end

--- Returns the `owner/name` key for `repo` in lower case, matching how GitHub compares repository names, for use in
--- `pushed` and `keep`.
function AgentGithub.key(repo: Github.Repository): string
  return (repo.owner .. "/" .. repo.name):lower()
end

--- How long a request to GitHub may take.
local TIMEOUT_NS <const> = Clock.seconds(30)

--- How long an installation token is reused. GitHub tokens last one hour, so a new one is minted ten minutes early.
local TOKEN_NS <const> = Clock.seconds(50 * 60)

local refuse <const> = Failure.refuser("github")

--- Returns why `name` is not a valid git and GitHub branch name, or nil if valid.
local function bad_branch(name: string): string?
  if name == "" then return "is empty" end
  if name:find("^[%w._/-]+$") == nil then
    return "holds a character other than letters, digits, '.', '_', '/' and '-'"
  end
  if name:sub(1, 1) == "-" then return "starts with '-'" end
  if not Git.valid_ref("refs/heads/" .. name) then
    return "is no branch name git takes: it holds '..' or '//', has a part that starts with '.' or ends with " ..
      "'.lock', or starts or ends with '/', or ends with '.'"
  end
  return nil
end

--- Returns a forge configured from `env`, false if no GitHub credential is set, or a failure if the configuration is
--- invalid (both credential types set, an App without a key file, a non-RSA key, or an invalid branch prefix). `read`
--- loads the key file (defaults to [`Fs.read`]); `github` configures GitHub API calls (such as a test's fake
--- `request`).
function AgentGithub.from(env: function(string): string?, read?: function(string): (string) | (nil, Failure),
                          github?: Github.Options): (AgentGithub.Forge | false) | (nil, Failure)
  local token, client = env("GITHUB_TOKEN"), env("GITHUB_APP_CLIENT_ID")
  local key_file = env("GITHUB_APP_KEY_FILE")
  if token == "" then token = nil end
  if client == "" then client = nil end
  if key_file == "" then key_file = nil end
  if token ~= nil and client ~= nil then
    return refuse("both GITHUB_TOKEN and GITHUB_APP_CLIENT_ID are set: set one")
  end
  if client == nil then
    if token == nil and key_file ~= nil then
      return refuse("GITHUB_APP_KEY_FILE is set with no GITHUB_APP_CLIENT_ID")
    end
    if token == nil then return false end
  end
  local prefix = env("COSMIC_AGENT_BRANCH_PREFIX") or "agent/"
  local bad = bad_branch(prefix .. "x")
  if prefix:sub(-1) ~= "/" then
    bad = "does not end with '/', so a push could name the default branch"
  end
  if bad ~= nil then return refuse("COSMIC_AGENT_BRANCH_PREFIX " .. bad) end
  local options: Github.Options = github or { timeout_ns = TIMEOUT_NS }
  if client == nil then
    local fixed = token
    return { prefix = prefix, github = options, timeout_ns = options.timeout_ns, pushed = {},
      token = function(_: Github.Repository): (string) | (nil, Failure)
        if fixed == nil then return refuse("no GITHUB_TOKEN is set") end
        return fixed
      end }
  end
  if key_file == nil then
    return refuse("GITHUB_APP_CLIENT_ID is set with no GITHUB_APP_KEY_FILE")
  end
  local pem, read_why = (read or Fs.read)(key_file)
  if pem == nil then return refuse("GITHUB_APP_KEY_FILE: " .. tostring(read_why)) end
  local secret, key_why = Key.decode(pem)
  if secret == nil then return refuse("GITHUB_APP_KEY_FILE: " .. tostring(key_why)) end
  if secret.alg ~= "rsa" then
    return refuse("GITHUB_APP_KEY_FILE: a GitHub App's key is RSA, and this one is " .. secret.alg)
  end
  local app: Github.App = { id = client, key = secret }
  -- Each repository's token and when it was made; a session pushes to its origin alone.
  local made: mut {string: string} = {}
  local at: mut {string: integer} = {}
  local function made_token(repo: Github.Repository): (string) | (nil, Failure)
    local name = repo.owner .. "/" .. repo.name
    local held, since = made[name], at[name]
    if held ~= nil and since ~= nil and Clock.monotonic_ns() - since < TOKEN_NS then return held end
    local got, why = Github.installation_token(app, repo, nil, options)
    if got == nil then return nil, why end
    made[name], at[name] = got.token, Clock.monotonic_ns()
    return got.token
  end
  return { prefix = prefix, github = options, timeout_ns = options.timeout_ns, pushed = {}, token = made_token }
end

--- Returns the host:port addresses the agent process needs to connect to for pushes and pull requests when `env` sets
--- a GitHub credential (as [`AgentGithub.from`] reads it), or an empty list if none is set.
function AgentGithub.reaches(env: function(string): string?): {string}
  if (env("GITHUB_TOKEN") or "") == "" and (env("GITHUB_APP_CLIENT_ID") or "") == "" then
    return {}
  end
  return { "github.com:443", "api.github.com:443" }
end

--- Returns why `forge` rejects branch `name`, or nil if it is allowed.
local function refused_branch(forge: AgentGithub.Forge, name: string): string?
  local bad = bad_branch(name)
  if bad ~= nil then return "the branch " .. name .. " " .. bad end
  if name:sub(1, #forge.prefix) ~= forge.prefix or #name == #forge.prefix then
    return "the branch " .. name .. " does not start with " .. forge.prefix .. ": name one under it (" ..
      forge.prefix .. "feature)"
  end
  return nil
end

--- Returns the GitHub origin repository for `repo`. The push URL must match the fetch URL so the clone's recorded
--- default branch applies.
local function origin(repo: Git.Repo): (Github.Repository) | (nil, Failure)
  local url = repo:remote_url("origin")
  if url == nil then return refuse("the repository has no remote origin to push to") end
  local pushed, ptrouble = Github.repository(url)
  if pushed == nil then return nil, ptrouble end
  local fetch_url = repo:fetch_url("origin")
  if fetch_url ~= nil then
    local fetched, _ = Github.repository(fetch_url)
    if fetched == nil or fetched.url ~= pushed.url then
      return refuse("origin pushes to " .. pushed.url .. " but fetches from elsewhere; push only to the repository it fetches")
    end
  end
  return pushed
end

--- Returns a copy of `forge` locked to the current origin of the repository at `cwd`. Later changes to git config
--- (including files a snippet can write) do not change the target. If there is no GitHub origin now, every push and
--- pull request fails.
function AgentGithub.fixed(forge: AgentGithub.Forge, cwd: string): AgentGithub.Forge
  local repo, why = Git.open(cwd, { plain = true })
  local found: Github.Repository? = nil
  if repo ~= nil then
    found, why = origin(repo)
  end
  return { ...forge, origin = function(): (Github.Repository) | (nil, Failure)
    if found ~= nil then return found end
    return refuse("as the session began: " .. tostring(why))
  end }
end

--- The repository `forge` pushes to.
local function target(forge: AgentGithub.Forge): (Github.Repository) | (nil, Failure)
  local fixed = forge.origin
  if fixed ~= nil then return fixed() end
  return refuse("no repository was fixed to push to (AgentGithub.fixed)")
end

--- Returns the origin's default branch as recorded by the clone, or nil if none is recorded. For example,
--- `refs/remotes/origin/HEAD` naming `refs/remotes/origin/main` returns `main`.
local function default_branch(repo: Git.Repo): string?
  local value, _ = repo:ref_value("refs/remotes/origin/HEAD")
  return if value ~= nil and value ~= false then value:match("^ref: refs/remotes/origin/(%S+)") else nil end
end

--- Limits on what [`AgentGithub.carried`] reports for a push: commits, bytes of commit messages and paths, and trees
--- read to find those paths.
local MOST_COMMITS <const> = 50
local MOST_CARRIED <const> = 20000
local MOST_TREES <const> = 5000

--- Returns true if `mode` is a directory mode. Git also accepts leading zeros.
local function is_tree(mode: string): boolean
  return mode:find("^0*40000$") ~= nil
end

--- Finds the paths that a commit changed.
local class Changes
  repo: Git.Repo
  paths: mut {string: boolean}
  mut bytes: integer
  mut trees: integer

  --- Adds paths under `prefix` where tree `oid` differs from every parent tree in `before`. Returns false if the
  --- limit is exceeded.
  function add(self, oid: string, before: {string}, prefix: string): (boolean) | (nil, Failure)
    self.trees = self.trees + 1 + #before
    if self.trees > MOST_TREES then return false end
    local entries, why = self.repo:tree(oid)
    if entries == nil then return nil, why end
    local olds: mut {{string: Git.TreeEntry}} = {}
    for at, each in ipairs(before) do
      local old, old_why = self.repo:tree(each)
      if old == nil then return nil, old_why end
      local named: mut {string: Git.TreeEntry} = {}
      for _, entry in ipairs(old) do
        named[entry.name] = entry
      end
      olds[at] = named
    end
    local here: mut {string: boolean} = {}
    for _, entry in ipairs(entries) do
      here[entry.name] = true
      local same = false
      local under: mut {string} = {}
      for _, named in ipairs(olds) do
        local was = named[entry.name]
        if was ~= nil then
          if was.oid == entry.oid and was.mode == entry.mode then same = true end
          if is_tree(was.mode) then under[#under + 1] = was.oid end
        end
      end
      if not same then
        local path = prefix .. entry.name
        if is_tree(entry.mode) then
          local fits, add_why = self:add(entry.oid, under, path .. "/")
          if fits == nil then return nil, add_why end
          if not fits then return false end
        elseif not self:keep(path) then
          return false
        end
      end
    end
    -- Paths present in every parent and missing from this commit.
    for name, entry in pairs(olds[1] or {}) do
      local gone = here[name] == nil
      for _, named in ipairs(olds) do
        if named[name] == nil then gone = false end
      end
      if gone and not self:keep(prefix .. name .. (if is_tree(entry.mode) then "/" else "" end)) then
        return false
      end
    end
    return true
  end

  --- Adds `path`. Returns false if the byte limit is exceeded.
  function keep(self, path: string): boolean
    if self.paths[path] == nil then
      self.paths[path] = true
      self.bytes = self.bytes + #path
    end
    return self.bytes <= MOST_CARRIED
  end
end

--- Returns the messages and changed paths for commits reachable from `head` that `haves` lack.
local function told(repo: Git.Repo, head: string, haves: {string}): (AgentGithub.Carried) | (nil, Failure)
  local too_much: AgentGithub.Carried = { head = head, haves = haves, unread = "the push sends more than auto mode can read " ..
      "(where the clone lacks what the origin holds now, a git fetch makes it less)" }
  local commits, log_why = repo:log({ from = head, without = haves, limit = MOST_COMMITS + 1 })
  if commits == nil then return nil, log_why end
  if #commits > MOST_COMMITS then return too_much end
  local changes: Changes = { repo = repo, paths = {}, bytes = 0, trees = 0 }
  local messages: mut {string} = {}
  for _, commit in ipairs(commits) do
    messages[#messages + 1] = String.as_utf8(String.trim(commit.message))
    changes.bytes = changes.bytes + #commit.message
    local before: mut {string} = {}
    -- A commit at a shallow boundary reports all its files, because the pack includes them all. The same holds when a
    -- parent is missing locally.
    local none: {string} = {}
    for _, parent in ipairs(if repo:cut(commit.oid) then none else commit.parents end) do
      local was, _ = repo:log({ from = parent, limit = 1 })
      if was ~= nil then before[#before + 1] = was[1]!.tree end
    end
    local fits, why = changes:add(commit.tree, before, "")
    if fits == nil then return nil, why end
    if not fits then return too_much end
  end
  local files: mut {string} = {}
  for path in pairs(changes.paths) do
    files[#files + 1] = String.as_utf8(path)
  end
  table.sort(files)
  local text, why = Json.encode({ commits = Json.array(messages), files = Json.array(files) })
  if text == nil then return nil, why end
  return { head = head, haves = haves, given = text }
end

--- Reads the repository state requested by `asked` from `repo`. Returns nil and a failure if pushing HEAD is refused.
function AgentGithub.read(repo: Git.Repo, asked: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure)
  local head, head_why = repo:head()
  if head == nil then return nil, head_why end
  if head == false then return refuse("HEAD has no commit to push") end
  local wanted = asked.head
  if wanted ~= nil and wanted ~= head then
    return refuse("HEAD moved to " .. head .. " while the push was judged or made: push again")
  end
  local old = asked.old
  if old ~= nil and old ~= head then
    local base, base_why = repo:merge_base(old, head)
    if base == nil then return nil, base_why end
    if base ~= old then
      return refuse("HEAD does not descend from " .. old .. ", which this session pushed to the branch: push to a new branch")
    end
  end
  -- The origin may hold objects this clone never fetched, and a tag may point to a non-commit.
  local haves: mut {string} = {}
  for _, oid in ipairs(asked.haves or {}) do
    if repo:has(oid) then
      local commit, _ = repo:log({ from = oid, limit = 1 })
      if commit ~= nil then haves[#haves + 1] = commit[1]!.oid end
    end
  end
  local carried: AgentGithub.Carried? = nil
  if asked.tells == true then
    local made, told_why = told(repo, head, haves)
    if made == nil then return nil, told_why end
    carried = made
  end
  local pack: string? = nil
  if asked.packs == true then
    local made, pack_why = repo:pack({ head }, haves)
    if made == nil then return nil, pack_why end
    pack = made
  end
  return { head = head, default = default_branch(repo), given = if carried ~= nil then carried.given else nil end,
    unread = if carried ~= nil then carried.unread else nil end, pack = pack }
end

--- Connection details for reaching the origin of `forge`.
local record Reached
  remote: Github.Repository
  url: string
  options: Git.PushOptions
end

local function reached(forge: AgentGithub.Forge): (Reached) | (nil, Failure)
  local remote, remote_why = target(forge)
  if remote == nil then return nil, remote_why end
  local token, token_why = forge.token(remote)
  if token == nil then return nil, token_why end
  return { remote = remote, url = forge.url or remote.url, options = { headers = Github.push_headers(token),
    timeout_ns = forge.timeout_ns, script = forge.script, sent = forge.sent } }
end

--- Returns what pushing HEAD (as read by `reads`) to `branch` would send, so a caller can judge it. Queries the
--- origin directly for what it lacks, because a command may overwrite what the clone last fetched. Returns nil and a
--- failure if [`AgentGithub.push`] would refuse the push.
function AgentGithub.carried(forge: AgentGithub.Forge, reads: AgentGithub.Reads, branch: string): (AgentGithub.Carried) | (nil, Failure)
  local why_not = refused_branch(forge, branch)
  if why_not ~= nil then return refuse(why_not) end
  local to, to_why = reached(forge)
  if to == nil then return nil, to_why end
  local refs, refs_why = Git.remote_refs(to.url, to.options)
  if refs == nil then return nil, refs_why end
  local haves: mut {string} = {}
  for _, oid in pairs(refs) do
    haves[#haves + 1] = oid
  end
  local found, why = reads({ haves = haves, tells = true })
  if found == nil then return nil, why end
  return { head = found.head, given = found.given, unread = found.unread, haves = haves }
end

--- Pushes HEAD (as read by `reads`) to the origin as `branch`, either as a new branch or moving forward one this
--- session pushed.
---
--- Fails if:
--- - `branch` does not start with the prefix,
--- - `branch` exists on the remote and this session did not push it,
--- - `branch` is the origin's default branch, or
--- - HEAD does not descend from what this session pushed to it.
function AgentGithub.push(forge: AgentGithub.Forge, reads: AgentGithub.Reads, branch: string): (AgentGithub.Pushed) | (nil, Failure)
  local why_not = refused_branch(forge, branch)
  if why_not ~= nil then return refuse(why_not) end
  local remote, remote_why = target(forge)
  if remote == nil then return nil, remote_why end
  local key = AgentGithub.key(remote)
  local held = forge.pushed[key]
  local old = if held ~= nil then held[branch] else nil end
  local judging = forge.judged
  local judged = if judging ~= nil then judging[branch] else nil end
  if judging ~= nil and judged == nil then
    return refuse("the push to " .. branch .. " was not judged: push again")
  end
  local found, found_why = reads({ head = if judged ~= nil then judged.head else nil end, old = old })
  if found == nil then return nil, found_why end
  if found.default == branch then
    return refuse("the branch " .. branch .. " is the origin's default branch")
  end
  local head = found.head
  local to, to_why = reached(forge)
  if to == nil then return nil, to_why end
  local done, push_why = Git.push_pack(to.url, { ref = "refs/heads/" .. branch, new = head, old = old },
    function(haves: {string}): (string) | (nil, Failure)
      -- Report the pack's contents and build the pack in one read: a command may have changed `.git/shallow` since
      -- the push was judged, changing what the pack sends.
      local packed, pack_why = reads({ head = head, haves = if judged ~= nil then judged.haves else haves end,
        tells = judged ~= nil, packs = true })
      if packed == nil then return nil, pack_why end
      if judged ~= nil and (packed.given ~= judged.given or packed.unread ~= judged.unread) then
        return refuse("what the push sends changed since it was judged: push again")
      end
      local pack = packed.pack
      if pack == nil then return refuse("no pack was made") end
      return pack
    end, to.options)
  if done == nil then return nil, push_why end
  local branches = held or {}
  branches[branch] = head
  forge.pushed[key] = branches
  local keep = forge.keep
  if keep ~= nil then
    -- Record after the push. If the run ends between the two, no later run can move the branch. In the other order, a
    -- later run could force it.
    local kept, keep_why = keep(key, branch, head)
    if kept == nil then
      return refuse("pushed " .. head .. " to " .. branch .. ", but a later session cannot move it forward: " ..
          tostring(keep_why))
    end
  end
  return { branch = branch, oid = head }
end

--- Opens pull request `pull` on the origin and returns its number and page. If `pull` names no base, reads the
--- origin's default branch with `reads`. Opens as a draft unless `draft` is false.
function AgentGithub.pull(forge: AgentGithub.Forge, reads: AgentGithub.Reads, pull: AgentGithub.NewPull):
    (Github.Pull) | (nil, Failure)
  local why_not = refused_branch(forge, pull.branch)
  if why_not ~= nil then return refuse(why_not) end
  local remote, remote_why = target(forge)
  if remote == nil then return nil, remote_why end
  local base = pull.base
  if base == nil then
    local found, found_why = reads({})
    if found == nil then return nil, found_why end
    base = found.default
    if base == nil then
      return refuse("the repository records no default branch of origin (refs/remotes/origin/HEAD): name the base")
    end
  end
  local token, token_why = forge.token(remote)
  if token == nil then return nil, token_why end
  return Github.create_pull(token, remote, { title = pull.title, head = pull.branch, base = base, body = pull.body,
    draft = pull.draft ~= false }, forge.github)
end

return AgentGithub
