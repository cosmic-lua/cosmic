local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local GithubApiFake = require("ci.github_api_fake")
local Json = require("cosmic.json")
local ZigCopy = require("ci.zig_copy")

local a <const> = string.rep("a", 64)
local b <const> = string.rep("b", 64)
local PIN <const> = "version 0.17.1\nx86_64-linux " .. a .. "\naarch64-macos " .. b .. "\n"

--- A context whose GitHub answers as `answers` says, by method and path
--- below the repository, an upload 201 unless `answers` holds its name, and
--- whose downloads write each URL into its file. `log` gets the requests
--- downloads and uploads, in order.
local function context(tmp: string, log: mut {string}, answers: {string:GithubApi.Reply}): ZigCopy.Context
  local fake = GithubApiFake.new(function(method: string, path: string, body: string): GithubApi.Reply?
    local line = method .. " " .. path .. (if method == "PATCH" then " " .. body else "" end)
    log[#log + 1] = line
    if method == "POST" then
      local asked = assert(Json.decode_object(body))
      assert(asked["tag_name"] == "zig-0.17.1" and asked["draft"] == true and asked["prerelease"] == true, body)
    end
    return answers[method .. " " .. path]
  end, "repos/o/r")
  local client: GithubApi.Client = {
    base = fake.client.base, fetch = fake.client.fetch,
    upload_origin = "https://uploads.test:443", upload_path = "",
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local name = request.url:match("^https://uploads%.test/repos/o/r/releases/7/assets%?name=(.*)$")
      if name == nil then return fake.client.send(request) end
      local line = "upload " .. name .. " " .. (request.body or "")
      log[#log + 1] = line
      return answers["upload " .. name] or GithubApiFake.reply("{}", 201), ""
    end,
  }
  return { client = client, repository = "o/r", pin = PIN, temp = tmp,
    download = function(url: string, path: string, sha256: string): string
      local line = "download " .. url .. " " .. sha256:sub(1, 1)
      log[#log + 1] = line
      assert(Fs.write(path, "bytes of " .. sha256:sub(1, 1)))
      return ""
    end }
end

--- GitHub's answer for release 7, with `assets` as its JSON list.
local function release(assets: string, status?: integer): GithubApi.Reply
  return GithubApiFake.reply('{"id":7,"upload_url":"https://uploads.test/repos/o/r/releases/7/assets{?name,label}",' ..
      '"assets":[' .. assets .. "]}", status)
end

local MADE <const> = release("", 201)
local LINUX <const> = '{"name":"zig-x86_64-linux-0.17.1.tar.xz","digest":"sha256:' .. a .. '"}'
local WHOLE <const> = release(LINUX .. ',{"name":"zig-aarch64-macos-0.17.1.tar.xz","digest":"sha256:' .. b .. '"}')

--- A release is made a draft, given every tarball, and only then published.
local function test_the_copy_is_published_once_it_holds_every_tarball(tmp: string)
  local log: mut {string} = {}
  local said = ZigCopy.publish(context(tmp, log,
    { ["POST /releases"] = MADE, ["GET /releases/7"] = WHOLE, ["PATCH /releases/7"] = GithubApiFake.reply("{}") }))
  assert(said == "zig-0.17.1 is published, with 2 tarballs", said)
  assert(table.concat(log, "\n") == table.concat({
    "GET /releases/tags/zig-0.17.1",
    "download https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz a",
    "download https://ziglang.org/download/0.17.1/zig-aarch64-macos-0.17.1.tar.xz b",
    "POST /releases",
    "upload zig-x86_64-linux-0.17.1.tar.xz bytes of a",
    "upload zig-aarch64-macos-0.17.1.tar.xz bytes of b",
    "GET /releases/7",
    'PATCH /releases/7 {"draft":false}',
  }, "\n"), table.concat(log, "\n"))
end

local function test_a_published_copy_is_left_alone(tmp: string)
  local log: mut {string} = {}
  local said = ZigCopy.publish(context(tmp, log, { ["GET /releases/tags/zig-0.17.1"] = WHOLE }))
  assert(said == "zig-0.17.1 is published already", said)
  assert(#log == 1, table.concat(log, "\n"))
end

--- A published copy that lacks a tarball the pin names, or holds other bytes, fails: it cannot be mended.
local function test_a_published_copy_that_is_not_the_pins_fails(tmp: string)
  for assets, want in pairs({ [LINUX] = "holds nothing as zig-aarch64-macos-0.17.1.tar.xz",
      [(LINUX:gsub("a+\"}$", 'c"}'))] = "holds sha256:c as zig-x86_64-linux-0.17.1.tar.xz",
      ['{"name":"zig-x86_64-linux-0.17.1.tar.xz","digest":null}'] = "holds no digest as zig-x86_64-linux" }) do
    local log: mut {string} = {}
    local ok, why = pcall(ZigCopy.publish, context(tmp, log, { ["GET /releases/tags/zig-0.17.1"] = release(assets) }))
    assert(not ok and tostring(why):find(want, 1, true) ~= nil, tostring(why))
    assert(#log == 1, table.concat(log, "\n"))
  end
end

--- An answer that is neither the release nor its absence makes nothing.
local function test_an_unclear_answer_makes_nothing(tmp: string)
  local log: mut {string} = {}
  local ok, why = pcall(ZigCopy.publish,
    context(tmp, log, { ["GET /releases/tags/zig-0.17.1"] = GithubApiFake.reply('{"message":"down"}', 502) }))
  assert(not ok and tostring(why):find("HTTP 502: down", 1, true) ~= nil, tostring(why))
  assert(#log == 1, table.concat(log, "\n"))
end

--- A tarball that is not the pin's makes no release.
local function test_a_failed_download_makes_no_release(tmp: string)
  local log: mut {string} = {}
  local base = context(tmp, log, { ["POST /releases"] = MADE })
  local ok, why = pcall(ZigCopy.publish, { client = base.client, repository = base.repository, pin = base.pin,
    temp = base.temp, download = function(_url: string, _path: string, _sha256: string): string
      return "sha256 mismatch"
    end })
  assert(not ok and tostring(why):find("x86_64-linux-0.17.1.tar.xz: sha256 mismatch", 1, true) ~= nil, tostring(why))
  assert(#log == 1, table.concat(log, "\n"))
end

--- A refused upload deletes the draft, and fails with the refusal, and with the deletion's where that is refused too.
local function test_a_failed_upload_deletes_the_draft(tmp: string)
  local log: mut {string} = {}
  local ok, why = pcall(ZigCopy.publish, context(tmp, log, { ["POST /releases"] = MADE,
    ["upload zig-aarch64-macos-0.17.1.tar.xz"] = GithubApiFake.reply('{"message":"no room"}', 500) }))
  assert(not ok and tostring(why):find("HTTP 500: no room", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("; the draft is left: DELETE repos/o/r/releases/7: HTTP 404", 1, true) ~= nil, tostring(why))
  assert(log[#log] == "DELETE /releases/7", table.concat(log, "\n"))
  ok, why = pcall(ZigCopy.publish, context(tmp, log, { ["POST /releases"] = MADE, ["GET /releases/7"] = release(LINUX),
    ["DELETE /releases/7"] = GithubApiFake.reply("", 204) }))
  assert(not ok and tostring(why):find("holds nothing as zig-aarch64-macos", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("draft is left", 1, true) == nil and log[#log] == "DELETE /releases/7", tostring(why))
end

--- A refused publication fails, and deletes nothing: the release may be published all the same.
local function test_a_failed_publication_deletes_nothing(tmp: string)
  local log: mut {string} = {}
  local ok, why = pcall(ZigCopy.publish, context(tmp, log, { ["POST /releases"] = MADE, ["GET /releases/7"] = WHOLE,
    ["PATCH /releases/7"] = GithubApiFake.reply('{"message":"late"}', 504) }))
  assert(not ok and tostring(why):find("HTTP 504: late", 1, true) ~= nil, tostring(why))
  assert(log[#log] == 'PATCH /releases/7 {"draft":false}', table.concat(log, "\n"))
end

--- bin/zig.pin in another shape is refused.
local function test_a_pin_of_another_shape_is_refused()
  for text, want in pairs({ [""] = "names no tarball", ["version 0.17.1\n"] = "names no tarball",
      ["x86_64-linux " .. a .. "\n"] = "does not start with", ["version ../1\n"] = "does not start with",
      ["version 0.17.1\nx86_64-linux abc\n"] = "a line is not" }) do
    local ok, why = pcall(ZigCopy.read_pin, text)
    assert(not ok and tostring(why):find(want, 1, true) ~= nil, tostring(why))
  end
end
