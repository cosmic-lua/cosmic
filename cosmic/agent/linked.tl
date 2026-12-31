--- The images of a conversation that is files ([`cosmic.agent.service`], [`cosmic.agent.files`]). Each is a file in the
--- folder `files` of the conversation, and a Markdown image link in a text says where it is: `![a shot](files/shot.png)`.

local Attachment = require("cosmic.agent.attachment")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Url = require("cosmic.url")

local record Linked
end

--- Returns the link to the image `name`.
function Linked.link(name: string): string
  return "![](files/" .. Url.escape(name) .. ")"
end

--- Calls `each` for each image link of `text`, with the name of the file and the offset of the last byte of the link.
local function walk(text: string, each: function(name: string, ends: integer))
  for written, after in text:gmatch("!%[[^%]\n]*%]%(files/([^%s()/]+)%)()") do
    local name, _ = Url.unescape(written)
    -- The name of one file, and no way to another folder.
    if name ~= nil and after is integer and name ~= ".." and name ~= "." and name:find("[/%z]") == nil then
      each(name, after - 1)
    end
  end
end

--- Returns the names of the files that `text` links as images, each once.
function Linked.names(text: string): {string}
  local out: mut {string} = {}
  local known: mut {string: boolean} = {}
  walk(text, function(name: string, _: integer)
    if known[name] == nil then out[#out + 1] = name end
    known[name] = true
  end)
  return out
end

--- Returns `text` as content blocks of the Messages API, with each image right after its link. `read` returns the bytes
--- of a file, or false if there is none: the link is then only text. Returns nil and a Failure if a file is no image.
function Linked.content(text: string, read: function(name: string): (string | false) | (nil, Failure)): ({Json.Value}) | (nil, Failure)
  local out: mut {Json.Value} = {}
  local from = 1
  local trouble: Failure? = nil
  walk(text, function(name: string, ends: integer)
    if trouble ~= nil then return end
    local bytes, unread = read(name)
    if bytes == nil then
      trouble = unread
    elseif bytes ~= false then
      local image, why = Attachment.new(bytes, "image")
      if image == nil then
        trouble = Failure.about(why, "files/" .. name)
        return
      end
      out[#out + 1] = { type = "text", text = text:sub(from, ends) }
      local block = Attachment.block(image)
      out[#out + 1] = block
      from = ends + 1
    end
  end)
  local why = trouble
  if why ~= nil then return nil, why end
  local rest = text:sub(from)
  if #out == 0 or rest:find("%S") ~= nil then out[#out + 1] = { type = "text", text = rest } end
  return out
end

return Linked
