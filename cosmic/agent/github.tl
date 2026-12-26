--- @public
--- What lets cosmic agent push a branch to GitHub and open a pull request of it, in the agent's own process: the
--- credential, read from the agent's environment, never reaches a snippet or the model. A snippet asks by
--- [`Host.git_push`] and [`Host.github_pr`]; the repository is the worktree's `origin` as the session began
--- ([`AgentGithub.fixed`]). A command may change that `origin` in `.git/config`, as any git command of the person's then
--- obeys: it counts from the next session on. The credential goes to github.com alone.
---
--- This process does not read the repository: a command writes all of it, and could lead a reader that sees more than
--- itself to what it may not see. What reads it ([`AgentGithub.Reads`]) is a process held as the commands are, which
--- answers with the pack to push.
---
--- One credential is set, of two kinds:
---
---     GITHUB_TOKEN           a fine-grained token: Contents and Pull requests to write
---     GITHUB_APP_CLIENT_ID   a GitHub App's client ID, with
---     GITHUB_APP_KEY_FILE    the App's private key (the PEM GitHub gives)
---
--- Or a person signs in by the code of an App ([`cosmic.agent.github_sign_in`]), and `cosmic agent` uses the token as one of
--- GITHUB_TOKEN; its reach is what the App is installed on and the person may write.
---
--- An App's installation token is narrowed to the origin repository, with Contents and Pull requests to write, and
--- made again before its hour ends. Every branch pushed starts with COSMIC_AGENT_BRANCH_PREFIX (`agent/` where it
--- is not set), which ends with `/`, and is not the origin's default branch. A branch is made new, or moved forward
--- from what this session pushed to it (in this run or, where the session is gone on with or forked, an earlier
--- one): never forced.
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
    --- What the origin lacks of it, as JSON: `commits` holds the messages, `files` the path of each file
    --- that one of these commits changed, also where a later one took it back. Nil where that is not known, or too much.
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
    --- The objects the origin holds, for the two below.
    haves?: {string}
    --- Whether `given` or `unread` is wanted.
    tells?: boolean
    --- Whether `pack` is wanted.
    packs?: boolean
  end

  --- What the repository answers.
  record Found
    --- The commit that HEAD is at.
    head: string
    --- The origin's default branch, as the clone recorded it; nil where it recorded none.
    default?: string
    --- What [`AgentGithub.Carried`] `given` says, where it was asked for.
    given?: string
    --- Why `given` is nil, where it was asked for.
    unread?: string
    --- A pack of what HEAD reaches and the origin lacks.
    pack?: string
  end

  --- Has the repository read, by [`AgentGithub.read`] where the commands cannot lead it astray.
  type Reads = function(asked: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure)

  --- What pushes and opens pull requests for a session: its credential, behind `token`.
  record Forge
    --- What every branch pushed starts with: `agent/`.
    prefix: string
    --- The token for a push to `repo` and a pull request on it.
    token: function(repo: Github.Repository): (string) | (nil, Failure)
    --- How each call reaches GitHub's API.
    github: Github.Options
    --- How long a push's each request may take.
    timeout_ns: integer
    --- The repository pushed to, which [`AgentGithub.fixed`] fixes; a forge with none pushes nowhere.
    origin?: function(): (Github.Repository) | (nil, Failure)
    --- For tests: the remote's replies to a push, as [`Git.PushOptions`] `script`.
    script?: {string}
    --- For tests with a `script`: what each push request wrote.
    sent?: mut {string}
    --- For tests with a `script`: the `http://` URL a push goes to in place of the origin's, which a script cannot
    --- answer over TLS.
    url?: string
    --- Each repository this session pushed to (`owner/name`, in lower case, as [`AgentGithub.key`] names it), each
    --- branch it pushed there, and the commit it pushed to it: an earlier run's too, where the session was gone on
    --- with or forked (cosmic.agent.sessions keeps them).
    pushed: mut {string: mut {string: string}}
    --- The only thing a push may carry now, by its branch, where someone judged one ([`AgentGithub.carried`]).
    mut judged?: {string: AgentGithub.Carried}
    --- Keeps a push past this run, where set, so that a session gone on with later moves the branch forward: the
    --- repository as `pushed` names it, the branch and the commit.
    keep?: function(repo: string, branch: string, oid: string): (true) | (nil, Failure)
  end

  --- A branch [`AgentGithub.push`] pushed.
  record Pushed
    --- The branch: `agent/trim`.
    branch: string
    --- The commit it is at now.
    oid: string
  end

  --- A pull request to open of a pushed branch.
  record NewPull
    --- The branch with the changes: one that starts with the prefix.
    branch: string
    --- Its title.
    title: string
    --- Its description, in Markdown.
    body?: string
    --- The branch to merge into: the origin's default (`refs/remotes/origin/HEAD`) where nil.
    base?: string
    --- Whether it opens as a draft: true where nil.
    draft?: boolean
  end
end

--- The name `pushed` and `keep` give `repo`: `owner/name` in lower case, as GitHub matches names.
function AgentGithub.key(repo: Github.Repository): string
  return (repo.owner .. "/" .. repo.name):lower()
end

--- How long a request to GitHub may take.
local TIMEOUT_NS <const> = Clock.seconds(30)

--- How long an installation token is used: GitHub's last an hour, so one is made again ten minutes before.
local TOKEN_NS <const> = Clock.seconds(50 * 60)

local refuse <const> = Failure.refuser("github")

--- Why `name` is no branch name git and GitHub take, or nil where it is one.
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

--- The forge `env` sets up, false where it sets no GitHub credential, or why it is refused: both kinds set, an App
--- with no key file, a key that is not RSA, or a prefix that is no branch name. `read` reads the key file
--- ([`Fs.read`] where nil); `github` reaches GitHub (a test's fake `request`).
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

--- What the agent's own process connects to for a push and a pull request where `env` sets a GitHub credential
--- (as [`AgentGithub.from`] reads it), for its sandbox to let it: none where it sets none.
function AgentGithub.reaches(env: function(string): string?): {string}
  if (env("GITHUB_TOKEN") or "") == "" and (env("GITHUB_APP_CLIENT_ID") or "") == "" then
    return {}
  end
  return { "github.com:443", "api.github.com:443" }
end

--- Why `forge` refuses the branch `name`, or nil where it takes it.
local function refused_branch(forge: AgentGithub.Forge, name: string): string?
  local bad = bad_branch(name)
  if bad ~= nil then return "the branch " .. name .. " " .. bad end
  if name:sub(1, #forge.prefix) ~= forge.prefix or #name == #forge.prefix then
    return "the branch " .. name .. " does not start with " .. forge.prefix .. ": name one under it (" ..
      forge.prefix .. "feature)"
  end
  return nil
end

--- The origin of `repo`, as GitHub names it.
--- The repository it pushes to must be the one it fetches from, whose
--- default branch the clone recorded.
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

--- `forge`, held to push to the origin the repository around `cwd` has now, whatever git's config says at a later
--- push: a file the config includes may be one a snippet can write. Where there is no origin on GitHub now, each push
--- and pull request is refused.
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

--- The origin's default branch, as the clone recorded it: `main` for `refs/remotes/origin/HEAD` naming
--- `refs/remotes/origin/main`; nil where it recorded none.
local function default_branch(repo: Git.Repo): string?
  local value, _ = repo:ref_value("refs/remotes/origin/HEAD")
  return if value ~= nil and value ~= false then value:match("^ref: refs/remotes/origin/(%S+)") else nil end
end

--- The most of a push that [`AgentGithub.carried`] tells: the commits, the bytes of their messages and paths, and the
--- trees it reads to find the paths.
local MOST_COMMITS <const> = 50
local MOST_CARRIED <const> = 20000
local MOST_TREES <const> = 5000

--- Whether `mode` is a directory's: git takes one with zeros before it too.
local function is_tree(mode: string): boolean
  return mode:find("^0*40000$") ~= nil
end

--- Finds the paths that a commit changed.
local class Changes
  repo: Git.Repo
  paths: mut {string: boolean}
  mut bytes: integer
  mut trees: integer

  --- Adds the paths under `prefix` where the tree `oid` is like none of `before`, the trees there in the parents of its
  --- commit: false where it is too much.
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
    -- What each parent had and the commit has not.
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

  --- Adds one path: false where it is too much.
  function keep(self, path: string): boolean
    if self.paths[path] == nil then
      self.paths[path] = true
      self.bytes = self.bytes + #path
    end
    return self.bytes <= MOST_CARRIED
  end
end

--- What the commits of `head` that `haves` lack say and change.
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
    -- All files are told of a commit at which the history ends, as the pack holds them all, and where a parent is not here.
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

--- What `asked` asks of `repo`; nil and why where a push of its HEAD is refused.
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
  -- The origin may hold what this clone never fetched, and a tag may name what is no commit.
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

--- What the origin of `forge` is reached by, and with.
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

--- What a push of the HEAD that `reads` reads to `branch` would send, for one who judges it: what the origin lacks, as
--- the origin itself says, since a command may write what the clone last fetched. Nil and why where
--- [`AgentGithub.push`] would refuse it.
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

--- Pushes the HEAD that `reads` reads to the origin as `branch`: a new branch, or one this session pushed, moved forward.
--- Refused where the branch does not start with the prefix, where it exists on the remote and this session did not push it,
--- where it is the origin's default branch, or where HEAD does not descend from what this session pushed to it.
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
      -- One read tells what the pack holds and makes it: a command may have changed since where the history ends
      -- (`.git/shallow`), and so what the judge was told.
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
    -- After the push: a run that ends between the two leaves the branch one no later run moves, never one it may force.
    local kept, keep_why = keep(key, branch, head)
    if kept == nil then
      return refuse("pushed " .. head .. " to " .. branch .. ", but a later session cannot move it forward: " ..
          tostring(keep_why))
    end
  end
  return { branch = branch, oid = head }
end

--- Opens the pull request `pull` on the origin, whose default branch `reads` reads where it names no base, a draft unless `draft` is false: its number and page.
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
