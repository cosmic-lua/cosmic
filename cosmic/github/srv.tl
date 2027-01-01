--- The pull requests of GitHub as files, for [`Directory.serve`]: a program reads them with `cat` and needs no client. The
--- path is the address at GitHub with another start, so https://github.com/cosmic-lua/cosmic/pull/7285 is
--- `cosmic-lua/cosmic/pull/7285/`.
---
---     cat /mnt/github/README                                 what each file is
---     cat /mnt/github/cosmic-lua/cosmic/pull/index           the open pull requests, a line of JSON for each
---     cat /mnt/github/cosmic-lua/cosmic/pull/7285/body.md    the description of one
---
--- [`GithubFiles.open`] makes the files, and [`GithubFiles.run`] serves them until a signal comes:
---
---     cosmic -e 'assert(require("cosmic.github.srv").run("github"))'
---
--- The service never has the person's token. It sends the name `key:api.github.com`, and [`cosmic.factotum.srv`] puts the
--- token in its place where the connection leaves the machine.
---
--- What GitHub said last is in an SQLite database. A file that is opened within 15 seconds of that is read from there, and so
--- is one while GitHub cannot be reached. The database can be deleted at any time.
--- @public

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Github = require("cosmic.github")
local GithubPulls = require("internal.cosmic.github_pulls")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local Time = require("cosmic.time")

--- The file `README`.
local README <const> = [[
The pull requests of GitHub: their state, texts, changes and checks.

# Files

    status                     a JSON object: `login` is the person, and `left` is how many points GitHub gives this
                               person until the hour ends. Most requests cost 1 of 5000
    OWNER/REPO/pull/index      a JSON object on a line for each open pull request, oldest first
    OWNER/REPO/pull/NUMBER/    a pull request. The listing has only the open ones, but each number works

In the folder of a pull request:

    status          a JSON object. It has what `index` has, and also `merged`, `mergeable`, `url` and `seen`, the time when
                    GitHub said this
    title           the title
    body.md         the description, in Markdown
    changes.diff    the change as a patch
    said            the conversation: a JSON object on a line for each comment and each review with a text, with `at`, `by`
                    and `text`. Comments on lines of the change are not here
    checks/index    a JSON object on a line for each check on the last commit, with `id`, `name`, `state` and `result`
    checks/ID/log   the output of a job of GitHub Actions, once it has ended

`ls` shows the repositories that the person gave the GitHub app. Others work by their path, if the person can read them.

In `status` and `index`, `state` is `open` or `closed`, and `checks` has the numbers of checks that are `failed`, `pending`
and `passed`. A field is missing if GitHub does not say, such as `mergeable` while it works that out.

What is read is at most 15 seconds old. If GitHub cannot be reached, it is what GitHub said last, and `seen` in `status` has
the time.

Each request needs a sign-in to GitHub. Without one, each read fails with a text that says how to sign in.

The code is not here: get it with `cosmic git`.

# Examples

    grep '"draft":false' OWNER/REPO/pull/index
    cat OWNER/REPO/pull/7285/body.md OWNER/REPO/pull/7285/changes.diff
    grep '"result":"failure"' OWNER/REPO/pull/7285/checks/index
]]

--- What stands for the person's token. [`cosmic.factotum.srv`] has the secret.
local TOKEN <const> = "key:api.github.com"
--- How old what is read can be.
local FRESH <const> = Clock.seconds(15)
--- How long GitHub may take for one request.
local ANSWER <const> = Clock.seconds(30)
--- The longest change or job log that is read.
local MOST <const> = 64 * 1024 * 1024
--- How long a closed pull request that nobody reads stays in the database.
local KEPT <const> = Clock.hours(24 * 30)

--- The schema, one step for each version ([`Sqlite.Handle.migrate`]). `object` is a [`GithubPulls.Pull`] and `detail` a
--- [`GithubPulls.Detail`]. `seen` is when `detail` came, and `fresh` is that time too, or 0 if it changed since then.
--- `diff_of` names the commits that `diff` is the change of. `given` has the repositories that
--- the person gave the app, as `owner/name`.
local STEPS <const>: {Sqlite.Migration} = { [[
CREATE TABLE repositories (name TEXT PRIMARY KEY, object TEXT NOT NULL, listed INTEGER NOT NULL) STRICT, WITHOUT ROWID;
CREATE TABLE pulls (repository TEXT NOT NULL, number INTEGER NOT NULL, open INTEGER NOT NULL, object TEXT NOT NULL,
  detail TEXT, seen INTEGER NOT NULL DEFAULT 0, fresh INTEGER NOT NULL DEFAULT 0, diff_of TEXT, diff BLOB,
  PRIMARY KEY (repository, number)) STRICT;
CREATE TABLE given (name TEXT PRIMARY KEY) STRICT, WITHOUT ROWID;
]] }

local type Pull = GithubPulls.Pull
local type Detail = GithubPulls.Detail
local PULL <const> = Shape.record_of("Pull")
local DETAIL <const> = Shape.record_of("Detail")

local record GithubFiles
  --- What [`GithubFiles.open`] takes.
  record Options
    --- The token, if it is not the name of the one that factotum has. A test or a CI job gives one.
    token?: string
    --- The database: `github.db` in the folder `cosmic` of [`Fs.state_dir`] if nil.
    path?: string
    --- Sends a request: [`Http.request`] if nil. A test gives its own.
    request?: Github.Request
  end

  --- The files while they are open.
  record Open
    --- The folder, for [`Service.run`] or [`Service.folder`].
    at: Service.At
    --- Closes the database. The files cannot be read after that.
    close: function(): (true) | (nil, Failure)
  end
end

--- A request that is under way, for all who need its result.
local record Flight
  mut done: boolean
  mut why?: Failure
  ended: Poll.Notifier
end

--- Returns whether what came at `ns` must be asked for again. A time to come is from a clock that was set back.
local function is_old(ns: integer): boolean
  local age = Clock.now_ns() - ns
  return age < 0 or age >= FRESH
end

--- Returns whether GitHub gave no answer, so that the copy is the best there is.
local function unreachable(why: Failure): boolean
  local code = why.code
  return code ~= nil and (code == 429 or code >= 500)
end

--- Returns `why` for a person, who may need to sign in.
local function for_person(why: Failure): Failure
  if why.code == 401 then
    return Failure.new("not signed in to GitHub: write github.com to /mnt/factotum/signin, then read that file for the code. In a web page, run GitHub")
  end
  return why
end

--- Returns `object` as a line of JSON.
local function line_of(object: {string: Json.Value}): string
  return assert(Json.encode(object)) .. "\n"
end

--- Returns what `index` says of `pull`.
local function about(pull: Pull): mut {string: Json.Value}
  local out: mut {string: Json.Value} = {
    id = tostring(pull.number), state = if pull.open then "open" else "closed" end, at = pull.at, changed = pull.changed,
    title = pull.title, draft = pull.draft, head = pull.head, base = pull.base, commit = pull.commit,
  }
  local by, review, checks = pull.by, pull.review, pull.checks
  if by ~= nil then out["by"] = by end
  if review ~= nil then out["review"] = review end
  if checks ~= nil then
    out["checks"] = { failed = checks.failed, pending = checks.pending, passed = checks.passed }
  end
  return out
end

local function said_lines(said: {GithubPulls.Said}): string
  local out: mut {string} = {}
  for i, each in ipairs(said) do
    local object: mut {string: Json.Value} = { at = each.at, text = each.text }
    local by, review = each.by, each.review
    if by ~= nil then object["by"] = by end
    if review ~= nil then object["review"] = review end
    out[i] = line_of(object)
  end
  return table.concat(out)
end

local function check_lines(checks: {GithubPulls.Check}): string
  local out: mut {string} = {}
  for i, each in ipairs(checks) do
    local object: mut {string: Json.Value} = { name = each.name, state = each.state }
    local id, result, at, url = each.id, each.result, each.at, each.url
    if id ~= nil then object["id"] = tostring(id) end
    if result ~= nil then object["result"] = result end
    if at ~= nil then object["at"] = at end
    if url ~= nil then object["url"] = url end
    out[i] = line_of(object)
  end
  return table.concat(out)
end

--- Returns the time `ns` in whole seconds, as GitHub writes one.
local function time_text(ns: integer): string
  return Time.format_rfc3339((ns // Clock.seconds(1)) * Clock.seconds(1))
end

--- Returns a file that only gives the text that `reads` returns.
local function text_file(reads: function(): (string) | (nil, Failure)): Service.At
  return Service.file({ read = function(): (string) | (nil, Failure)
    local text, why = reads()
    if text == nil then return nil, for_person(why) end
    return text
  end })
end

--- The copy of what GitHub has, and what asks GitHub for more.
local class Copy
  client: GithubPulls.Client
  db: Sqlite.Handle
  --- The requests that are under way, by what they are for.
  flights: mut {string: Flight}
  --- When GitHub said which repositories the person gave the app.
  mut given_at: integer
  --- The text of the file `status` at the top, and when GitHub said so.
  mut person: string
  mut person_at: integer

  --- Runs `work`, or waits for its result if another task has started it under the same name. It goes on when the task
  --- that waits is cancelled, because the others need its result.
  function once(self, name: string, work: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    local flight = self.flights[name]
    if flight == nil then
      local started: Flight = { done = false, why = nil, ended = Poll.notifier() }
      self.flights[name], flight = started, started
      local _ = Poll.spawn(function()
        local ran, raised = pcall(function()
          local done, why = work()
          if done == nil then started.why = why end
        end)
        if not ran then started.why = Failure.new(tostring(raised)) end
        self.flights[name] = nil
        started.done = true
        started.ended:notify_all()
      end)
    end
    while not flight.done do
      local woken, why = flight.ended:wait()
      if woken == nil then return nil, why end
    end
    local why = flight.why
    if why ~= nil then return nil, why end
    return true
  end

  --- Puts `pull` in the copy, and `detail` if it is known. Does nothing if the copy has a later state, because one server of
  --- GitHub can be behind another.
  function keep(self, name: string, pull: Pull, detail?: Detail): (true) | (nil, Failure)
    local row, unread = self.db:one("SELECT object FROM pulls WHERE repository = ?1 AND number = ?2", { name, { integer = pull.number } })
    if row == nil and unread ~= nil then return nil, unread end
    local before = if row ~= nil then row:text(1) else nil end
    if before ~= nil and assert(Shape.decode_into(before, PULL.spec)).changed > pull.changed then
      if detail == nil then return true end
      -- What is older is better than nothing. The next read asks again.
      return self.db:run("UPDATE pulls SET detail = ?3, seen = ?4, fresh = 0 WHERE repository = ?1 AND number = ?2 AND detail IS NULL",
        { name, { integer = pull.number }, assert(Json.encode_any(detail)), { integer = Clock.now_ns() } })
    end
    local object = assert(Json.encode_any(pull))
    local open = if pull.open then 1 else 0 end
    if detail ~= nil then
      return self.db:run([[INSERT INTO pulls (repository, number, open, object, detail, seen, fresh) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6)
        ON CONFLICT DO UPDATE SET open = ?3, object = ?4, detail = ?5, seen = ?6, fresh = ?6]],
        { name, { integer = pull.number }, { integer = open }, object, assert(Json.encode_any(detail)), { integer = Clock.now_ns() } })
    end
    if before == object then return true end
    return self.db:run([[INSERT INTO pulls (repository, number, open, object) VALUES (?1, ?2, ?3, ?4)
      ON CONFLICT DO UPDATE SET open = ?3, object = ?4, fresh = 0]], { name, { integer = pull.number }, { integer = open }, object })
  end

  --- Brings the open pull requests of `repo` into the copy, and the state of those that are no longer open.
  function list(self, name: string, repo: Github.Repository): (true) | (nil, Failure)
    local listed, why = self.client:list(repo)
    if listed == nil then return nil, why end
    local there: mut {integer: boolean} = {}
    for _, pull in ipairs(listed.pulls) do
      there[pull.number] = true
    end
    local open, unread = self.db:map("SELECT number FROM pulls WHERE repository = ?1 AND open = 1", { name },
      function(row: Sqlite.Row): integer return row:integer(1) end)
    if open == nil then return nil, unread end
    local gone: mut {integer} = {}
    for _, number in ipairs(open) do
      if there[number] == nil then gone[#gone + 1] = number end
    end
    local closed, unasked = self.client:some(repo, gone)
    if closed == nil then return nil, unasked end
    return self.db:transact(function(): (true) | (nil, Failure)
      for _, pulls in ipairs({ listed.pulls, closed }) do
        for _, pull in ipairs(pulls) do
          local kept, unkept = self:keep(name, pull)
          if kept == nil then return nil, unkept end
        end
      end
      return self.db:run("INSERT OR REPLACE INTO repositories (name, object, listed) VALUES (?1, ?2, ?3)",
        { name, assert(Json.encode_any(listed.repository)), { integer = Clock.now_ns() } })
    end)
  end

  --- Returns when the open pull requests of the repository `name` were listed last, 0 for never.
  function listed(self, name: string): (integer) | (nil, Failure)
    local row, why = self.db:one("SELECT listed FROM repositories WHERE name = ?1", { name })
    if row ~= nil then return row:integer(1) end
    if why ~= nil then return nil, why end
    return 0
  end

  --- Returns the open pull requests of `repo`.
  function open_pulls(self, name: string, repo: Github.Repository): ({Pull}) | (nil, Failure)
    local listed, unread = self:listed(name)
    if listed == nil then return nil, unread end
    if is_old(listed) then
      local done, why = self:once(name, function(): (true) | (nil, Failure)
        return self:list(name, repo)
      end)
      if done == nil and (listed == 0 or not unreachable(why)) then return nil, why end
    end
    return self.db:map("SELECT object FROM pulls WHERE repository = ?1 AND open = 1 ORDER BY number", { name },
      function(row: Sqlite.Row): Pull return assert(Shape.decode_into(row:text(1), PULL.spec)) end)
  end

  --- Returns what the copy has of the pull request `number`, when that came, and when it was sure last. Returns false if it
  --- has nothing.
  function kept(self, name: string, number: integer): (Detail | false, integer, integer) | (nil, Failure)
    local row, why = self.db:one("SELECT detail, seen, fresh FROM pulls WHERE repository = ?1 AND number = ?2 AND detail IS NOT NULL",
      { name, { integer = number } })
    if row ~= nil then
      return assert(Shape.decode_into(row:text(1), DETAIL.spec)), row:integer(2), row:integer(3)
    end
    if why ~= nil then return nil, why end
    return false, 0, 0
  end

  --- Returns all that is known of the pull request `number` of `repo`, and when GitHub said so.
  function detail(self, name: string, repo: Github.Repository, number: integer): (Detail, integer) | (nil, Failure)
    local old, old_seen, fresh = self:kept(name, number)
    if old == nil then return nil, old_seen end
    if old ~= false and not is_old(fresh) then return old, old_seen end
    local done, why = self:once(("%s#%d"):format(name, number), function(): (true) | (nil, Failure)
      local detail, unasked = self.client:one(repo, number)
      if detail == nil then return nil, unasked end
      return self:keep(name, detail.pull, detail)
    end)
    if done == nil then
      if old ~= false and unreachable(why) then return old, old_seen end
      return nil, why
    end
    local now, seen = self:kept(name, number)
    if now == nil then return nil, seen end
    if now == false then
      return nil, Failure.new("the copy of the pull request is gone: read the file again")
    end
    return now, seen
  end

  --- Returns the change of the pull request as a patch. It stays the same while the two commits do.
  function diff(self, name: string, repo: Github.Repository, number: integer): (string) | (nil, Failure)
    local detail, why = self:detail(name, repo, number)
    if detail == nil then return nil, why end
    local of = detail.base_commit .. ".." .. detail.pull.commit
    local row, unread = self.db:one("SELECT diff FROM pulls WHERE repository = ?1 AND number = ?2 AND diff_of = ?3",
      { name, { integer = number }, of })
    if row ~= nil then return row:bytes(1) end
    if unread ~= nil then return nil, unread end
    local diff, unasked = Github.pull_diff(self.client.token, repo, number, { ...self.client.opts, max_bytes = MOST })
    if diff == nil then return nil, unasked end
    local kept, unkept = self.db:run("UPDATE pulls SET diff = ?3, diff_of = ?4 WHERE repository = ?1 AND number = ?2",
      { name, { integer = number }, Sqlite.blob(diff), of })
    if kept == nil then return nil, unkept end
    return diff
  end

  --- Returns the repositories that the person gave the app, as `owner/name`.
  function repositories(self): ({string}) | (nil, Failure)
    local asked, why: true?, Failure? = true, nil
    if is_old(self.given_at) then
      asked, why = self:once("", function(): (true) | (nil, Failure)
        local names, unasked = self.client:repositories()
        if names == nil then return nil, unasked end
        local kept, unkept = self.db:transact(function(): (true) | (nil, Failure)
          local cleared, uncleared = self.db:run("DELETE FROM given")
          if cleared == nil then return nil, uncleared end
          for _, name in ipairs(names) do
            local put, unput = self.db:run("INSERT OR IGNORE INTO given (name) VALUES (?1)", { name })
            if put == nil then return nil, unput end
          end
          return true
        end)
        if kept == nil then return nil, unkept end
        self.given_at = Clock.now_ns()
        return true
      end)
    end
    local names, unread = self.db:map("SELECT name FROM given ORDER BY name", {}, function(row: Sqlite.Row): string
      return row:text(1)
    end)
    if names == nil then return nil, unread end
    if why ~= nil and asked == nil and (#names == 0 or not unreachable(why)) then
      return nil, for_person(why)
    end
    return names
  end

  --- Returns the file `status` at the top.
  function status(self): (string) | (nil, Failure)
    if is_old(self.person_at) then
      local login, left = self.client:person()
      if login == nil then
        if self.person_at > 0 and unreachable(left) then return self.person end
        return nil, left
      end
      self.person_at = Clock.now_ns()
      self.person = line_of({ login = login, left = left, seen = time_text(self.person_at) })
    end
    return self.person
  end
end

--- Returns the files of the checks of a pull request, which `detail_of` returns.
local function checks_folder(copy: Copy, repo: Github.Repository, detail_of: function(): (Detail) | (nil, Failure)): Service.At
  --- Returns the checks, or a Failure if GitHub does not let the app read them.
  local function checks(): ({GithubPulls.Check}) | (nil, Failure)
    local detail, why = detail_of()
    if detail == nil then return nil, why end
    local refused = detail.pull.checks_why
    if refused ~= nil then
      return nil, Failure.new("GitHub does not give the checks: " .. refused)
    end
    return detail.checks
  end
  return Service.folder({
    index = text_file(function(): (string) | (nil, Failure)
      local all, why = checks()
      if all == nil then return nil, why end
      return check_lines(all)
    end),
  }, {
    names = function(): ({string}) | (nil, Failure)
      local all, why = checks()
      if all == nil then return nil, for_person(why) end
      local out: mut {string} = {}
      for _, check in ipairs(all) do
        local id = check.id
        if id ~= nil and check.run ~= nil then out[#out + 1] = tostring(id) end
      end
      return out
    end,
    find = function(text: string): Service.At?
      local id = math.tointeger(tonumber(text:match("^%d+$")))
      if id == nil then return nil end
      return Service.folder({ log = text_file(function(): (string) | (nil, Failure)
        local log, why = Github.job_log(copy.client.token, repo, id, { ...copy.client.opts, max_bytes = MOST })
        if log == nil and why.code == 404 then
          return nil, Failure.new("GitHub has no log of this check: the job has not ended, or it is no job of GitHub Actions, or the log is too old")
        end
        if log == nil then return nil, why end
        return log
      end) })
    end,
  })
end

--- Returns the folder of the pull request `number`.
local function pull_folder(copy: Copy, name: string, repo: Github.Repository, number: integer): Service.At
  --- Returns the file with the text that `says` makes of the detail.
  local function told(says: function(detail: Detail, seen: integer): string): Service.At
    return text_file(function(): (string) | (nil, Failure)
      local detail, seen = copy:detail(name, repo, number)
      if detail == nil then return nil, seen end
      return says(detail, seen)
    end)
  end
  return Service.folder({
    status = told(function(detail: Detail, seen: integer): string
      local object = about(detail.pull)
      object["merged"], object["url"], object["seen"] = detail.pull.merged, detail.pull.url, time_text(seen)
      local mergeable = detail.mergeable
      if mergeable ~= nil then object["mergeable"] = mergeable end
      return line_of(object)
    end),
    title = told(function(detail: Detail): string return detail.pull.title .. "\n" end),
    ["body.md"] = told(function(detail: Detail): string return detail.body end),
    ["changes.diff"] = text_file(function(): (string) | (nil, Failure)
      return copy:diff(name, repo, number)
    end),
    said = told(function(detail: Detail): string return said_lines(detail.said) end),
    checks = checks_folder(copy, repo, function(): (Detail) | (nil, Failure)
      local detail, why = copy:detail(name, repo, number)
      if detail == nil then return nil, why end
      return detail
    end),
  })
end

--- Returns the folder `pull` of a repository.
local function pulls_folder(copy: Copy, name: string, repo: Github.Repository): Service.At
  return Service.folder({
    index = text_file(function(): (string) | (nil, Failure)
      local pulls, why = copy:open_pulls(name, repo)
      if pulls == nil then return nil, why end
      local out: mut {string} = {}
      for i, pull in ipairs(pulls) do
        out[i] = line_of(about(pull))
      end
      return table.concat(out)
    end),
  }, {
    names = function(): ({string}) | (nil, Failure)
      local pulls, why = copy:open_pulls(name, repo)
      if pulls == nil then return nil, for_person(why) end
      local out: mut {string} = {}
      for i, pull in ipairs(pulls) do
        out[i] = tostring(pull.number)
      end
      return out
    end,
    -- A path asks nothing of GitHub, so a number that is no pull request fails when its files are read.
    find = function(text: string): Service.At?
      local number = math.tointeger(tonumber(text:match("^[1-9]%d*$")))
      return if number ~= nil then pull_folder(copy, name, repo, number) else nil end
    end,
  })
end

--- Returns the folder of the person or organization `owner`.
local function owner_folder(copy: Copy, owner: string): Service.At
  return Service.folder({}, {
    names = function(): ({string}) | (nil, Failure)
      local all, why = copy:repositories()
      if all == nil then return nil, why end
      local out: mut {string} = {}
      for _, full in ipairs(all) do
        local its, name = full:match("^([^/]+)/(.+)$")
        if its ~= nil and name ~= nil and its:lower() == owner:lower() then out[#out + 1] = name end
      end
      return out
    end,
    find = function(name: string): Service.At?
      local repo, _ = Github.repository("https://github.com/" .. owner .. "/" .. name)
      -- An address can end with .git or not, but a folder has one name.
      if repo == nil or repo.name ~= name then return nil end
      -- GitHub takes a name in any case for the same one.
      return Service.folder({ pull = pulls_folder(copy, (owner .. "/" .. name):lower(), repo) })
    end,
  })
end

--- Opens the files, in a task of [`Poll.run`]. Makes the database if it is missing. Returns nil and a Failure if it cannot
--- be opened.
function GithubFiles.open(how?: GithubFiles.Options): (GithubFiles.Open) | (nil, Failure)
  local given: GithubFiles.Options = how or {}
  local path = given.path
  if path == nil then
    local folder, why = Fs.state_dir("cosmic")
    if folder == nil then return nil, why end
    path = folder .. "/github.db"
  end
  local db, unopened = Sqlite.open(path, { writable = true, mode = 0x180, wal = true, synchronous = "normal" })
  if db == nil then return nil, unopened end
  local version, old = db:migrate(STEPS)
  if version == nil then
    local _, _ = db:close()
    return nil, old
  end
  local cleared, uncleared = db:run("DELETE FROM pulls WHERE open = 0 AND seen < ?1", { { integer = Clock.now_ns() - KEPT } })
  if cleared == nil then
    local _, _ = db:close()
    return nil, uncleared
  end
  local copy: Copy = {
    client = GithubPulls.client(given.token or TOKEN, { timeout_ns = ANSWER, request = given.request }),
    db = db, flights = {}, given_at = 0, person = "", person_at = 0,
  }
  return {
    at = Service.folder({
      README = Service.readme(README),
      status = text_file(function(): (string) | (nil, Failure) return copy:status() end),
    }, {
      names = function(): ({string}) | (nil, Failure)
        local all, why = copy:repositories()
        if all == nil then return nil, why end
        local out: mut {string} = {}
        local there: mut {string: boolean} = {}
        for _, full in ipairs(all) do
          local owner = full:match("^[^/]+") or full
          if there[owner] == nil then out[#out + 1] = owner end
          there[owner] = true
        end
        return out
      end,
      find = function(owner: string): Service.At?
        return if owner:find("^%w[%w_-]*$") ~= nil then owner_folder(copy, owner) else nil end
      end,
    }),
    close = function(): (true) | (nil, Failure) return db:close() end,
  }
end

--- Serves the files as the service `name` until a signal comes ([`Service.run`]).
--- @entry a program that serves the pull requests of the person
function GithubFiles.run(name: string): (true) | (nil, Failure)
  local open: mut {GithubFiles.Open} = {}
  return Service.run(name, function(): (Service.At) | (nil, Failure)
    local files, why = GithubFiles.open()
    if files == nil then return nil, why end
    open[1] = files
    return files.at
  end, function()
    for _, files in ipairs(open) do
      local _, _ = files.close()
    end
  end)
end

return GithubFiles
