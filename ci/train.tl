--- What train.yml does (`driver.tl train`): lands the pull requests that
--- are ready, several at once, on one tested commit.
---
--- One is ready when it is no draft, its branch is in this repository and
--- its checks passed (macos.yml's too, where it has one), and who opened it may push here: to mark it ready is
--- to ask for it to land. A fork's never boards. Anyone may open one of a
--- branch that is here already, so one that an App or a stranger opened
--- waits for an approval of its very head by someone who may push. The trains'
--- comment on it names, out of sight, a head that is off the trains or a
--- suspect. A push makes a new head that is neither, and whoever may push
--- can delete the comment, to let a head board again.
---
--- A train is a branch `train/run-<run id>-<attempt>`, with `-2` after it for a
--- step's second: main with each pull
--- request squashed onto it as one commit, whose message ends in a
--- `Landed-from: #N at <head>` line, after the one that names its share of
--- the checked suites. Its push runs ci.yml, and main
--- then moves to that very commit, so what lands is what was tested. One
--- run of this command does what the train's state asks for and ends;
--- train.yml starts it again when any run of ci, macos.yml or find.yml ends, and on a
--- schedule. Nothing is kept between runs but the branches, those comments (no
--- commit status: a job that may set one could report the `ci` that main
--- requires) and main's own commits, so a run that stops anywhere is taken up by the next:
---
--- - a train that main moved past, by another that landed, is dropped, its
---   run is cancelled, and it is built again. One whose change at fault is looked
---   for goes on until that is known, and so does one whose jobs run again, or that failed for good, since
---   its change at fault would fail the next train too; one that failed once with nobody named, or
---   as main does, is built again. One that holds a pull request which was closed or made a draft
---   is dropped at once, but for one of suspects, or whose change at fault is looked for; one on top of another only once that is over. One of suspects goes on too, as
---   what it fails still says who is at fault; where it passes, its pull
---   requests are suspects no more;
--- - one whose run is going is left to it, but where two of its jobs failed the
---   same test, or the compiler refused a file in one: then the change at fault is looked for at once, as below, and
---   the run is cancelled. A step sees that when it next runs, which any
---   run of ci that ends starts, as a pull request's;
--- - one whose run failed for the first time has its failed jobs run again,
---   but for one that most likely fails again. A file the compiler refused has the change at fault
---   looked for at once, since the same tree is refused again, and main, which
---   passed, holds none. A break that keeps the boot's own code from loading says
---   no such thing, and is run again. Where tests alone failed, and
---   each of them in two jobs, the first failure counts as the second;
--- - one that passed moves main (never forced: git refuses it where main
---   moved), unless one of its pull requests was closed or made a draft since, or its
---   branch no longer holds the tested commit: then the train is dropped, and built again.
---   A push on top of that commit stops nothing: what was tested lands;
--- - one of several that failed twice in a suite's tests, or does not build, has the change at
---   fault looked for: main and each of its commits run those tests, or only build, all at once
---   (ci/find.tl). A change they fail with, and passed before, is put off, with
---   a comment that says what failed, and the others board the next train.
---   Where that names none, a first failure has its jobs run again. Where the search had cut that
---   first attempt short, and the second fails tests it did not ask about, those are looked for in the same way;
--- - one that this did not settle, or whose push started no
---   run, is taken apart. Its pull requests become suspects, and the next trains hold a half
---   of the suspects each, until the one that fails is alone in a train. That one
---   is put off, with a comment that says what failed. Where one was pushed to
---   since, most likely the one at fault, the rest first go on together, once;
--- - one that fails as main does alone blames nobody: its pull requests are
---   held until main moves, or three hours, and only others board, one of
---   which may repair main. Main alone is tested, as the branch `train/main-<run id>-<attempt>`,
---   where a lone pull request failed twice, or only the checked suites did:
---   a train runs one share of those (ci/train_suites.tl), so a break may
---   have landed in a train that ran another share. It runs every test of
---   what the failed train ran, and its own failed jobs again once where one
---   gave no answer;
--- - an open pull request whose head main names in a `Landed-from:` line
---   is closed, with the commit that holds it. Where the line names an older
---   head of it, it stays open for the rest, and main is merged into its branch.
---
--- At most two trains go at once, beside one that failed: one of the pull requests that are no
--- suspects, and one of a half of the suspects or, where there are none, of others that
--- became ready since, or that the first had no room for. The second is built on top of
--- the first, so that both can land: it is left alone until the first landed,
--- and dropped where that one did not or will not. None is built on one of which a job failed. Where there is no first, or its first
--- attempt failed, the suspects go on main, and so does their other half
--- where there are only suspects.
---
--- One that failed holds nobody back while its jobs run again, its change at fault is
--- looked for, or main alone is tested: a train of the others goes on main beside it,
--- unless one of others or one made by hand stands on it, and it may still pass.
--- Whichever passes first lands, and the other is built again. Where that one failed too,
--- main may be at fault, and the others wait.
---
--- A pull request that conflicts with main is put off too, with a comment
--- naming the files, also before its checks ended, as GitHub runs none on it, and so is one that met a bump of the harness's epoch
--- on main and kept either side's value. One that conflicts only with another in the
--- train waits for the next train.
---
--- A pull request gets a comment of the trains' only where its owner must act, or
--- where the trains keep a mark on its head: a comment, and an edit of one, wakes
--- an agent that watches it. Joining a train, leaving one and landing say nothing:
--- the trains' commits name their pull requests, so GitHub links them there. It
--- holds one such comment at most. One that is put off gets it anew at the end,
--- as GitHub tells a person of no edit, and one that is past is taken off, not edited: at the latest as the pull request boards as no suspect, or lands.
---
--- The App may not push a change to a workflow file, so such a pull request
--- lands by hand, with [`Train.by_hand`] (`driver.tl train-by-hand`) and the
--- rights of who runs it: `train/hand-<numbers>-<time>`, held to the same
--- rules. It stands on the train that runs, but for one of suspects, if that one passed, or is in its
--- first attempt and none of its jobs named a test that failed. While its run goes on, the action builds no
--- train beside it: another could overtake it. One the action built before and
--- that passes lands, for its pull requests may be many: the one made by hand is then built again. Once it passed, it
--- goes before that one too, but only [`LANDED_WITHIN`] of when it could land, since the App may not land it and whoever may can be away.
--- One that failed its first attempt has its failed jobs run again by the action once it stands on main alone, as one of its own has, and goes first
--- meanwhile, unless one of its pull requests was pushed to since. One older than [`HAND_WITHIN`], or that failed for good, holds up nothing.
--- One of suspects on main, or one that failed and runs again, still may land
--- before the train it stands on landed. The action then closes its pull requests.
---
--- It reads REPOSITORY, RUN_ID, RUN_ATTEMPT, MOST (the most pull requests a
--- train holds), GITHUB_WORKSPACE (a checkout of main with its history),
--- GH_TOKEN (the job's own token, for the API) and PUSH_TOKEN (the whilpbot
--- App's, for git's pushes alone: a push by the job's own token starts no
--- run of ci).
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failures = require("ci.failures")
local Find = require("ci.find")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local FailedJobs = require("ci.failed_jobs")
local Proc = require("cosmic.proc")
local Report = require("ci.report")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")
local TrainSuites = require("ci.train_suites")

local record Train
  --- What a run of git answers: whether it succeeded, and its standard output.
  record Ran
    ok: boolean
    output: string
  end
  --- Runs git with `argv` in the checkout; `env` adds variables to its environment.
  type Git = function(argv: {string}, env?: {string:string}): Ran
  record Context
    client: GithubApi.Client
    repository: string
    --- Names the train this run builds, `run-<run id>-<attempt>`: no name
    --- is used twice.
    name: string
    --- The most pull requests one train holds.
    most: integer
    --- The App's token, for git's pushes alone; "" by hand, where git's own
    --- credentials push to `origin`.
    push_token: string
    git: Git
    --- Who may push here, as this step has learned it, by login.
    writers: mut {string:boolean}
    --- The runs of main alone that still speak for main, by commit: a head that one holds stays off.
    broken: mut {string:boolean}
    --- The time, in seconds since the epoch.
    now: integer
  end
end

--- One pull request of a train, as its commit names it.
local record Member
  number: integer
  head: string
  commit: string
end

local record Label
  name: string
end
local record RepoItem
  full_name: string
end
local record PullUser
  login: string
  type: string
end
local record PermissionAnswer
  permission: string
end
local PERMISSION <const> = Shape.record_of("PermissionAnswer")
local record Side
  ref: string
  sha: string
  repo?: RepoItem
end
local record PullItem
  number: integer
  state: string
  title: string
  draft: boolean
  --- This job may not comment on it then, so the trains could keep no mark on it.
  locked?: boolean
  labels: {Label}
  --- Nil where the account is gone.
  user?: PullUser
  head: Side
  base: Side
end
local PULL <const> = Shape.record_of("PullItem")

local record RefObject
  sha: string
end
local record RefItem
  ref: string
  object: RefObject
end
local REF <const> = Shape.record_of("RefItem")

local record RunItem
  id: integer
  --- When it ended, for one that did.
  updated_at?: string
  --- When it was made: one of main's may begin later.
  created_at?: string
  status: string
  conclusion?: string
  run_attempt: integer
end
local record RunsAnswer
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunsAnswer")
local RUN <const> = Shape.record_of("RunItem")

local record AppItem
  slug: string
end
local record CheckItem
  status: string
  conclusion?: string
  started_at?: string
  app: AppItem
end
local record ChecksAnswer
  check_runs: {CheckItem}
end
local CHECKS <const> = Shape.record_of("ChecksAnswer")

local record UserItem
  login: string
end
local record CommentItem
  id: integer
  body?: string
  user?: UserItem
end
local COMMENT <const> = Shape.record_of("CommentItem")

local record ReviewItem
  state: string
  commit_id?: string
  user?: PullUser
end
local REVIEW <const> = Shape.record_of("ReviewItem")

--- main, as each step fetches it.
local MAIN <const> = "refs/remotes/origin/main"

--- A pull request with this label boards before the others.
local FIRST <const> = "security"
--- The first line of the trains' comment on a pull request, which GitHub does not show.
local MARK <const> = "<!-- cosmic-train -->\n"
--- Who writes it, by the job's own token: another's comment that quotes the mark is not it.
local WRITER <const> = "github-actions[bot]"
--- How long taking the comments off a train's pull requests may take, in nanoseconds.
local CLEARED_WITHIN <const> = Clock.minutes(1)
--- The most bytes of a comment that quote what failed.
local MOST_QUOTED <const> = 4000
--- The most bytes of a pull request's own messages its commit holds.
local MOST_BODY <const> = 6000
--- How long a pushed train may show no run of ci, in seconds.
local STARTED_WITHIN <const> = 30 * 60
--- How long after it was built a train made by hand may keep the action from
--- building one, in seconds.
local HAND_WITHIN <const> = 90 * 60
--- How long a train made by hand that passed keeps the action from building or
--- landing one, in seconds, from when it could land.
local LANDED_WITHIN <const> = 5 * 60
--- How long a run of main alone holds the heads that failed as it did, in
--- seconds: then they are tried again, for a failure that was not main's
--- own (a service, the date).
local HELD_WITHIN <const> = 3 * 60 * 60
--- The job that sums up a train's others, and joins what the native suites'
--- halves, and the whole checked suite's shares, say of the C functions.
local GATE <const> = "ci"
--- The jobs of the checked suites, of which a train may run a share alone.
local CHECKED_JOBS <const> = "^linux%-x86_64%-checked"
--- Those of them that ran one, as ci/train_suites.tl names them.
local SHARED_JOBS <const> = "^linux%-x86_64%-checked.*%-%dof%d$"
--- The jobs a train runs only where its share is wide, or its change is.
local WIDE_JOBS <const> = "^linux%-x86_64%-checked%-%d$"
--- The most error annotations GitHub keeps of a step.
local MOST_KEPT <const> = 10
--- The most commits a comment names.
local MOST_COMMITS <const> = 50
--- Who the action's commits are by.
local APP_NAME <const> = "whilpbot[bot]"
local APP_EMAIL <const> = "whilpbot[bot]@users.noreply.github.com"
--- The files whose change the App may not push.
local WORKFLOWS <const> = "^%.github/workflows/"
--- What GitHub reads in a commit's message, in brackets, as no run of any workflow.
local SKIPS: {string:boolean} = { ["skip ci"] = true, ["ci skip"] = true, ["no ci"] = true,
  ["skip actions"] = true, ["actions skip"] = true }

local function path_of(c: Train.Context, rest: string): string
  return "repos/" .. c.repository .. "/" .. rest
end

--- Git's standard output, without its last newline; a git that fails raises.
local function git(c: Train.Context, argv: {string}): string
  local ran = c.git(argv)
  assert(ran.ok, "git " .. table.concat(argv, " ") .. " failed")
  return (ran.output:gsub("\n$", ""))
end

--- Pushes `refspec`, with the App's token in git's environment alone;
--- `lease` is a `--force-with-lease` value, "" for none.
local function pushed(c: Train.Context, refspec: string, lease: string): boolean
  if c.push_token == "" then
    return c.git({ "push", "--no-verify", "origin", refspec }).ok
  end
  local header = "AUTHORIZATION: basic " .. Codec.base64("x-access-token:" .. c.push_token)
  local env: {string:string} = { GIT_CONFIG_COUNT = "1",
    GIT_CONFIG_KEY_0 = "http.https://github.com/.extraheader", GIT_CONFIG_VALUE_0 = header,
    GIT_TERMINAL_PROMPT = "0" }
  local argv: mut {string} = { "push", "--no-verify" }
  if lease ~= "" then argv[#argv + 1] = "--force-with-lease=" .. lease end
  argv[#argv + 1] = "https://github.com/" .. c.repository .. ".git"
  argv[#argv + 1] = refspec
  return c.git(argv, env).ok
end

--- Sends one change to the API; a status other than `wanted` raises.
local function change(c: Train.Context, method: string, rest: string, value: any, wanted: integer)
  local reply = assert(GithubApi.request(c.client, method, path_of(c, rest), value))
  assert(reply.status == wanted, method .. " " .. rest .. " answered " .. tostring(reply.status) .. ": " .. reply.body)
end

--- Deletes the API's `rest`; one that is not there is no failure.
local function removed(c: Train.Context, rest: string)
  local reply = assert(GithubApi.request(c.client, "DELETE", path_of(c, rest)))
  assert(reply.status == 200 or reply.status == 204 or reply.status == 404,
    "DELETE " .. rest .. " answered " .. tostring(reply.status) .. ": " .. reply.body)
end

--- The second line of the trains' comment, which GitHub does not show
--- either, "" for a head that is none of these:
---
--- - `<!-- off SHA -->`;
--- - `<!-- suspect SHA N FROM -->`: N is the share of the checked suites that
---   the train which failed ran, for the smaller ones to run it again,
---   `Nwide` where it is wide, and `whole` after either where the suspects
---   ride together, once, before they are halved. FROM is that train's name,
---   without `train/`: a failure is one suspect's among those of one FROM;
--- - `<!-- held SHA MAIN -->`: MAIN is the commit of the run of main alone
---   that failed too.
local function mark_line(standing: string, sha: string, ...: string): string
  return "<!-- " .. table.concat({ standing, sha, ... }, " ") .. " -->\n"
end

--- How the trains hold a head.
local record Standing
  --- "off", "suspect", "held", or "" for none of them.
  state: string
  --- What a [`mark_line`] names after the head, "" for nothing.
  more: string
  --- The train that made it a suspect, "" for none, or for a mark that names none.
  from: string
end

--- The trains' own comments on `number`, oldest first.
local function comments_on(c: Train.Context, number: integer): {CommentItem}
  local pages = assert(GithubApi.pages(c.client, path_of(c, "issues/" .. tostring(number) .. "/comments?per_page=100")))
  local found: mut {CommentItem} = {}
  for _, page in ipairs(pages) do
    for _, item in ipairs((assert(Shape.decode_into(page, Shape.list(COMMENT.spec))))) do
      local user = item.user
      if user ~= nil and user.login == WRITER and (item.body or ""):sub(1, #MARK) == MARK then
        found[#found + 1] = item
      end
    end
  end
  return found
end

--- How the trains hold the head `sha` of `number`.
local function standing(c: Train.Context, number: integer, sha: string): Standing
  local all = comments_on(c, number)
  local last = all[#all]
  if last ~= nil then
    local state, head, more, from = (last.body or ""):sub(#MARK + 1):match("^<!%-%- (%a+) (%x+) ?(%w*) ?([%w%-]*) %-%->\n")
    if head == sha and (state == "off" or state == "suspect" or state == "held") then
      return { state = state, more = more or "", from = from or "" }
    end
  end
  return { state = "", more = "", from = "" }
end

--- Makes `text` the trains' comment on `number`: in place of the one there, or,
--- where there is none or `anew`, as a new one at the end, which GitHub tells its owner of.
--- `line` is its [`mark_line`], "" for none.
local function tell(c: Train.Context, number: integer, text: string, anew: boolean, line: string)
  local old = comments_on(c, number)
  local last = old[#old]
  local body = MARK .. line .. text
  if last == nil or anew then
    change(c, "POST", "issues/" .. tostring(number) .. "/comments", { body = body }, 201)
  elseif last.body ~= body then
    change(c, "PATCH", "issues/comments/" .. tostring(last.id), { body = body }, 200)
  end
  -- The others: a step that stopped here before left more than one.
  for i, item in ipairs(old) do
    if anew or i < #old then removed(c, "issues/comments/" .. tostring(item.id)) end
  end
end

--- Takes the trains' comments off `number`, and with them its mark: what they say is past.
local function clear(c: Train.Context, number: integer)
  for _, item in ipairs(comments_on(c, number)) do
    removed(c, "issues/comments/" .. tostring(item.id))
  end
end

--- Clears each of `numbers`. The trains do not hang on it: one that cannot be
--- cleared is a warning in the log, and none is begun after [`CLEARED_WITHIN`].
local function clear_each(c: Train.Context, numbers: {integer})
  local ends = Clock.now_ns() + CLEARED_WITHIN
  for _, number in ipairs(numbers) do
    if Clock.now_ns() > ends then
      print("::warning::train: GitHub is slow, so some pull requests keep a comment that is past")
      return
    end
    local ok, why = pcall(function() clear(c, number) end)
    if not ok then
      local reason = tostring(why):gsub("[\r\n].*", "")
      print("::warning::train: #" .. tostring(number) .. " keeps a comment that is past: " .. reason)
    end
  end
end

local function numbers_of(members: {Member}): {integer}
  local numbers: mut {integer} = {}
  for _, member in ipairs(members) do
    numbers[#numbers + 1] = member.number
  end
  return numbers
end

--- The train's branch as a link to its runs of ci, which works before the run is there.
local function linked(c: Train.Context, name: string): string
  return "[`" .. name .. "`](https://github.com/" .. c.repository .. "/actions/workflows/ci.yml?query=branch%3A" ..
    name:gsub("/", "%%2F") .. ")"
end

--- `text` as a Markdown code block that nothing in it ends, cut to
--- [`MOST_QUOTED`]: four spaces a line, no other line end than a newline,
--- and only ASCII where the cut, or the text, is no UTF-8.
local function quoted(text: string): string
  local short = text:gsub("\r", "")
  if #short > MOST_QUOTED then short = short:sub(1, MOST_QUOTED) .. "\n(cut)" end
  if utf8.len(short) == nil then short = short:gsub("[\128-\255]", "?") end
  return "\n\n    " .. (short:gsub("\n", "\n    "))
end

--- Keeps the head of `pull` off the trains, and says `why` on it.
local function put_off(c: Train.Context, pull: PullItem, why: string)
  -- By hand, whoever runs it reads why, and nothing is built.
  if c.push_token == "" then error("#" .. tostring(pull.number) .. ": " .. why, 0) end
  tell(c, pull.number, why .. "\n\nThis head is off the trains. Push a fix, and it boards again once its checks pass. " ..
      "Where the change is not at fault, delete this comment instead.", true, mark_line("off", pull.head.sha))
end

local function has_label(pull: PullItem, name: string): boolean
  for _, label in ipairs(pull.labels) do
    if label.name == name then return true end
  end
  return false
end

--- Whether the newest check named `name` from GitHub Actions on `sha`
--- passed; nil where there is none. A closed and reopened pull request
--- leaves a cancelled or skipped one of its earlier run, which says nothing.
--- With `cancelled`, a cancelled one counts, and did not pass.
local function verdict(c: Train.Context, sha: string, name: string, cancelled?: boolean): boolean?
  local text = assert(GithubApi.get(c.client, path_of(c, "commits/" .. sha .. "/check-runs?check_name=" .. name ..
      "&filter=latest&per_page=100")))
  local newest: CheckItem? = nil
  for _, check in ipairs((assert(CHECKS:decode_into(text))).check_runs) do
    if check.app.slug == "github-actions" and check.conclusion ~= "skipped" and
        (cancelled == true or check.conclusion ~= "cancelled") then
      if newest == nil or (check.started_at or "") > (newest.started_at or "") then
        newest = check
      end
    end
  end
  if newest == nil then return nil end
  return newest.conclusion == "success"
end

--- The commit's number and head its message's last line names; nil for
--- none. A line like it further up is the pull request's own text.
local function named_by(message: string, commit: string): Member?
  local last = message:gsub("%s+$", ""):match("([^\n]*)$") or ""
  local number, head = last:match("^Landed%-from: #(%d+) at (%x+)$")
  local whole = math.tointeger(tonumber(number))
  if whole == nil or head == nil then return nil end
  return { number = whole, head = head, commit = commit }
end

--- The pull requests the commits of `sha` above main hold, oldest first.
--- Nil where a commit names none: someone pushed it to the train.
local function members_of(c: Train.Context, sha: string): {Member}?
  local members: mut {Member} = {}
  for commit in git(c, { "rev-list", "--reverse", MAIN .. ".." .. sha }):gmatch("%x+") do
    local member = named_by(git(c, { "log", "-1", "--format=%B", commit }), commit)
    if member == nil then return nil end
    members[#members + 1] = member
  end
  return members
end

--- The heads of `number` that landed, each with the commit that brought it to main, newest first.
local function landed_heads(c: Train.Context, number: integer): {Member}
  local found: mut {Member} = {}
  local line = "Landed-from: #" .. tostring(number) .. " at "
  for commit in git(c, { "log", "--format=%H", "--fixed-strings", "--grep=" .. line, MAIN }):gmatch("%x+") do
    local member = named_by(git(c, { "log", "-1", "--format=%B", commit }), commit)
    if member ~= nil and member.number == number then found[#found + 1] = member end
  end
  return found
end

--- Whether main reverted `commit` since: it holds the change no more, and a merge with that commit would take it out
--- of a branch that holds it.
local function reverted(c: Train.Context, commit: string): boolean
  return git(c, { "log", "--format=%H", "--fixed-strings", "--grep=This reverts commit " .. commit, commit .. ".." .. MAIN }) ~= ""
end

--- What the branch at `head` of `number` adds to `base`, as `git log` takes it: without what landed with an older
--- head, unless there is nothing else. One that main reverted counts where the branch does not hold main's commit of
--- it, as then the branch brings it anew.
local function own_range(c: Train.Context, number: integer, base: string, head: string): {string}
  local whole = base .. ".." .. head
  local range: mut {string} = { whole }
  for _, member in ipairs(landed_heads(c, number)) do
    if c.git({ "merge-base", "--is-ancestor", member.head, head }).ok and
        (c.git({ "merge-base", "--is-ancestor", member.commit, head }).ok or not reverted(c, member.commit)) then
      range[#range + 1] = "^" .. member.head
    end
  end
  if #range > 1 and git(c, { "rev-list", "--count", "--no-merges", table.unpack(range) }) == "0" then
    return { whole }
  end
  return range
end

--- What the commit `ours` with `theirs` merged into it would be: the name of its tree, or nil and the files that
--- conflict, a line each.
local function merge_of(c: Train.Context, ours: string, theirs: string): string?, string
  local ran = c.git({ "merge-tree", "--write-tree", "--no-messages", "--name-only", ours, theirs })
  local tree, files = ran.output:match("^(%x+)\n?(.*)$")
  assert(tree ~= nil and files ~= nil, "git merge-tree failed")
  if ran.ok then return tree, "" end
  if files == "" then files = "(git names no file, as where one directory was renamed to two)" end
  return nil, (files:gsub("%s+$", ""))
end

--- Merges main into the branch of `pull`, which was pushed to since main got
--- `member`, an older head of it as one commit. git knows nothing of the two
--- being the same change, so the branch conflicts with its own commit on main, and GitHub runs no checks of one that
--- conflicts. So the merge is made with the older head and that commit
--- joined. True where main holds all of it already, and nothing was pushed.
local function caught_up(c: Train.Context, pull: PullItem, member: Member): boolean
  local head = pull.head.sha
  if standing(c, pull.number, head).state == "off" then return false end
  local tree = git(c, { "rev-parse", member.commit .. "^{tree}" })
  local joined = git(c, { "commit-tree", tree, "-p", member.commit, "-p", member.head, "-m", "joined" })
  local whole, files = merge_of(c, head, joined)
  local holds = "Main holds this pull request up to " .. member.head .. ", as " .. member.commit .. ". "
  if whole == nil then
    put_off(c, pull, holds .. "What was pushed since conflicts with main. Merge main, and keep this branch's side where " ..
        "main's is only the older push:" .. quoted(files))
    return false
  end
  if whole == tree then return true end
  local made = git(c, { "commit-tree", whole, "-p", head, "-p", member.commit, "-m",
    "Merge main, which holds #" .. tostring(pull.number) .. " up to " .. member.head })
  -- Never forced, so git refuses it where the branch was pushed to again: the next step makes another.
  if pushed(c, made .. ":refs/heads/" .. pull.head.ref, "") then
    tell(c, pull.number, holds .. "What was pushed since stays open here, and lands with a later train, once its checks pass and, where it needs one, its new head is approved. Main is merged into this branch for it: " ..
        "fetch the branch before the next push.", true, "")
    return false
  end
  if git(c, { "ls-remote", "origin", "refs/heads/" .. pull.head.ref }):match("^%x+") == head then
    put_off(c, pull, holds .. "The push that merges main into this branch, for what was pushed since, failed. " ..
        "Delete this comment to have it tried again, or merge main, and keep this branch's side where main's is only the older push.")
  end
  return false
end

--- Closes each of `pulls` whose very head main holds, with its commit:
--- those of a train that landed, whichever step moved main. One that was pushed to since
--- stays open, with main merged into it ([`caught_up`]). Those that may board.
local function close_landed(c: Train.Context, pulls: {PullItem}): {PullItem}
  local rest: mut {PullItem} = {}
  for _, pull in ipairs(pulls) do
    local commit: string? = nil
    local older: Member? = nil
    local all: mut {Member} = {}
    for _, member in ipairs(landed_heads(c, pull.number)) do
      if not reverted(c, member.commit) then all[#all + 1] = member end
    end
    for _, member in ipairs(all) do
      if member.head == pull.head.sha then commit = member.commit end
    end
    local boards = commit == nil
    local repo = pull.head.repo
    if commit == nil and #all > 0 and repo ~= nil and repo.full_name == c.repository and pull.locked ~= true then
      -- Where git cannot tell, the next step does.
      boards = c.git({ "fetch", "--no-tags", "origin", pull.head.sha }).ok
      if not boards then
        print("::warning::train: the branch of #" .. tostring(pull.number) .. " was not fetched")
      end
      for _, member in ipairs(all) do
        if boards and older == nil and c.git({ "merge-base", "--is-ancestor", member.head, pull.head.sha }).ok then
          older = member
        end
      end
    end
    if older ~= nil and not c.git({ "merge-base", "--is-ancestor", older.commit, pull.head.sha }).ok then
      local last = older
      boards = false
      local called, became = pcall(function(): boolean return caught_up(c, pull, last) end)
      if not called then
        -- The next step tries again.
        local why = tostring(became):gsub("[\r\n].*", "")
        print("::warning::train: main was not merged into #" .. tostring(pull.number) .. ": " .. why)
      elseif became then
        commit = last.commit
      end
    end
    if boards then
      rest[#rest + 1] = pull
    elseif commit ~= nil then
      -- First, as no step reads it again once it is closed.
      clear_each(c, { pull.number })
      change(c, "PATCH", "pulls/" .. tostring(pull.number), { state = "closed" }, 200)
    end
  end
  return rest
end

--- Whether a change from `from` to `to` holds a workflow file; its first path, "" for none.
local function workflow_in(c: Train.Context, from: string, to: string): string
  for path in git(c, { "diff", "--name-only", "--no-renames", "-z", from, to }):gmatch("[^%z]+") do
    if path:find(WORKFLOWS) ~= nil then return path end
  end
  return ""
end

--- The file that holds the test harness's epoch, and its line of the epoch, a token.
local EPOCH_FILE <const> = "internal/build/harness_epoch.tl"
local EPOCH_LINE <const> = 'harness_epoch%.epoch = "([^"]+)"'

--- Why `tree`, main with the change that `range` names ([`own_range`]), may stand on verdicts no run of it earned, "" where it
--- does not. A branch that bumped the epoch before it held main's newest bump must end on a token of neither: under
--- either stand the verdicts earned without the other's change. A bump made on top of main's is no such one, whatever
--- token it sets. The rule errs to refuse, which costs a merge of main and a fresh token drawn on top of it: a bump that
--- the branch took back counts, and so does one that came with another change, landed or not, unless main holds its
--- token now, as history does not tell either from a resolution that kept a value, nor a change that main took back
--- from one that stands. What it does not see is a rebase, which leaves no trace of when a bump was made.
--- `--full-history`, as git else leaves out the side of a merge whose file was not kept, and `--cc`, which shows a
--- token drawn in a merge.
local function epoch_kept(c: Train.Context, range: {string}, tree: string): string
  local words: mut {string} = { table.unpack(range) }
  words[#words + 1] = "--"
  words[#words + 1] = EPOCH_FILE
  local bumps = git(c, { "log", "--full-history", "--cc", "--format=%x00%H", "--unified=0", table.unpack(words) })
  if bumps:find("\n%++" .. EPOCH_LINE) == nil then return "" end
  local mains = c.git({ "show", MAIN .. ":" .. EPOCH_FILE })
  local merged = c.git({ "show", tree .. ":" .. EPOCH_FILE })
  local current = if mains.ok then mains.output:match(EPOCH_LINE) else nil end
  local kept = if merged.ok then merged.output:match(EPOCH_LINE) else nil end
  -- A change to the file's place or form is no bump, and harness_epoch_test.tl holds what it makes of it.
  if current == nil or kept == nil then return "" end
  -- The commit that brought main its token: the newest to add or drop it, as main's tip holds it.
  local brought = git(c, { "log", "--max-count=1", "--format=%H", '-S"' .. current .. '"', MAIN, "--", EPOCH_FILE }):match("^%x+")
  local missed = false
  local taken = kept == current
  for commit, patch in bumps:gmatch("%z(%x+)([^%z]*)") do
    for token in patch:gmatch("\n%++" .. EPOCH_LINE) do
      if token ~= current and (brought == nil or not c.git({ "merge-base", "--is-ancestor", brought, commit }).ok) then
        missed = true
        if token == kept then taken = true end
      end
    end
  end
  if not missed or not taken then return "" end
  return "This branch holds a bump of `epoch` in " .. EPOCH_FILE .. " made before it held main's newest bump, and ends on " ..
    "one of the two values. Tests may stand on verdicts earned without the other's change. Merge main, then keep neither: set `epoch` to \"\" " ..
    "and run `bin/cosmic test internal/build/harness_epoch_test.tl`, which prints a fresh value."
end

--- Why `members` may not land as they were tested, "" where they may. With `failed`, their train failed: what was
--- pushed on top of one since may be its fix, so that one is not waited for either.
local function changed(c: Train.Context, members: {Member}, failed?: boolean): string
  for _, member in ipairs(members) do
    local which = "#" .. tostring(member.number)
    local pull = assert(PULL:decode_into((assert(GithubApi.get(c.client, path_of(c, "pulls/" .. tostring(member.number)))))))
    if pull.state ~= "open" or pull.draft or pull.base.ref ~= "main" then
      return which .. " was closed or made a draft"
    end
    -- What was tested lands without what was pushed on top of it since, which stays for a later train.
    if pull.head.sha ~= member.head then
      if failed == true then return which .. " was pushed to since" end
      git(c, { "fetch", "--no-tags", "origin", pull.head.sha })
      if not c.git({ "merge-base", "--is-ancestor", member.head, pull.head.sha }).ok then
        return which .. " no longer holds the commit that was tested"
      end
    end
  end
  return ""
end

--- Moves main to the train at `sha`, whose run passed: "", or why it did
--- not, and the train is to be built again.
local function moved(c: Train.Context, sha: string, members: {Member}): string
  if not c.git({ "merge-base", "--is-ancestor", MAIN, sha }).ok then return "main moved" end
  if verdict(c, sha, "ci") ~= true then return "its commit holds no passed ci check" end
  local why = changed(c, members)
  if why ~= "" then return why end
  -- Never forced, so git and main's ruleset both refuse a main that moved.
  local took = pushed(c, sha .. ":refs/heads/main", "")
  git(c, { "fetch", "--no-tags", "origin", "+refs/heads/main:" .. MAIN })
  if c.git({ "merge-base", "--is-ancestor", sha, MAIN }).ok then return "" end
  -- Raises, and keeps the train, so the next step pushes it again and this
  -- one shows red: building it again would cost a whole run.
  assert(took or not c.git({ "merge-base", "--is-ancestor", MAIN, sha }).ok, "the push to main was refused: " .. sha)
  return "main moved"
end

local function run_url(c: Train.Context, run: RunItem): string
  return "https://github.com/" .. c.repository .. "/actions/runs/" .. tostring(run.id)
end

--- What the failed jobs of a run said failed, sorted.
local function lines_of(failed: FailedJobs.Run): {string}
  local lines: mut {string} = {}
  for message in pairs(failed.messages) do
    lines[#lines + 1] = message
  end
  table.sort(lines)
  return lines
end

--- What the failed jobs of `run` say failed, for a comment.
local function failures(c: Train.Context, run: RunItem?): string
  if run == nil then return "its push started no run of ci" end
  local lines = lines_of(FailedJobs.of(c.client, c.repository, run.id))
  return run_url(c, run) ..
    (if #lines == 0 then "\n\nNo job said which test failed, so the runner may be at fault." else quoted(table.concat(lines, "\n")) end)
end

--- Takes apart the train `name` of `members`, whose run `run` failed for good, or never
--- started: its pull requests are the suspects, and those that were suspects
--- with them are no more, as the failure is found here. One that
--- was withdrawn, locked or pushed to since is neither. `share` is what the
--- smaller trains run of the checked suites, and `note` what is said besides
--- of one that is put off. `aboard` holds the pull requests of the other trains.
local function took_apart(c: Train.Context, name: string, members: {Member}, run: RunItem?, pulls: {PullItem},
                          share: TrainSuites.Share, note: string, aboard: {integer:boolean}): string
  local held: mut {integer:PullItem} = {}
  local open: mut {integer} = {}
  for _, member in ipairs(members) do
    for _, pull in ipairs(pulls) do
      if pull.number == member.number and pull.locked ~= true then
        open[#open + 1] = pull.number
        if pull.head.sha == member.head then held[pull.number] = pull end
      end
    end
  end
  local only = members[1]
  if only ~= nil and #members == 1 then
    local pull = held[only.number]
    if pull == nil then
      clear_each(c, open)
      return "its one pull request changed since: #" .. tostring(only.number)
    end
    -- A step that stopped after it put this off has said why.
    if standing(c, pull.number, pull.head.sha).state ~= "off" then
      put_off(c, pull, "This change failed the train's run, alone on main: " .. failures(c, run) .. note)
    end
    return "put off, since it fails alone: #" .. tostring(only.number)
  end
  local from = name:gsub("^train/", "")
  -- A push to one of them is most likely the fix of what failed. Once: each push would else cost a train.
  local moved_on: mut {integer} = {}
  for _, number in ipairs(open) do
    if held[number] == nil then moved_on[#moved_on + 1] = number end
  end
  local whole = #moved_on > 0
  -- The train that made them suspects before this one, nil for none.
  local before: string? = nil
  for number, pull in pairs(held) do
    local stands = standing(c, number, pull.head.sha)
    if stands.state == "suspect" then
      local together = stands.more:find("whole$") ~= nil
      -- A step that stopped here marked it already.
      whole = whole and (stands.from == from) == together
      if stands.from ~= from then before = stands.from end
    end
  end
  local more = tostring(share.number) .. (if share.wide then "wide" else "" end) .. (if whole then "whole" else "" end)
  local failed = "Off " .. linked(c, name) .. ", which failed. " .. (if whole
    then "Another of its changes was pushed to since, so the rest go on the next train together."
    else "Smaller trains now find the change at fault." end)
  -- First, so that a step which stops here is taken up with `before` still named.
  for _, pull in ipairs(pulls) do
    local repo = pull.head.repo
    if before ~= nil and held[pull.number] == nil and aboard[pull.number] ~= true and repo ~= nil and
        repo.full_name == c.repository and not pull.draft and pull.locked ~= true then
      local stands = standing(c, pull.number, pull.head.sha)
      if stands.state == "suspect" and stands.from == before then
        clear(c, pull.number)
      end
    end
  end
  -- Each says whether it is a suspect, so one that cannot be told stops the step.
  for _, pull in ipairs(pulls) do
    if held[pull.number] ~= nil then
      tell(c, pull.number, failed, false, mark_line("suspect", pull.head.sha, more, from))
    end
  end
  -- What a train said on one of these is of an older head. One put off since is put off again by [`close_landed`].
  clear_each(c, moved_on)
  return "its pull requests are suspects (" .. tostring(#members) .. ")"
end

--- The open pull requests to main.
local function open_pulls(c: Train.Context): {PullItem}
  local pages = assert(GithubApi.pages(c.client, path_of(c, "pulls?state=open&base=main&sort=created&direction=asc&per_page=100")))
  local found: mut {PullItem} = {}
  for _, page in ipairs(pages) do
    for _, pull in ipairs((assert(Shape.decode_into(page, Shape.list(PULL.spec))))) do
      found[#found + 1] = pull
    end
  end
  return found
end

--- Whether `user` is a person who may push here.
local function may_push(c: Train.Context, user: PullUser?): boolean
  if user == nil or user.type ~= "User" then return false end
  local known = c.writers[user.login]
  if known ~= nil then return known end
  local rest = "collaborators/" .. user.login .. "/permission"
  local reply = assert(GithubApi.request(c.client, "GET", path_of(c, rest)))
  local may = false
  -- 404: the account is gone.
  if reply.status ~= 404 then
    assert(reply.status == 200, rest .. " answered " .. tostring(reply.status) .. ": " .. reply.body)
    local permission = assert(PERMISSION:decode_into(reply.body)).permission
    may = permission == "admin" or permission == "write"
  end
  c.writers[user.login] = may
  return may
end

--- Whether someone who may push here approved the very head of `pull`, and
--- none of them asks for changes: the last word of each counts, which
--- GitHub lists oldest first, and a comment is none.
local function approved(c: Train.Context, pull: PullItem): boolean
  local pages = assert(GithubApi.pages(c.client, path_of(c, "pulls/" .. tostring(pull.number) .. "/reviews?per_page=100")))
  local last: mut {string:ReviewItem} = {}
  for _, page in ipairs(pages) do
    for _, review in ipairs((assert(Shape.decode_into(page, Shape.list(REVIEW.spec))))) do
      local user = review.user
      if user ~= nil and review.state ~= "COMMENTED" and review.state ~= "PENDING" and may_push(c, user) then
        last[user.login] = review
      end
    end
  end
  local found = false
  for _, review in pairs(last) do
    if review.state == "CHANGES_REQUESTED" then return false end
    if review.state == "APPROVED" and review.commit_id == pull.head.sha then found = true end
  end
  return found
end

--- Fetches the head of `pull`; false where it was pushed to since the list was read.
local function fetched(c: Train.Context, pull: PullItem): boolean
  local ref = "refs/train/" .. tostring(pull.number)
  git(c, { "fetch", "--no-tags", "origin", "+refs/pull/" .. tostring(pull.number) .. "/head:" .. ref })
  return git(c, { "rev-parse", ref }) == pull.head.sha
end

--- What a pull request that conflicts with main in `files` is told.
local function conflicts(files: string): string
  return "This branch conflicts with main, in:" .. quoted(files)
end

--- Why `pull` cannot board now, or nil where it can, and how the trains
--- hold its head. Its owner sees each of these on the pull request, so none is
--- said there again, but for a conflict with main where the head has no gate yet: its run goes on, or GitHub, which
--- says nothing, started none because of the conflict.
local function waits(c: Train.Context, pull: PullItem): string?, Standing
  local none: Standing = { state = "", more = "", from = "" }
  if pull.draft then return "it is a draft", none end
  if pull.locked == true then return "its conversation is locked", none end
  local repo = pull.head.repo
  if repo == nil or repo.full_name ~= c.repository then
    return "its branch is not in this repository", none
  end
  local gate = verdict(c, pull.head.sha, "gate")
  if gate == nil and fetched(c, pull) then
    local tree, files = merge_of(c, MAIN, pull.head.sha)
    if tree == nil then
      if c.push_token == "" or standing(c, pull.number, pull.head.sha).state ~= "off" then
        put_off(c, pull, conflicts(files))
      end
      return "it conflicts with main", none
    end
  end
  if gate ~= true then return "its checks have not passed", none end
  if not may_push(c, pull.user) and not approved(c, pull) then
    return "who opened it may not push here, and nobody who may approved its head", none
  end
  local stands = standing(c, pull.number, pull.head.sha)
  if stands.state == "off" and c.push_token ~= "" then return "its head was put off", stands end
  if stands.state == "held" and c.broken[stands.more] == true and c.push_token ~= "" then
    return "main fails the same tests", stands
  end
  -- macos.yml runs for the paths it lists alone, so most heads have no such check. GitHub calls a run past its time
  -- cancelled.
  if verdict(c, pull.head.sha, "macos", true) == false then
    return "its macOS check has not passed", stands
  end
  return nil, stands
end

--- What became of a pull request the train was given.
local enum Boarded
  "on"
  "waits"
  "off"
end

--- The message of `pull`'s commit: its title, its own commits' messages
--- since `base` (cut to [`MOST_BODY`]), and the lines that name the train's
--- share of the checked suites and it. A `[skip ci]` in either would leave the whole train with no run.
local function message_of(c: Train.Context, pull: PullItem, range: {string}, share: TrainSuites.Share): string
  local head = pull.head.sha
  local one = git(c, { "rev-list", "--count", "--no-merges", table.unpack(range) }) == "1"
  local body = git(c, { "log", "--reverse", "--no-merges", "--format=" .. (if one then "%b" else "* %s%n%n%b" end), table.unpack(range) })
  if #body > MOST_BODY then body = body:sub(1, MOST_BODY) .. "\n(cut)" end
  local text = pull.title .. " (#" .. tostring(pull.number) .. ")\n\n" .. body:gsub("%s+$", "")
  text = text:gsub("%[([%a ]+)%]", function(words: string): string?
    return if SKIPS[words:lower()] == true then "(" .. words .. ")" else nil end
  end)
  text = text:gsub("([Ss]kip%-[Cc]hecks):", "%1 =")
  return text .. "\n\n" .. TrainSuites.line(share) .. "\nLanded-from: #" .. tostring(pull.number) .. " at " .. head .. "\n"
end

--- Puts `pull` on HEAD as one commit, or raises.
local function board_or_raise(c: Train.Context, pull: PullItem, share: TrainSuites.Share): Boarded
  local head = pull.head.sha
  -- A push since the list was read: its checks have not passed.
  if not fetched(c, pull) then return "waits" end
  local base = git(c, { "merge-base", MAIN, head })
  local path = workflow_in(c, base, head)
  if c.push_token == "" then
    -- The action puts off every change to a workflow file: that holds nothing here.
    assert(path ~= "" or standing(c, pull.number, head).state ~= "off", "#" .. tostring(pull.number) .. " was put off: see the comment on it")
  elseif path ~= "" then
    put_off(c, pull, "The train cannot push a change to a workflow file. This one lands by hand, " ..
        "with `bin/cosmic ci/driver.tl train-by-hand`, as doc/landing.md says:" .. quoted(path))
    return "off"
  end
  local tree, files = merge_of(c, MAIN, head)
  if tree == nil then
    put_off(c, pull, conflicts(files))
    return "off"
  end
  if tree == git(c, { "rev-parse", MAIN .. "^{tree}" }) then
    put_off(c, pull, "This branch changes nothing main does not hold already.")
    return "off"
  end
  local range = own_range(c, pull.number, base, head)
  local kept = epoch_kept(c, range, tree)
  if kept ~= "" then
    put_off(c, pull, kept)
    return "off"
  end
  -- A conflict with the train, or nothing left to add to it, is another's
  -- change in it: that one may not land.
  if not c.git({ "merge", "--squash", head }).ok or c.git({ "diff", "--cached", "--quiet" }).ok then
    return "waits"
  end
  local author = git(c, { "log", "--reverse", "--no-merges", "--format=%an <%ae>", table.unpack(range) }):match("^[^\n]+")
  git(c, { "commit", "--no-verify", "--quiet", "--cleanup=verbatim",
    "--author=" .. assert(author, "it has no commit of its own"), "--message=" .. message_of(c, pull, range, share) })
  return "on"
end

--- Puts `pull` on HEAD as one commit. HEAD and the tree are as they were
--- where it does not go on; one that git or the API fails for waits, and
--- keeps no other from boarding: that failure goes to `said`.
local function board(c: Train.Context, pull: PullItem, share: TrainSuites.Share, said: mut {string}): Boarded
  local called, became = pcall(function(): Boarded return board_or_raise(c, pull, share) end)
  if not called then
    local why = tostring(became):gsub("[\r\n].*", "")
    local warning = "::warning::train: #" .. tostring(pull.number) .. " did not board: " .. why
    said[#said + 1] = warning
  end
  if called and became == "on" then return "on" end
  git(c, { "reset", "--quiet", "--hard", "HEAD" })
  return if called and became == "off" then "off" else "waits" end
end

--- The newest commit of `rev` that a train landed with a share whose line
--- starts with `line`, "" for none, and the share. A pull request's own
--- text may hold such a line too, which counts for nothing.
local function landed_with(c: Train.Context, rev: string, line: string): string, TrainSuites.Share
  local found = git(c, { "log", "--max-count=" .. tostring(MOST_COMMITS), "--format=%H%n%B%x00", "--grep=^" .. line, rev })
  for commit, message in found:gmatch("(%x+)\n([^%z]*)%z") do
    local share = TrainSuites.named(message)
    if share.number ~= 0 and TrainSuites.line(share):sub(1, #line) == line then
      return commit, share
    end
  end
  return "", { number = 0, wide = false }
end

--- The share of the checked suites a train on `base` runs: the one after
--- the newest a train landed with.
local function next_share(c: Train.Context, base: string): TrainSuites.Share
  local _, newest = landed_with(c, base, "Checked-share: ")
  return TrainSuites.after(newest)
end

--- A train that goes on after the step looked at it.
local record Going
  name: string
  sha: string
  --- The pull requests it holds, without those of a train it stands on.
  numbers: {integer}
  --- How the trains hold them: all of one train are held alike.
  stands: Standing
  --- Whether it can still land, is in its first attempt and failed nothing yet.
  sound: boolean
  --- Whether it is no train of suspects, and failed, and none made by hand waits on it: others go on beside it.
  failed: boolean
end

--- The most trains of the action that go at once, some ten runners each. Neither main alone, which one may wait for, nor
--- one that failed, which runs a few jobs again, is counted.
local AT_ONCE <const> = 2
--- How many of `going` count for [`AT_ONCE`]: all but one that failed.
local function counted(going: {Going}): integer
  for _, train in ipairs(going) do
    if train.failed then return #going - 1 end
  end
  return #going
end

--- What the log says of one that is no suspect while a train of others goes.
local ANOTHER <const> = "waits for the train that goes"

--- The newest run of ci, or of the workflow file `of`, a push of the train's branch started on `sha`, nil for none.
local function run_of(c: Train.Context, name: string, sha: string, of?: string): RunItem?
  local text = assert(GithubApi.get(c.client, path_of(c, "actions/workflows/" .. (of or "ci.yml") .. "/runs?event=push&branch=" .. name ..
      "&head_sha=" .. sha .. "&per_page=1")))
  return assert(RUNS:decode_into(text)).workflow_runs[1]
end

--- Whether the first attempt of `run`, one that ran again, was cancelled: what it did not run it did not say.
local function cut_short(c: Train.Context, run: RunItem): boolean
  if run.run_attempt < 2 then return false end
  local text = assert(GithubApi.get(c.client, path_of(c, "actions/runs/" .. tostring(run.id) .. "/attempts/1")))
  return assert(RUN:decode_into(text)).conclusion == "cancelled"
end

--- One branch of a train.
local record Branch
  --- Without `refs/heads/`.
  name: string
  sha: string
end

--- The branches `kind` names: `run`, the action's, `hand`, or `main`, main alone.
local function trains(c: Train.Context, kind: string): {Branch}
  local pages = assert(GithubApi.pages(c.client, path_of(c, "git/matching-refs/heads/train/" .. kind .. "-")))
  local found: mut {Branch} = {}
  for _, page in ipairs(pages) do
    for _, item in ipairs((assert(Shape.decode_into(page, Shape.list(REF.spec))))) do
      local name = item.ref:match(if kind == "hand" then "^refs/heads/(train/hand%-[%d%-]+)$" else "^refs/heads/(train/" .. kind .. "%-%d+%-%d+%-?%d*)$" end)
      if name ~= nil then found[#found + 1] = { name = name, sha = item.object.sha } end
    end
  end
  return found
end

--- When the commit `sha` was made, in seconds since the epoch; 0 where git's answer is no time.
local function made_at(c: Train.Context, sha: string): integer
  return Report.seconds_of(git(c, { "log", "-1", "--format=%cd", "--date=format-local:%Y-%m-%dT%H:%M:%SZ", sha })) or 0
end

--- The commit of main `sha` stands on.
local function base_of(c: Train.Context, sha: string): string
  return git(c, { "merge-base", MAIN, sha })
end

--- Whether `alone`, a branch of main alone, speaks for main as it stood at
--- `base`: it stands on that commit, and its run is not over, or ended (where none
--- started, the branch was made) no longer than [`HELD_WITHIN`] ago.
local function speaks(c: Train.Context, alone: Branch, base: string): boolean
  git(c, { "fetch", "--no-tags", "origin", alone.sha })
  if git(c, { "rev-parse", alone.sha .. "^" }) ~= base then
    return false
  end
  local run = run_of(c, alone.name, alone.sha)
  if run ~= nil and run.status ~= "completed" then return true end
  local since = if run ~= nil then Report.seconds_of(run.updated_at or "") else nil end
  return c.now - (since or made_at(c, alone.sha)) < HELD_WITHIN
end

--- Has the failed jobs of `run` run again; false where GitHub will not.
local function ran_again(c: Train.Context, run: RunItem): boolean
  local again = assert(GithubApi.request(c.client, "POST", path_of(c, "actions/runs/" .. tostring(run.id) .. "/rerun-failed-jobs")))
  if again.status == 201 then return true end
  -- GitHub at fault, or a limit on requests, is asked again by the next step.
  assert(again.status < 500 and again.status ~= 429 and again.body:lower():find("rate limit", 1, true) == nil,
    "the re-run answered " .. tostring(again.status) .. ": " .. again.body)
  return false
end

--- Cancels the run of the train `name` at `sha`, which cannot land, so its
--- runners go to the next. The train is over whether or not GitHub takes it:
--- a run that it does not cancel is a warning in the log, and goes to its end.
local function cancelled(c: Train.Context, name: string, sha: string, of?: string)
  local ok, why = pcall(function()
    local run = run_of(c, name, sha, of)
    if run == nil or run.status == "completed" then return end
    -- 409: it ended meanwhile.
    local reply = assert(GithubApi.request(c.client, "POST", path_of(c, "actions/runs/" .. tostring(run.id) .. "/cancel")))
    assert(reply.status == 202 or reply.status == 409, "the cancel answered " .. tostring(reply.status))
  end)
  if not ok then
    local line = tostring(why):gsub("[\r\n].*", "")
    print("::warning::train: the run of " .. name .. " goes on: " .. line)
  end
end

--- `share`, wide where the train that ran it `failed` in what only a wide
--- one is sure to run: the change that broke it may not reach the core itself.
local function widened(share: TrainSuites.Share, failed: FailedJobs.Run): TrainSuites.Share
  local wide, gate_alone = share.wide, true
  for _, job in ipairs(failed.jobs) do
    wide = wide or job.name:find(WIDE_JOBS) ~= nil
    gate_alone = gate_alone and job.name == GATE
  end
  -- The gate fails alone where no share of a suite entered a C function: most often of the checked one, whose shares
  -- a pull request did not run. Where it was a native suite's, a wide train runs that one too.
  return { number = share.number, wide = wide or (gate_alone and #failed.jobs > 0) }
end

--- What a failure's line names, for two runs to be compared by: the test
--- of a `test: FAIL` line, whose message may hold a time or a path, and
--- else the line, without the checkout's path, which each run names anew,
--- and the place in the file, which a change above it moves.
local function test_named(line: string): string
  return line:match("^(test: %u+%s+%S+%s+[%w_]+)") or (line:gsub("^/%S-/work/[^/%s]+/[^/%s]+/", ""):gsub("^([^:%s]+):%d+:%d+: ", "%1: "))
end

--- What `job` said failed of its tests, without what the runner said of itself.
local function tests_of(job: FailedJobs.Job): {string}
  return Failures.pick(table.concat(job.said, "\n"))
end

--- Whether `job` said any.
local function answered(job: FailedJobs.Job): boolean
  return #tests_of(job) > 0
end

--- Whether the jobs `failed` would most likely fail again: each but the gate failed in tests alone, all of which
--- another, on a machine of its own, failed too. Whatever one job alone says, or a job that says nothing, may be a
--- flake or a lost runner, which would hide that main fails the rest as well ([`fault_of`]).
local function fails_again(failed: FailedJobs.Run): boolean
  local jobs_of: mut {string:integer} = {}
  local found: mut {{string:boolean}} = {}
  for _, job in ipairs(failed.jobs) do
    if job.name ~= GATE then
      local tests: mut {string:boolean} = {}
      for _, line in ipairs(tests_of(job)) do
        if line:find("^test: FAIL  %S+ test_") == nil then return false end
        tests[test_named(line)] = true
      end
      if next(tests) == nil then return false end
      for test in pairs(tests) do
        jobs_of[test] = (jobs_of[test] or 0) + 1
      end
      found[#found + 1] = tests
    end
  end
  for _, tests in ipairs(found) do
    for test in pairs(tests) do
      if jobs_of[test] == 1 then return false end
    end
  end
  return #found > 0
end

--- Whose fault a failure is.
local enum Fault
  "main"
  "change"
  --- Main alone gave no answer.
  "unknown"
end

--- Whose fault it is that a train failed in the jobs `failed`, where main
--- alone ended as `mains`: main's where it fails all of it too.
local function fault_of(failed: FailedJobs.Run, mains: FailedJobs.Run): Fault
  local too: mut {string:boolean} = {}
  for message in pairs(mains.messages) do
    too[test_named(message)] = true
  end
  local unknown = false
  for _, job in ipairs(failed.jobs) do
    -- The gate fails with any other.
    if job.name ~= GATE or #failed.jobs == 1 then
      if mains.passed[job.name] == true then return "change" end
      local same: FailedJobs.Job? = nil
      for _, each in ipairs(mains.jobs) do
        if each.name == job.name then same = each end
      end
      local answers = same ~= nil and answered(same)
      if not answered(job) or not answers then
        -- Two that fail alike and say nothing, as at a time limit, are the
        -- same, but for a gate, which main's other jobs fail too.
        unknown = unknown or same == nil or (answered(job) and not answers) or (job.name == GATE and #mains.jobs > 1)
      else
        local both, more = false, false
        for _, message in ipairs(tests_of(job)) do
          if too[test_named(message)] == true then both = true else more = true end
        end
        if more then
          if same ~= nil and #same.said < MOST_KEPT then return "change" end
          -- Main names some of a longer list: where the train's are among them, the rest may well be too.
          unknown = unknown or not both
        end
      end
    end
  end
  return if unknown then "unknown" else "main" end
end

--- The commits that landed since the newest one a train of `share` landed
--- before, for a comment; "" where there is none.
local function landed_since(c: Train.Context, share: TrainSuites.Share): string
  local last = landed_with(c, MAIN, TrainSuites.line({ number = share.number, wide = false }))
  if last == "" then return "" end
  local commits = git(c, { "log", "--max-count=" .. tostring(MOST_COMMITS), "--format=%s", last .. ".." .. MAIN })
  if commits == "" then return "" end
  return "\n\nMain last passed this share of the checked suites at " .. last .. ". What landed since:" .. quoted(commits)
end

--- Whether main alone is at fault for what a train failed.
local record Blame
  --- What the step waits for before it can tell, "" for nothing.
  waiting: string
  --- Whether main is.
  held: boolean
  --- What to say of the train's failure where main alone gave no answer, "" for nothing.
  note: string
end

--- Holds the train `name`'s pull requests where what its run `failed` is
--- all that main alone, tested with the same share, fails too. `base` is the
--- commit of main the train stands on, which main may have moved past, and
--- `new` names the branch of main alone it makes. `broken` where main is known to fail some of it.
local function as_main_fails(c: Train.Context, name: string, base: string, new: string, members: {Member}, failed: FailedJobs.Run,
                             pulls: {PullItem}, share: TrainSuites.Share, broken: boolean): Blame
  local none: Blame = { waiting = "", held = false, note = "" }
  -- No share to test main with, as in a train pushed before trains named one,
  -- or no job to compare, as where GitHub started none.
  if share.number == 0 or #failed.jobs == 0 then return none end
  local alone: Branch? = nil
  for _, each in ipairs(trains(c, "main")) do
    if speaks(c, each, base) then
      local ran = TrainSuites.named(git(c, { "log", "-1", "--format=%B", each.sha }))
      if ran.number == share.number and ran.wide == share.wide then alone = each end
    end
  end
  local checked_only, shared = true, false
  for _, job in ipairs(failed.jobs) do
    checked_only = checked_only and (job.name == GATE or job.name:find(CHECKED_JOBS) ~= nil)
    shared = shared or job.name:find(SHARED_JOBS) ~= nil
  end
  if alone == nil then
    -- None that is as it was tested: nobody is blamed.
    local current = false
    for _, member in ipairs(members) do
      for _, pull in ipairs(pulls) do
        current = current or (pull.number == member.number and pull.head.sha == member.head)
      end
    end
    if not current then return none end
    -- Else one of several is most often at fault, and halving finds it.
    if #members > 1 and not checked_only and not broken then return none end
    git(c, { "checkout", "--quiet", "--detach", "--force", base })
    git(c, { "commit", "--no-verify", "--quiet", "--allow-empty",
      "--author=" .. APP_NAME .. " <" .. APP_EMAIL .. ">", "--message=Test main alone, which " .. name .. " failed on\n\n" .. TrainSuites.line(share) })
    local made = "train/main-" .. new
    local branch = "refs/heads/" .. made
    assert(pushed(c, "HEAD:" .. branch, branch .. ":"), "the push of main alone was refused: " .. branch)
    return { waiting = name .. " failed: " .. made .. " runs main alone first", held = false, note = "" }
  end
  local mains = run_of(c, alone.name, alone.sha)
  if mains == nil then
    if c.now - made_at(c, alone.sha) < STARTED_WITHIN then
      return { waiting = name .. " failed: " .. alone.name .. " has no run of ci yet", held = false, note = "" }
    end
    return { waiting = "", held = false, note = "\n\nMain alone could not be tested, so main may fail this too: its push started no run of ci." }
  end
  if mains.status ~= "completed" then
    return { waiting = name .. " failed: main alone is in its run " .. tostring(mains.id) .. ": " .. mains.status, held = false, note = "" }
  end
  if mains.conclusion == "success" then return none end
  local said_by_main = FailedJobs.of(c.client, c.repository, mains.id)
  local fault = fault_of(failed, said_by_main)
  if fault == "change" then return none end
  -- One that said nothing may have lost its runner.
  local quiet = false
  for _, job in ipairs(said_by_main.jobs) do
    quiet = quiet or (job.name ~= GATE and not answered(job))
  end
  if (fault == "unknown" or quiet) and mains.run_attempt == 1 and ran_again(c, mains) then
    return { waiting = name .. " failed: main alone gave no whole answer, so its failed jobs run again", held = false, note = "" }
  end
  if fault == "unknown" then
    return { waiting = "", held = false, note = "\n\nMain alone could not be tested whole, so main may fail this too: " .. run_url(c, mains) }
  end
  local lines = lines_of(said_by_main)
  local moved_since = base ~= git(c, { "rev-parse", MAIN })
  local text = "Off " .. linked(c, name) .. ", which failed as main does without this change: " .. run_url(c, mains) ..
    (if #lines == 0 then "" else quoted(table.concat(lines, "\n")) end) ..
    (if moved_since then "\n\nMain moved since, so this head boards the next train."
      else "\n\nThis head waits until main moves, or for three hours. A pull request that repairs main boards before it." end)
  local since = if shared then landed_since(c, share) else "" end
  local first = true
  for _, member in ipairs(members) do
    for _, pull in ipairs(pulls) do
      if pull.number == member.number and pull.head.sha == member.head and pull.locked ~= true then
        -- Each head needs the mark, so each gets a comment. One that is there is edited, but on the first, whose owner
        -- GitHub tells once.
        local anew = first and not moved_since and standing(c, pull.number, pull.head.sha).state ~= "held"
        tell(c, pull.number, text .. since, anew, mark_line("held", pull.head.sha, alone.sha))
        first = false
      end
    end
  end
  return { waiting = "", held = true, note = "" }
end

--- Deletes each branch of main alone that speaks neither for main nor for
--- the commit of main that one of `going` stands on, and learns those that
--- speak for main, for [`waits`].
local function main_alone(c: Train.Context, going: {Going})
  local main = git(c, { "rev-parse", MAIN })
  for _, each in ipairs(trains(c, "main")) do
    local kept = false
    for _, train in ipairs(going) do
      kept = kept or speaks(c, each, base_of(c, train.sha))
    end
    if speaks(c, each, main) then
      -- One that passed when it ran again holds nothing.
      local run = run_of(c, each.name, each.sha)
      c.broken[each.sha] = run ~= nil and run.conclusion ~= "success"
    elseif not kept then
      -- One that is not deleted is met again by the next step.
      cancelled(c, each.name, each.sha)
      pushed(c, ":refs/heads/" .. each.name, "refs/heads/" .. each.name .. ":" .. each.sha)
    end
  end
end

--- The first pull request of a train made by hand that its name does not
--- name, so that is of the train it stands on; nil for none.
local function unnamed_in(name: string, members: {Member}): Member?
  local numbers = (name:match("^train/hand(%-.*)%-%d+$") or "") .. "-"
  for _, member in ipairs(members) do
    if numbers:find("-" .. tostring(member.number) .. "-", 1, true) == nil then return member end
  end
  return nil
end

--- Whether a train made by hand that passed in `run` could land since [`LANDED_WITHIN`]: main
--- may have come to what it stands on only later, which main's own run tells. One that is not there yet says that it came just now.
local function sits(c: Train.Context, run: RunItem): boolean
  local function past(at?: string): boolean
    local seconds = Report.seconds_of(at or "")
    return seconds ~= nil and c.now - seconds >= LANDED_WITHIN
  end
  if not past(run.updated_at) then return false end
  local mains = run_of(c, "main", git(c, { "rev-parse", MAIN }))
  return mains ~= nil and past(mains.created_at)
end

--- The name of a train made by hand that goes before the action's, ""
--- for none: one that may still land, and has not waited [`LANDED_WITHIN`] for that. The action deletes one that main
--- holds, or that no longer stands on main. With `on`, the one that stands on
--- that commit, of a train of the action's: it waits for that one, however long ago it passed.
--- With `passed`, one whose run is not over goes before nothing. One that failed goes on where the action has
--- its failed jobs run again, once, as those of its own trains: whoever made it need not be there.
local function by_hand_first(c: Train.Context, on?: string, passed?: boolean): string
  local first = ""
  for _, train in ipairs(trains(c, "hand")) do
    git(c, { "fetch", "--no-tags", "origin", train.sha })
    if not c.git({ "merge-base", "--is-ancestor", MAIN, train.sha }).ok or
        c.git({ "merge-base", "--is-ancestor", train.sha, MAIN }).ok then
      if c.push_token ~= "" then
        -- One that is not deleted is met again by the next step.
        cancelled(c, train.name, train.sha)
        pushed(c, ":refs/heads/" .. train.name, "refs/heads/" .. train.name .. ":" .. train.sha)
      end
    elseif first == "" then
      -- The time is what its builder's clock said, or whoever pushed it made up.
      local age = c.now - (math.tointeger(tonumber(train.name:match("%d+$"))) or 0)
      local members = members_of(c, train.sha)
      if age > -HAND_WITHIN and age < HAND_WITHIN and members ~= nil and
          (if on == nil then unnamed_in(train.name, members) == nil else c.git({ "merge-base", "--is-ancestor", on, train.sha }).ok end) then
        local run = run_of(c, train.name, train.sha)
        local ahead = passed ~= true
        local again = false
        if run ~= nil and run.status == "completed" then
          -- A cancelled one was given up.
          again = ahead and on == nil and c.push_token ~= "" and run.conclusion == "failure" and run.run_attempt == 1
          ahead = run.conclusion == "success" and (on ~= nil or not sits(c, run))
        end
        local failed = again or (run ~= nil and run.run_attempt > 1 and run.conclusion ~= "success")
        if (ahead or again) and changed(c, members, failed) == "" then
          if again and run ~= nil then
            local jobs = FailedJobs.of(c.client, c.repository, run.id)
            again = not jobs.unbuilt and not fails_again(jobs) and ran_again(c, run)
          end
          if ahead or again then first = train.name end
        end
      end
    end
  end
  return first
end

--- Builds and pushes the next trains from `pulls`, beside those that are `going`, and says what it did, and who waits.
local function built(c: Train.Context, pulls: {PullItem}, going: {Going}): string
  local aboard: mut {integer:boolean} = {}
  local below: Going? = nil
  local failed = 0
  for _, train in ipairs(going) do
    for _, number in ipairs(train.numbers) do
      aboard[number] = true
    end
    if train.failed then failed = failed + 1 end
    -- One that failed keeps the others waiting no longer; a second one does, as main may be at fault.
    if train.stands.state ~= "suspect" and (not train.failed or (failed > 1 and below == nil)) then
      below = train
    end
  end
  -- Beside one made by hand on the same train, one of the two would be built again.
  if below ~= nil and below.sound then
    local first = by_hand_first(c, below.sha)
    if first ~= "" then return first .. " goes first: no train on " .. below.name end
  end
  local others, suspects: mut {PullItem}, mut {PullItem} = {}, {}
  local said: mut {string} = {}
  local suspects_share: TrainSuites.Share = { number = 0, wide = false }
  local whole = true
  local from: string? = nil
  for _, first in ipairs({ true, false }) do
    for _, pull in ipairs(pulls) do
      if has_label(pull, FIRST) == first and aboard[pull.number] ~= true then
        local why: string? = nil
        local stands: Standing = { state = "", more = "", from = "" }
        -- One the API fails for keeps no other off.
        local called, trouble = pcall(function()
          -- A train of others goes already, and none can stand on it, so only suspects can board: a step runs whenever
          -- any run of ci ends, and GitHub's API answers a job's token some 1000 times an hour.
          if below ~= nil and not below.sound and not pull.draft and pull.locked ~= true and
              standing(c, pull.number, pull.head.sha).state ~= "suspect" then
            why = ANOTHER
          else
            why, stands = waits(c, pull)
          end
        end)
        if not called then
          why = "its state could not be read: " .. tostring(trouble):gsub("[\r\n].*", "")
        end
        if why ~= nil then
          local line = (if why == ANOTHER then ANOTHER else "not ready, " .. why! end) .. ": #" .. tostring(pull.number)
          said[#said + 1] = line
        elseif stands.state ~= "suspect" then
          others[#others + 1] = pull
        elseif from == nil or from == stands.from then
          from = stands.from
          suspects[#suspects + 1] = pull
          whole = whole and stands.more:find("whole$") ~= nil
          -- One marked before a mark named its share names none: that train ran every share.
          local number, wide = stands.more:match("^(%d)(%a*)$")
          if number ~= nil then
            suspects_share = { number = math.tointeger(tonumber(number)) or 0, wide = wide!:find("^wide") ~= nil }
          end
        else
          local line = "waits for the suspects of " .. from .. ": #" .. tostring(pull.number)
          said[#said + 1] = line
        end
      end
    end
  end
  -- The other half goes already.
  for _, train in ipairs(going) do
    if train.stands.state == "suspect" and train.stands.from == from then whole = true end
  end
  local following = next_share(c, MAIN)
  local made = 0
  local tried: mut {integer:boolean} = {}
  -- One made by hand that was pushed meanwhile, beside which none goes.
  local by_hand = ""

  --- Pushes a train of at most `most` of `group` on `base`; the commit it stands at, nil for none.
  local function train_of(group: {PullItem}, most: integer, share: TrainSuites.Share, base: string, under?: string): string?
    local untried = false
    for _, pull in ipairs(group) do
      untried = untried or tried[pull.number] ~= true
    end
    if counted(going) + made >= AT_ONCE or not untried or by_hand ~= "" then return nil end
    git(c, { "checkout", "--quiet", "--detach", "--force", base })
    local on: mut {string} = {}
    local numbers: mut {integer} = {}
    for _, pull in ipairs(group) do
      if #on < most and tried[pull.number] ~= true then
        tried[pull.number] = true
        local named = "#" .. tostring(pull.number)
        local became = board(c, pull, share, said)
        if became == "on" then
          on[#on + 1] = named
          numbers[#numbers + 1] = pull.number
        else
          said[#said + 1] = (if became == "waits" then "left for the next train: " else "put off: " end) .. named
        end
      end
    end
    if #on == 0 then return nil end
    -- One made by hand may have been pushed while this was built. One of the two would overtake the other.
    by_hand = by_hand_first(c)
    if by_hand == "" and under ~= nil then by_hand = by_hand_first(c, base) end
    if by_hand ~= "" then
      local line = by_hand .. " goes first: no train of " .. table.concat(on, ", ")
      said[#said + 1] = line
      return nil
    end
    made = made + 1
    local name = "train/" .. c.name .. (if made == 1 then "" else "-" .. tostring(made) end)
    local branch = "refs/heads/" .. name
    local sha = git(c, { "rev-parse", "HEAD" })
    -- A lease on no value: the push makes the branch, and refuses one that exists.
    assert(pushed(c, "HEAD:" .. branch, branch .. ":"), "the push of the train was refused: " .. branch)
    local holds = name .. " holds " .. tostring(#on) .. ": " .. table.concat(on, ", ") ..
      (if under ~= nil then ", on " .. under else "" end)
    said[#said + 1] = holds
    -- What put an older head off is past, and one that main's failure held is held no more. A suspect stays one.
    if group == others then clear_each(c, numbers) end
    return sha
  end

  local base = MAIN
  local under: string? = nil
  if below ~= nil then
    if below.sound then base, under = below.sha, below.name end
  else
    local sha = train_of(others, c.most, following, MAIN)
    if sha ~= nil then base, under = sha, "train/" .. c.name end
  end
  -- The others go on top as well, but for a place that suspects take: what holds those holds more.
  if under ~= nil and #suspects == 0 then
    train_of(others, c.most, TrainSuites.after(following), base, under)
  end
  -- The tests that failed are in the share the failed train ran.
  local again: TrainSuites.Share = { number = if suspects_share.number ~= 0 then suspects_share.number else following.number end,
    wide = suspects_share.wide }
  train_of(suspects, if whole then c.most else (#suspects + 1) // 2 end, again, base, under)
  -- With no other train to test, the other half goes at once.
  if under == nil then train_of(suspects, c.most, again, MAIN) end
  if made == 0 and #going == 0 and by_hand == "" then
    said[#said + 1] = "no pull request can board: no train"
  end
  return table.concat(said, "\n")
end

--- How the trains hold the pull requests of a train: as its last, since the first may be of the train it stands on.
local function held_as(c: Train.Context, members: {Member}): Standing
  local last = members[#members]
  if last == nil then return { state = "", more = "", from = "" } end
  return standing(c, last.number, last.head)
end

--- The branch that asks whose change failed the train `name`, and the one that asks `again` for what else it failed.
local function find_of(name: string, again?: boolean): string
  return "find/" .. name:gsub("^train/run%-", "") .. (if again == true then "-again" else "" end)
end

--- The branches that ask whose change failed a train ([`Find`]), or the one `named` ([`find_of`]).
local function finds(c: Train.Context, named?: string): {Branch}
  local one = named or "find/"
  local pages = assert(GithubApi.pages(c.client, path_of(c, "git/matching-refs/heads/" .. one)))
  local found: mut {Branch} = {}
  for _, page in ipairs(pages) do
    for _, item in ipairs((assert(Shape.decode_into(page, Shape.list(REF.spec))))) do
      local branch = item.ref:match("^refs/heads/(find/%d+%-%d+%-?%d*)$") or item.ref:match("^refs/heads/(find/%d+%-%d+%-?%d*%-again)$")
      if branch ~= nil and (named == nil or branch == one) then
        found[#found + 1] = { name = branch, sha = item.object.sha }
      end
    end
  end
  return found
end

--- What a step learned of whose change failed a train.
local record Search
  --- What the step waits for before it can tell, "" for nothing.
  waiting: string
  --- What was asked, once it was read.
  asked?: Find.Asked
  --- Nil where nobody could tell.
  found?: Find.Found
  --- The run that says so.
  run?: RunItem
end

--- Looks for the change of the train `name` at `sha` whose run `failed`: asks for a run of find.yml, waits for it,
--- then reads it. Where `early`, as its run goes on, only a test that two jobs failed, or a tree that one was refused, is worth asking about.
--- `before` is what an earlier search of the train asked, for one more that asks only what that did not.
local function searched(c: Train.Context, name: string, sha: string, members: {Member}, failed: FailedJobs.Run,
                        early: boolean, before?: Find.Asked): Search
  local none: Search = { waiting = "" }
  local made = find_of(name, before ~= nil)
  local branch = finds(c, made)[1]
  if branch == nil then
    local points: mut {Find.Point} = { { name = "main", sha = base_of(c, sha) } }
    for _, member in ipairs(members) do
      points[#points + 1] = { name = "#" .. tostring(member.number), sha = member.commit }
    end
    local asked = Find.asked(failed, points, early, before)
    if asked == nil then return none end
    git(c, { "checkout", "--quiet", "--detach", "--force", sha })
    git(c, { "commit", "--no-verify", "--quiet", "--allow-empty",
      "--author=" .. APP_NAME .. " <" .. APP_EMAIL .. ">", "--message=" .. Find.message(name, asked) })
    local ref = "refs/heads/" .. made
    assert(pushed(c, "HEAD:" .. ref, ref .. ":"), "the push of the search was refused: " .. ref)
    return { waiting = name .. " failed: " .. made .. " tests each of its changes" }
  end
  git(c, { "fetch", "--no-tags", "origin", branch.sha })
  local asked = Find.named(git(c, { "log", "-1", "--format=%B", branch.sha }) .. "\n")
  local run = run_of(c, branch.name, branch.sha, "find.yml")
  if run == nil then
    if c.now - made_at(c, branch.sha) >= STARTED_WITHIN then return none end
    return { waiting = name .. " failed: " .. branch.name .. " has no run yet" }
  end
  if run.status ~= "completed" then
    return { waiting = name .. " failed: its changes are tested in the run " .. tostring(run.id) .. ": " .. run.status }
  end
  if asked == nil then return none end
  return { waiting = "", asked = asked, found = Find.read(asked, FailedJobs.of(c.client, c.repository, run.id)), run = run }
end

--- Puts off each change of the train `name` that `found` names in `run`.
--- One pushed to since is only told.
local function left_out(c: Train.Context, name: string, members: {Member}, pulls: {PullItem}, failed: FailedJobs.Run,
                        found: Find.Found, run: RunItem): string
  local guilty: mut {string:boolean} = {}
  for _, culprit in ipairs(found.culprits) do
    guilty[culprit] = true
  end
  local who = table.concat(found.culprits, ", ")
  local lines: mut {string} = {}
  for _, line in ipairs(lines_of(failed)) do
    if #found.tests == 0 then lines[#lines + 1] = line end
    for _, test in ipairs(found.tests) do
      if line:find("  " .. test .. ":", 1, true) ~= nil then lines[#lines + 1] = line end
    end
  end
  for _, member in ipairs(members) do
    for _, pull in ipairs(pulls) do
      if pull.number == member.number and pull.locked ~= true and guilty["#" .. tostring(pull.number)] == true and
          standing(c, pull.number, pull.head.sha).state ~= "off" then
        local why = " failed the train " .. linked(c, name) .. (if #found.tests == 0
          then ": the commit before it builds, and with it the tree does not: "
          else ": these tests pass on the commit before it, and one or more fail with it: " end) .. run_url(c, run) ..
          (if #found.tests == 0 then ". The train's jobs said:" else "" end) .. quoted(table.concat(lines, "\n"))
        if pull.head.sha == member.head then
          put_off(c, pull, "This change" .. why)
        else
          tell(c, pull.number, "An older push of this change" .. why ..
              "\n\nThe head pushed since is not put off: it boards once its checks pass. Where it does not fix this, push a fix, or make this a draft.", false, "")
        end
      end
    end
  end
  return (if #found.tests == 0 then "put off, since the tree does not build from it on: " else "put off, since the tests fail from it on: " end) .. who
end

--- What a step made of a train.
local record Settled
  --- Whether the train is over.
  over: boolean
  --- What the step did, or why the train goes on.
  said: string
  --- Whether it goes on, can still land, is in its first attempt and failed nothing yet.
  sound?: boolean
  --- Whether it goes on, and failed: it runs again, or the step looks for who is at fault.
  failed?: boolean
  --- Whether one that failed may still pass: its jobs run again, or may do so after the search.
  again?: boolean
end

--- Does what the state of the train `name` at `sha` asks for. `new`
--- is as [`as_main_fails`]'s, and `aboard` as [`took_apart`]'s.
local function settled(c: Train.Context, name: string, sha: string, pulls: {PullItem}, new: string,
                       aboard: {integer:boolean}): Settled
  git(c, { "fetch", "--no-tags", "origin", sha })
  -- A step that stopped after it moved main left the rest to this one.
  if c.git({ "merge-base", "--is-ancestor", sha, MAIN }).ok then
    return { over = true, said = name .. " landed: " .. sha }
  end
  local members = members_of(c, sha)
  if members == nil then
    cancelled(c, name, sha)
    return { over = true, said = name .. " is dropped: it holds a commit that names no pull request" }
  end
  local held = held_as(c, members).state
  -- Why it cannot land, where a pull request left it. Asked again, as the list may miss one that is open.
  local left = ""
  for _, member in ipairs(members) do
    local ready = held ~= "" or left ~= ""
    for _, pull in ipairs(pulls) do
      ready = ready or (pull.number == member.number and not pull.draft)
    end
    if not ready then left = changed(c, { member }) end
  end
  local past = left ~= "" or not c.git({ "merge-base", "--is-ancestor", MAIN, sha }).ok
  -- One that main moved past, or that a pull request left, cannot land: it is built again.
  local function rebuilt(): Settled
    cancelled(c, name, sha)
    return { over = true, said = name .. " is built again: " .. (if left ~= "" then left else "main moved" end) }
  end
  local share = TrainSuites.named(git(c, { "log", "-1", "--format=%B", sha }))
  local run = run_of(c, name, sha)
  -- Nothing waits for its first attempt then. One that failed goes on until it is known who is at fault: the change
  -- would fail the next train too. One off or held was taken apart by a step that stopped before the branch went.
  local fails = run ~= nil and (run.run_attempt > 1 or run.status == "completed") and run.conclusion ~= "success"
  if past and held == "" and not fails and #finds(c, find_of(name)) == 0 then return rebuilt() end
  -- What it fails is asked no more, but by a search: one that runs again has none, or one that named nobody.
  if left ~= "" and (#finds(c, find_of(name)) == 0 or (run ~= nil and run.status ~= "completed" and run.run_attempt > 1)) then
    return rebuilt()
  end
  if run == nil then
    local at = Report.seconds_of(git(c, { "log", "-1", "--format=%cd", "--date=format-local:%Y-%m-%dT%H:%M:%SZ", sha }))
    if at ~= nil and c.now - at < STARTED_WITHIN then
      return { over = false, said = name .. " has no run of ci yet", sound = not past }
    end
    return { over = true, said = name .. " started no run of ci: " .. took_apart(c, name, members, nil, pulls, share, "", aboard) }
  end
  if run.status ~= "completed" then
    local fine = run.run_attempt == 1
    -- What two jobs failed will not pass in the others, so they need not end first.
    if run.run_attempt == 1 and held == "" then
      local so_far = FailedJobs.of(c.client, c.repository, run.id)
      -- What one failed most often fails again.
      fine = next(so_far.messages) == nil
      local search: Search = if not fine and #members > 1 then searched(c, name, sha, members, so_far, true) else { waiting = "" } end
      if search.waiting ~= "" or search.found ~= nil then
        cancelled(c, name, sha)
        return { over = false, said = if search.waiting ~= "" then search.waiting else name .. " failed: its run is cancelled" end,
          failed = true, again = true }
      end
    end
    return { over = false, said = name .. " is in its run " .. tostring(run.id) .. ": " .. run.status, sound = not past and fine,
      failed = run.run_attempt > 1, again = run.run_attempt > 1 }
  end
  if run.conclusion == "success" then
    -- One that passed too would have to be built and tested again by whoever made it.
    local first = if past then "" else by_hand_first(c, nil, true) end
    if first ~= "" then
      return { over = false, said = name .. " passed, and " .. first .. " goes first" }
    end
    local why = moved(c, sha, members)
    if why ~= "" then
      -- What passed is at fault for nothing: they are suspects no more.
      clear_each(c, numbers_of(members))
    end
    return { over = true, said = name .. (if why == "" then " landed: " .. sha else " passed, and is built again: " .. why end) }
  end
  local failed = FailedJobs.of(c.client, c.repository, run.id)
  -- Every job stopped before its tests, so none of them asks for a wide share.
  if failed.unbuilt then
    if #members > 1 and held ~= "suspect" then
      local search = searched(c, name, sha, members, failed, false)
      if search.waiting ~= "" then return { over = false, said = search.waiting, failed = true } end
      local found, by = search.found, search.run
      if found ~= nil and by ~= nil and #found.culprits > 0 then
        return { over = true, said = name .. " does not build: " .. left_out(c, name, members, pulls, failed, found, by) }
      end
    end
    if left ~= "" then return rebuilt() end
    return { over = true, said = name .. " does not build: " .. took_apart(c, name, members, run, pulls, share, "", aboard) }
  end
  -- One cancelled for its search waits for that first.
  local final = run.run_attempt > 1 or fails_again(failed) or #finds(c, find_of(name)) > 0
  local broken = false
  -- Suspects were taken apart where no search told them apart. One off was put off by a step that stopped before the branch went.
  if final and #members > 1 and held ~= "suspect" then
    local search = searched(c, name, sha, members, failed, false)
    -- One that named nobody asked of a first attempt it cut short: what the second fails besides is asked about too
    -- before the train is halved. A first attempt that ran whole passed those tests, so they are flakes. One that a pull request left asks nothing more, but reads what it asked.
    local first = search.found
    if first ~= nil and #first.culprits == 0 and not first.main and
        (left == "" or #finds(c, find_of(name, true)) > 0) and cut_short(c, run) then
      local more = searched(c, name, sha, members, failed, false, search.asked)
      if more.waiting ~= "" or more.found ~= nil then search = more end
    end
    if search.waiting ~= "" then
      return { over = false, said = search.waiting, failed = true, again = run.run_attempt == 1 }
    end
    local found, by = search.found, search.run
    if found ~= nil and by ~= nil then
      if #found.culprits > 0 then
        return { over = true, said = name .. " failed: " .. left_out(c, name, members, pulls, failed, found, by) }
      end
      broken = found.main
      -- Main may be repaired since.
      if past and held == "" and broken then return rebuilt() end
    end
    -- No change is at fault, so it may be a flake after all. A run that was cancelled for the search said too little:
    -- main alone is held to what a whole run failed.
    final = run.run_attempt > 1 or (run.conclusion ~= "cancelled" and (broken or found == nil))
  end
  -- It may be a flake, and its pull requests can board at once. So can those of one whose search named nobody, where one left it.
  if left ~= "" or (not final and past and held == "") then return rebuilt() end
  if not final and ran_again(c, run) then
    return { over = false, said = name .. " failed its first attempt: its failed jobs run again", failed = true, again = true }
  end
  local again = widened(share, failed)
  local blame = as_main_fails(c, name, base_of(c, sha), new, members, failed, pulls, again, broken)
  if blame.waiting ~= "" then return { over = false, said = blame.waiting, failed = true } end
  if blame.held then
    return { over = true, said = name .. " failed: main fails the same tests alone, so its pull requests wait for main to move" }
  end
  return { over = true, said = name .. " failed: " .. took_apart(c, name, members, run, pulls, again, blame.note, aboard) }
end

--- One train of the action's as a step meets it.
local record Met
  branch: Branch
  --- The train it stands on, nil for main.
  below?: Branch
  --- The pull requests it holds, without those of `below`.
  numbers: {integer}
end

--- The action's trains, each after the one it stands on.
local function met(c: Train.Context): {Met}
  local running = trains(c, "run")
  git(c, { "fetch", "--no-tags", "origin", "+refs/heads/main:" .. MAIN })
  for _, train in ipairs(running) do
    git(c, { "fetch", "--no-tags", "origin", train.sha })
  end
  local lower, upper: mut {Met}, mut {Met} = {}, {}
  for _, train in ipairs(running) do
    local below: Branch? = nil
    for _, other in ipairs(running) do
      if other.name ~= train.name and c.git({ "merge-base", "--is-ancestor", other.sha, train.sha }).ok then
        below = other
      end
    end
    -- One of the other's: no train holds it twice.
    local others: mut {integer:boolean} = {}
    if below ~= nil then
      for _, number in ipairs(numbers_of(members_of(c, below.sha) or {})) do
        others[number] = true
      end
    end
    local numbers: mut {integer} = {}
    for _, number in ipairs(numbers_of(members_of(c, train.sha) or {})) do
      if others[number] ~= true then numbers[#numbers + 1] = number end
    end
    local list = if below == nil then lower else upper end
    list[#list + 1] = { branch = train, below = below, numbers = numbers }
  end
  for _, each in ipairs(upper) do
    lower[#lower + 1] = each
  end
  return lower
end

--- Builds a train by hand of `numbers`, on the action's running one where
--- there is one in its first attempt of which no job named a test that failed, and pushes it.
local function built_by_hand(c: Train.Context, numbers: {integer}): string
  local first = by_hand_first(c)
  assert(first == "", first .. " goes first: land it, cancel its run, or wait until it is over")
  local base, stands_on = MAIN, ""
  local seen: mut {string:boolean} = {}
  for _, each in ipairs(met(c)) do
    local train = each.branch
    seen[train.name] = true
    local run = run_of(c, train.name, train.sha)
    -- Another goes on main beside one that failed, and may land first.
    local failed = run ~= nil and run.conclusion ~= "success" and (run.status == "completed" or run.run_attempt > 1)
    -- A job that named a test most often fails again; one that named none may have lost its runner.
    if not failed and run ~= nil and run.conclusion ~= "success" then
      for _, job in ipairs(FailedJobs.of(c.client, c.repository, run.id).jobs) do
        failed = failed or answered(job)
      end
    end
    -- One that main moved past, or that failed, never lands, nor would one that stands on it. Nor may one of suspects.
    local members = members_of(c, train.sha) or {}
    if not failed and c.git({ "merge-base", "--is-ancestor", MAIN, train.sha }).ok and held_as(c, members).state ~= "suspect" then
      base, stands_on = train.sha, train.name
    elseif not failed or (run ~= nil and (run.status ~= "completed" or run.run_attempt == 1)) then
      -- It may yet land, or say that they are at fault.
      for _, aboard in ipairs(each.numbers) do
        for _, number in ipairs(numbers) do
          assert(number ~= aboard, "#" .. tostring(number) .. " is on " .. train.name .. ": wait until that one is over")
        end
      end
    end
  end
  git(c, { "checkout", "--quiet", "--detach", "--force", base })
  local share = next_share(c, base)
  local named = ""
  for _, number in ipairs(numbers) do
    local text = assert(GithubApi.get(c.client, path_of(c, "pulls/" .. tostring(number))))
    local pull = assert(PULL:decode_into(text))
    local which = "#" .. tostring(number)
    assert(pull.state == "open" and pull.base.ref == "main", which .. " is not open, or not to main")
    local why = waits(c, pull)
    assert(why == nil, which .. " cannot board: " .. (why or ""))
    assert(board_or_raise(c, pull, share) == "on", which .. " conflicts with the pull requests before it" ..
        (if stands_on == "" then "" else ", or with " .. stands_on .. ": wait until that one landed" end))
    named = named .. "-" .. tostring(number)
  end
  -- One the action pushed while this was built stands beside it, so only one of the two could land: build on that one.
  for _, train in ipairs(trains(c, "run")) do
    if seen[train.name] ~= true then return built_by_hand(c, numbers) end
  end
  local name = "train/hand" .. named .. "-" .. tostring(c.now)
  assert(pushed(c, "HEAD:refs/heads/" .. name, ""), "the push of the train was refused: " .. name)
  return name .. " is pushed" .. (if stands_on == "" then "" else ", on " .. stands_on end) .. ". Its tests run at\n  " ..
    "https://github.com/" .. c.repository .. "/actions/workflows/ci.yml?query=branch%3A" .. name:gsub("/", "%%2F") ..
    "\nOnce they passed, land it:\n  driver.tl train-by-hand " .. name
end

--- Moves main to the train `name`, or raises why it may not.
local function landed_by_hand(c: Train.Context, name: string): string
  local sha = ""
  for _, train in ipairs(trains(c, "hand")) do
    if train.name == name then sha = train.sha end
  end
  assert(sha ~= "", "there is no train of this name: main holds its pull requests if it landed, " ..
      "and it is to be built again if another landed before it: " .. name)
  git(c, { "fetch", "--no-tags", "origin", sha })
  if c.git({ "merge-base", "--is-ancestor", sha, MAIN }).ok then
    return name .. " landed already: " .. sha
  end
  local members = assert(members_of(c, sha), name .. " holds a commit that names no pull request: build it again")
  local below = unnamed_in(name, members)
  assert(below == nil, name .. " stands on a train that has not landed (#" .. tostring(below and below.number) ..
      "). Wait for that one; if it failed, build this one again")
  local run = run_of(c, name, sha)
  assert(run ~= nil and run.status == "completed", name .. " has not finished its run of ci")
  assert(run.conclusion == "success", name .. " failed: https://github.com/" .. c.repository .. "/actions/runs/" .. tostring(run.id))
  local why = moved(c, sha, members)
  assert(why == "", name .. " passed, but may not land: " .. why .. ". Build it again")
  return name .. " landed: " .. sha .. "\nThe train action closes its pull requests, after its running train if there is one."
end

--- What `driver.tl train-by-hand` does with `words`: the numbers of pull
--- requests build a train of them, a train's name lands it. Raises where
--- it does neither.
function Train.by_hand(c: Train.Context, words: {string}): string
  local usage <const> = "usage: driver.tl train-by-hand NUMBER... | train/hand-NUMBERS-TIME"
  local one = assert(words[1], usage)
  git(c, { "fetch", "--no-tags", "origin", "+refs/heads/main:" .. MAIN })
  if one:find("^train/hand%-") ~= nil then
    assert(#words == 1, usage)
    return landed_by_hand(c, one)
  end
  local numbers: mut {integer} = {}
  for _, word in ipairs(words) do
    numbers[#numbers + 1] = assert(math.tointeger(tonumber(word:match("^#?(%d+)$"))), usage)
  end
  return built_by_hand(c, numbers)
end

--- Deletes the branch of `train`, which is over; one that is not deleted stops the step.
local function deleted(c: Train.Context, train: Branch)
  assert(pushed(c, ":refs/heads/" .. train.name, "refs/heads/" .. train.name .. ":" .. train.sha),
    "the branch was not deleted: " .. train.name)
end

--- Acts on the trains and builds the next ones where fewer than [`AT_ONCE`] go, and
--- says what it did, for the log. A `train/` branch of any other name is
--- its owner's.
function Train.step(c: Train.Context): string
  local said: mut {string} = {}
  local running = met(c)
  local pulls = open_pulls(c)
  local going: mut {Going} = {}
  local over: mut {string:boolean} = {}
  --- Ends what stands on `train`, which `why` keeps from landing.
  local function ended(train: Branch, why: string)
    for _, upper in ipairs(running) do
      if upper.below ~= nil and upper.below.name == train.name and over[upper.branch.name] ~= true then
        cancelled(c, upper.branch.name, upper.branch.sha)
        deleted(c, upper.branch)
        over[upper.branch.name] = true
        said[#said + 1] = upper.branch.name .. " is built again: " .. train.name .. " " .. why
      end
    end
  end
  for i, each in ipairs(running) do
    local train, below = each.branch, each.below
    if below ~= nil and over[below.name] ~= true and over[train.name] ~= true then
      said[#said + 1] = train.name .. " stands on " .. below.name .. ", which goes on"
      going[#going + 1] = { name = train.name, sha = train.sha, numbers = each.numbers,
        stands = held_as(c, members_of(c, train.sha) or {}), sound = false, failed = false }
    elseif over[train.name] ~= true then
      local aboard: mut {integer:boolean} = {}
      for _, other in ipairs(running) do
        if other ~= each and over[other.branch.name] ~= true then
          for _, number in ipairs(other.numbers) do
            aboard[number] = true
          end
        end
      end
      local new = c.name:gsub("^run%-", "") .. (if i == 1 then "" else "-" .. tostring(i) end)
      local made = settled(c, train.name, train.sha, pulls, new, aboard)
      said[#said + 1] = made.said
      if not made.over then
        -- It is kept to find what is at fault, but will not land: what stands on it would hold the others back for nothing.
        if made.failed == true and (made.again ~= true or not c.git({ "merge-base", "--is-ancestor", MAIN, train.sha }).ok) then
          ended(train, "will not land")
        end
        local stands = held_as(c, members_of(c, train.sha) or {})
        -- One made by hand on it would be overtaken.
        local free = made.again ~= true or by_hand_first(c, train.sha) == ""
        going[#going + 1] = { name = train.name, sha = train.sha, numbers = each.numbers,
          stands = stands, sound = made.sound == true, failed = made.failed == true and stands.state ~= "suspect" and free }
      else
        over[train.name] = true
        if not c.git({ "merge-base", "--is-ancestor", train.sha, MAIN }).ok then
          -- What stands on it cannot land. Before its own branch goes, for a step that stops here to be taken up.
          ended(train, "did not land")
        end
        deleted(c, train)
      end
    end
  end
  for _, search in ipairs(finds(c)) do
    local wanted = false
    for _, train in ipairs(going) do
      wanted = wanted or search.name == find_of(train.name) or search.name == find_of(train.name, true)
    end
    if not wanted then
      -- One that is not deleted is met again by the next step.
      cancelled(c, search.name, search.sha, "find.yml")
      pushed(c, ":refs/heads/" .. search.name, "refs/heads/" .. search.name .. ":" .. search.sha)
    end
  end
  -- Also where no train is built: one that failed has its jobs run again.
  local first = by_hand_first(c)
  if counted(going) >= AT_ONCE then return table.concat(said, "\n") end
  -- Read again: a train takes a while to take apart.
  local left = close_landed(c, open_pulls(c))
  main_alone(c, going)
  if first ~= "" then
    said[#said + 1] = first .. " goes first: no train"
  else
    local did = built(c, left, going)
    if did ~= "" then said[#said + 1] = did end
  end
  return table.concat(said, "\n")
end

--- Git, run in `workspace` with this process's environment and `env`.
local function git_in(workspace: string, base: {string:string}): Train.Git
  local program = Proc.find("git")
  return function(argv: {string}, env?: {string:string}): Train.Ran
    if program == nil then return { ok = false, output = "" } end
    local words: mut {string} = { program }
    for _, word in ipairs(argv) do
      words[#words + 1] = word
    end
    local whole: mut {string:string} = {}
    for name, value in pairs(base) do
      whole[name] = value
    end
    for name, value in pairs(env or {}) do
      whole[name] = value
    end
    local result, _ = Child.run(words, { env = whole, cwd = workspace, stdin = "null", stdout = "capture",
      timeout_ns = Clock.minutes(5) })
    if result == nil then return { ok = false, output = "" } end
    return { ok = result.ok, output = result.stdout or "" }
  end
end

--- The context the job's environment `env` gives.
function Train.context(env: {string:string}): Train.Context
  -- git gets no token but the one `pushed` hands it. The commits are the App's. Each names its
  -- author, since a runner has no identity of its own, without which git refuses to commit.
  local base: mut {string:string} = { TZ = "UTC",
    GIT_COMMITTER_NAME = APP_NAME, GIT_COMMITTER_EMAIL = APP_EMAIL }
  for _, name in ipairs({ "PATH", "HOME", "LANG", "TMPDIR" }) do
    local value = env[name]
    if value ~= nil then base[name] = value end
  end
  return {
    client = assert(GithubApi.live(env)),
    repository = StepEnv.required(env, "REPOSITORY"),
    name = "run-" .. StepEnv.required(env, "RUN_ID") .. "-" .. StepEnv.required(env, "RUN_ATTEMPT"),
    most = assert(StepEnv.whole(env, "MOST", 16)),
    push_token = StepEnv.required(env, "PUSH_TOKEN"),
    writers = {},
    broken = {},
    git = git_in(StepEnv.required(env, "GITHUB_WORKSPACE"), base),
    now = Clock.now_ns() // 1000000000,
  }
end

--- `driver.tl train-by-hand`, run in a clone: git works in a worktree of its
--- own, which goes after, so the caller's stays as it is.
function Train.by_hand_command(argv: {string}): integer
  return StepEnv.run_command("train-by-hand", {}, function(): string
    local env = Env.all()
    local whole: mut {string:string} = {}
    for name, value in pairs(env) do
      -- From a git hook these name the caller's own tree.
      if name:find("^GIT_[A-Z]*DIR") == nil and name ~= "GIT_WORK_TREE" and name ~= "GIT_INDEX_FILE" and name ~= "GIT_PREFIX" and
          name ~= "GIT_OBJECT_DIRECTORY" then
        whole[name] = value
      end
    end
    whole["TZ"] = "UTC"
    local here = git_in(".", whole)
    local dir = assert(Fs.mkdtemp("train"))
    local place = dir .. "/tree"
    local called, said = pcall(function(): string
      assert(here({ "worktree", "add", "--quiet", "--detach", place, "HEAD" }).ok, "git made no worktree: run this in a clone")
      return Train.by_hand({
        client = assert(GithubApi.live(env)), repository = env["REPOSITORY"] or "cosmic-lua/cosmic", name = "", most = 0,
        push_token = "", git = git_in(place, whole), writers = {}, broken = {}, now = Clock.now_ns() // 1000000000,
      }, argv)
    end)
    here({ "worktree", "remove", "--force", place })
    local _, _ = Fs.remove(dir)
    if not called then error(said, 0) end
    return tostring(said)
  end)
end

--- `driver.tl train`.
function Train.command(argv: {string}, context?: Train.Context): integer
  return StepEnv.run_command("train", argv, function(): string
    return Train.step(context or Train.context(Env.all()))
  end)
end

return Train
