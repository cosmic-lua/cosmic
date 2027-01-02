--- The lines of the file `log` of a conversation ([`cosmic.agent.srv`]).

local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local type Runner = require("cosmic.agent.runner")
local Time = require("cosmic.time")

local record LogLine
  --- The first text of a conversation.
  record First
    --- When it came.
    at: string
    --- Its first 200 characters.
    text: string
  end
end

--- Returns the line `number` of the log, about the text `turn`, at `now`. `fields` has a name and a value in turn, in the order
--- that the line has them.
function LogLine.line(now: Time.Instant, number: integer, turn: integer, kind: string, fields: {{Json.Value}}): (string) | (nil, Failure)
  -- Milliseconds are enough, and each line has all three digits of them.
  local at = Time.format_rfc3339((now // 1000000000) * 1000000000):gsub("Z$", (".%03dZ"):format((now // 1000000) % 1000))
  local parts: mut {string} = { ('{"line":%d,"turn":%d,"at":"%s","kind":"%s"'):format(number, turn, at, kind) }
  for _, field in ipairs(fields) do
    local name, why = Json.encode(field[1]!)
    if name == nil then return nil, why end
    local value, unsaid = Json.encode(field[2]!)
    if value == nil then return nil, unsaid end
    parts[#parts + 1] = name .. ":" .. value
  end
  return table.concat(parts, ",") .. "}\n"
end

--- Returns the fields of a line `ask`: the text `text` of `by`, which is "" if nobody said.
function LogLine.ask_fields(text: string, by: string): {{Json.Value}}
  local fields: mut {{Json.Value}} = { { "text", text } }
  if by ~= "" then fields[#fields + 1] = { "by", by } end
  return fields
end

--- Returns the fields of a line `usage` of the log.
function LogLine.usage_fields(usage: Runner.Usage): {{Json.Value}}
  local fields: mut {{Json.Value}} = { { "model", usage.model } }
  local function add(name: string, value?: number)
    if value ~= nil then fields[#fields + 1] = { name, value } end
  end
  add("input", usage.input)
  add("output", usage.output)
  add("cache_read", usage.cache_read)
  add("cache_write", usage.cache_write)
  add("cost_usd", usage.cost_usd)
  add("context", usage.context)
  add("held", usage.held)
  return fields
end

--- Returns the first text of a log, or nil if it has none. `part` returns at most `count` bytes of the log from the offset
--- `at`, "" at the end.
function LogLine.first(part: function(at: integer, count: integer): (string) | (nil, Failure)): LogLine.First?
  local start, _ = part(0, 65536)
  while start ~= nil and start:find("\n", 1, true) == nil do
    local more, _ = part(#start, 1048576)
    if more == nil or more == "" then return nil end
    start = start .. more
  end
  local line = if start ~= nil then Json.decode_object(start:match("^[^\n]*")!) else nil end
  if line == nil then return nil end
  local at, text = Json.string_of(line["at"]), Json.string_of(line["text"]) or ""
  if at == nil then return nil end
  local ends = utf8.offset(text, 201)
  return { at = at, text = if ends ~= nil then text:sub(1, ends - 1) else text end }
end

return LogLine
