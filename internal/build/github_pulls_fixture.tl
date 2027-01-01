--- A fake of GitHub with the repository `o/r`, and two others without pull requests, for the tests of [`cosmic.github.srv`]. It answers each query with all the
--- fields that GitHub has for it, whatever the query asks for. Test support.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type Github = require("cosmic.github")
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
  --- The status that each request gets instead of an answer, 0 for no connection, or 200 for a reply that nobody can read.
  mut fails?: integer
  --- How many requests get an answer before `fails` counts.
  mut answers: integer
  --- Whether GitHub does the next change and its answer is lost.
  mut loses: boolean
  --- Whether the token may not read checks.
  mut no_checks: boolean
  --- How many of a list are on one page.
  mut page: integer
  --- How long the answer to a query is on its way. A change takes 100 ms.
  mut way: integer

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
    local reply, lost = self:reply(method, path, query, Json.object_of(body["variables"]) or {}, headers["Accept"] or "")
    assert(Clock.sleep(if query:find("^query") ~= nil then self.way else Clock.ms(100) end))
    if reply == nil then return nil, lost end
    if self.loses and query:find("^mutation") ~= nil then
      self.loses = false
      return nil, Failure.new("the connection was lost")
    end
    return reply
  end

  --- Returns the answer as GitHub has it now.
  function reply(self, method: string, path: string, query: string, variables: {string: Json.Value}, accept: string): (Http.Reply) | (nil, Failure)
    local fails = if self.answers > 0 then nil else self.fails end
    self.answers = math.max(self.answers - 1, 0)
    if fails == 0 then return nil, Failure.new("no connection") end
    if fails ~= nil then
      return { status = fails, body = '{"message":"Bad luck"}', headers = {} }
    end
    if query ~= "" then
      return { status = 200, body = assert(Json.encode(self:graphql(query, variables))), headers = {} }
    end
    if method == "POST" then return { status = 201, body = "{}", headers = {} } end
    return self:rest(path, accept)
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
    local mutation = query:match("change: (%w+)%(input: %$input%)")
    if mutation ~= nil then
      return self:change(mutation, assert(Json.object_of(variables["input"])))
    end
    local errors: mut {Json.Value} = {}
    local repository: mut {string: Json.Value} = { id = "R1", nameWithOwner = "o/r", viewerDefaultMergeMethod = "SQUASH", defaultBranchRef = { name = "main" } }
    if query:find("pullRequests(", 1, true) ~= nil then
      local open: mut {Json.Value} = {}
      for _, pull in ipairs(self.pulls) do
        local node = self:node(pull, {})
        if pull.state == "OPEN" and variables["owner"] == "o" and variables["name"] == "r" then
          open[#open + 1] = node
        end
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

  --- Answers the mutation `name`.
  function change(self, name: string, input: {string: Json.Value}): {string: Json.Value}
    local id = Json.string_of(input["subjectId"]) or Json.string_of(input["pullRequestId"]) or ""
    local pull = self:find(math.tointeger(tonumber(id:match("^PR_(%d+)$"))))
    local words: string? = nil
    if name == "createPullRequest" then
      assert(input["repositoryId"] == "R1")
      local head = assert(Json.string_of(input["headRefName"]))
      for _, other in ipairs(self.pulls) do
        if other.state == "OPEN" and other.head == head then
          words = "A pull request already exists for o:" .. head .. "."
        end
      end
      if words == nil then
        local made = self:pull(assert(Json.string_of(input["title"])))
        made.head, made.base = head, assert(Json.string_of(input["baseRefName"]))
        made.body, made.draft = assert(Json.string_of(input["body"])), input["draft"] == true
        pull = made
      end
    elseif pull == nil then
      words = "Could not resolve to a node"
    else
      if name == "addComment" then
        self:say(pull, "me", assert(Json.string_of(input["body"])))
      elseif name == "updatePullRequest" then
        local title, body = Json.string_of(input["title"]), Json.string_of(input["body"])
        if title == "" then
          words = "Title can't be blank"
        elseif title ~= nil then
          pull.title = title
        end
        if body ~= nil then pull.body, pull.edited = body, now() end
      elseif name == "closePullRequest" then
        pull.state = "CLOSED"
      elseif name == "reopenPullRequest" then
        if pull.state == "MERGED" then
          words = "Could not open the pull request."
        else
          pull.state = "OPEN"
        end
      elseif name == "convertPullRequestToDraft" then
        pull.draft = true
      elseif name == "markPullRequestReadyForReview" then
        pull.draft = false
      elseif name == "mergePullRequest" then
        assert(input["mergeMethod"] == "SQUASH")
        local wanted = input["expectedHeadOid"]
        if wanted ~= nil and wanted ~= pull.commit then
          words = "Head branch was modified. Review and try the merge again."
        else
          pull.state = "MERGED"
        end
      else
        error("the fake has no mutation " .. name)
      end
      if words == nil then pull.changed = now() end
    end
    if words ~= nil or pull == nil then
      return { data = { change = Json.null }, errors = Json.array({ { type = "UNPROCESSABLE", message = words or "", path = Json.array({ "change" }) } }) }
    end
    local node = self:node(pull, {})
    return { data = { change = { [if name == "addComment" then "subject" else "pullRequest" end] = node } } }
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
    -- GitHub gives null for what is not there.
    out["lastEditedAt"], out["reviewDecision"] = pull.edited or Json.null, Json.null
    local checks = #pull.checks > 0 and not self.no_checks
    out["counts"] = if checks then { contexts = { checkRunCountsByState = Json.array(counts) } } else Json.null end
    out["all"] = if checks then { contexts = self:page_of(contexts, variables["checks"]) } else Json.null end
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
  return { pulls = {}, asked = {}, fails = nil, answers = 0, loses = false, no_checks = false, page = 100, way = Clock.ms(100) }
end

return GithubPullsFixture
