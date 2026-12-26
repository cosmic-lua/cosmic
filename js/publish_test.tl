--- Holds [`js/publish.tl`] to what a browser that keeps a file for a year needs: nothing that is up ever changes.

local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Test = require("cosmic.test")
local publish = require("js.publish")

--- Publishes `files` as `version` in a bucket that holds `up`, and gives what was put there, in order.
local function published(up: mut {string:string}, version: string, files: {string:string}): {string}
  local dir = assert(Fs.mkdtemp("js-"))
  for name, body in pairs(files) do
    assert(Fs.write(dir .. "/" .. name, body))
  end
  local put: mut {string} = {}
  publish({ version, dir }, function(key: string, body?: string, headers?: {string:string}): Http.Reply
    local status, had = 200, up[key]
    if body ~= nil then
      up[key] = body
      put[#put + 1] = key .. " " .. ((headers or {})["Cache-Control"] or "")
    elseif had == nil then
      status = 404
    end
    return { status = status, body = had or "", headers = {} }
  end)
  return put
end

local FILES <const> = { ["core.js"] = "core", ["cosmic.wasm"] = "wasm", ["qr.d.ts"] = "types" }

local function test_latest_goes_up_last_and_the_rest_for_ever()
  local up: mut {string:string} = {}
  local put = published(up, "20261226-b9f563291", FILES)
  assert(#put == 4 and put[4] == "latest public, max-age=300" and up["latest"] == "20261226-b9f563291\n")
  assert(put[1] == "20261226-b9f563291/core.js public, max-age=31536000, immutable", put[1])
end

local function test_a_file_that_is_up_never_changes()
  local up: mut {string:string} = { ["20261226-b9f563291/core.js"] = "core" }
  assert(#published(up, "20261226-b9f563291", FILES) == 3, "a file that is up went up again")
  local other: mut {string:string} = { ["20261226-b9f563291/qr.d.ts"] = "others" }
  Test.raises(function() published(other, "20261226-b9f563291", FILES) end, "is up with other bytes")
  assert(other["20261226-b9f563291/core.js"] == nil and other["latest"] == nil, "a part of a refused version went up")
end

local function test_a_version_and_a_folder_of_modules_are_asked_for()
  Test.raises(function() published({}, "latest", FILES) end, "usage")
  Test.raises(function() published({}, "20261226-b9f563291", { ["qr.js"] = "" }) end, "has no modules")
end
