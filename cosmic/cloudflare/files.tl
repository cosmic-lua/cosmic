--- Reads and uploads static files for a file-only Worker.
---
--- Cloudflare takes a list of file hashes and returns the missing ones grouped into buckets. Each bucket uploads in
--- one request using the upload token. The last bucket request returns the token used to create the Worker, so the
--- site switches in one step after every file is uploaded. `_headers` and `_redirects` are rule files and go with the
--- Worker.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Mime = require("cosmic.mime")
local Shape = require("cosmic.shape")
local remote = require("cosmic.cloudflare.remote")

local record files
  record Listed
    hash: string
    size: integer
  end
  --- A directory of files.
  record Site
    root: string
    manifest: {string: Listed}
    --- Maps each file hash to its path.
    at: {string:string}
    --- Contents of `_headers` and `_redirects`, or nil when absent.
    headers?: string
    redirects?: string
    --- Combined hash of all files and rules.
    content: string
  end
end

--- Maximum file size in bytes allowed by Cloudflare.
local FILE_MOST <const> = 25 * 1024 * 1024

local record Upload
  jwt?: string
  buckets?: {{string}}
end
local record Answer
  result: Upload
end
local ANSWER <const> = Shape.record_of("Answer")

--- Reads all files under `root` and returns the site manifest, or nil and an error message.
function files.read(root: string): files.Site?, string
  local refused = ""
  local names, unlisted = Fs.walk(root, { skip = function(path: string, name: string, kind: string): boolean
    -- Block dotfiles (such as .env and .git) so they are not published by accident.
    local why = if name:sub(1, 1) == "." and name ~= ".well-known" then "names starting with a dot are not allowed, except .well-known" elseif
      kind ~= "file" and kind ~= "dir" then "expected a file, not a " .. kind else nil end
    if why ~= nil and refused == "" then refused = path .. ": " .. why end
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
      return nil, name .. " has " .. tostring(#body) .. " bytes; the limit is " .. tostring(FILE_MOST)
    end
    -- Include the MIME type in the hash because Cloudflare stores each file with its Content-Type.
    local hash = Hash.hex_sha256(Mime.of(name) .. "\n" .. body):sub(1, 32)
    all[#all + 1] = name .. "\0" .. hash
    if name == "_headers" or name == "_redirects" then
      rules[name] = body
    else
      manifest["/" .. name] = { hash = hash, size = #body }
      at[hash] = name
    end
  end
  if next(manifest) == nil then return nil, root .. " has no files" end
  return { root = root, manifest = manifest, at = at, headers = rules["_headers"], redirects = rules["_redirects"],
    content = Hash.hex_sha256(table.concat(all, "\0")) }, ""
end

--- Uploads the files in `site` that Cloudflare does not have. Returns the completion token, or nil and an error
--- message.
function files.send(send: remote.Send, name: string, site: files.Site): string?, string
  local list, unlisted = Json.encode_any({ manifest = site.manifest })
  if list == nil then return nil, tostring(unlisted) end
  local function answer(request: remote.Request): Upload?, string
    local said = remote.ask(send, request)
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
  -- With nothing to upload, the session token is already the completion token.
  if #buckets == 0 then return session, "" end
  local complete: string? = nil
  for _, bucket in ipairs(buckets) do
    local parts: mut {remote.Part} = {}
    for i, hash in ipairs(bucket) do
      local file = site.at[hash]
      if file == nil then
        return nil, "Cloudflare requested a file not in the site: " .. hash
      end
      local body, unread = Fs.read(site.root .. "/" .. file)
      if body == nil then return nil, tostring(unread) end
      parts[i] = { name = hash, type = Mime.of(file), body = Codec.base64(body), file = true }
    end
    local body, content_type = remote.form(parts)
    local got, why = answer({ method = "POST", path = "/workers/assets/upload?base64=true", token = session, content_type = content_type, body = body })
    if got == nil then return nil, why end
    complete = got.jwt or complete
  end
  if complete == nil then return nil, "Cloudflare did not confirm all files were uploaded" end
  return complete, ""
end

return files
