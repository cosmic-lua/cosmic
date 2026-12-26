--- Holds [`js/publish.tl`] to what a browser that keeps a file for a year needs: nothing that is up ever changes.

local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Test = require("cosmic.test")
local publish = require("js.publish")

local VERSION <const> = "20261226-b9f563291"
local FILES <const> = { ["core.js"] = "core", ["cosmic.wasm"] = "wasm", ["qr.d.ts"] = "types" }

--- Publishes `files` as `version` in a bucket that holds `up`, and gives what was put there, in order. `answers` has the status of what does not
--- go well, by method and key, and `seen` changes what its address gives.
local function published(up: mut {string:string}, version: string, files: {string:string}, answers?: {string:integer}, seen?: function(mut Http.Reply)): {string}
  local dir = assert(Fs.mkdtemp("js-"))
  for name, body in pairs(files) do
    assert(Fs.write(dir .. "/" .. name, body))
  end
  local put: mut {string} = {}
  local with: mut {string: {string:string}} = {}
  publish({ version, dir }, {
    ask = function(key: string, body?: string, headers?: {string:string}): Http.Reply
      local bad = (answers or {})[(if body == nil then "GET " else "PUT " end) .. key]
      if bad ~= nil then return { status = bad, body = "", headers = {} } end
      if body == nil then
        return { status = if up[key] == nil then 404 else 200 end, body = up[key] or "", headers = {} }
      end
      up[key], with[key] = body, headers or {}
      put[#put + 1] = key .. " " .. (with[key]!["Cache-Control"] or "") .. " " .. (with[key]!["Content-Type"] or "")
      return { status = 200, body = "", headers = {} }
    end,
    see = function(key: string): Http.Reply
      local had = with[key] or { ["Content-Type"] = "text/javascript; charset=utf-8", ["Cache-Control"] = "public, max-age=31536000, immutable" }
      local reply: mut Http.Reply = { status = 200, body = up[key] or "", headers = { ["content-type"] = had["Content-Type"]!,
        ["cache-control"] = had["Cache-Control"]!, ["access-control-allow-origin"] = "*" } }
      if seen ~= nil then seen(reply) end
      return reply
    end,
  })
  return put
end

local function test_latest_goes_up_last_and_the_rest_for_ever()
  local up: mut {string:string} = {}
  local put = published(up, VERSION, FILES)
  assert(#put == 4 and put[4] == "latest public, max-age=300 text/plain; charset=utf-8" and up["latest"] == VERSION .. "\n")
  assert(put[2] == VERSION .. "/cosmic.wasm public, max-age=31536000, immutable application/wasm", put[2])
end

local function test_a_file_that_is_up_never_changes()
  local up: mut {string:string} = { [VERSION .. "/core.js"] = "core" }
  assert(#published(up, VERSION, FILES) == 3, "a file that is up went up again")
  local other: mut {string:string} = { [VERSION .. "/qr.d.ts"] = "others" }
  Test.raises(function() published(other, VERSION, FILES) end, "is up with other bytes")
  assert(other[VERSION .. "/core.js"] == nil and other["latest"] == nil, "a part of a refused version went up")
end

local function test_latest_names_no_version_that_is_not_whole_or_not_readable()
  for says, answer in pairs({ ["cannot be read: HTTP 403"] = "GET " .. VERSION .. "/core.js", ["did not go up: HTTP 403"] = "PUT " .. VERSION .. "/qr.d.ts" }) do
    local up: mut {string:string} = {}
    Test.raises(function() published(up, VERSION, FILES, { [answer] = 403 }) end, says)
    assert(up["latest"] == nil, answer)
  end
  local changes: {function(mut Http.Reply)} = {
    function(reply: mut Http.Reply) reply.status = 404 end,
    function(reply: mut Http.Reply) reply.body = "other" end,
    function(reply: mut Http.Reply) reply.headers = { ["content-type"] = reply.headers["content-type"]!, ["cache-control"] = reply.headers["cache-control"]! } end,
    function(reply: mut Http.Reply) reply.headers = { ["content-type"] = reply.headers["content-type"]!, ["access-control-allow-origin"] = "*" } end,
    function(reply: mut Http.Reply) reply.headers = { ["cache-control"] = reply.headers["cache-control"]!, ["access-control-allow-origin"] = "*" } end,
  }
  for i, seen in ipairs(changes) do
    local up: mut {string:string} = {}
    Test.raises(function() published(up, VERSION, FILES, nil, seen) end, "is not as a page needs it")
    assert(up["latest"] == nil, "case " .. tostring(i))
  end
end

local function test_a_version_and_a_folder_of_modules_are_asked_for()
  Test.raises(function() published({}, "latest", FILES) end, "usage")
  Test.raises(function() published({}, VERSION, { ["qr.js"] = "" }) end, "has no modules")
end
