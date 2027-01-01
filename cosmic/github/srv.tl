--- The pull requests of GitHub as files, for [`Directory.serve`]: a program reads them with `cat`, changes them with `echo`, and needs no client. The
--- path is the address at GitHub with another start, so https://github.com/cosmic-lua/cosmic/pull/7285 is
--- `cosmic-lua/cosmic/pull/7285/`.
---
---     cat /mnt/github/README                                 what each file is
---     cat /mnt/github/cosmic-lua/cosmic/pull/index           the open pull requests, a line of JSON for each
---     cat /mnt/github/cosmic-lua/cosmic/pull/7285/body.md    the description of one
---     echo 'Good.' >> /mnt/github/cosmic-lua/cosmic/pull/7285/said
---                                                            adds a comment
---
--- [`GithubFiles.open`] makes the files, and [`GithubFiles.run`] serves them until a signal comes:
---
---     cosmic -e 'assert(require("cosmic.github.srv").run("github"))'
---
--- The service never has the person's token. It sends the name `key:api.github.com`, and [`cosmic.factotum.srv`] puts the
--- token in its place where the connection leaves the machine.
---
--- `OWNER/REPO/pull` is a folder of conversations as [`cosmic.service.conversations`] has them, so a program that knows
--- comments works with pull requests too.
---
--- What GitHub said last is in an SQLite database. A file that is opened within 15 seconds of that is read from there, and so
--- is one while GitHub cannot be reached. The database can be deleted at any time.
--- @public

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Github = require("cosmic.github")
local GithubPulls = require("internal.cosmic.github_pulls")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Time = require("cosmic.time")

--- The file `README`.
local README <const> = [[
The pull requests of GitHub: read, open, change, answer and merge them.

# Files

    status                     a JSON object: `login` is the person, and `left` is how many points GitHub gives this
                               person until the hour ends. Most requests cost 1 of 5000
    event                      a read waits for the next change in any repository that `ls` shows
    OWNER/REPO/pull/index      a JSON object on a line for each open pull request, oldest first
    OWNER/REPO/pull/new        takes a pull request as JSON and opens it. If the file stays open, a read then gives its
                               number. `head` is a branch that is pushed, and `title` is needed too. `body`, `base` and
                               `draft` can be there. `base` is the default branch if it is missing
    OWNER/REPO/pull/event      a read waits for the next change in the repository
    OWNER/REPO/pull/NUMBER/    a pull request. The listing has only the open ones, but each number works

In the folder of a pull request:

    status          a JSON object. It has what `index` has, and also `merged`, `mergeable`, `url` and `seen`, the time when
                    GitHub said this
    title           the title. A write changes it
    body.md         the description, in Markdown. A write changes it
    changes.diff    the change as a patch
    said            the conversation: a JSON object on a line for each comment and each review with a text, with `at`, `by`
                    and `text`. Comments on lines of the change are not here. What a program writes until it closes the
                    file is one more comment, with `>` and with `>>`
    checks/index    a JSON object on a line for each check on the last commit, with `id`, `name`, `state` and `result`
    checks/ID/log   the output of a job of GitHub Actions, once it has ended
    ctl             takes one command on each line. A read gives the lines for what is so now
    event           a read waits for the next change of the pull request

# The lines of ctl

    state closed    closes the pull request
    state open      opens it again
    draft           makes it a draft
    ready           makes it ready for review
    merge           merges the newest commit, in the way that GitHub's button has for this person and repository
    merge COMMIT    merges only if that is the newest commit. The first characters of it are enough
    rerun           runs the failed jobs of GitHub Actions again

A write returns once GitHub has the change, and what is read after that has it too. It fails with GitHub's words if GitHub
refuses. Who can write to these files acts as the person who is signed in.

`ls` shows the repositories that the person gave the GitHub app. Others work by their path, if the person can read them.

In `status` and `index`, `state` is `open` or `closed`, and `checks` has the numbers of checks that are `failed`, `pending`
and `passed`. A field is missing if GitHub does not say, such as `mergeable` while it works that out.

What is read is at most 15 seconds old. If GitHub cannot be reached, it is what GitHub said last, and `seen` in `status` has
the time.

# The lines of event

Each line is a JSON object with `repo`, `id`, which is the number, and `op`:

    new       the pull request was opened
    said      someone wrote a comment or a review. `by` and `text` are as in `said`
    pushed    it has another last commit, `commit`
    edited    it has another title, description or base
    ready     it is ready for review
    draft     it is a draft again
    checks    a check has failed, or all checks are done. `checks` has the numbers
    closed    it was closed. `merged` says if it was merged
    open      it was opened again

To miss nothing, open `event` first and then read the files. What changes here, `event` gives at once. For the rest, the
service asks GitHub once a minute while a program has an `event` open, and every 5 minutes after 10 minutes without a
change. What changes and changes back between two questions is left out.

If GitHub cannot be reached, a read waits on. If GitHub refuses, as after the end of a sign-in, the read fails, and the next
one waits again. The `event` at the top is for the repositories that `ls` shows when it is opened, and it does not open if
one of them cannot be read.

Each request needs a sign-in to GitHub. Without one, each read and write fails with a text that says how to sign in.

The code is not here: get it with `cosmic git`.

# Examples

    grep '"draft":false' OWNER/REPO/pull/index
    cat OWNER/REPO/pull/7285/body.md OWNER/REPO/pull/7285/changes.diff
    grep '"result":"failure"' OWNER/REPO/pull/7285/checks/index
    echo rerun > OWNER/REPO/pull/7285/ctl
    echo 'Rename `near` first.' >> OWNER/REPO/pull/7285/said
    exec 3<> OWNER/REPO/pull/new
    echo '{"head":"my-branch","title":"sh: a shorter prompt","body":"...","draft":true}' >&3
    read number <&3
    exec 3< OWNER/REPO/pull/7285/event
    grep -q '"merged":true' OWNER/REPO/pull/7285/status || grep -m1 '"merged":true' <&3
]]

--- What stands for the person's token. [`cosmic.factotum.srv`] has the secret.
local TOKEN <const> = "key:api.github.com"
--- How old what is read can be.
local FRESH <const> = Clock.seconds(15)
--- How long GitHub may take for one request.
local ANSWER <const> = Clock.seconds(30)
--- The longest answer that is read, such as a job log.
local MOST <const> = 64 * 1024 * 1024
--- How long a closed pull request that nobody reads stays in the database.
local KEPT <const> = Clock.hours(24 * 30)

--- The time between two questions for changes: while there are some, and when there was none for [`QUIET`].
local OFTEN <const>, SELDOM <const>, QUIET <const> = Clock.seconds(60), Clock.minutes(5), Clock.minutes(10)
--- How far the clock of this machine can be from GitHub's.
local SKEW <const> = Clock.minutes(5)

--- The schema, one step for each version ([`Sqlite.Handle.migrate`]). `object` is a [`GithubPulls.Pull`] and `detail` a
--- [`GithubPulls.Detail`]. `seen` is when `detail` came, and `fresh` is that time too, or 0 if it changed since then.
--- `listed` and `fresh` of a repository are the same for the list of its open pull requests. `diff_of` names the commits
--- that `diff` is the change of. `given` has the repositories that the person gave the app, as `owner/name`.
local STEPS <const>: {Sqlite.Migration} = { [[
CREATE TABLE repositories (name TEXT PRIMARY KEY, object TEXT NOT NULL, listed INTEGER NOT NULL,
  fresh INTEGER NOT NULL) STRICT, WITHOUT ROWID;
CREATE TABLE pulls (repository TEXT NOT NULL, number INTEGER NOT NULL, open INTEGER NOT NULL, object TEXT NOT NULL,
  detail TEXT, seen INTEGER NOT NULL DEFAULT 0, fresh INTEGER NOT NULL DEFAULT 0, diff_of TEXT, diff BLOB,
  PRIMARY KEY (repository, number)) STRICT;
CREATE TABLE given (name TEXT PRIMARY KEY) STRICT, WITHOUT ROWID;
]] }

--- What a program writes to `new`.
local record Draft
  head: string
  title: string
  body?: string
  base?: string
  draft?: boolean
end

local type Pull = GithubPulls.Pull
local type Detail = GithubPulls.Detail
local type Repository = GithubPulls.Repository
local PULL <const> = Shape.record_of("Pull")
local DETAIL <const> = Shape.record_of("Detail")
local DRAFT <const> = Shape.record_of("Draft"):strict()
local REPOSITORY <const> = Shape.record_of("Repository")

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
    --- Ends what asks GitHub, and closes the database. The files cannot be read after that.
    close: function(): (true) | (nil, Failure)
  end
end

--- A request that is under way, for all who need its result.
local record Flight
  mut done: boolean
  mut why?: Failure
  ended: Poll.Notifier
  mut task?: Poll.Task
  --- When it began, a time of [`Clock.monotonic_ns`].
  began: integer
end

--- A program that has an `event` open.
local record Watch
  --- The repositories that it waits for, by name.
  names: {string: Github.Repository}
  --- The pull request that it waits for, or nil for all.
  number?: integer
  --- The lines that it has not read.
  lines: mut {string}
  --- Why GitHub refused the last question for a repository, by its name. The next read fails with it.
  whys: mut {string: Failure}
  more: Poll.Notifier
end

--- What asks GitHub for the changes in a repository while a program waits for them.
local record Asker
  task: Poll.Task
  --- Told when something has changed, because the next question comes sooner then.
  stir: Poll.Notifier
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

--- Returns what a line of `said` has.
local function said_object(said: GithubPulls.Said): {string: Json.Value}
  local object: mut {string: Json.Value} = { at = said.at, text = said.text }
  local by, review = said.by, said.review
  if by ~= nil then object["by"] = by end
  if review ~= nil then object["review"] = review end
  return object
end

--- Returns the line of `event` that says that `op` was done to `pull`, with the fields of `more`.
local function event_line(pull: Pull, op: string, more?: {string: Json.Value}): string
  local object: mut {string: Json.Value} = { id = tostring(pull.number), op = op, at = pull.changed,
    repo = pull.url:match("^https://[^/]+/([^/]+/[^/]+)/") or "" }
  for name, value in pairs(more or {}) do
    object[name] = value
  end
  return line_of(object)
end

local function said_lines(said: {GithubPulls.Said}): string
  local out: mut {string} = {}
  for i, each in ipairs(said) do
    out[i] = line_of(said_object(each))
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

--- Returns the texts of `now` that `before` does not have.
local function new_texts(before: Pull, now: Pull): {GithubPulls.Said}
  local there: mut {string: boolean} = {}
  local last = ""
  for _, text in ipairs(before.recent) do
    there[text.key] = true
    if text.at > last then last = text.at end
  end
  local out: mut {GithubPulls.Said} = {}
  for _, text in ipairs(now.recent) do
    -- An older text can come back into the newest ones when one after it is deleted.
    if there[text.key] == nil and text.at >= last then out[#out + 1] = text end
  end
  return out
end

--- Returns whether the checks of `now` are worth a line: one more has failed, or the last one has ended.
local function checks_news(before: Pull, now: Pull): boolean
  local checks, old = now.checks, before.checks
  if checks == nil then return false end
  if old == nil or before.commit ~= now.commit then
    return checks.failed > 0 or (checks.pending == 0 and checks.passed > 0)
  end
  return checks.failed > old.failed or (checks.pending == 0 and old.pending > 0)
end

--- Returns the lines of `event` for the change from `before` to `now`.
local function news_of(before: Pull, now: Pull): {string}
  local out: mut {string} = {}
  local function add(op: string, more?: {string: Json.Value})
    local line = event_line(now, op, more)
    out[#out + 1] = line
  end
  if now.open and not before.open then add("open") end
  for _, text in ipairs(new_texts(before, now)) do
    add("said", said_object(text))
  end
  if now.commit ~= before.commit then add("pushed", { commit = now.commit }) end
  if now.title ~= before.title or now.edited ~= before.edited or now.base ~= before.base then
    add("edited")
  end
  if now.draft ~= before.draft then add(if now.draft then "draft" else "ready" end) end
  if checks_news(before, now) then add("checks", { checks = about(now)["checks"]! }) end
  if before.open and not now.open then add("closed", { merged = now.merged }) end
  return out
end

--- Returns the name of a pull request here.
local function key_of(name: string, number: integer): string
  return ("%s#%d"):format(name, number)
end

--- The copy of what GitHub has, and what asks GitHub for more.
local class Copy
  client: GithubPulls.Client
  db: Sqlite.Handle
  --- The requests that are under way, by what they are for.
  flights: mut {string: Flight}
  --- When a change of a pull request was done last, by its name and number, and of any one in a repository, by its name.
  --- What was asked before that is older.
  written: mut {string: integer}
  --- Held while GitHub makes a change, so that the answers come in the order of the changes.
  changing: Poll.Lock
  --- The programs that have an `event` open, and what asks GitHub for changes meanwhile, for each repository.
  watches: mut {Watch}
  askers: mut {string: Asker}
  --- When a repository was changed last, as far as it is known here.
  stirred: mut {string: integer}
  --- When GitHub said which repositories the person gave the app.
  mut given_at: integer
  --- The text of the file `status` at the top, and when GitHub said so.
  mut person: string
  mut person_at: integer

  --- Runs `work`, or waits for its result if another task has started it under the same name. It goes on when the task
  --- that waits is cancelled, because the others need its result.
  function once(self, name: string, work: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    local flight = self.flights[name]
    -- What was asked before a change does not have it. So that one ends first, and then GitHub is asked again.
    while flight ~= nil and flight.began < (self.written[name] or 0) do
      local woken, why = flight.ended:wait()
      if woken == nil then return nil, why end
      flight = self.flights[name]
    end
    if flight == nil then
      local started: Flight = { done = false, why = nil, ended = Poll.notifier(), task = nil, began = Clock.monotonic_ns() }
      self.flights[name], flight = started, started
      started.task = Poll.spawn(function()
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

  --- Puts `pull` in the copy, and `detail` if it is known. GitHub was asked at `asked`, a time of [`Clock.monotonic_ns`].
  --- Does nothing if the copy has a later state: a change can overtake the answer to a question, and one server of GitHub
  --- can be behind another. Returns the lines of `event` for what is new, which are for [`Copy.tell`] once it is all stored.
  function keep(self, name: string, asked: integer, pull: Pull, detail?: Detail): ({string}) | (nil, Failure)
    local row, unread = self.db:one("SELECT object FROM pulls WHERE repository = ?1 AND number = ?2", { name, { integer = pull.number } })
    if row == nil and unread ~= nil then return nil, unread end
    local before = if row ~= nil then row:text(1) else nil end
    local old = if before ~= nil then assert(Shape.decode_into(before, PULL.spec)) else nil end
    local overtaken = asked < (self.written[key_of(name, pull.number)] or asked)
    if old ~= nil and (overtaken or old.changed > pull.changed) then
      if detail == nil then return {} end
      -- What is older is better than nothing. The next read asks again.
      local put, unput = self.db:run("UPDATE pulls SET detail = ?3, seen = ?4, fresh = 0 WHERE repository = ?1 AND number = ?2 AND detail IS NULL",
        { name, { integer = pull.number }, assert(Json.encode_any(detail)), { integer = Clock.now_ns() } })
      if put == nil then return nil, unput end
      return {}
    end
    local news: {string} = {}
    if old ~= nil then
      news = news_of(old, pull)
    elseif pull.open then
      local listed, unlisted = self:listed(name)
      if listed == nil then return nil, unlisted end
      -- Each one that was open at the last list is in the copy. So this one is new, or it was closed then.
      if listed > 0 then
        local new = assert(Time.parse_rfc3339(pull.at)) > listed - SKEW
        -- Its checks can have ended before the first question.
        local lines: mut {string} = { event_line(pull, if new then "new" else "open" end) }
        for _, line in ipairs(news_of({ ...pull, checks = nil }, pull)) do
          lines[#lines + 1] = line
        end
        news = lines
      end
    end
    local object = assert(Json.encode_any(pull))
    local open = if pull.open then 1 else 0 end
    if detail ~= nil then
      local put, unput = self.db:run([[INSERT INTO pulls (repository, number, open, object, detail, seen, fresh) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6)
        ON CONFLICT DO UPDATE SET open = ?3, object = ?4, detail = ?5, seen = ?6, fresh = ?6]],
        { name, { integer = pull.number }, { integer = open }, object, assert(Json.encode_any(detail)), { integer = Clock.now_ns() } })
      if put == nil then return nil, unput end
      return news
    end
    if before == object then return news end
    local put, unput = self.db:run([[INSERT INTO pulls (repository, number, open, object) VALUES (?1, ?2, ?3, ?4)
      ON CONFLICT DO UPDATE SET open = ?3, object = ?4, fresh = 0]], { name, { integer = pull.number }, { integer = open }, object })
    if put == nil then return nil, unput end
    return news
  end

  --- Brings the open pull requests of `repo` into the copy, and the state of those that are no longer open.
  function list(self, name: string, repo: Github.Repository): (true) | (nil, Failure)
    local asked = Clock.monotonic_ns()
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
      if there[number] == nil then
        gone[#gone + 1], there[number] = number, true
      end
    end
    -- A program can also wait for one that is closed.
    for _, each in ipairs(self.watches) do
      local number = each.number
      if number ~= nil and each.names[name] ~= nil and there[number] == nil then
        gone[#gone + 1], there[number] = number, true
      end
    end
    local closed, unasked = self.client:some(repo, gone)
    if closed == nil then return nil, unasked end
    local news: mut {{string}} = {}
    local numbers: mut {integer} = {}
    local stored, unstored = self.db:transact(function(): (true) | (nil, Failure)
      for _, pulls in ipairs({ listed.pulls, closed }) do
        for _, pull in ipairs(pulls) do
          local kept, unkept = self:keep(name, asked, pull)
          if kept == nil then return nil, unkept end
          news[#news + 1], numbers[#numbers + 1] = kept, pull.number
        end
      end
      local now = Clock.now_ns()
      local fresh = if asked < (self.written[name] or asked) then 0 else now end
      return self.db:run("INSERT OR REPLACE INTO repositories (name, object, listed, fresh) VALUES (?1, ?2, ?3, ?4)",
        { name, assert(Json.encode_any(listed.repository)), { integer = now }, { integer = fresh } })
    end)
    if stored == nil then return nil, unstored end
    for i, lines in ipairs(news) do
      self:tell(name, numbers[i]!, lines)
    end
    return true
  end

  --- Returns when the open pull requests of the repository `name` were listed last, and when that list was sure last. Each
  --- is 0 for never.
  function listed(self, name: string): (integer, integer) | (nil, Failure)
    local row, why = self.db:one("SELECT listed, fresh FROM repositories WHERE name = ?1", { name })
    if row ~= nil then return row:integer(1), row:integer(2) end
    if why ~= nil then return nil, why end
    return 0, 0
  end

  --- Returns the open pull requests of `repo`.
  function open_pulls(self, name: string, repo: Github.Repository): ({Pull}) | (nil, Failure)
    local listed, fresh = self:listed(name)
    if listed == nil then return nil, fresh end
    if is_old(fresh) then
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
    local done, why = self:once(key_of(name, number), function(): (true) | (nil, Failure)
      local asked = Clock.monotonic_ns()
      local detail, unasked = self.client:one(repo, number)
      if detail == nil then return nil, unasked end
      local news, unkept = self:keep(name, asked, detail.pull, detail)
      if news == nil then return nil, unkept end
      self:tell(name, number, news)
      return true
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

  --- Makes the next read of the pull request `number` ask GitHub.
  function age(self, name: string, number: integer): (true) | (nil, Failure)
    return self.db:run("UPDATE pulls SET fresh = 0 WHERE repository = ?1 AND number = ?2", { name, { integer = number } })
  end

  --- Says that the pull request `number` may have changed now, or that there may be one more if it is nil. The next read
  --- of it and of the list asks GitHub.
  function doubt(self, name: string, number?: integer): (true) | (nil, Failure)
    local now = Clock.monotonic_ns()
    self.written[name] = now
    self:stir(name)
    if number ~= nil then
      self.written[key_of(name, number)] = now
      local aged, unaged = self:age(name, number)
      if aged == nil then return nil, unaged end
    end
    return self.db:run("UPDATE repositories SET fresh = 0 WHERE name = ?1", { name })
  end

  --- Runs the mutation `mutation` with `input`, and puts the pull request as it is then in the copy. Returns its number.
  --- `of` is the number if it is known before.
  function change(self, name: string, repo: Github.Repository, of: integer?, mutation: string, input: {string: Json.Value}): (integer) | (nil, Failure)
    local held, unheld = self.changing:acquire()
    if held == nil then return nil, unheld end
    local _held <close> = Defer.new(function() self.changing:release() end)
    local number, why: integer?, Failure? = nil, nil
    -- What is sent cannot be taken back, so the copy must hear of it also if the program ends.
    Poll.shielded(function()
      local detail, whole = self.client:change(repo, mutation, input)
      if detail == nil then
        -- GitHub can have the change if only its answer was lost.
        why = whole
        local _, _ = self:doubt(name, of)
        return
      end
      local now = Clock.monotonic_ns()
      self.written[key_of(name, detail.pull.number)] = now
      local news, unkept = self:keep(name, now, detail.pull, if whole then detail else nil end)
      if news == nil then
        why = unkept
        return
      end
      self:tell(name, detail.pull.number, news)
      if not whole then
        local doubted, undoubted = self:doubt(name, detail.pull.number)
        if doubted == nil then
          why = undoubted
          return
        end
      end
      number = detail.pull.number
    end)
    local made, failed = number, why
    if made == nil then return nil, failed or Failure.new("the change was cut off") end
    return made
  end

  --- Changes the pull request `number` as `change` does. `input` is what the mutation takes beside its id.
  function change_one(self, name: string, repo: Github.Repository, number: integer, mutation: string, input?: {string: Json.Value}): (true) | (nil, Failure)
    local detail, unread = self:detail(name, repo, number)
    if detail == nil then return nil, unread end
    local all: mut {string: Json.Value} = { [if mutation == "addComment" then "subjectId" else "pullRequestId" end] = detail.pull.key }
    for field, value in pairs(input or {}) do
      all[field] = value
    end
    local done, why = self:change(name, repo, number, mutation, all)
    if done == nil then return nil, why end
    return true
  end

  --- Returns what is known of the repository, as it was listed last.
  function repository(self, name: string, repo: Github.Repository): (Repository) | (nil, Failure)
    local pulls, why = self:open_pulls(name, repo)
    if pulls == nil then return nil, why end
    local row, unread = self.db:one("SELECT object FROM repositories WHERE name = ?1", { name })
    if row == nil then
      return nil, unread or Failure.new("the copy of the repository is gone: try again")
    end
    return assert(Shape.decode_into(row:text(1), REPOSITORY.spec))
  end

  --- Opens the pull request that the JSON `text` describes, and returns its number.
  function begin(self, name: string, repo: Github.Repository, text: string): (integer) | (nil, Failure)
    local draft, unfit = Shape.decode_into(text, DRAFT.spec)
    if draft == nil then
      return nil, Failure.within(unfit, "new takes {\"head\":BRANCH,\"title\":TEXT} with body, base and draft if needed")
    end
    local repository, why = self:repository(name, repo)
    if repository == nil then return nil, why end
    return self:change(name, repo, nil, "createPullRequest", { repositoryId = repository.key, headRefName = draft.head,
      baseRefName = draft.base or repository.branch, title = draft.title, body = draft.body or "", draft = draft.draft == true })
  end

  --- Merges the pull request `number`. Its newest commit must begin with `commit`, which is "" for any.
  function merge(self, name: string, repo: Github.Repository, number: integer, commit: string): (true) | (nil, Failure)
    local repository, why = self:repository(name, repo)
    if repository == nil then return nil, why end
    local input: mut {string: Json.Value} = { mergeMethod = repository.method }
    if commit ~= "" then
      local aged, unaged = self:age(name, number)
      if aged == nil then return nil, unaged end
      local detail, unread = self:detail(name, repo, number)
      if detail == nil then return nil, unread end
      local newest = detail.pull.commit
      if newest:sub(1, #commit) ~= commit:lower() then
        return nil, Failure.new(("the newest commit is %s, not %s: look at the change again"):format(newest, commit))
      end
      input["expectedHeadOid"] = newest
    end
    return self:change_one(name, repo, number, "mergePullRequest", input)
  end

  --- Runs the failed jobs of the pull request `number` again.
  function rerun(self, name: string, repo: Github.Repository, number: integer): (true) | (nil, Failure)
    local aged, unaged = self:age(name, number)
    if aged == nil then return nil, unaged end
    local detail, unread = self:detail(name, repo, number)
    if detail == nil then return nil, unread end
    local refused = detail.pull.checks_why
    if refused ~= nil then
      return nil, Failure.new("GitHub does not give the checks: " .. refused)
    end
    local runs: mut {integer: boolean} = {}
    for _, check in ipairs(detail.checks) do
      local run = check.run
      if run ~= nil and runs[run] == nil and GithubPulls.failed(check) then
        runs[run] = true
        local done, why = self.client:rerun(repo, run)
        local doubted, undoubted = self:doubt(name, number)
        if done == nil then return nil, why end
        if doubted == nil then return nil, undoubted end
      end
    end
    if next(runs) == nil then
      return nil, Failure.new("no job of GitHub Actions has failed on the last commit")
    end
    return true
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
    local diff, unasked = Github.pull_diff(self.client.token, repo, number, self.client.opts)
    if diff == nil then return nil, unasked end
    local kept, unkept = self.db:run("UPDATE pulls SET diff = ?3, diff_of = ?4 WHERE repository = ?1 AND number = ?2",
      { name, { integer = number }, Sqlite.blob(diff), of })
    if kept == nil then return nil, unkept end
    return diff
  end

  --- Says that the repository `name` changes now, so that the next question of an [`Asker`] comes soon.
  function stir(self, name: string)
    self.stirred[name] = Clock.monotonic_ns()
    local asker = self.askers[name]
    if asker ~= nil then asker.stir:notify_all() end
  end

  --- Gives `lines` to each program that waits for the pull request `number`.
  function tell(self, name: string, number: integer, lines: {string})
    if #lines == 0 then return end
    self:stir(name)
    for _, each in ipairs(self.watches) do
      if each.names[name] ~= nil and (each.number == nil or each.number == number) then
        table.move(lines, 1, #lines, #each.lines + 1, each.lines)
        each.more:notify_all()
      end
    end
  end

  --- Returns whether a program waits for the repository `name`.
  function watched(self, name: string): boolean
    for _, each in ipairs(self.watches) do
      if each.names[name] ~= nil then return true end
    end
    return false
  end

  --- Asks GitHub for the changes in `repo` until the task is cancelled. `stir` is that of its [`Asker`].
  function asks(self, name: string, repo: Github.Repository, stir: Poll.Notifier)
    local asked = Clock.monotonic_ns()
    self.stirred[name] = asked
    while true do
      local now = Clock.monotonic_ns()
      local quiet = now - (self.stirred[name] or 0) >= QUIET
      local due = asked + (if quiet then SELDOM else OFTEN end)
      if due > now then
        local _, ended = stir:wait(due - now)
        if ended ~= nil and ended.kind == "cancelled" then return end
      else
        local done, why = self:once(name, function(): (true) | (nil, Failure)
          return self:list(name, repo)
        end)
        if done == nil and why.kind == "cancelled" then return end
        asked = Clock.monotonic_ns()
        local refused = if done == nil and not unreachable(why) then for_person(why) else nil end
        for _, each in ipairs(self.watches) do
          if each.names[name] ~= nil then
            if done ~= nil then each.whys[name] = nil end
            if refused ~= nil then
              each.whys[name] = refused
              each.more:notify_all()
            end
          end
        end
      end
    end
  end

  --- Opens an `event` for the repositories `names`, or for the pull request `number` of one. It begins with what GitHub
  --- says now.
  function watch(self, names: {string: Github.Repository}, number?: integer): (Directory.Open) | (nil, Failure)
    for name, repo in pairs(names) do
      local pulls, why = self:open_pulls(name, repo)
      if pulls == nil then return nil, for_person(why) end
      if number ~= nil then
        local detail, unread = self:detail(name, repo, number)
        if detail == nil then return nil, for_person(unread) end
      end
    end
    local watch: Watch = { names = names, number = number, lines = {}, whys = {}, more = Poll.notifier() }
    self.watches[#self.watches + 1] = watch
    for name, repo in pairs(names) do
      if self.askers[name] == nil then
        local stir = Poll.notifier()
        self.askers[name] = { task = Poll.spawn(function() self:asks(name, repo, stir) end), stir = stir }
      end
    end
    local rest, last, last_at = "", "", -1
    return {
      read = function(at: integer, count: integer): (string) | (nil, Failure)
        -- A read at the same offset as the last did not get what that gave.
        if at == last_at then rest = last .. rest end
        last, last_at = "", -1
        while rest == "" do
          local line = table.remove(watch.lines, 1)
          local of, trouble = next(watch.whys)
          if line ~= nil then
            rest = line
          elseif of ~= nil and trouble ~= nil then
            watch.whys[of] = nil
            return nil, trouble
          else
            local woken, why = watch.more:wait()
            if woken == nil then return nil, why end
          end
        end
        last, last_at = rest:sub(1, count), at
        rest = rest:sub(count + 1)
        return last
      end,
      close = function(_: boolean): true
        for i, each in ipairs(self.watches) do
          if each == watch then
            table.remove(self.watches, i)
            break
          end
        end
        for name in pairs(names) do
          local asker = self.askers[name]
          if asker ~= nil and not self:watched(name) then
            asker.task:cancel()
            self.askers[name] = nil
          end
        end
        return true
      end,
    }
  end

  --- Ends all tasks, and closes the database.
  function close(self): (true) | (nil, Failure)
    for _, asker in pairs(self.askers) do
      asker.task:cancel()
    end
    for _, flight in pairs(self.flights) do
      local task = flight.task
      if task ~= nil then task:cancel() end
    end
    -- A change that is under way has to come into the copy.
    Poll.shielded(function() assert(self.changing:acquire()) end)
    return self.db:close()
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
    if why ~= nil and asked == nil and ((#names == 0 and self.given_at == 0) or not unreachable(why)) then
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

--- Returns a file `event`, which `opens` opens.
local function event_file(opens: function(): (Directory.Open) | (nil, Failure)): Service.At
  return Service.file({ mode = 0x124, open = function(_: Directory.How): (Directory.Open) | (nil, Failure)
    return opens()
  end })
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
        local log, why = Github.job_log(copy.client.token, repo, id, copy.client.opts)
        if log == nil and why.code == 404 then
          return nil, Failure.new("GitHub has no log of this check: the job has not ended, or it is no job of GitHub Actions, or the log is too old")
        end
        if log == nil then return nil, why end
        return log
      end) })
    end,
  })
end

--- The lines of `ctl` that are one mutation.
local CHANGES <const>: {string: string} = {
  closed = "closePullRequest", open = "reopenPullRequest", draft = "convertPullRequestToDraft", ready = "markPullRequestReadyForReview",
}

--- Returns the folder of the pull request `number`.
local function pull_folder(copy: Copy, name: string, repo: Github.Repository, number: integer): Service.At
  --- Returns what reads the text that `says` makes of the detail.
  local function told(says: function(detail: Detail, seen: integer): string): function(): (string) | (nil, Failure)
    return function(): (string) | (nil, Failure)
      local detail, seen = copy:detail(name, repo, number)
      if detail == nil then return nil, for_person(seen) end
      return says(detail, seen)
    end
  end
  --- Changes the pull request by the mutation `mutation`.
  local function change(mutation: string, input?: {string: Json.Value}): (true) | (nil, Failure)
    local done, why = copy:change_one(name, repo, number, mutation, input)
    if done == nil then return nil, for_person(why) end
    return true
  end
  return Service.folder({
    status = text_file(told(function(detail: Detail, seen: integer): string
      local object = about(detail.pull)
      object["merged"], object["url"], object["seen"] = detail.pull.merged, detail.pull.url, time_text(seen)
      local mergeable = detail.mergeable
      if mergeable ~= nil then object["mergeable"] = mergeable end
      return line_of(object)
    end)),
    title = Service.file({
      read = told(function(detail: Detail): string return detail.pull.title .. "\n" end),
      write = function(text: string): (true) | (nil, Failure)
        return change("updatePullRequest", { title = String.trim(text) })
      end,
    }),
    ["body.md"] = Service.file({
      read = told(function(detail: Detail): string return detail.body end),
      write = function(text: string): (true) | (nil, Failure)
        return change("updatePullRequest", { body = text })
      end,
    }),
    ["changes.diff"] = text_file(function(): (string) | (nil, Failure)
      return copy:diff(name, repo, number)
    end),
    said = Service.posts(told(function(detail: Detail): string return said_lines(detail.said) end), function(text: string): (true) | (nil, Failure)
      if text:find("%S") == nil then return true end
      -- The dot keeps the spaces at the start, which can be code in Markdown.
      return change("addComment", { body = String.trim("." .. text):sub(2) })
    end),
    ctl = Service.control(told(function(detail: Detail): string
      return (if detail.pull.open then "state open\n" else "state closed\n" end) .. (if detail.pull.draft then "draft\n" else "ready\n" end)
    end), {
      state = function(value: string): (true) | (nil, Failure)
        if value ~= "closed" and value ~= "open" then
          return nil, Failure.new("use: state closed, or state open")
        end
        return change(CHANGES[value]!)
      end,
      draft = Service.bare(function(verb: string): (true) | (nil, Failure)
        return change(CHANGES[verb]!)
      end),
      ready = Service.bare(function(verb: string): (true) | (nil, Failure)
        return change(CHANGES[verb]!)
      end),
      merge = function(commit: string): (true) | (nil, Failure)
        if commit:find("^%x*$") == nil then
          return nil, Failure.new("use: merge, or merge COMMIT")
        end
        local done, why = copy:merge(name, repo, number, commit)
        if done == nil then return nil, for_person(why) end
        return true
      end,
      rerun = Service.bare(function(_: string): (true) | (nil, Failure)
        local done, why = copy:rerun(name, repo, number)
        if done == nil then return nil, for_person(why) end
        return true
      end),
    }),
    event = event_file(function(): (Directory.Open) | (nil, Failure)
      return copy:watch({ [name] = repo }, number)
    end),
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
    new = Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      local number, why = copy:begin(name, repo, text)
      if number == nil then return nil, for_person(why) end
      local answer = Service.log()
      answer:append(("%d\n"):format(number))
      answer:finish()
      return answer
    end, function(): Service.Log? return nil end),
    event = event_file(function(): (Directory.Open) | (nil, Failure)
      return copy:watch({ [name] = repo })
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
  -- A web page has no memory that two programs share, so only a database for one program can have a write-ahead log there.
  local db, unopened = Sqlite.open(path, { writable = true, exclusive = true, busy_timeout_ns = Clock.seconds(5), mode = 0x180, wal = true, synchronous = "normal" })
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
    client = GithubPulls.client(given.token or TOKEN, { timeout_ns = ANSWER, max_bytes = MOST, request = given.request }),
    db = db, flights = {}, written = {}, changing = Poll.lock("the files of pull requests need a task of Poll.run"),
    watches = {}, askers = {}, stirred = {}, given_at = 0, person = "", person_at = 0,
  }
  return {
    at = Service.folder({
      README = Service.readme(README),
      status = text_file(function(): (string) | (nil, Failure) return copy:status() end),
      event = event_file(function(): (Directory.Open) | (nil, Failure)
        local all, why = copy:repositories()
        if all == nil then return nil, why end
        local names: mut {string: Github.Repository} = {}
        for _, full in ipairs(all) do
          local repo, _ = Github.repository("https://github.com/" .. full)
          if repo ~= nil then names[full:lower()] = repo end
        end
        return copy:watch(names)
      end),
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
    close = function(): (true) | (nil, Failure) return copy:close() end,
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
