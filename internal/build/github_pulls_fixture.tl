--- A fake of GitHub with one repository, `o/r`, for the tests of [`cosmic.github.srv`]. It answers each query with all the
--- fields that GitHub has for it, whatever the query asks for. Test support.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Time = require("cosmic.time")

--- A comment, or a review if it has a state.
local record Text
  key: string
  at: string
  by: string
  text: string
  state?: string
end

--- A check of the last commit: a job if it has an id, and otherwise a commit status.
local record Check
  id?: integer
  name: string
  --- In capitals, as GitHub has it, and nil while the check runs.
  result?: string
end

--- A pull request at GitHub.
local record Pull
  number: integer
  mut title: string
  mut body: string
  mut state: string
  mut draft: boolean
  mut head: string
  mut base: string
  mut commit: string
  at: string
  mut changed: string
  mut edited?: string
  texts: mut {Text}
  checks: mut {Check}
end

--- Returns the time as GitHub writes it.
local function now(): string
  return Time.format_rfc3339((Clock.now_ns() // Clock.seconds(1)) * Clock.seconds(1))
end

local class Fake
  pulls: mut {Pull}
  --- What was asked, a line for each request.
  asked: mut {string}
  --- The status that each request gets instead of an answer, or 0 for no connection.
  mut fails?: integer
  --- Whether the token may not read checks.
  mut no_checks: boolean
  --- How many of a list are on one page.
  mut page: integer

  --- Adds an open pull request with one commit.
  function pull(self, title: string): Pull
    local number = 7000 + #self.pulls + 1
    local at = now()
    local pull: Pull = { number = number, title = title, body = "", state = "OPEN", draft = false, head = "topic",
      base = "main", commit = ("%040d"):format(number), at = at, changed = at, edited = nil, texts = {}, checks = {} }
    self.pulls[#self.pulls + 1] = pull
    return pull
  end

  --- Adds a comment to `pull`, or a review with the state `state`.
  function say(self, pull: Pull, by: string, text: string, state?: string)
    local said: Text = { key = ("T%d_%d"):format(pull.number, #pull.texts + 1), at = now(), by = by, text = text, state = state }
    pull.texts[#pull.texts + 1] = said
    pull.changed = now()
  end

  --- Returns the options of the service that asks this fake.
  function options(self): Github.Options
    return { timeout_ns = Clock.seconds(30), request = self:requests() }
  end

  --- Returns what answers requests.
  function requests(self): Github.Request
    return function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      return self:answer(method, url, how)
    end
  end

  --- Answers one request.
  function answer(self, method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local path = url:match("^https://api%.github%.com(/.*)$")
    local headers = how.headers or {}
    assert(path ~= nil and headers["Authorization"] == "Bearer key:api.github.com", url)
    local given = how.body
    local body: {string: Json.Value} = if given is string then assert(Json.decode_object(given)) else {} end
    local query = Json.string_of(body["query"]) or ""
    self.asked[#self.asked + 1] = if query == "" then method .. " " .. path else (query:match("^%w+") or "") end
    -- Others run while GitHub works.
    assert(Clock.sleep(Clock.ms(100)))
    local fails = self.fails
    if fails == 0 then return nil, Failure.new("no connection") end
    if fails ~= nil then
      return { status = fails, body = '{"message":"Bad luck"}', headers = {} }
    end
    if query ~= "" then
      return { status = 200, body = assert(Json.encode(self:graphql(query, Json.object_of(body["variables"]) or {}))), headers = {} }
    end
    return self:rest(path, headers["Accept"] or "")
  end

  --- Answers a request of the REST API.
  function rest(self, path: string, accept: string): Http.Reply
    local number = math.tointeger(tonumber(path:match("^/repos/o/r/pulls/(%d+)$")))
    if number ~= nil and accept == "application/vnd.github.diff" then
      return { status = 200, body = "diff --git a/" .. self:find(number)!.commit .. "\n", headers = {} }
    end
    if path == "/repos/o/r/actions/jobs/11/logs" then
      return { status = 200, body = "\u{feff}line\r\n", headers = {} }
    end
    if path:find("^/user/installations%?") ~= nil then
      return { status = 200, body = '{"installations":[{"id":5}]}', headers = {} }
    end
    if path:find("^/user/installations/5/repositories%?") ~= nil then
      return { status = 200, body = '{"repositories":[{"full_name":"o/r"},{"full_name":"o/two"},{"full_name":"p/r"}]}', headers = {} }
    end
    return { status = 404, body = '{"message":"Not Found"}', headers = {} }
  end

  --- Returns the pull request `number`.
  function find(self, number: integer?): Pull?
    for _, pull in ipairs(self.pulls) do
      if pull.number == number then return pull end
    end
    return nil
  end

  --- Answers a query.
  function graphql(self, query: string, variables: {string: Json.Value}): {string: Json.Value}
    if query:find("viewer {", 1, true) ~= nil then
      return { data = { viewer = { login = "me" }, rateLimit = { remaining = 4990 } } }
    end
    assert(variables["owner"] == "o" and variables["name"] == "r", "the fake has only o/r")
    local errors: mut {Json.Value} = {}
    local repository: mut {string: Json.Value} = { id = "R1", nameWithOwner = "o/r", viewerDefaultMergeMethod = "SQUASH", defaultBranchRef = { name = "main" } }
    if query:find("pullRequests(", 1, true) ~= nil then
      local open: mut {Json.Value} = {}
      for _, pull in ipairs(self.pulls) do
        local node = self:node(pull, {})
        if pull.state == "OPEN" then open[#open + 1] = node end
      end
      repository["pullRequests"] = self:page_of(open, variables["after"])
    end
    for name, text in query:gmatch("(%w+): pullRequest%(number: (%d+)%)") do
      local pull = self:find(math.tointeger(tonumber(text)))
      if pull ~= nil then repository[name] = self:node(pull, {}) end
    end
    local number = Json.integer_of(variables["number"])
    if number ~= nil then
      local pull = self:find(number)
      if pull ~= nil then
        repository["pullRequest"] = self:node(pull, variables)
      else
        errors[#errors + 1] = { type = "NOT_FOUND", path = Json.array({ "repository", "pullRequest" }), message = ("Could not resolve to a PullRequest with the number of %d."):format(number) }
      end
    end
    if self.no_checks then
      errors[#errors + 1] = { type = "FORBIDDEN", path = Json.array({ "repository", "pullRequest", "counts" }), message = "Resource not accessible by integration" }
    end
    if #errors == 0 then return { data = { repository = repository } } end
    return { data = { repository = repository }, errors = Json.array(errors) }
  end

  --- Returns the page of `all` after the cursor `after`, which is a number.
  function page_of(self, all: {Json.Value}, after: Json.Value?): {string: Json.Value}
    local from = math.tointeger(tonumber(Json.string_of(after))) or 0
    local nodes: mut {Json.Value} = {}
    for i, value in ipairs(all) do
      if i > from and i <= from + self.page then nodes[#nodes + 1] = value end
    end
    return { pageInfo = { hasNextPage = #all > from + self.page, endCursor = tostring(from + #nodes) }, nodes = Json.array(nodes) }
  end

  --- Returns `pull` as GraphQL has it, with the page of each list that `variables` names.
  function node(self, pull: Pull, variables: {string: Json.Value}): {string: Json.Value}
    local texts: mut {Json.Value} = {}
    local contexts: mut {Json.Value} = {}
    for _, text in ipairs(pull.texts) do
      local state = text.state
      texts[#texts + 1] = if state ~= nil then
        { id = text.key, submittedAt = text.at, state = state, author = { login = text.by }, body = text.text }
        else
        { id = text.key, createdAt = text.at, author = { login = text.by }, body = text.text }
        end
    end
    local runs: mut {string: integer} = { SUCCESS = 0 }
    for _, check in ipairs(pull.checks) do
      local id, result = check.id, check.result
      local state = result or "IN_PROGRESS"
      runs[state] = (runs[state] or 0) + 1
      if id == nil then
        contexts[#contexts + 1] = { context = check.name, state = result or "PENDING", createdAt = pull.at }
      else
        local context: mut {string: Json.Value} = { databaseId = id, name = check.name, status = if result ~= nil then "COMPLETED" else "IN_PROGRESS" end,
          startedAt = pull.at, detailsUrl = "https://github.com/o/r/runs/" .. tostring(id), checkSuite = { workflowRun = { databaseId = 900 } } }
        if result ~= nil then context["conclusion"] = result end
        contexts[#contexts + 1] = context
      end
    end
    local counts: mut {Json.Value} = {}
    for state, count in pairs(runs) do
      counts[#counts + 1] = { state = state, count = count }
    end
    local out: mut {string: Json.Value} = {
      id = "PR_" .. tostring(pull.number), number = pull.number, title = pull.title, body = pull.body, state = pull.state, isDraft = pull.draft,
      createdAt = pull.at, updatedAt = pull.changed, url = ("https://github.com/o/r/pull/%d"):format(pull.number),
      headRefName = pull.head, headRefOid = pull.commit, baseRefName = pull.base, baseRefOid = ("b"):rep(40), mergeable = "MERGEABLE",
      author = { login = "me" }, recent = { nodes = Json.array(texts) }, talk = self:page_of(texts, variables["talk"]),
    }
    local edited = pull.edited
    if edited ~= nil then out["lastEditedAt"] = edited end
    if #pull.checks > 0 and not self.no_checks then
      out["counts"] = { contexts = { checkRunCountsByState = Json.array(counts) } }
      out["all"] = { contexts = self:page_of(contexts, variables["checks"]) }
    end
    return out
  end
end

local record GithubPullsFixture
  --- The fake.
  type Fake = Fake
  --- A pull request of the fake.
  type Pull = Pull
  --- Returns the time as the fake writes it.
  now: function(): string
end

GithubPullsFixture.now = now

--- Returns a fake without pull requests.
function GithubPullsFixture.new(): Fake
  return { pulls = {}, asked = {}, fails = nil, no_checks = false, page = 100 }
end

return GithubPullsFixture
