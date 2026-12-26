--- The files of a Worker with no program, for `cosmic deploy`.
---
--- Cloudflare takes a list of the files with their hashes, and says which it lacks, in buckets. Each bucket goes up in one
--- request with the token of that upload, the last of which answers with the token that the Worker is then made with. So a site
--- changes in one step, once every file is there. The files `_headers` and `_redirects` are rules, and go with the Worker.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Mime = require("cosmic.mime")
local Shape = require("cosmic.shape")
local api = require("cmd.cosmic.deploy_api")
local bare = require("internal.build.bare")

local record files
  record Listed
    hash: string
    size: integer
  end
  --- A directory of files.
  record Site
    root: string
    manifest: {string: Listed}
    --- A file for each hash.
    at: {string:string}
    --- What the files `_headers` and `_redirects` say; nil where there is none.
    headers?: string
    redirects?: string
    --- The hash of all that.
    content: string
  end
end

--- The most bytes that a file may have there.
local FILE_MOST <const> = 25 * 1024 * 1024

local record Upload
  jwt?: string
  buckets?: {{string}}
end
local record Answer
  result: Upload
end
local ANSWER <const> = Shape.record_of("Answer")

--- The files under `root`, or nil and why they cannot go.
function files.read(root: string): files.Site?, string
  local refused = ""
  local names, unlisted = Fs.walk(root, { skip = function(path: string, name: string, kind: string): boolean
    -- What a site shows by accident is most often one of these: .env, .git.
    local why = if name:sub(1, 1) == "." and name ~= ".well-known" then "a name that begins with a dot does not go there, but .well-known" elseif
      kind ~= "file" and kind ~= "dir" then "it is no file, but a " .. kind else nil end
    if why ~= nil and refused == "" then refused = bare.escape(path) .. ": " .. why end
    return why ~= nil
  end })
  if names == nil then return nil, tostring(unlisted) end
  if refused ~= "" then return nil, refused end
  local manifest: mut {string: files.Listed} = {}
  local at: mut {string:string} = {}
  local all: mut {string} = {}
  local rules: mut {string:string} = {}
  for _, name in ipairs(names) do
    local body, unread = Fs.read(root .. "/" .. name)
    if body == nil then return nil, tostring(unread) end
    if #body > FILE_MOST then
      return nil, bare.escape(name) .. " has " .. tostring(#body) .. " bytes, and a file there has at most " .. tostring(FILE_MOST)
    end
    -- The name's extension too, as a file is kept with its Content-Type.
    local hash = Hash.hex_sha256(Mime.of(name) .. "\n" .. body):sub(1, 32)
    all[#all + 1] = name .. "\0" .. hash
    if name == "_headers" or name == "_redirects" then
      rules[name] = body
    else
      manifest["/" .. name] = { hash = hash, size = #body }
      at[hash] = name
    end
  end
  if next(manifest) == nil then return nil, root .. " has no file" end
  return { root = root, manifest = manifest, at = at, headers = rules["_headers"], redirects = rules["_redirects"],
    content = Hash.hex_sha256(table.concat(all, "\0")) }, ""
end

--- Sends the files of `site` that Cloudflare lacks: the token that says that all are there, or nil and why not.
function files.send(send: api.Send, name: string, site: files.Site): string?, string
  local list, unlisted = Json.encode_any({ manifest = site.manifest })
  if list == nil then return nil, tostring(unlisted) end
  local function answer(request: api.Request): Upload?, string
    local said = api.ask(send, request)
    local body = said.body
    if body == nil then return nil, said.why end
    local read, unread = ANSWER:decode_into(body)
    if read == nil then return nil, "Cloudflare's answer about the files: " .. tostring(unread) end
    return read.result, ""
  end
  local opened, closed = answer({ method = "POST", path = "/workers/scripts/" .. name .. "/assets-upload-session", content_type = "application/json", body = list })
  if opened == nil then return nil, closed end
  local session = opened.jwt
  if session == nil then return nil, "Cloudflare gave no token for the upload" end
  local buckets = opened.buckets or {}
  -- With nothing to send, that token is already the one that says so.
  if #buckets == 0 then return session, "" end
  local complete: string? = nil
  for _, bucket in ipairs(buckets) do
    local parts: mut {api.Part} = {}
    for i, hash in ipairs(bucket) do
      local file = site.at[hash]
      if file == nil then
        return nil, "Cloudflare asks for a file that is not of the site: " .. bare.escape(hash)
      end
      local body, unread = Fs.read(site.root .. "/" .. file)
      if body == nil then return nil, tostring(unread) end
      parts[i] = { name = hash, type = Mime.of(file), body = Codec.base64(body), file = true }
    end
    local body, content_type = api.form(parts)
    local got, why = answer({ method = "POST", path = "/workers/assets/upload?base64=true", token = session, content_type = content_type, body = body })
    if got == nil then return nil, why end
    complete = got.jwt or complete
  end
  if complete == nil then return nil, "Cloudflare did not say that every file is there" end
  return complete, ""
end

return files
