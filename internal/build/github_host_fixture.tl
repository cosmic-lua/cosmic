--- Stand-in for GitHub's REST API backed by one repository on disk. It serves refs, commits, trees and files, accepts
--- the objects and refs a push makes, and opens pull requests, matching GitHub's API, omitting time zones from commit
--- timestamps. No network. Test support.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local Github = require("cosmic.github")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local Time = require("cosmic.time")
local Url = require("cosmic.url")

--- A reply from the stand-in.
local record Reply
  --- Its status.
  status: integer
  --- Its body.
  body: string
end

--- The maximum number of commits a page of `commits` returns.
local PAGE <const> = 100

local function json(status: integer, value: Json.Value): Reply
  return { status = status, body = assert(Json.encode(value)) }
end

local function said(status: integer, message: string): Reply
  return json(status, { message = message })
end

local class Host
  --- The repository's directory, which holds its `.git`.
  root: string
  --- `owner/name`.
  name: string
  token: string
  mut private: boolean
  --- Each request, as `GET /repos/...`.
  mut asked: mut {string}
  --- The pull requests opened, each request's body.
  mut pulls: mut {{string: Json.Value}}
  --- Converts commit timestamps it receives to UTC, like a host that does not keep time zones.
  mut forgets_zones: boolean
  --- Lists trees one directory at a time only.
  mut cuts_trees: boolean
  --- Bytes returned for the next requested file or blob instead of its own.
  mut wrong_file?: string

  function repo(self): Git.Repo
    return assert(Git.open(self.root))
  end

  function branches(self): {string:string}
    local out: mut {string:string} = {}
    local at = self.root .. "/.git/refs/heads"
    for _, name in ipairs(assert(Fs.list(at))) do
      out["refs/heads/" .. name] = assert(Fs.read(at .. "/" .. name)):gsub("%s+$", "")
    end
    return out
  end

  --- Returns the commit `oid` formatted as the API returns it.
  function told(self, oid: string): {string: Json.Value}
    local data = assert(self:repo():read(oid)).data
    local c = assert(self:repo():commit_info(oid))
    local function who(p: Git.Person): Json.Value
      return { name = p.name, email = p.email, date = Time.format_rfc3339(p.time * 1000000000) }
    end
    local parents: mut {Json.Value} = {}
    for _, parent in ipairs(c.parents) do
      parents[#parents + 1] = { sha = parent }
    end
    local verification: mut {string: Json.Value} = { verified = false, payload = Json.null, signature = Json.null }
    local head, message = data:match("^(.-)\n(\n.*)$")
    local signed: mut {string} = {}
    local signature: mut {string} = {}
    local signs = false
    for line in assert(head):gmatch("[^\n]+") do
      signs = line:sub(1, 7) == "gpgsig " or (signs and line:sub(1, 1) == " ")
      if signs then
        signature[#signature + 1] = line:gsub("^gpgsig ", ""):gsub("^ ", "")
      else
        signed[#signed + 1] = line
      end
    end
    if #signature > 0 then
      verification = { verified = true, payload = table.concat(signed, "\n") .. "\n" .. message!,
        signature = table.concat(signature, "\n") }
    end
    return { sha = oid, author = who(c.author), committer = who(c.committer), message = c.message:gsub("\n$", ""),
      tree = { sha = c.tree }, parents = Json.array(parents), verification = verification }
  end

  function tree(self, oid: string, deep: boolean): Json.Value
    local out: mut {Json.Value} = {}
    local function list(tree: string, at: string)
      for _, e in ipairs(assert(self:repo():tree(tree))) do
        local kind = if e.mode == "40000" then "tree" elseif e.mode == "160000" then "commit" else "blob" end
        out[#out + 1] = { path = at .. e.name, mode = if kind == "tree" then "040000" else e.mode end, type = kind, sha = e.oid }
        if deep and kind == "tree" and not self.cuts_trees then list(e.oid, at .. e.name .. "/") end
      end
    end
    list(oid, "")
    return { sha = oid, tree = Json.array(out), truncated = deep and self.cuts_trees }
  end

  --- Returns the bytes of file `oid`, or `wrong_file` once if set.
  function file(self, oid: string): string
    local wrong = self.wrong_file
    self.wrong_file = nil
    return wrong or assert(self:repo():read(oid)).data
  end

  function make(self, path: string, body: {string: Json.Value}): Reply
    if path == "git/blobs" then
      local data = Codec.unbase64(assert(Json.string_of(body["content"])))!
      return json(201, { sha = GitFixture.loose(self.root, "blob", data) })
    elseif path == "git/trees" then
      local parts: mut {string} = {}
      for _, value in ipairs(assert(Json.array_of(body["tree"]))) do
        local e = assert(Json.object_of(value))
        local oid = assert(Json.string_of(e["sha"]))
        if not self:repo():has(oid) then
          return said(422, "tree.sha " .. oid .. " is not a valid object")
        end
        parts[#parts + 1] = assert(Json.string_of(e["mode"])):gsub("^0", "") .. " " .. assert(Json.string_of(e["path"])) ..
          "\0" .. Codec.unhex(oid)!
      end
      return json(201, { sha = GitFixture.loose(self.root, "tree", table.concat(parts)) })
    elseif path == "git/commits" then
      local lines = "tree " .. assert(Json.string_of(body["tree"])) .. "\n"
      for _, parent in ipairs(assert(Json.array_of(body["parents"]))) do
        local oid = assert(Json.string_of(parent))
        if not self:repo():has(oid) then return said(422, "Parent does not exist: " .. oid) end
        lines = lines .. "parent " .. oid .. "\n"
      end
      for _, role in ipairs({ "author", "committer" }) do
        local p = assert(Json.object_of(body[role]))
        local date = assert(Json.string_of(p["date"]))
        local zone = if self.forgets_zones or date:sub(-1) == "Z" then "+0000" else date:sub(-6):gsub(":", "") end
        lines = lines .. role .. " " .. assert(Json.string_of(p["name"])) .. " <" .. assert(Json.string_of(p["email"])) ..
          "> " .. tostring(assert(Time.parse_rfc3339(date)) // 1000000000) .. " " .. zone .. "\n"
      end
      return json(201, { sha = GitFixture.loose(self.root, "commit", lines .. "\n" .. assert(Json.string_of(body["message"]))) })
    elseif path == "git/refs" then
      local ref = assert(Json.string_of(body["ref"]))
      if self:branches()[ref] ~= nil then return said(422, "Reference already exists") end
      assert(Fs.write(self.root .. "/.git/" .. ref, assert(Json.string_of(body["sha"])) .. "\n"))
      return json(201, { ref = ref })
    elseif path == "pulls" then
      self.pulls[#self.pulls + 1] = body
      local number = #self.pulls
      return json(201, { number = number, html_url = "https://github.com/" .. self.name .. "/pull/" .. tostring(number) })
    end
    return said(404, "Not Found")
  end

  function told_of(self, path: string): Reply
    if path == "" then return json(200, { default_branch = "main", private = self.private }) end
    if path:find("^git/matching%-refs/heads") ~= nil then
      local refs: mut {Json.Value} = {}
      for name, oid in pairs(self:branches()) do
        refs[#refs + 1] = { ref = name, object = { sha = oid } }
      end
      if #refs == 0 then return said(409, "Git Repository is empty.") end
      return json(200, Json.array(refs))
    end
    local base, tip, page = path:match("^compare/(%x+)%.%.%.(%x+)%?per_page=100&page=(%d+)$")
    if base ~= nil then
      if not self:repo():has(base) or not self:repo():has(tip!) then
        return said(404, "Not Found")
      end
      if self:repo():merge_base(base, tip!) == false then return said(404, "No common ancestor") end
      local since = assert(self:repo():log({ from = tip!, without = { base } }))
      local some: mut {Json.Value} = {}
      -- The oldest come first.
      local last = #since - (math.tointeger(tonumber(page!))! - 1) * PAGE
      for i = last, math.max(1, last - PAGE + 1), -1 do
        local all = self:told(since[i]!.oid)
        some[#some + 1] = { sha = since[i]!.oid, commit = all, parents = all["parents"]! }
      end
      return json(200, { total_commits = #since, commits = Json.array(some) })
    end
    local from = path:match("^commits%?per_page=100&sha=(%x+)$")
    local oid = from or path:match("^git/%a+/(%x+)")
    if oid == nil or not self:repo():has(oid) then return said(404, "Not Found") end
    if from ~= nil then
      local list: mut {Json.Value} = {}
      for _, c in ipairs(assert(self:repo():log({ from = from, limit = PAGE }))) do
        local all = self:told(c.oid)
        list[#list + 1] = { sha = c.oid, commit = all, parents = all["parents"]! }
      end
      return json(200, Json.array(list))
    end
    if path:find("^git/commits/") ~= nil then return json(200, self:told(oid)) end
    if path:find("^git/trees/") ~= nil then
      return json(200, self:tree(oid, path:find("?recursive=1", 1, true) ~= nil))
    end
    return json(200, { content = Codec.base64(self:file(oid)), encoding = "base64" })
  end

  --- Returns the reply GitHub sends for `method` on `url` with `authorization` and JSON `body`.
  function answer(self, method: string, url: string, authorization: string?, body: string?): Reply
    local parts = assert(Url.parse(url))
    self.asked[#self.asked + 1] = method .. " " .. parts.host .. parts.path
    local known = authorization == "Bearer " .. self.token
    if parts.host == "raw.githubusercontent.com" then
      assert(authorization == nil, "a token goes to the API alone")
      local commit, path = parts.path:match("^/" .. self.name .. "/(%x+)/(.*)$")
      if self.private or commit == nil then return said(404, "404: Not Found") end
      local e = assert(self:repo():files(commit))[assert(Url.unescape(path!))]
      if e == nil then return said(404, "404: Not Found") end
      return { status = 200, body = self:file(e.oid) }
    end
    if authorization ~= nil and not known then return said(401, "Bad credentials") end
    if parts.path == "/graphql" then
      if not known then return said(401, "This endpoint requires you to be authenticated.") end
      local query = assert(Json.string_of(assert(Json.decode_object(body or ""))["query"]))
      local owner, name = query:match('^query{repository%(owner:"([^"]*)",name:"([^"]*)"%){.*}}$')
      assert(self.name == tostring(owner) .. "/" .. tostring(name), query)
      local out: mut {string: Json.Value} = {}
      for alias, oid in query:gmatch('(b%d+):object%(oid:"(%x+)"%){%.%.%.on Blob{text}}') do
        -- Keeps `wrong_file` set for the single-file request that follows.
        local text = self.wrong_file or assert(self:repo():read(oid)).data
        out[alias] = { text = if text:find("\0", 1, true) == nil then text else Json.null end }
      end
      return json(200, { data = { repository = out } })
    end
    local base = "/repos/" .. self.name
    local path = parts.path .. (if parts.query ~= nil then "?" .. parts.query! else "" end)
    if path:sub(1, #base) ~= base or (self.private and not known) then
      return said(404, "Not Found")
    end
    path = path:sub(#base + 2)
    if method == "GET" then return self:told_of(path) end
    if not known then return said(403, "Resource not accessible by personal access token") end
    if next(self:branches()) == nil then return said(409, "Git Repository is empty.") end
    local given = assert(Json.decode_object(body or "{}"))
    if method == "POST" then return self:make(path, given) end
    local ref = "refs/" .. (path:match("^git/refs/(.*)$") or "")
    local old, new = self:branches()[ref], assert(Json.string_of(given["sha"]))
    if method ~= "PATCH" or old == nil then return said(422, "Reference does not exist") end
    if Json.boolean_of(given["force"]) ~= true and self:repo():merge_base(old, new) ~= old then
      return said(422, "Update is not a fast forward")
    end
    assert(Fs.write(self.root .. "/.git/" .. ref, new .. "\n"))
    return json(200, { ref = ref })
  end

  function options(self): Github.Options
    return { timeout_ns = Clock.seconds(30), request = function(method: string, url: string, how: Http.RequestOptions):
        (Http.Reply) | (nil, Failure)
      local body = how.body
      local got = self:answer(method, url, (how.headers or {})["Authorization"], if body is string then body else nil end)
      return { status = got.status, body = got.body, headers = {} }
    end }
  end
end

local record github_host_fixture
  --- A stand-in.
  type Host = Host
end

--- Returns a stand-in serving the repository at `root` as `name` (`owner/name`) with `token`.
function github_host_fixture.host(root: string, name: string, token: string, private: boolean): Host
  return { root = root, name = name, token = token, private = private, asked = {}, pulls = {}, forgets_zones = false,
    cuts_trees = false, wrong_file = nil }
end

return github_host_fixture
