--- What a run of the agent's evals spent ([`agent`]), read from the sessions.db of its tool.

local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local AgentTypes = require("eval.agent_types")
local Causes = require("eval.causes")
local Printed = require("eval.printed")

local record AgentSpent
end

--- What the session of a run spent, from `db`: the newest session whose directory's name holds `marker`.
function AgentSpent.of(db: Sqlite.Handle, marker: string): AgentTypes.Spent?
  -- An older cosmic, which a run can compare with, has numbers as ids.
  local found, _ = db:rows("SELECT CAST(id AS TEXT) FROM sessions WHERE instr(cwd, ?1) > 0 ORDER BY rowid DESC LIMIT 1",
    { { text = marker } })
  local row = found and found[1]
  if row == nil then return nil end
  local id = row:text(1)
  local r, _ = db:rows("SELECT count(*), coalesce(sum(input_tokens), 0), coalesce(sum(output_tokens), 0), " ..
      "coalesce(sum(cache_read), 0), coalesce(sum(coalesce(cache_write_5m, 0) + coalesce(cache_write_1h, 0)), 0), " ..
      "coalesce(sum(cost), 0.0), coalesce(sum(ms), 0) FROM requests WHERE session = ?1", { { text = id } })
  local o, _ = db:rows("SELECT count(*), coalesce(sum(tool = 'run'), 0) FROM outputs WHERE session = ?1",
    { { text = id } })
  -- What the model read of each call, where that is less than the whole.
  local calls, _ = db:rows("SELECT tool, input, coalesce(shown, text) FROM outputs WHERE session = ?1 ORDER BY rowid",
    { { text = id } })
  -- A helper's name starts with a small letter, after no other word (MyHost.x).
  local helpers: mut {string: integer} = {}
  local resends, sorts = 0, 0
  local printed: mut {string: integer} = {}
  local before: string? = nil
  for _, call in ipairs(calls or {}) do
    local seen: mut {string: boolean} = {}
    -- The code as the snippet has it, not its JSON, where `\nHost.x` would hide a helper that starts a line.
    local input = call:text(2)
    local fields, _ = Json.decode_object(input)
    local code = fields and fields["code"]
    local text = if code is string then code else input end
    Printed.add(printed, call:text(1), text, call:text(3))
    if call:text(1) ~= "run" then continue end
    for name in text:gmatch("%f[%w_]Host%.([%l_][%w_]*)") do
      if seen[name] == nil then
        seen[name] = true
        helpers[name] = (helpers[name] or 0) + 1
      end
    end
    if text == before then resends = resends + 1 end
    before = text
    if text:find("%f[%w_]Host%.sort%f[^%w_]") ~= nil or text:find("%f[%w_]table%.sort%f[^%w_]") ~= nil or
        text:find("%f[%w_]version_sort%f[^%w_]") ~= nil then
      sorts = sorts + 1
    end
  end
  -- A request whose stream failed at once is kept with status 200, mostly with no usage, and sent again.
  local first, _ = db:rows("SELECT cache_read, coalesce(input_tokens, 0) + cache_read + " ..
      "coalesce(cache_write_5m, 0) + coalesce(cache_write_1h, 0) FROM requests WHERE session = ?1 AND status = 200 AND cache_read IS NOT NULL " ..
      "ORDER BY rowid LIMIT 1", { { text = id } })
  local refusals, _ = db:rows("SELECT text FROM outputs WHERE session = ?1 AND tool = 'run' AND " ..
      "instr(text, 'The checker refused the snippet') = 1", { { text = id } })
  local codes: mut {string: integer} = {}
  local causes: mut {string: integer} = {}
  local guesses: mut {string: integer} = {}
  local layers: mut {string: integer} = {}
  for _, refusal in ipairs(refusals or {}) do
    local seen: mut {string: boolean} = {}
    local named: mut {string: boolean} = {}
    local tags: mut {string: boolean} = {}
    for _, finding in ipairs(Causes.findings(refusal:text(1))) do
      if seen[finding.code] == nil then
        seen[finding.code] = true
        codes[finding.code] = (codes[finding.code] or 0) + 1
      end
      local cause = finding.cause.tag .. ": " .. finding.cause.name
      if named[cause] == nil then
        named[cause] = true
        causes[cause] = (causes[cause] or 0) + 1
      end
      if tags[finding.cause.tag] == nil then
        tags[finding.cause.tag] = true
        layers[finding.cause.tag] = (layers[finding.cause.tag] or 0) + 1
      end
      local guess = Causes.guess(finding)
      if guess ~= nil then guesses[guess] = 1 end
    end
  end
  -- A summary of what came before is a compaction block at the head of a message, whoever wrote it: the server, or the
  -- agent by a request of its own. An older tool's database may have no such table.
  local summed, _ = db:rows("SELECT count(*) FROM messages WHERE session = ?1 AND json_type(message, '$.content') = 'array' " ..
      "AND EXISTS (SELECT 1 FROM json_each(message, '$.content') WHERE type = 'object' AND value ->> '$.type' = 'compaction')",
    { { text = id } })
  local compacted = summed and summed[1]
  local req, out = r and r[1], o and o[1]
  if req == nil or out == nil then return nil end
  local opened = first and first[1]
  return { requests = req:integer(1), input = req:integer(2), output = req:integer(3), cache_read = req:integer(4),
    cache_write = req:integer(5), cost = req:number(6), seconds = req:integer(7) / 1000, tools = out:integer(1),
    runs = out:integer(2), refused = #(refusals or {}), codes = codes, causes = causes, layers = layers, guesses = guesses,
    resends = resends, sorts = sorts, helpers = helpers, printed = printed,
    first_read = if opened ~= nil then opened:integer(1) else 0 end, start = if opened ~= nil then opened:integer(2) else 0 end,
    compactions = if compacted ~= nil then compacted:integer(1) else 0 end,
    -- cosmic agent has none.
    subagents = 0 }
end

return AgentSpent
