--- A GitHub repository's objects and refs over its REST API, for
--- [`cosmic.git`] to clone, fetch and push where git's own protocol is out
--- of reach. A browser is such a place: api.github.com answers a page of
--- any site, and github.com's git endpoints answer none.
---
---     local repo = assert(Github.repository("https://github.com/owner/name"))
---     local carrier = GithubCarrier.new(token, repo, { timeout_ns = Clock.seconds(30) })
---     local clone = assert(Git.clone(repo.url, "name",
---       { carrier = carrier, depth = 1, timeout_ns = Clock.seconds(30) }))
---
--- What comes is what git would bring: the API tells a commit and a tree
--- field by field, their bytes are made again here, and each is refused
--- unless its hash is the one asked for. A file's bytes come from
--- raw.githubusercontent.com where the repository is public, which
--- counts against no limit of the API. The texts of a private one come
--- from the GraphQL API, many in one request. What neither gives, or
--- gives wrong, comes from the REST API, a file in each request.
---
--- A push makes the same objects on GitHub, holds each to the same hash,
--- and moves the branch last and only forward, so a push that stops half
--- way changes no branch.
---
--- It has limits git does not. GitHub answers 60 requests an hour without
--- a token, and a clone takes four and one for each commit past the first.
--- One fetch brings at most [`GithubCarrier.MOST_COMMITS`] commits and 1 GiB of files. Tags are not told, and
--- a branch is not made to go back or removed. A commit with an `encoding` or a
--- `mergetag` cannot be made again from what the API tells, nor a tree with a
--- name that is not UTF-8: a fetch that needs one is refused. So is a push of
--- a signed commit, and one to a repository with no commit.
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

  --- What [`GithubCarrier.new`] takes.
  record Options
    --- How long each request may take.
    timeout_ns: integer
    --- Sends a request to the API or for a file: [`Http.request`] when nil. A test hands its own.
    request?: Github.Request
    --- Told how many files have come, and of how many, as each comes.
    progress?: function(done: integer, of: integer)
  end
end

GithubCarrier.MOST_COMMITS = 250

local refuse <const> = Failure.refuser("github")

--- The most bytes of one API reply: a blob of 100 MB, GitHub's largest, in base64.
local REPLY_MOST <const> = 150 * 1024 * 1024
--- The most bytes of files one fetch brings, as over git's own protocol.
local FILES_MOST <const> = 1 << 30
--- The longest commit message to try with two zones that differ, some 7000 hashes of it.
local MESSAGE_MOST <const> = 64 * 1024
--- How many files are asked for at once: of the host of public files, and of the API, which slows who asks for many.
local RAW_AT_ONCE <const>, API_AT_ONCE <const> = 64, 16
--- How many files one request for texts names, how long one of them and all of them are at most, and how many such requests go at once.
local TEXTS_MOST <const>, TEXT_MOST <const>, TEXTS_BYTES <const>, TEXTS_AT_ONCE <const> = 100, 256 * 1024, 1024 * 1024, 8
--- The most branches read, 100 to a page.
local REF_PAGES <const> = 50
--- Where the files of public repositories are.
local RAW <const> = "https://raw.githubusercontent.com"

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

--- The bytes of the commit `oid`, of which GitHub told `fields`: those
--- that hash to it. A signed commit's are the text that was signed, with
--- the signature put back. Of any other the API leaves out the zone of each
--- time and whether the message ends in a newline, so each is tried.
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

--- One entry of a tree as the API lists it.
local record Entry
  --- Its path from the top of the tree asked for.
  path: string
  --- `100644`, `040000` for a tree.
  mode: string
  kind: string
  oid: string
  --- How long a file is.
  size: integer
end

--- A file to bring, and one commit and path it is at.
local record File
  oid: string
  commit: string
  path: string
  size: integer
end

--- The bytes of the tree whose entries are `entries`, `path` their name alone.
local function tree_bytes(entries: {Entry}): string
  local sorted: mut {Entry} = { table.unpack(entries) }
  local function key(e: Entry): string
    return if e.kind == "tree" then e.path .. "/" else e.path end
  end
  table.sort(sorted, function(a: Entry, b: Entry): boolean return key(a) < key(b) end)
  local parts: mut {string} = {}
  for _, e in ipairs(sorted) do
    -- [`entries_of`] took 40 hex digits alone.
    local part = e.mode:gsub("^0+", "") .. " " .. e.path .. "\0" .. Codec.unhex(e.oid)!
    parts[#parts + 1] = part
  end
  return table.concat(parts)
end

--- The entries a trees reply lists, and whether GitHub cut the list short.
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
  --- Whether the repository is public, once [`about`] asked.
  mut public?: boolean
  mut default?: string
  --- What GitHub told of a commit, by its oid.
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
      return nil, Failure.coded(why.message .. "; GitHub answers 60 requests an hour without a token, and 5000 with one", why.code!)
    end
    return nil, why
  end

  --- Asks for the repository itself, once.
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
        -- GitHub's words for a repository with no commit.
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
      -- A page that tells nothing new is a host that does not page.
      if #listed < 100 or before == 0 then break end
    end
    local default = self.default
    return { refs = refs, head = if default ~= nil then "refs/heads/" .. default else nil end }
  end

  --- What GitHub tells of the commit `oid`.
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

  --- Learns up to 100 commits, `oid` and its ancestors, with one request.
  function learn(self, oid: string): (true) | (nil, Failure)
    local got, why = self:get("commits?per_page=100&sha=" .. oid)
    if got == nil then return nil, why end
    for _, value in ipairs(Json.array_of(got) or {}) do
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
      end
    end
    return true
  end

  --- Hands on each tree under the tree `oid` the store lacks, and
  --- each file it lacks to `files`. `at` is the commit's oid and the path
  --- of the tree in it, with a `/` at its end where there is one.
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

  --- The bytes of `file` from the host of public files, or nil where they are not what its oid names.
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

  --- The bytes of `file` from the API: refused unless they are what its oid names.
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

  --- What GitHub's GraphQL API tells of the texts of `files`, by their place in the list, in one request; nil where it tells none.
  --- A binary file has none there, and a long one is cut.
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

  --- Brings `files`, by the way that brings most at once and then what it left by the next: many texts in one
  --- request, which takes a token; one file in each of the host of public files; and one in each of the API.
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
      if progress ~= nil then progress(done, #files) end
    end
    --- Does `work` for each number up to `count`, `at_once` of them at a time, until one fails.
    local function each(count: integer, at_once: integer, work: function(i: integer))
      local next_one = 1
      Poll.within(function()
        local tasks: mut {Poll.Task} = {}
        for _ = 1, math.min(at_once, count) do
          local task = Poll.spawn(function()
            while failed == nil and next_one <= count do
              local i = next_one
              next_one = next_one + 1
              work(i)
            end
          end)
          tasks[#tasks + 1] = task
        end
        for _, task in ipairs(tasks) do
          local ended, why = task:join()
          if not ended then failed = failed or why end
        end
      end)
    end

    local left = files
    -- Measured on 6,000 files: one in each request of the file host is as fast as this for public ones.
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
      -- One that fails is asked once more, and after some in a row that failed twice the others are not asked.
      local refused = 0
      each(#lists, TEXTS_AT_ONCE, function(i: integer)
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
      end)
      left = missed
    end
    if self.public == true and self.repo.host == "github.com" then
      -- Twice, as a connection that breaks takes with it all that were asked for, and without a token the API answers few.
      for _, at_once in ipairs({ RAW_AT_ONCE, API_AT_ONCE }) do
        local missed: mut {File} = {}
        -- How many it did not give, one after the other: a host that gives none is not asked for all.
        local refused = 0
        each(#left, at_once, function(i: integer)
          local file = left[i]!
          local data = if refused < at_once then self:raw_file(file) else nil end
          if data ~= nil then
            refused = 0
            keep(data)
          else
            refused = refused + 1
            missed[#missed + 1] = file
          end
        end)
        left = missed
      end
    end
    each(#left, API_AT_ONCE, function(i: integer)
      local data, why = self:api_file(left[i]!)
      if data == nil then failed = failed or why else keep(data) end
    end)
    local why = failed
    if why ~= nil then return nil, why end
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
    local brought = 0
    local at = 1
    while at <= #queue do
      local oid = queue[at]!
      at = at + 1
      local level = depth_of[oid]!
      -- With a depth, the store may hold a commit whose parents are wanted now.
      if depth == nil and wanted.has_history(oid) then continue end
      brought = brought + 1
      if brought > GithubCarrier.MOST_COMMITS then
        return refuse("more than " .. tostring(GithubCarrier.MOST_COMMITS) ..
            " commits to bring, which GitHub's API is too slow for; ask for the newest alone with a depth (`--depth`)")
      end
      if self.told[oid] == nil and (depth == nil or depth > 1) then
        local ok, why = self:learn(oid)
        if not ok then return nil, why end
      end
      local fields, why = self:commit(oid)
      if fields == nil then return nil, why end
      if not wanted.has(oid) then
        local data = commit_bytes(oid, fields)
        if data == nil then
          return refuse("commit " .. oid .. " cannot be made again from what GitHub's API tells of it")
        end
        wanted.take("commit", data)
      end
      local tree = Json.string_of((Json.object_of(fields["tree"]) or {})["sha"])
      if tree == nil or not is_oid(tree) then
        return refuse("the reply for commit " .. oid .. " names no tree")
      end
      local ok, ttrouble = self:trees(tree, oid, "", wanted, seen, files, 1)
      if not ok then return nil, ttrouble end
      local parents = Json.array_of(fields["parents"]) or {}
      if depth ~= nil and level >= depth then
        if #parents > 0 then cut[#cut + 1] = oid end
      elseif depth ~= nil or wanted.cuts[oid] ~= true then
        if wanted.cuts[oid] == true then uncut[#uncut + 1] = oid end
        for _, value in ipairs(parents) do
          local parent = Json.string_of((Json.object_of(value) or {})["sha"])
          if parent == nil or not is_oid(parent) then
            return refuse("the reply for commit " .. oid .. " names a parent with no sha")
          end
          if depth_of[parent] == nil then
            depth_of[parent] = level + 1
            queue[#queue + 1] = parent
          end
        end
      end
    end
    local came, ftrouble = self:all_files(files, wanted)
    if not came then return nil, ftrouble end
    return { cut = cut, uncut = uncut }
  end

  --- Sends `body` to `path` of the repository, and refuses an answer that
  --- names another object than `oid`, where given.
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

  --- Makes the commit `c` on GitHub.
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

  --- Makes the tree `oid` on GitHub, after those of `lacks` beneath it.
  function put_tree(self, repo: Git.Repo, oid: string, lacks: mut {string:boolean}): (true) | (nil, Failure)
    if lacks[oid] ~= true then return true end
    lacks[oid] = false
    local entries, why = repo:tree(oid)
    if entries == nil then return nil, why end
    local listed: mut {Json.Value} = {}
    for _, e in ipairs(entries) do
      local kind = if e.mode == "40000" or e.mode == "040000" then "tree" elseif e.mode == "160000" then "commit" else "blob" end
      if kind == "tree" then
        local ok, trouble = self:put_tree(repo, e.oid, lacks)
        if not ok then return nil, trouble end
      end
      listed[#listed + 1] = { path = e.name, mode = if kind == "tree" then "040000" else e.mode end, type = kind, sha = e.oid }
    end
    return self:put("POST", "git/trees", { tree = Json.array(listed) }, 201, oid)
  end

  function send(self, repo: Git.Repo, oids: {string}, update: Git.Update): (true) | (nil, Failure)
    if self.token == "" then return refuse("a push needs a token") end
    local lacks: mut {string:boolean} = {}
    local roots: mut {string} = {}
    local commits: mut {string} = {}
    for _, oid in ipairs(oids) do
      local object, why = repo:read(oid)
      if object == nil then return nil, why end
      if object.kind == "blob" then
        local ok, trouble = self:put("POST", "git/blobs", { content = Codec.base64(object.data), encoding = "base64" }, 201, oid)
        if not ok then return nil, trouble end
      elseif object.kind == "tree" then
        lacks[oid] = true
        roots[#roots + 1] = oid
      elseif object.kind == "commit" then
        commits[#commits + 1] = oid
      end
    end
    for _, oid in ipairs(roots) do
      local ok, why = self:put_tree(repo, oid, lacks)
      if not ok then return nil, why end
    end
    -- A commit after its parents: `oids` may hold them the other way round.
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
    -- Without `force` GitHub refuses a move that is not forward, so what another pushed meanwhile stays.
    return self:put("PATCH", "git/refs/" .. name, { sha = update.new, force = false }, 200)
  end
end

--- What carries a clone, a fetch or a push of `repo` over GitHub's API,
--- with `token`: `""` for a public repository to read. The token goes to
--- the API's host alone.
function GithubCarrier.new(token: string, repo: Github.Repository, opts: GithubCarrier.Options): Git.Carrier
  local carrier: Carrier = { token = token, repo = repo, opts = opts, public = nil, default = nil, told = {} }
  return carrier
end

return GithubCarrier
