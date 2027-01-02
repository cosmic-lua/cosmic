--- Serves a GitHub repository's objects and refs over the GitHub REST API, so [`cosmic.git`] can clone, fetch and
--- push where git's own protocol is out of reach. A browser is one such place: api.github.com responds to pages from
--- any site, while github.com's git endpoints do not.
---
---     local repo = assert(Github.repository("https://github.com/owner/name"))
---     local carrier = GithubCarrier.new(token, repo, { timeout_ns = Clock.seconds(30) })
---     local clone = assert(Git.clone(repo.url, "name",
---       { carrier = carrier, depth = 1, timeout_ns = Clock.seconds(30) }))
---
--- The carrier reconstructs the same objects that git would fetch. The API returns commits and trees field by field,
--- the carrier rebuilds their raw bytes, and it rejects any object whose hash does not match the requested hash. For
--- public repositories, file bytes come from raw.githubusercontent.com, which does not count against API rate limits.
--- For private repositories, text files come in batches from the GraphQL API. Any file that neither source provides
--- or returns accurately comes from the REST API, one file per request.
---
--- A push creates the same objects on GitHub, verifies each hash, and updates the branch last and only forward. A
--- push that stops halfway leaves the branch unchanged.
---
--- A fetch into a repository whose history is cut (a clone with a depth) brings the commits made since. Where one of them
--- continues from a commit older than the cut, the history is cut at that older commit too.
---
--- The carrier has limits that git does not. Without a token, GitHub allows 60 requests an hour. A clone takes four
--- requests plus one for each commit after the first, and a push asks for each of its commits before it sends them.
--- One fetch retrieves at most [`GithubCarrier.MOST_COMMITS`] commits and 1 GiB of files. Tags are not listed, and
--- branches cannot be rewound or deleted. A commit with an `encoding` or `mergetag`, or a tree with a non-UTF-8 name,
--- cannot be rebuilt from the API, so any fetch that needs one fails. Pushing a signed commit or pushing to a
--- repository with no commits also fails.
--- @public

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local type Git = require("cosmic.git")
local Github = require("cosmic.github")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local JsonApi = require("internal.cosmic.json_api")
local Poll = require("cosmic.poll")
local Time = require("cosmic.time")
local Url = require("cosmic.url")

local record GithubCarrier
  --- The most commits one fetch brings.
  MOST_COMMITS: integer

  --- Options for [`GithubCarrier.new`].
  record Options
    --- How long each request may take.
    timeout_ns: integer
    --- Request function for API calls and file downloads. Defaults to [`Http.request`]. Tests can pass their own.
    request?: Github.Request
    --- Called as each part of a fetch or push is done, with how many are done, the total and what they are: first a
    --- fetch's commits, then its files, or a push's objects.
    progress?: function(done: integer, of: integer, part: Part)
  end

  --- What [`Options.progress`] counts.
  enum Part
    "commit"
    "file"
    "object"
  end
end

-- Each commit takes a request, and GitHub takes at most 900 a minute from one caller.
GithubCarrier.MOST_COMMITS = 800

local refuse <const> = Failure.refuser("github")

--- The most bytes of one API reply: a blob of 100 MB, GitHub's largest, in base64.
local REPLY_MOST <const> = 150 * 1024 * 1024
--- The most bytes of files one fetch brings, as over git's own protocol.
local FILES_MOST <const> = 1 << 30
--- The longest commit message to try with two differing time zones (about 7000 hashes).
local MESSAGE_MOST <const> = 64 * 1024
--- Maximum concurrent file requests: to the public file host, and to the API (which slows callers that send many at
--- once).
local RAW_AT_ONCE <const>, API_AT_ONCE <const> = 64, 16
--- Limits for batched text requests: files per request, max bytes per file, max total bytes per request, and max
--- concurrent requests.
local TEXTS_MOST <const>, TEXT_MOST <const>, TEXTS_BYTES <const>, TEXTS_AT_ONCE <const> = 100, 256 * 1024, 1024 * 1024, 8
--- Maximum commits of the store to compare with a wanted one before its history is taken for another.
local HAVES_MOST <const> = 16
--- Maximum pages of branches to read, at 100 per page.
local REF_PAGES <const> = 50
--- Where the files of public repositories are.
local RAW <const> = "https://raw.githubusercontent.com"

--- Calls `work` for each index up to `count`, up to `at_once` at a time. After a failure, starts no more and returns it.
local function each(count: integer, at_once: integer, work: function(i: integer): Failure?): Failure?
  local next_one = 1
  local failed: Failure? = nil
  Poll.within(function()
    local tasks: mut {Poll.Task} = {}
    for _ = 1, math.min(at_once, count) do
      local task = Poll.spawn(function()
        while failed == nil and next_one <= count do
          local i = next_one
          next_one = next_one + 1
          failed = work(i) or failed
        end
      end)
      tasks[#tasks + 1] = task
    end
    for _, task in ipairs(tasks) do
      local ended, why = task:join()
      if not ended then failed = failed or why end
    end
  end)
  return failed
end

--- The name git gives an object of `kind` with the bytes `data`.
local function name_of(kind: string, data: string): string
  return Codec.hex(Hash.digest("unsafe-sha1", kind .. " " .. tostring(#data) .. "\0" .. data))
end

local function is_oid(text: string?): boolean
  return text ~= nil and #text == 40 and text:find("^[0-9a-f]+$") ~= nil
end

--- Every offset from UTC a zone has had since git began, UTC first: the
--- API tells a commit's times in UTC and not the zone they were written in.
local ZONES <const>: {string} = (function(): {string}
  local out: mut {string} = { "+0000" }
  for _, sign in ipairs({ "-", "+" }) do
    for hour = 0, 14 do
      for _, minute in ipairs({ 0, 30, 45 }) do
        if hour + minute > 0 then
          local zone = ("%s%02d%02d"):format(sign, hour, minute)
          out[#out + 1] = zone
        end
      end
    end
  end
  return out
end)()

--- `name <email> seconds`, as a commit's line has it before the zone.
local function person_of(value: Json.Value?): string?
  local object = Json.object_of(value)
  if object == nil then return nil end
  local name, email, date = Json.string_of(object["name"]), Json.string_of(object["email"]), Json.string_of(object["date"])
  if name == nil or email == nil or date == nil then return nil end
  local ns, _ = Time.parse_rfc3339(date)
  if ns == nil then return nil end
  return name .. " <" .. email .. "> " .. tostring(ns // 1000000000)
end

--- Rebuilds the raw bytes of commit `oid` from GitHub's `fields`, matching its hash. For a signed commit, this
--- restores the signature to the signed payload. For an unsigned commit, the API omits the time zones and whether the
--- message ends in a newline, so each combination is tried.
local function commit_bytes(oid: string, fields: {string: Json.Value}): string?
  local signed = Json.object_of(fields["verification"]) or {}
  local payload, signature = Json.string_of(signed["payload"]), Json.string_of(signed["signature"])
  if payload ~= nil and signature ~= nil then
    local head, message = payload:match("^(.-)\n\n(.*)$")
    if head == nil or message == nil then return nil end
    local bare = signature:gsub("\n+$", "")
    for _, ending in ipairs({ "", "\n", "\n\n" }) do
      local lines = (bare .. ending):gsub("\n", "\n ")
      for _, text in ipairs({ message, message .. "\n", (message:gsub("\n+$", "")) }) do
        local data = head .. "\ngpgsig " .. lines .. "\n\n" .. text
        if name_of("commit", data) == oid then return data end
      end
    end
    return nil
  end
  local author, committer = person_of(fields["author"]), person_of(fields["committer"])
  local tree = Json.string_of((Json.object_of(fields["tree"]) or {})["sha"])
  local message = Json.string_of(fields["message"])
  if author == nil or committer == nil or tree == nil or message == nil then return nil end
  local head = "tree " .. tree .. "\n"
  for _, parent in ipairs(Json.array_of(fields["parents"]) or {}) do
    head = head .. "parent " .. (Json.string_of((Json.object_of(parent) or {})["sha"]) or "") .. "\n"
  end
  local function tried(a: string, b: string): string?
    for _, ending in ipairs({ "\n", "" }) do
      local data = head .. "author " .. author .. " " .. a .. "\ncommitter " .. committer .. " " .. b .. "\n\n" ..
        message .. ending
      if name_of("commit", data) == oid then return data end
    end
    return nil
  end
  for _, zone in ipairs(ZONES) do
    local found = tried(zone, zone)
    if found ~= nil then return found end
  end
  if #message > MESSAGE_MOST then return nil end
  for _, a in ipairs(ZONES) do
    for _, b in ipairs(ZONES) do
      local found = if a ~= b then tried(a, b) else nil end
      if found ~= nil then return found end
    end
  end
  return nil
end

--- Refuses a fetch of more commits than the API brings.
local function too_many(): (nil, Failure)
  return refuse("more than " .. tostring(GithubCarrier.MOST_COMMITS) ..
      " commits to bring, which GitHub's API is too slow for; ask for the newest alone with a depth (`--depth`)")
end

--- One entry of a tree as the API lists it.
local record Entry
  --- Path from the top of the requested tree.
  path: string
  --- `100644`, `040000` for a tree.
  mode: string
  kind: string
  oid: string
  --- How long a file is.
  size: integer
end

--- A file to fetch, with a commit and path where it appears.
local record File
  oid: string
  commit: string
  path: string
  size: integer
end

--- Returns the tree bytes for `entries`. Each entry's `path` must be its name alone.
local function tree_bytes(entries: {Entry}): string
  local sorted: mut {Entry} = { table.unpack(entries) }
  local function key(e: Entry): string
    return if e.kind == "tree" then e.path .. "/" else e.path end
  end
  table.sort(sorted, function(a: Entry, b: Entry): boolean return key(a) < key(b) end)
  local parts: mut {string} = {}
  for _, e in ipairs(sorted) do
    -- [`entries_of`] accepts only 40 hex digits.
    local part = e.mode:gsub("^0+", "") .. " " .. e.path .. "\0" .. Codec.unhex(e.oid)!
    parts[#parts + 1] = part
  end
  return table.concat(parts)
end

--- Returns the entries listed in a trees reply, and whether GitHub truncated the list.
local function entries_of(reply: Json.Value): ({Entry}, boolean) | (nil, Failure)
  local object = Json.object_of(reply) or {}
  local listed = Json.array_of(object["tree"])
  if listed == nil then return refuse("a tree's reply has no list") end
  local out: mut {Entry} = {}
  for _, value in ipairs(listed) do
    local e = Json.object_of(value) or {}
    local path, mode, kind, oid = Json.string_of(e["path"]), Json.string_of(e["mode"]), Json.string_of(e["type"]),
      Json.string_of(e["sha"])
    if path == nil or mode == nil or kind == nil or oid == nil or not is_oid(oid) then
      return refuse("a tree's reply has an entry with no path, mode, type or sha")
    end
    out[#out + 1] = { path = path, mode = mode, kind = kind, oid = oid, size = Json.integer_of(e["size"]) or 0 }
  end
  return out, Json.boolean_of(object["truncated"]) == true
end

local class Carrier is Git.Carrier
  token: string
  repo: Github.Repository
  opts: GithubCarrier.Options
  --- Whether the repository is public, set by [`about`].
  mut public?: boolean
  mut default?: string
  --- Cached commit objects from GitHub, keyed by oid.
  mut told: mut {string: {string: Json.Value}}

  function options(self): Github.Options
    return { timeout_ns = self.opts.timeout_ns, request = self.opts.request, max_bytes = REPLY_MOST }
  end

  function get(self, path: string): (Json.Value) | (nil, Failure)
    local got, why = Github.get(self.token, self.repo, path, self:options())
    if got ~= nil then return got end
    if why.code == 404 and self.token == "" then
      return nil, Failure.coded("github: there is no public repository " .. self.repo.owner .. "/" .. self.repo.name ..
          ", or no such object in it; a private one needs a token", 404)
    end
    if (why.code == 403 or why.code == 429) and self.token == "" then
      return nil, Failure.coded(why.message .. "; GitHub allows 60 requests an hour without a token, and 5000 with one", why.code!)
    end
    return nil, why
  end

  --- Fetches the repository metadata once.
  function about(self): (true) | (nil, Failure)
    if self.public ~= nil then return true end
    local got, why = self:get("")
    if got == nil then return nil, why end
    local object = Json.object_of(got) or {}
    self.default = Json.string_of(object["default_branch"])
    self.public = Json.boolean_of(object["private"]) == false
    return true
  end

  function refs(self): (Git.RemoteRefs) | (nil, Failure)
    local known, why = self:about()
    if not known then return nil, why end
    local refs: mut {string:string} = {}
    for page = 1, REF_PAGES do
      local got, gtrouble = self:get("git/matching-refs/heads?per_page=100&page=" .. tostring(page))
      if got == nil then
        -- GitHub returns this status for a repository with no commits.
        if gtrouble.code == 409 then break end
        return nil, gtrouble
      end
      local listed = Json.array_of(got)
      if listed == nil then return refuse("the refs reply is not a list") end
      local before = 0
      for _, value in ipairs(listed) do
        local ref = Json.object_of(value) or {}
        local name, oid = Json.string_of(ref["ref"]), Json.string_of((Json.object_of(ref["object"]) or {})["sha"])
        if name == nil or oid == nil then return refuse("a ref has no name or no sha") end
        if refs[name] == nil then before = before + 1 end
        refs[name] = oid
      end
      -- A page with no new refs means the host does not paginate.
      if #listed < 100 or before == 0 then break end
    end
    local default = self.default
    return { refs = refs, head = if default ~= nil then "refs/heads/" .. default else nil end }
  end

  --- Returns the GitHub commit object for `oid`.
  function commit(self, oid: string): ({string: Json.Value}) | (nil, Failure)
    local known = self.told[oid]
    if known ~= nil then return known end
    local got, why = self:get("git/commits/" .. oid)
    if got == nil then return nil, why end
    local object = Json.object_of(got)
    if object == nil then return refuse("the reply for commit " .. oid .. " is not an object") end
    self.told[oid] = object
    return object
  end

  --- Fetches up to 100 commits (`oid` and its ancestors) in one request.
  function learn(self, oid: string): (true) | (nil, Failure)
    local got, why = self:get("commits?per_page=100&sha=" .. oid)
    if got == nil then return nil, why end
    local _ = self:keep(Json.array_of(got) or {})
    return true
  end

  --- Keeps the commits in `list`, a reply of the API, and returns their oids.
  function keep(self, list: {Json.Value}): {string}
    local oids: mut {string} = {}
    for _, value in ipairs(list) do
      local listed = Json.object_of(value) or {}
      local sha, fields = Json.string_of(listed["sha"]), Json.object_of(listed["commit"])
      if sha ~= nil and fields ~= nil then
        local all: mut {string: Json.Value} = {}
        for k, v in pairs(fields) do
          all[k] = v
        end
        local parents = listed["parents"]
        if parents ~= nil then all["parents"] = parents end
        self.told[sha] = all
        oids[#oids + 1] = sha
      end
    end
    return oids
  end

  --- Returns which commits `wanted` may bring into a cut history: `new`, those that came since a commit that the store
  --- holds, and `whole`, the wants that GitHub joins to no such commit, whose history is brought to its first commit.
  function since(self, wanted: Git.Wanted): (mut {string:boolean}, mut {string:boolean}) | (nil, Failure)
    local new: mut {string:boolean} = {}
    local whole: mut {string:boolean} = {}
    local lacks = 0
    -- The commit that the want before was joined to, which the next one most likely goes on from too.
    local last: string? = nil
    for _, want in ipairs(wanted.wants) do
      local joined = false
      -- GitHub answers 404 for a commit it does not hold, and for two that share no history. The likeliest come first.
      local haves: mut {string} = {}
      if last ~= nil then haves[1] = last end
      for _, have in ipairs(wanted.haves) do
        if have ~= last and #haves < HAVES_MOST then haves[#haves + 1] = have end
      end
      for _, have in ipairs(haves) do
        local page, total = 1, 0
        while page == 1 or (page - 1) * 100 < total do
          local got, why = self:get("compare/" .. have .. "..." .. want .. "?per_page=100&page=" .. tostring(page))
          if got == nil then
            if why.code == 404 and page == 1 then break end
            return nil, why
          end
          joined = true
          local reply = Json.object_of(got) or {}
          total = Json.integer_of(reply["total_commits"]) or 0
          for _, oid in ipairs(self:keep(Json.array_of(reply["commits"]) or {})) do
            if new[oid] == nil and not wanted.has_history(oid) then lacks = lacks + 1 end
            new[oid] = true
          end
          if lacks > GithubCarrier.MOST_COMMITS then return too_many() end
          page = page + 1
        end
        if joined then
          last = have
          break
        end
      end
      if not joined then whole[want] = true end
    end
    return new, whole
  end

  --- Fetches each tree under `oid` that the store lacks, and appends each missing file to `files`. `at` is the
  --- commit's oid and the tree's path in it, with a trailing `/` when non-empty.
  function trees(self, oid: string, commit: string, at: string, wanted: Git.Wanted, seen: mut {string:boolean},
                 files: mut {File}, depth: integer): (true) | (nil, Failure)
    if seen[oid] == true or wanted.has(oid) then return true end
    if depth > 128 then return refuse("a tree is more than 128 lists deep") end
    local got, why = self:get("git/trees/" .. oid .. "?recursive=1")
    if got == nil then return nil, why end
    local entries, cut = entries_of(got)
    if entries == nil then return nil, cut end
    local whole = not cut
    if not whole then
      got, why = self:get("git/trees/" .. oid)
      if got == nil then return nil, why! end
      entries, cut = entries_of(got)
      if entries == nil then return nil, cut end
      if cut then return refuse("tree " .. oid .. " has more entries than GitHub lists") end
    end
    -- The entries of each directory, by its path from here.
    local dirs: mut {string: mut {Entry}} = { [""] = {} }
    local names: mut {string:string} = { [""] = oid }
    for _, e in ipairs(entries) do
      if e.kind == "tree" then
        dirs[e.path] = {}
        names[e.path] = e.oid
      end
    end
    for _, e in ipairs(entries) do
      local dir, leaf = e.path:match("^(.*)/([^/]+)$")
      local into = dirs[dir or ""]
      if into == nil then
        return refuse("tree " .. oid .. " lists " .. e.path .. " and not its directory")
      end
      into[#into + 1] = { path = leaf or e.path, mode = e.mode, kind = e.kind, oid = e.oid, size = e.size }
      if e.kind == "blob" and seen[e.oid] == nil and not wanted.has(e.oid) then
        seen[e.oid] = true
        files[#files + 1] = { oid = e.oid, commit = commit, path = at .. e.path, size = e.size }
      elseif not whole and e.kind == "tree" then
        local ok, trouble = self:trees(e.oid, commit, at .. e.path .. "/", wanted, seen, files, depth + 1)
        if not ok then return nil, trouble end
      end
    end
    for path, list in pairs(dirs) do
      local name = names[path]!
      if seen[name] == nil and not wanted.has(name) and (whole or path == "") then
        local data = tree_bytes(list)
        if name_of("tree", data) ~= name then
          return refuse("what GitHub lists for tree " .. name .. " is not that tree")
        end
        seen[name] = true
        wanted.take("tree", data)
      end
    end
    return true
  end

  --- Returns the bytes of `file` from the public raw-file host, or nil if the content does not match its oid.
  function raw_file(self, file: File): string?
    local path = file.path:gsub("[^/]+", function(part: string): string
      return Url.escape(part)
    end)
    local got, _ = JsonApi.send({
      module = "github", method = "GET", label = file.path, token = "", accept = "*/*",
      url = RAW .. "/" .. self.repo.owner .. "/" .. self.repo.name .. "/" .. file.commit .. "/" .. path,
      timeout_ns = self.opts.timeout_ns, request = self.opts.request, classical = true, max_bytes = REPLY_MOST,
      want = { 200 },
    })
    return if got ~= nil and name_of("blob", got.body) == file.oid then got.body else nil end
  end

  --- Returns the bytes of `file` from the API. Fails if the content does not match its oid.
  function api_file(self, file: File): (string) | (nil, Failure)
    local got, why = self:get("git/blobs/" .. file.oid)
    if got == nil then return nil, why end
    local content = Json.string_of((Json.object_of(got) or {})["content"])
    if content == nil then return refuse("the reply for " .. file.path .. " has no content") end
    local data, dtrouble = Codec.unbase64_lines(content)
    if data == nil then return nil, dtrouble end
    if name_of("blob", data) ~= file.oid then
      return refuse("what GitHub sent for " .. file.path .. " is not blob " .. file.oid)
    end
    return data
  end

  --- Returns the text of `files` from GitHub's GraphQL API in one request, indexed by position in `files`, or nil if
  --- none is returned. Binary files have no entry, and long files are truncated.
  function texts(self, files: {File}): {integer: string}?
    local asked: mut {string} = {}
    for i, file in ipairs(files) do
      asked[i] = ('b%d:object(oid:"%s"){...on Blob{text}}'):format(i, file.oid)
    end
    local body, _ = Json.encode({ query = ('query{repository(owner:"%s",name:"%s"){%s}}'):format(self.repo.owner, self.repo.name,
      table.concat(asked, " ")) })
    if body == nil then return nil end
    local got, _ = JsonApi.send({
      module = "github", method = "POST", label = "/graphql", token = self.token, accept = "application/json", body = body,
      url = self.repo.api .. "/graphql", timeout_ns = self.opts.timeout_ns, request = self.opts.request, classical = true,
      max_bytes = REPLY_MOST, want = { 200 },
    })
    if got == nil then return nil end
    local reply, _ = Json.decode_object(got.body)
    local repository = Json.object_of((Json.object_of((reply or {})["data"]) or {})["repository"])
    if repository == nil then return nil end
    local out: mut {integer: string} = {}
    for i, file in ipairs(files) do
      local text = Json.string_of((Json.object_of(repository["b" .. tostring(i)]) or {})["text"])
      if text ~= nil and name_of("blob", text) == file.oid then out[i] = text end
    end
    return out
  end

  --- Fetches `files` in order from fastest to slowest, falling back for any files that remain. It requests multiple
  --- texts in one request (requires a token), then one file per request from the public file host, and finally one
  --- file per request from the API.
  function all_files(self, files: {File}, wanted: Git.Wanted): (true) | (nil, Failure)
    local done, bytes = 0, 0
    local failed: Failure? = nil
    local progress = self.opts.progress
    local function keep(data: string)
      bytes = bytes + #data
      if bytes > FILES_MOST then
        failed = failed or Failure.new("github: the files to bring hold more than 1 GiB")
        return
      end
      wanted.take("blob", data)
      done = done + 1
      if progress ~= nil then progress(done, #files, "file") end
    end

    local left = files
    -- Measured on 6,000 files: one request per file to the file host is as fast as this for public repositories.
    if self.public ~= true and self.token ~= "" and self.repo.host == "github.com" then
      local missed: mut {File} = {}
      local lists: mut {mut {File}} = {}
      local list: mut {File} = {}
      local size = 0
      for _, file in ipairs(files) do
        if file.size > TEXT_MOST then
          missed[#missed + 1] = file
          continue
        end
        if #list == TEXTS_MOST or size + file.size > TEXTS_BYTES then
          lists[#lists + 1] = list
          list, size = {}, 0
        end
        list[#list + 1] = file
        size = size + file.size
      end
      lists[#lists + 1] = list
      -- A failed batch is retried once. After several consecutive batches fail twice, the remaining batches are
      -- skipped.
      local refused = 0
      local broke = each(#lists, TEXTS_AT_ONCE, function(i: integer): Failure?
        local some = lists[i]!
        local texts: {integer: string}? = nil
        for _ = 1, 2 do
          if texts == nil and #some > 0 and refused < TEXTS_AT_ONCE then
            texts = self:texts(some)
          end
        end
        refused = if texts == nil then refused + 1 else 0 end
        for at, file in ipairs(some) do
          local text = if texts ~= nil then texts[at] else nil end
          if text ~= nil then keep(text) else missed[#missed + 1] = file end
        end
        return failed
      end)
      if broke ~= nil then return nil, broke end
      left = missed
    end
    if self.public == true and self.repo.host == "github.com" then
      -- Runs two passes: a dropped connection fails all in-flight requests, and without a token the API allows few
      -- requests.
      for _, at_once in ipairs({ RAW_AT_ONCE, API_AT_ONCE }) do
        local missed: mut {File} = {}
        -- Consecutive failures: stops requesting remaining files if the host returns none.
        local refused = 0
        local broke = each(#left, at_once, function(i: integer): Failure?
          local file = left[i]!
          local data = if refused < at_once then self:raw_file(file) else nil end
          if data ~= nil then
            refused = 0
            keep(data)
          else
            refused = refused + 1
            missed[#missed + 1] = file
          end
          return failed
        end)
        if broke ~= nil then return nil, broke end
        left = missed
      end
    end
    local broke = each(#left, API_AT_ONCE, function(i: integer): Failure?
      local data, why = self:api_file(left[i]!)
      if data == nil then return why end
      keep(data)
      return failed
    end)
    if broke ~= nil then return nil, broke end
    return true
  end

  function bring(self, wanted: Git.Wanted): (Git.Carried) | (nil, Failure)
    local known, ktrouble = self:about()
    if not known then return nil, ktrouble end
    local files: mut {File} = {}
    local seen: mut {string:boolean} = {}
    local cut: mut {string} = {}
    local uncut: mut {string} = {}
    -- Breadth first, so that each commit is met first at its least depth.
    local queue: mut {string} = {}
    local depth_of: mut {string:integer} = {}
    for _, oid in ipairs(wanted.wants) do
      if depth_of[oid] == nil then
        depth_of[oid] = 1
        queue[#queue + 1] = oid
      end
    end
    local depth = wanted.depth
    -- In a cut history, a walk over the parents alone cannot tell a commit older than the cut, and would bring all the
    -- history from there.
    local cuts_here = depth == nil and next(wanted.cuts) ~= nil
    local new: mut {string:boolean} = {}
    local whole: mut {string:boolean} = {}
    if cuts_here then
      local since, others = self:since(wanted)
      if since == nil then return nil, others end
      new, whole = since, others
    end
    -- The commits to bring and their trees, whose files are asked for once every commit is known: a fetch of too many
    -- ends before it has asked for the first.
    local roots: mut {{commit: string, tree: string}} = {}
    local at = 1
    while at <= #queue do
      local oid = queue[at]!
      at = at + 1
      local level = depth_of[oid]!
      -- With a depth, the store may hold a commit whose parents are wanted now.
      if depth == nil and wanted.has_history(oid) then continue end
      if #roots >= GithubCarrier.MOST_COMMITS then
        return too_many()
      end
      if self.told[oid] == nil and (not cuts_here or whole[oid] == true) and (depth == nil or depth > 1) then
        local ok, why = self:learn(oid)
        if not ok then return nil, why end
      end
      local fields, why = self:commit(oid)
      if fields == nil then return nil, why end
      if not wanted.has(oid) then
        local data = commit_bytes(oid, fields)
        if data == nil then
          return refuse("commit " .. oid .. " cannot be rebuilt from GitHub's API reply")
        end
        wanted.take("commit", data)
      end
      local tree = Json.string_of((Json.object_of(fields["tree"]) or {})["sha"])
      if tree == nil or not is_oid(tree) then
        return refuse("the reply for commit " .. oid .. " names no tree")
      end
      roots[#roots + 1] = { commit = oid, tree = tree }
      local parents = Json.array_of(fields["parents"]) or {}
      if (depth ~= nil and level >= depth) or (cuts_here and new[oid] ~= true and whole[oid] ~= true) then
        if #parents > 0 then cut[#cut + 1] = oid end
      elseif depth ~= nil or wanted.cuts[oid] ~= true then
        if wanted.cuts[oid] == true then uncut[#uncut + 1] = oid end
        for _, value in ipairs(parents) do
          local parent = Json.string_of((Json.object_of(value) or {})["sha"])
          if parent == nil or not is_oid(parent) then
            return refuse("the reply for commit " .. oid .. " names a parent with no sha")
          end
          if whole[oid] == true then whole[parent] = true end
          if depth_of[parent] == nil then
            depth_of[parent] = level + 1
            queue[#queue + 1] = parent
          end
        end
      end
    end
    local done = 0
    local progress = self.opts.progress
    local broke = each(#roots, API_AT_ONCE, function(i: integer): Failure?
      local root = roots[i]!
      local ok, why = self:trees(root.tree, root.commit, "", wanted, seen, files, 1)
      if not ok then return why end
      done = done + 1
      if progress ~= nil then progress(done, #roots, "commit") end
      return nil
    end)
    if broke ~= nil then return nil, broke end
    local came, ftrouble = self:all_files(files, wanted)
    if not came then return nil, ftrouble end
    return { cut = cut, uncut = uncut }
  end

  --- Sends `body` to `path` in the repository. Fails if `oid` is given and the reply names a different object.
  function put(self, method: string, path: string, body: {string: Json.Value}, want: integer, oid?: string):
      (true) | (nil, Failure)
    local text, etrouble = Json.encode(body)
    if text == nil then return nil, etrouble end
    local label = "/repos/" .. self.repo.owner .. "/" .. self.repo.name .. "/" .. path
    local got, why = JsonApi.send({
      module = "github", method = method, url = self.repo.api .. label, label = label, token = self.token,
      accept = "application/vnd.github+json", body = text, timeout_ns = self.opts.timeout_ns,
      request = self.opts.request, classical = true, max_bytes = REPLY_MOST, want = { want },
      refused = Github.refusal,
    })
    if got == nil then
      if why.code == 409 and method == "POST" then
        return nil, Failure.coded(why.message .. "; GitHub's API takes no push to a repository with no commit: " ..
            "add a file to it on github.com first", 409)
      end
      return nil, why
    end
    if oid == nil then return true end
    local object, dtrouble = Json.decode_object(got.body)
    if object == nil then return nil, dtrouble end
    local made = Json.string_of(object["sha"])
    if made ~= oid then
      return refuse("GitHub made " .. tostring(made) .. " of " .. path:gsub("^git/", "") .. " " .. oid ..
          ", so nothing was pushed")
    end
    return true
  end

  --- Creates commit `c` on GitHub.
  function put_commit(self, repo: Git.Repo, oid: string): (true) | (nil, Failure)
    local c, why = repo:commit_info(oid)
    if c == nil then return nil, why end
    local whole, wtrouble = repo:read(oid)
    if whole == nil then return nil, wtrouble end
    for line in (whole.data:match("^(.-)\n\n") or ""):gmatch("[^\n]+") do
      local field = line:match("^(%a%S*) ")
      if field ~= nil and field ~= "tree" and field ~= "parent" and field ~= "author" and field ~= "committer" then
        return refuse("commit " .. oid .. " holds a field GitHub's API does not take (" .. field ..
            (if field == "gpgsig" then ", its signature" else "" end) .. "): push it with git")
      end
    end
    local function who(p: Git.Person): {string: Json.Value}
      local sign, hours, minutes = p.tz:match("^([+-])(%d%d)(%d%d)$")
      local offset = (math.tointeger(tonumber(hours or "0")) or 0) * 3600 + (math.tointeger(tonumber(minutes or "0")) or 0) * 60
      if sign == "-" then offset = -offset end
      local wall = Time.format_rfc3339((p.time + offset) * 1000000000):gsub("Z$", "")
      return { name = p.name, email = p.email,
        date = wall .. (if offset == 0 then "Z" else (sign or "+") .. (hours or "00") .. ":" .. (minutes or "00") end) }
    end
    local parents: mut {Json.Value} = {}
    for _, parent in ipairs(c.parents) do
      parents[#parents + 1] = parent
    end
    return self:put("POST", "git/commits", { message = c.message, tree = c.tree, parents = Json.array(parents),
      author = who(c.author), committer = who(c.committer) }, 201, oid)
  end

  function holds(self, oid: string): (boolean) | (nil, Failure)
    if self.token == "" then return refuse("a push needs a token") end
    local found, why = self:commit(oid)
    if found ~= nil then return true end
    -- GitHub answers 409 for any object of a repository with no commit, and the push then tells of it.
    if why.code == 404 or why.code == 409 then return false end
    return nil, why
  end

  --- Creates tree `oid` on GitHub after creating any missing trees under it from `lacks`, and calls `made` for each.
  function put_tree(self, repo: Git.Repo, oid: string, lacks: mut {string:boolean}, made: function()): (true) | (nil, Failure)
    if lacks[oid] ~= true then return true end
    lacks[oid] = false
    local entries, why = repo:tree(oid)
    if entries == nil then return nil, why end
    local listed: mut {Json.Value} = {}
    for _, e in ipairs(entries) do
      local kind = if e.mode == "40000" or e.mode == "040000" then "tree" elseif e.mode == "160000" then "commit" else "blob" end
      if kind == "tree" then
        local ok, trouble = self:put_tree(repo, e.oid, lacks, made)
        if not ok then return nil, trouble end
      end
      listed[#listed + 1] = { path = e.name, mode = if kind == "tree" then "040000" else e.mode end, type = kind, sha = e.oid }
    end
    local ok, trouble = self:put("POST", "git/trees", { tree = Json.array(listed) }, 201, oid)
    if not ok then return nil, trouble end
    made()
    return true
  end

  function send(self, repo: Git.Repo, oids: {string}, update: Git.Update): (true) | (nil, Failure)
    if self.token == "" then return refuse("a push needs a token") end
    local lacks: mut {string:boolean} = {}
    local roots: mut {string} = {}
    local commits: mut {string} = {}
    local done = 0
    local progress = self.opts.progress
    local function made()
      done = done + 1
      if progress ~= nil then progress(done, #oids, "object") end
    end
    for _, oid in ipairs(oids) do
      local object, why = repo:read(oid)
      if object == nil then return nil, why end
      if object.kind == "blob" then
        local ok, trouble = self:put("POST", "git/blobs", { content = Codec.base64(object.data), encoding = "base64" }, 201, oid)
        if not ok then return nil, trouble end
        made()
      elseif object.kind == "tree" then
        lacks[oid] = true
        roots[#roots + 1] = oid
      elseif object.kind == "commit" then
        commits[#commits + 1] = oid
      end
    end
    for _, oid in ipairs(roots) do
      local ok, why = self:put_tree(repo, oid, lacks, made)
      if not ok then return nil, why end
    end
    -- Create each commit after its parents, as `oids` may list them in reverse order.
    local waiting: mut {string:boolean} = {}
    for _, oid in ipairs(commits) do
      waiting[oid] = true
    end
    while next(waiting) ~= nil do
      local moved = false
      for _, oid in ipairs(commits) do
        if waiting[oid] == true then
          local c, why = repo:commit_info(oid)
          if c == nil then return nil, why end
          local ready = true
          for _, parent in ipairs(c.parents) do
            if waiting[parent] == true then ready = false end
          end
          if ready then
            local ok, trouble = self:put_commit(repo, oid)
            if not ok then return nil, trouble end
            made()
            waiting[oid] = nil
            moved = true
          end
        end
      end
      if not moved then return refuse("the commits to push are each other's parents") end
    end
    if update.old == nil then
      return self:put("POST", "git/refs", { ref = update.ref, sha = update.new }, 201)
    end
    local name = update.ref:gsub("^refs/", ""):gsub("[^/]+", function(part: string): string
      return Url.escape(part)
    end)
    -- Without `force`, GitHub refuses a non-fast-forward update, preserving concurrent pushes.
    return self:put("PATCH", "git/refs/" .. name, { sha = update.new, force = false }, 200)
  end
end

--- Returns a carrier that clones, fetches, or pushes `repo` over GitHub's API using `token` (pass `""` to read a
--- public repository). The token is sent only to the API host.
function GithubCarrier.new(token: string, repo: Github.Repository, opts: GithubCarrier.Options): Git.Carrier
  local carrier: Carrier = { token = token, repo = repo, opts = opts, public = nil, default = nil, told = {} }
  return carrier
end

return GithubCarrier
