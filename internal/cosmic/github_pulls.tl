--- Pull requests by GitHub's GraphQL API, for [`cosmic.github.srv`]. One query has all open pull requests of a repository
--- with the state of their checks, and one has all that is known of a single pull request. Each costs 1 of the 5,000 points
--- that GitHub gives a person for an hour.

local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")

--- A text in the conversation of a pull request.
local record Said
  --- GitHub's id of it.
  key: string
  --- When it was written.
  at: string
  --- The login of its author, if GitHub names one.
  by?: string
  --- The text, in Markdown.
  text: string
  --- What a review decides: `approved`, `changes_requested`, `commented` or `dismissed`. Nil for a comment.
  review?: string
end

--- How many checks of the last commit have failed, have not ended, and are fine.
local record Checks
  failed: integer
  pending: integer
  passed: integer
end

--- A check of the last commit.
local record Check
  --- The id of a check run, which is that of its job in GitHub Actions. Nil for a commit status.
  id?: integer
  name: string
  --- `queued`, `in_progress`, `completed` or another word of GitHub.
  state: string
  --- `success`, `failure` or another word of GitHub, once it has ended.
  result?: string
  --- When it began.
  at?: string
  url?: string
  --- The id of its run in GitHub Actions.
  run?: integer
end

--- A pull request, as the list of a repository has it.
local record Pull
  --- GitHub's id of it for a change.
  key: string
  number: integer
  title: string
  open: boolean
  draft: boolean
  merged: boolean
  --- When it was made, and when it was changed last. The end of a check is no change.
  at: string
  changed: string
  --- When the description was changed last.
  edited?: string
  by?: string
  url: string
  --- The branch with the changes, the branch to merge into, and the last commit.
  head: string
  base: string
  commit: string
  --- What the reviews decide: `approved`, `changes_requested` or `review_required`.
  review?: string
  --- Nil if the last commit has no checks, or if `checks_why` says why they are not known.
  checks?: Checks
  checks_why?: string
  --- The newest texts of the conversation, oldest first.
  recent: {Said}
end

--- All that is known of a pull request.
local record Detail
  pull: Pull
  --- The description, in Markdown.
  body: string
  --- Whether it merges without a conflict. Nil while GitHub works it out.
  mergeable?: boolean
  --- The commit that it is compared with.
  base_commit: string
  said: {Said}
  checks: {Check}
end

--- A repository.
local record Repository
  --- GitHub's id of it for a change.
  key: string
  --- `owner/name`, as GitHub writes it.
  name: string
  --- Its default branch.
  branch: string
  --- How the person merges by default: `MERGE`, `SQUASH` or `REBASE`.
  method: string
end

--- The open pull requests of a repository, oldest first.
local record Listed
  repository: Repository
  pulls: {Pull}
end

-- The records from here have the names of GitHub's fields.
local record Author
  login: string
end

local record Count
  state: string
  count: integer
end

local record Counts
  checkRunCountsByState?: {Count}
  statusContextCountsByState?: {Count}
end

local record Rollup
  contexts: Counts
end

local record Item
  id?: string
  createdAt?: string
  submittedAt?: string
  state?: string
  author?: Author
  body?: string
end

local record Items
  nodes: {Item}
end

local record Node
  id: string
  number: integer
  title: string
  state: string
  isDraft: boolean
  createdAt: string
  updatedAt: string
  lastEditedAt?: string
  url: string
  headRefName: string
  headRefOid: string
  baseRefName: string
  reviewDecision?: string
  author?: Author
  counts?: Rollup
  recent?: Items
end

local record PageInfo
  hasNextPage: boolean
  endCursor?: string
end

local record Nodes
  pageInfo: PageInfo
  nodes: {Node}
end

local record Branch
  name: string
end

local record RepositoryNode
  id: string
  nameWithOwner: string
  viewerDefaultMergeMethod: string
  defaultBranchRef?: Branch
  pullRequests: Nodes
end

local record Run
  databaseId: integer
end

local record Suite
  workflowRun?: Run
end

local record Context
  databaseId?: integer
  name?: string
  status?: string
  conclusion?: string
  startedAt?: string
  detailsUrl?: string
  checkSuite?: Suite
  context?: string
  state?: string
  createdAt?: string
  targetUrl?: string
end

local record Contexts
  pageInfo: PageInfo
  nodes: {Context}
end

local record AllChecks
  contexts: Contexts
end

local record Talk
  pageInfo: PageInfo
  nodes: {Item}
end

--- What only the query for one pull request has.
local record More
  body: string
  mergeable: string
  baseRefOid: string
  talk: Talk
  all?: AllChecks
end

local NODE <const> = Shape.record_of("Node"):lenient()
local MORE <const> = Shape.record_of("More"):lenient()
local REPOSITORY <const> = Shape.record_of("RepositoryNode"):lenient()

local ITEMS <const> = [[nodes {
  ... on IssueComment { id createdAt author { login } body }
  ... on PullRequestReview { id submittedAt state author { login } body } }]]

--- What both queries ask of a pull request.
local FIELDS <const> = [[
fragment Fields on PullRequest { id number title state isDraft createdAt updatedAt lastEditedAt url headRefName headRefOid
  baseRefName reviewDecision author { login }
  counts: statusCheckRollup { contexts(first: 1) {
    checkRunCountsByState { state count } statusContextCountsByState { state count } } } }
]]

local RECENT <const> = "recent: timelineItems(last: 30, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW]) { " .. ITEMS .. " }"

local LIST <const> = [[query($owner: String!, $name: String!, $after: String) { repository(owner: $owner, name: $name) {
  id nameWithOwner viewerDefaultMergeMethod defaultBranchRef { name }
  pullRequests(states: OPEN, first: 50, after: $after, orderBy: {field: CREATED_AT, direction: ASC}) {
    pageInfo { hasNextPage endCursor } nodes { ...Fields ]] .. RECENT .. " } } } }\n" .. FIELDS

local DETAIL <const> = [[
fragment Detail on PullRequest { ...Fields body mergeable baseRefOid ]] .. RECENT .. [[
  talk: timelineItems(first: 100, after: $talk, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW]) {
    pageInfo { hasNextPage endCursor } ]] .. ITEMS .. [[ }
  all: statusCheckRollup { contexts(first: 100, after: $checks) { pageInfo { hasNextPage endCursor } nodes {
    ... on CheckRun { databaseId name status conclusion startedAt detailsUrl checkSuite { workflowRun { databaseId } } }
    ... on StatusContext { context state createdAt targetUrl } } } } }
]] .. FIELDS

local ONE <const> = [[query($owner: String!, $name: String!, $number: Int!, $talk: String, $checks: String) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) { ...Detail } } }
]] .. DETAIL

--- The most pull requests that one query of [`Client.some`] names.
local SOME <const> = 50

--- What the count of a state means for the whole. Every other state has not ended.
local ENDED <const>: {string: string} = {
  ACTION_REQUIRED = "failed", CANCELLED = "failed", ERROR = "failed", FAILURE = "failed", STARTUP_FAILURE = "failed",
  TIMED_OUT = "failed", COMPLETED = "passed", NEUTRAL = "passed", SKIPPED = "passed", STALE = "passed", SUCCESS = "passed",
}

local function login_of(author: Author?): string?
  return if author ~= nil then author.login else nil end
end

local function checks_of(rollup: Rollup?): Checks?
  if rollup == nil then return nil end
  local failed, pending, passed = 0, 0, 0
  for _, counts in ipairs({ rollup.contexts.checkRunCountsByState or {}, rollup.contexts.statusContextCountsByState or {} }) do
    for _, each in ipairs(counts) do
      local what = ENDED[each.state]
      if what == "failed" then
        failed = failed + each.count
      elseif what == "passed" then
        passed = passed + each.count
      else
        pending = pending + each.count
      end
    end
  end
  return { failed = failed, pending = pending, passed = passed }
end

--- Returns the texts of `items`. A review can have none, and one that its author has not sent yet has no time.
local function said_of(items: {Item}): mut {Said}
  local out: mut {Said} = {}
  for _, item in ipairs(items) do
    local key, at, text = item.id, item.createdAt or item.submittedAt, item.body
    if key ~= nil and at ~= nil and text ~= nil and text:find("%S") ~= nil then
      local state = item.state
      out[#out + 1] = { key = key, at = at, by = login_of(item.author), text = (text:gsub("\r\n", "\n")),
        review = if state ~= nil then state:lower() else nil end }
    end
  end
  return out
end

local function pull_of(node: Node, checks_why: string?): Pull
  local review, recent = node.reviewDecision, node.recent
  return {
    key = node.id, number = node.number, title = node.title, open = node.state == "OPEN", draft = node.isDraft,
    merged = node.state == "MERGED", at = node.createdAt, changed = node.updatedAt, edited = node.lastEditedAt,
    by = login_of(node.author), url = node.url, head = node.headRefName, base = node.baseRefName, commit = node.headRefOid,
    review = if review ~= nil then review:lower() else nil end, checks = checks_of(node.counts), checks_why = checks_why,
    recent = if recent ~= nil then said_of(recent.nodes) else {} end,
  }
end

local function check_of(context: Context): Check
  local status = context.context
  if status ~= nil then
    local state = (context.state or ""):lower()
    local waits = state == "pending" or state == "expected"
    return { name = status, state = if waits then state else "completed" end, result = if waits then nil else state end,
      at = context.createdAt, url = context.targetUrl }
  end
  local conclusion, suite = context.conclusion, context.checkSuite
  local run = if suite ~= nil then suite.workflowRun else nil end
  return {
    id = context.databaseId, name = context.name or "", state = (context.status or ""):lower(),
    result = if conclusion ~= nil then conclusion:lower() else nil end, at = context.startedAt, url = context.detailsUrl,
    run = if run ~= nil then run.databaseId else nil end,
  }
end

--- Returns why GitHub gives no checks, or nil. The token may have no permission to read them, and the rest is there then.
local function checks_refused(errors: {Github.GraphqlError}): string?
  for _, each in ipairs(errors) do
    if each.path:find("%.counts") ~= nil or each.path:find("%.all") ~= nil then
      return each.message
    end
  end
  return nil
end

--- Returns the Failure for a reply that lacks what was asked for. Its `code` is 200, because GitHub answered.
local function lacking(what: string, errors: {Github.GraphqlError}): (nil, Failure)
  local first = errors[1]
  return nil, Failure.coded("github: " .. (if first ~= nil then first.message else what .. " is not in the reply" end), 200)
end

--- Returns the Failure for a reply that is not as GitHub describes it.
local function misfit(unfit: Failure): Failure
  return Failure.coded("github: " .. unfit.message, 200)
end

--- A detail of which there may be more pages.
local record Part
  detail: Detail
  --- Where the next page of each list begins, nil after the last.
  talk?: string
  checks?: string
end

local function next_of(page: PageInfo): string?
  return if page.hasNextPage then page.endCursor else nil end
end

local function part_of(value: Json.Value?, errors: {Github.GraphqlError}): (Part) | (nil, Failure)
  if value == nil then return lacking("the pull request", errors) end
  local node, unfit = NODE:into(value)
  if node == nil then return nil, misfit(unfit) end
  local more, unfit_more = MORE:into(value)
  if more == nil then return nil, misfit(unfit_more) end
  local said = said_of(more.talk.nodes)
  local checks: mut {Check} = {}
  local all = more.all
  if all ~= nil then
    for i, context in ipairs(all.contexts.nodes) do
      checks[i] = check_of(context)
    end
  end
  return {
    detail = {
      pull = pull_of(node, checks_refused(errors)), body = (more.body:gsub("\r\n", "\n")),
      mergeable = if more.mergeable == "MERGEABLE" then true elseif more.mergeable == "CONFLICTING" then false else nil end,
      base_commit = more.baseRefOid, said = said, checks = checks,
    },
    talk = next_of(more.talk.pageInfo), checks = if all ~= nil then next_of(all.contexts.pageInfo) else nil end,
  }
end

--- Returns `why`, with the code 503 if it has none because no answer came.
local function unanswered(why: Failure): Failure
  return if why.code ~= nil then why else Failure.coded(why.message, 503) end
end

--- What asks GitHub, for the person whose token it has.
local class Client
  token: string
  opts: Github.Options

  --- Sends `query` with `variables`. The `code` of a Failure is 503 if no answer came.
  function ask(self, query: string, variables: {string: Json.Value}): (Github.GraphqlReply) | (nil, Failure)
    local reply, why = Github.graphql(self.token, query, variables, self.opts)
    if reply == nil then return nil, unanswered(why) end
    return reply
  end

  --- Returns the open pull requests of `repo`.
  function list(self, repo: Github.Repository): (Listed) | (nil, Failure)
    local pulls: mut {Pull} = {}
    local after: string? = nil
    while true do
      local variables: mut {string: Json.Value} = { owner = repo.owner, name = repo.name }
      if after ~= nil then variables["after"] = after end
      local reply, why = self:ask(LIST, variables)
      if reply == nil then return nil, why end
      local value = reply.data["repository"]
      if value == nil then return lacking("the repository", reply.errors) end
      local got, unfit = REPOSITORY:into(value)
      if got == nil then return nil, misfit(unfit) end
      local refused = checks_refused(reply.errors)
      for _, node in ipairs(got.pullRequests.nodes) do
        local pull = pull_of(node, refused)
        pulls[#pulls + 1] = pull
      end
      after = next_of(got.pullRequests.pageInfo)
      if after == nil then
        local branch = got.defaultBranchRef
        return { repository = { key = got.id, name = got.nameWithOwner, method = got.viewerDefaultMergeMethod,
          branch = if branch ~= nil then branch.name else "main" end }, pulls = pulls }
      end
    end
  end

  --- Returns the pull requests `numbers` of `repo`, without those that GitHub does not have.
  function some(self, repo: Github.Repository, numbers: {integer}): ({Pull}) | (nil, Failure)
    local pulls: mut {Pull} = {}
    for first = 1, #numbers, SOME do
      local asked: mut {string} = {}
      for i = first, math.min(first + SOME - 1, #numbers) do
        asked[#asked + 1] = ("p%d: pullRequest(number: %d) { ...Fields %s }"):format(numbers[i]!, numbers[i]!, RECENT)
      end
      local reply, why = self:ask("query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { " ..
          table.concat(asked, " ") .. " } }\n" .. FIELDS, { owner = repo.owner, name = repo.name })
      if reply == nil then return nil, why end
      local repository = Json.object_of(reply.data["repository"])
      if repository == nil then return lacking("the repository", reply.errors) end
      local refused = checks_refused(reply.errors)
      for i = first, math.min(first + SOME - 1, #numbers) do
        local value = repository["p" .. tostring(numbers[i]!)]
        if value ~= nil then
          local node, unfit = NODE:into(value)
          if node == nil then return nil, misfit(unfit) end
          local pull = pull_of(node, refused)
          pulls[#pulls + 1] = pull
        end
      end
    end
    return pulls
  end

  --- Returns all that is known of the pull request `number` of `repo`. `first` is the first page, if it is known.
  function one(self, repo: Github.Repository, number: integer, first?: Part): (Detail) | (nil, Failure)
    local said: mut {Said} = {}
    local checks: mut {Check} = {}
    local variables: mut {string: Json.Value} = { owner = repo.owner, name = repo.name, number = number }
    local asks_talk, asks_checks = true, true
    local known = first
    while true do
      local part = known
      known = nil
      if part == nil then
        local reply, why = self:ask(ONE, variables)
        if reply == nil then return nil, why end
        local read, unread = part_of((Json.object_of(reply.data["repository"]) or {})["pullRequest"], reply.errors)
        if read == nil then return nil, unread end
        part = read
      end
      -- A list that has ended comes again while the other one goes on.
      if asks_talk then table.move(part.detail.said, 1, #part.detail.said, #said + 1, said) end
      if asks_checks then
        table.move(part.detail.checks, 1, #part.detail.checks, #checks + 1, checks)
      end
      local talk, later = part.talk, part.checks
      asks_talk, asks_checks = asks_talk and talk ~= nil, asks_checks and later ~= nil
      if not asks_talk and not asks_checks then
        return { ...part.detail, said = said, checks = checks }
      end
      if talk ~= nil then variables["talk"] = talk end
      if later ~= nil then variables["checks"] = later end
    end
  end

  --- Runs the mutation `name` with `input`, and returns the pull request as it is then. Returns false too if the long lists
  --- of the detail are not whole. GitHub has the change then, so this is no Failure.
  function change(self, repo: Github.Repository, name: string, input: {string: Json.Value}): (Detail, boolean) | (nil, Failure)
    local gives = if name == "addComment" then "subject" else "pullRequest" end
    local query = ("mutation($input: %s%sInput!, $talk: String, $checks: String) { change: %s(input: $input) { %s { ...Detail } } }\n"):format(
      name:sub(1, 1):upper(), name:sub(2), name, gives)
    local reply, why = self:ask(query .. DETAIL, { input = input })
    if reply == nil then return nil, why end
    local part, unread = part_of((Json.object_of(reply.data["change"]) or {})[gives], reply.errors)
    if part == nil then return nil, unread end
    local whole = self:one(repo, part.detail.pull.number, part)
    if whole == nil then return part.detail, false end
    return whole, true
  end

  --- Runs the failed jobs of the run `id` of GitHub Actions again.
  function rerun(self, repo: Github.Repository, id: integer): (true) | (nil, Failure)
    local done, why = Github.api("POST", ("/repos/%s/%s/actions/runs/%d/rerun-failed-jobs"):format(repo.owner, repo.name, id), self.token, self.opts, 201)
    if done == nil then return nil, why end
    return true
  end

  --- Returns the login of the person, and how many points are left in this hour.
  function person(self): (string, integer) | (nil, Failure)
    local reply, why = self:ask("{ viewer { login } rateLimit { remaining } }", {})
    if reply == nil then return nil, why end
    local login = Json.string_of((Json.object_of(reply.data["viewer"]) or {})["login"])
    if login == nil then return lacking("the login", reply.errors) end
    return login, Json.integer_of((Json.object_of(reply.data["rateLimit"]) or {})["remaining"]) or 0
  end

  --- Returns the `owner/name` of each repository that the person gave the GitHub app.
  function repositories(self): ({string}) | (nil, Failure)
    local names: mut {string} = {}
    local given, why = self:pages("/user/installations", "installations")
    if given == nil then return nil, why end
    for _, installation in ipairs(given) do
      local id = Json.integer_of(installation["id"])
      if id ~= nil then
        local listed, unlisted = self:pages(("/user/installations/%d/repositories"):format(id), "repositories")
        if listed == nil then return nil, unlisted end
        for _, repository in ipairs(listed) do
          local name = Json.string_of(repository["full_name"])
          if name ~= nil then names[#names + 1] = name end
        end
      end
    end
    return names
  end

  --- Returns the objects in the list `name` of each page at `path`.
  function pages(self, path: string, name: string): ({{string: Json.Value}}) | (nil, Failure)
    local out: mut {{string: Json.Value}} = {}
    local page = 1
    while true do
      local reply, why = Github.api("GET", ("%s?per_page=100&page=%d"):format(path, page), self.token, self.opts)
      if reply == nil then return nil, unanswered(why) end
      local list = Json.array_of(reply[name]) or {}
      for _, value in ipairs(list) do
        out[#out + 1] = Json.object_of(value) or {}
      end
      if #list < 100 then return out end
      page = page + 1
    end
  end
end

local record GithubPulls
  --- A text in a conversation.
  type Said = Said
  --- The numbers of checks.
  type Checks = Checks
  --- A check.
  type Check = Check
  --- A pull request.
  type Pull = Pull
  --- All that is known of a pull request.
  type Detail = Detail
  --- A repository.
  type Repository = Repository
  --- The open pull requests of a repository.
  type Listed = Listed
  --- What asks GitHub, as [`GithubPulls.client`] makes it.
  type Client = Client
end

--- Returns whether `check` has failed.
function GithubPulls.failed(check: Check): boolean
  return ENDED[(check.result or ""):upper()] == "failed"
end

--- Returns what asks GitHub with `token`.
function GithubPulls.client(token: string, opts: Github.Options): GithubPulls.Client
  return { token = token, opts = opts }
end

return GithubPulls
