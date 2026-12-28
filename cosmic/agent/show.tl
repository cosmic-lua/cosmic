--- @public
--- Formats an agent's events ([`Agent.Event`]) as `cosmic agent` does. Each function returns a handler for an agent's
--- `on` callback, so a program can match `cosmic agent` or wrap it to show more.
---
--- [`Show.text`] formats events for a terminal. It sends the turn's answer to one writer, and sends each tool call,
--- the first lines of what run (or an older session's bash) printed, each failed call, and what the model says along
--- the way to another. [`Show.json`] formats `--json` and rpc output as one line of JSON per event.
---
---     local agent = Agent.new({ sign = sign, cwd = cwd })
---     local text = Show.text(function(line: string) print(line) end,
---       function(line: string) io.stderr:write(line, "\n") end)
---     agent.on = function(e: Agent.Event)
---       if e.kind == "request" then print("cost", e.request.cost) end
---       text(e)
---     end

local Agent = require("cosmic.agent")
local type AgentEdit = require("cosmic.edit")
local Diff = require("cosmic.diff")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local Sessions = require("cosmic.agent.sessions")
local Tools = require("cosmic.agent.tools")

local record Show
  --- Formats a run call's code for display, or returns nil to show it as the model wrote it. `cosmic agent` uses the
  --- layout `cosmic fix` writes.
  type Arrange = function(code: string): string?

  --- The options of [`Show.transcript`].
  record TranscriptOptions
    --- Maximum lines shown for one tool result or call input, or nil for all lines.
    most_lines?: integer
    --- Time zone for timestamps in a transcript, or nil for UTC.
    zone?: Time.Zone
    --- Whether to keep the user's words as typed by escaping Markdown characters. A reader preserves their spaces and
    --- line breaks only if it renders white space as written.
    typed?: boolean
  end

  --- Kind of session record: user text, agent text, agent thinking, a tool call with its result, a clear mark showing
  --- the agent started fresh ([`Agent.Session.clear`]), or a note that something else (such as an image) was sent.
  enum RecordKind "user" "agent" "thought" "call" "clear" "other" end

  --- One thing that happened in a session ([`Show.records`]).
  record Record
    --- What it is.
    kind: Show.RecordKind
    --- The full text. For a call, this is what it returned; for an "other" record, it is the API's name for it.
    text: string
    --- Timestamp of the message (as returned by [`Clock.now_ns`]), if known.
    at?: integer
    --- The model that produced the record, when it is from the agent and the model is known.
    model?: string
    --- A call's tool.
    tool?: string
    --- What a call does, in a line.
    title?: string
    --- A call's program.
    code?: string
    --- A call's input as JSON, when it is not a program.
    input?: string
    --- Whether a call failed.
    failed?: boolean
    --- Whether a call has no result yet: its program still runs, or the agent was ended first.
    waits?: boolean
  end

  --- A session read as records ([`Show.records`]).
  record Records
    --- Returns the records in an API `message` in order, attaching `at` and `model` when known. Emits a tool call
    --- only once its result arrives.
    read: function(message: Json.Value, at?: integer, model?: string): {Show.Record}
    --- Returns the records in an event object from [`Show.message`] (such as each line of
    --- `cosmic agent show --json`). Returns an empty list for any other object.
    event: function(event: {string: Json.Value}): {Show.Record}
    --- Returns the calls that are still waiting for a result.
    waiting: function(): {Show.Record}
  end
end

--- Trims `text` to one line of at most 80 bytes.
---
---     print(Show.brief("one\ntwo")) -- one ...
function Show.brief(text: string): string
  local line = text:gsub("\n.*", " ...")
  if #line > 80 then line = String.cut(line, 77) .. "..." end
  return line
end

--- Returns a short summary of a tool call's `input` trimmed with [`Show.brief`]: its shell command, its path, or its
--- JSON.
---
---     print(Show.input({ path = "a.tl", offset = 3 })) -- a.tl
function Show.input(input: Tools.Object): string
  for _, k in ipairs({ "command", "path" }) do
    local v = input[k]
    if v is string then return Show.brief(v) end
  end
  local text, _ = Json.encode(input)
  return Show.brief(text or "")
end

-- Maximum lines shown for one call's code, diff, or failure.
local MOST_LINES <const> = 12

--- Splits `text` into lines, without a trailing empty line for a final newline.
local function lines_of(text: string): {string}
  local out: mut {string} = {}
  if text == "" then return out end
  for line in (text .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = line
  end
  if #out > 1 and out[#out] == "" then out[#out] = nil end
  return out
end

--- Strips control bytes (except tab and newline), C1 controls (U+0080 to U+009F, which can start escape sequences in
--- some terminals), and bidi marks and overrides from `text`. Output from a file, program, or model must not move the
--- terminal cursor, send escape sequences, or reorder displayed text. Invalid UTF-8 bytes are replaced first so
--- stripping a character cannot reveal a hidden one around it.
local function safe(text: string): string
  local clean = String.as_utf8(text):gsub("[%z\1-\8\11-\31\127]", ""):gsub("\xC2[\x80-\x9F]", ""):gsub("\xD8\x9C", ""):gsub("\xE2\x80[\x8E\x8F\xAA-\xAE]", ""):gsub("\xE2\x81[\xA6-\xA9]", "")
  return clean
end

--- Trims `line` to at most 120 bytes.
local function cut(line: string): string
  if #line > 120 then return String.cut(line, 117) .. "..." end
  return line
end

-- Maximum lines shown for a call's result.
local MOST_ANSWER_LINES <const> = 6

--- Writes `lines` to `err` inside a Markdown code fence with info string `info`, prefixing the first line with
--- `lead`. Trims to `most` lines and 120 bytes per line. The fence uses one more backtick than the longest run of
--- backticks in the shown lines so no line closes it.
local function fenced(err: function(line: string), info: string, lines: {string}, lead: string, most: integer)
  local shown: mut {string} = {}
  local ticks = 3
  for i, line in ipairs(lines) do
    if i > most then break end
    local one = (if i == 1 then lead else "" end) .. cut(safe(line))
    shown[#shown + 1] = one
    for run in one:gmatch("`+") do
      if #run >= ticks then ticks = #run + 1 end
    end
  end
  local fence = string.rep("`", ticks)
  err(fence .. info)
  for _, line in ipairs(shown) do
    err(line)
  end
  if #lines > most then err("... " .. String.counted(#lines - most, "more line")) end
  err(fence)
end

--- Returns diff lines between `old` and `new` (using [`Diff.lines`]), with `-` for removed lines, `+` for added
--- lines, and one line of context on each side. Separates changes further apart than the context with an `@@` line.
---
---     for _, l in ipairs(Show.diff("a\nb\nc", "a\nB\nc")) do print(l) end -- " a", "-b", "+B", " c"
function Show.diff(old: string, new: string): {string}
  local out: mut {string} = {}
  for n, hunk in ipairs(Diff.lines(old:gsub("\n$", ""), new:gsub("\n$", ""), { context = 1 })) do
    if n > 1 then out[#out + 1] = "@@" end
    for _, line in ipairs(hunk.lines) do
      local mark = if line.op == "add" then "+" elseif line.op == "del" then "-" else " " end
      out[#out + 1] = mark .. line.text
    end
  end
  return out
end

--- Parses the replacements from an edit call's `input` (from older sessions that used the edit tool instead of
--- Host.edit). Accepts `edits` as a list, a single object, or a JSON string of either, or top-level `oldText` and
--- `newText`. Returns nil and an error message on failure.
local function replacements(input: Tools.Object): {AgentEdit.Replacement}?, string
  local out: mut {AgentEdit.Replacement} = {}
  local list = input["edits"]
  if list is string then
    local decoded, _ = Json.decode(list)
    list = decoded
  end
  local single, _ = Json.to_object(list)
  if single ~= nil and not Json.is_array(list) then list = Json.array({ single }) end
  local items, _ = Json.to_array(list)
  for i, item in ipairs(items or {}) do
    local e, _ = Json.to_object(item)
    local old, new = e and e["oldText"], e and e["newText"]
    if not (old is string) or not (new is string) then
      return nil, string.format("edits[%d]", i - 1) .. " needs oldText and newText, each a string"
    end
    out[#out + 1] = { old = old, new = new }
  end
  local old, new = input["oldText"], input["newText"]
  if old is string and new is string then
    out[#out + 1] = { old = old, new = new }
  end
  if #out == 0 then return nil, "edits must hold at least one replacement" end
  return out, ""
end

--- Writes "edit <path>" followed by the replacements `made` in one diff fence as [`Show.diff`] lines, each preceded
--- by an "@@" line.
local function edited(put: function(line: string), path: string, made: {AgentEdit.Replacement})
  put("edit " .. path)
  local diff: mut {string} = {}
  for _, r in ipairs(made) do
    diff[#diff + 1] = "@@"
    for _, line in ipairs(Show.diff(r.old, r.new)) do
      diff[#diff + 1] = line
    end
  end
  fenced(put, "diff", diff, "", MOST_LINES)
end

--- Returns the line shown for writing `n` lines to `path`.
local function written(path: string, n: integer): string
  return "write " .. path .. " (" .. String.counted(n, "line") .. ")"
end

--- Returns the title the model gave a run call in `input`, on one line and cut by [`Show.brief`], or nil if none was
--- given.
---
---     print(Show.title({ code = "print(1)", title = "Print one" })) -- Print one
function Show.title(input: Tools.Object): string?
  local title = input["title"]
  if not (title is string) then return nil end
  -- A line of Markdown: one that begins as a fence would take in what follows.
  local line = String.trim((title:gsub("%s+", " "):gsub("`", "'"):gsub("~~~+", "~")))
  return if line == "" then nil else Show.brief(line) end
end

--- Returns the Markdown lines for a tool call at a terminal:
---
--- - run: the title and code in a teal code fence (so a Markdown viewer colors it), laid out by `layout` if given and
---   it lays the code out.
--- - bash: the command in a console code fence, after "$ ".
--- - edit: the path, then its changes in a diff code fence as [`Show.diff`] lines (each replacement after a "@@"
---   line).
--- - read and write: the path.
--- - other tools: the name and [`Show.input`].
---
---     for _, l in ipairs(Show.call("read", { path = "a.tl", offset = 3 })) do print(l) end -- read a.tl, from line 3
function Show.call(name: string, input: Tools.Object, layout?: Show.Arrange): {string}
  local out: mut {string} = {}
  local function put(line: string) out[#out + 1] = line end
  local path = input["path"]
  local code = input["code"]
  local command = input["command"]
  if name == "run" and code is string then
    local title = Show.title(input)
    if title ~= nil then put(title) end
    local laid = if layout ~= nil then layout(code) else nil end
    fenced(put, "teal", lines_of(laid or code), "", MOST_LINES)
  elseif name == "bash" and command is string then
    fenced(put, "console", lines_of(command), "$ ", MOST_LINES)
  elseif name == "edit" and path is string then
    local made, _ = replacements(input)
    edited(put, path, made or {})
  elseif name == "write" and path is string then
    local content = input["content"]
    put(written(path, if content is string then #lines_of(content) else 0 end))
  elseif name == "read" and path is string then
    local offset = input["offset"]
    local at = Json.integer_of(offset)
    local from = if at ~= nil then ", from line " .. tostring(at) else "" end
    put("read " .. path .. from)
  else
    put(name .. " " .. Show.input(input))
  end
  return out
end

--- Returns an event handler that formats events as `cosmic agent` shows them at a terminal.
---
--- It writes the turn's answer to `out`, and writes everything else to `err`:
---
--- - Words the model says in a message that also calls a tool.
--- - Each tool call formatted by [`Show.call`] (with run's code laid out by `layout`).
--- - Below each call, the first lines of output from run (or bash in an older session) in an output code fence, or
---   from a failed call in an error code fence. Empty output shows no fence.
--- - Each file a snippet changed: an edit as an edit call shows, and a write as "write <path> (n lines)".
---
--- No control character other than tab and newline is shown, nor any character that reverses text direction. All
--- other events, including deltas, show nothing.
function Show.text(out: function(line: string), err: function(line: string), layout?: Show.Arrange):
    function(event: Agent.Event)
  local raw_out, raw_err = out, err
  out = function(line: string) raw_out(safe(line)) end
  err = function(line: string) raw_err(safe(line)) end
  return function(e: Agent.Event)
    if e.kind == "text" then
      if e.calls == true then err(e.text) else out(e.text) end
    elseif e.kind == "tool" then
      for _, line in ipairs(Show.call(e.name, e.input, layout)) do
        err(line)
      end
    elseif e.kind == "result" then
      if e.result.is_error then
        fenced(err, "error", lines_of(e.result.text), "", MOST_LINES)
      elseif (e.name == "run" or e.name == "bash") and e.result.text ~= "" then
        fenced(err, "output", lines_of(e.result.text), "", MOST_ANSWER_LINES)
      end
      -- File changes from a snippet appear after its output, in the same format as the edit and write tools of older
      -- sessions.
      for _, c in ipairs(e.result.changes or {}) do
        local made, more = c.edits, c.more
        if more ~= nil then
          err("... " .. String.counted(more, "more change") .. " not shown")
        elseif made ~= nil then
          edited(err, c.path, made)
        else
          err(written(c.path, c.lines or 0))
        end
      end
    end
  end
end

--- Returns a session message as the JSON object printed by `cosmic agent show --json` and `ask --json`. It holds
--- `type`, `message` as the API takes it, and (when known) `at` in RFC 3339 UTC and `model`. [`Show.records`] reads
--- these objects.
---
--- A clear marker ([`Agent.Session.clear`]) returns `{type = "clear", at}`.
function Show.message(message: Json.Value, at?: integer, model?: string): mut {string: Json.Value}
  local object = Json.object_of(message)
  local first = Json.object_of((Json.array_of(object and object["content"]) or {})[1])
  local clear = first ~= nil and first["type"] == "clear"
  local out: mut {string: Json.Value} = if clear then { type = "clear" } else { type = "message", message = message } end
  if at ~= nil then out["at"] = Time.format_rfc3339(at, nil, { digits = 3 }) end
  if model ~= nil and not clear then out["model"] = String.as_utf8(model) end
  return out
end

--- Returns the JSON object that `cosmic agent ask --json` writes for `e`, or nil for events it skips (such as text,
--- which is carried by its message):
---
--- - `{type = "delta", text, index}` for a piece of streamed text.
--- - `{type = "tool", name, input}`
--- - `{type = "result", name, is_error}`
--- - `{type = "blocked", name, caller, reason}`
--- - `{type = "message", message, at, model}` ([`Show.message`])
--- - `{type = "request", request = {model, status, ms, the token counts, cost, warm, summary}}`
---
--- In a request, warm is true for a request that asks for no reply ([`Agent.Session.warm`]) and summary is true for
--- one that asks the model to summarize the conversation ([`Provider.summary`]). Neither is a turn.
local function object_of(e: Agent.Event): Json.Value?
  if e.kind == "delta" then return { type = "delta", text = e.text, index = e.index } end
  if e.kind == "tool" then return { type = "tool", name = e.name, input = e.input } end
  if e.kind == "result" then
    return { type = "result", name = e.name, is_error = e.result.is_error }
  end
  if e.kind == "blocked" then
    return { type = "blocked", name = e.name, caller = e.caller, reason = e.reason }
  end
  if e.kind == "message" then return Show.message(e.message, e.at, e.model) end
  if e.kind == "request" then
    local q = e.request
    local usage: mut {string: Json.Value} = { model = q.served or q.model, status = q.status, ms = q.ms }
    local function put(k: string, v?: integer)
      if v ~= nil then usage[k] = v end
    end
    put("input_tokens", q.input_tokens)
    put("output_tokens", q.output_tokens)
    put("cache_read", q.cache_read)
    put("cache_write_5m", q.cache_write_5m)
    put("cache_write_1h", q.cache_write_1h)
    local cost = q.cost
    if cost ~= nil then usage["cost"] = cost end
    -- A warm request asks for no reply (Agent.Session.warm).
    if q.max_tokens == 0 then usage["warm"] = true end
    if q.summary == true then usage["summary"] = true end
    return { type = "request", request = usage }
  end
  return nil
end

--- Returns an event handler that writes each event to `out` as a JSON line in the format of
--- `cosmic agent ask --json`.
function Show.json(out: function(line: string)): function(event: Agent.Event)
  return function(e: Agent.Event)
    local object = object_of(e)
    if object == nil then return end
    local text, why = Json.encode(object)
    out(text or assert(Json.encode({ type = "error", error = tostring(why) })))
  end
end

--- Returns `text` in a Markdown code fence with info string `info`, using one more backtick than the longest backtick
--- run in `text`, cut to `most` lines.
local function fence(text: string, info: string, most?: integer): string
  local all = lines_of(safe(text))
  local lines: mut {string} = {}
  local more = 0
  for i, line in ipairs(all) do
    if most ~= nil and i > most then
      more = more + 1
    elseif most ~= nil and #line > 400 then
      table.insert(lines, String.cut(line, 397) .. "...")
    else
      table.insert(lines, line)
    end
  end
  local longest = 2
  for run in text:gmatch("`+") do
    if #run > longest then longest = #run end
  end
  local mark = ("`"):rep(longest + 1)
  local body = table.concat(lines, "\n")
  local tail = if more > 0 then "\n... (" .. tostring(more) .. " more)" else "" end
  return mark .. info .. "\n" .. body .. tail .. "\n" .. mark
end

--- A pending tool call waiting for its result, with its timestamp and model.
local record Asked
  part: Sessions.Part
  at?: integer
  model?: string
end

--- Returns the column after `text`, where a tab advances to the next fourth column.
local function column(text: string): integer
  local at = 0
  for c in text:gmatch(".") do
    at = at + (if c == "\t" then 4 - at % 4 else 1 end)
  end
  return at
end

--- Formats the agent's `text` for a transcript. Unclosed code blocks are closed so later content stays outside them.
--- A fence inside a list ends with its item. Top-level block quotes gain one level because one level marks the user's
--- words. Block quotes inside a list stay unchanged.
local function said(text: string): string
  local lines: mut {string} = {}
  local open: string? = nil
  -- The starting column of the current list item's text, or 0 if not in a list.
  local item = 0
  -- Whether the previous line is part of a paragraph. An empty list item, or an ordered item with a number other than
  -- 1, does not end the paragraph.
  local para = false
  -- Whether the previous line starts an empty list item.
  local empty = false
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local indent = column(line:match("^%s*") or "")
    local mark, gap = line:match("^( ? ? ?[-*+])(%s*)")
    if mark == nil then mark, gap = line:match("^( ? ? ?%d+[.)])(%s*)") end
    local bare = line:gsub("%s", "")
    local rule = #bare > 2 and (bare:find("^%-+$") ~= nil or bare:find("^%*+$") ~= nil or bare:find("^_+$") ~= nil)
    local made = line
    local starts = mark ~= nil and gap ~= nil and not rule and (gap ~= "" or bare == mark:gsub("%s", "")) and
      (not para or (gap ~= "" and bare ~= mark:gsub("%s", "") and (mark:find("%d") == nil or mark:find("^%s*1[.)]") ~= nil)))
    local goes_on = false
    if open ~= nil then
      local run = line:match("^ ? ? ?(```+)%s*$") or line:match("^ ? ? ?(~~~+)%s*$")
      if run ~= nil and run:sub(1, #open) == open then open = nil end
    elseif bare == "" and empty then
      -- An item that starts with a blank line ends there.
      item = 0
    elseif bare ~= "" and (item == 0 or indent < item) then
      item = 0
      if starts and mark ~= nil and gap ~= nil then
        local at = column(mark .. gap)
        item = if gap == "" or at - #mark > 4 then #mark + 1 else at end
      elseif line:find("^ ? ? ?>") ~= nil then
        made = "> " .. line:sub(indent + 1)
      else
        open = line:match("^ ? ? ?(```+)[^`]*$") or line:match("^ ? ? ?(~~~+)")
        -- A heading, rule, code block, or heading underline does not continue a paragraph.
        goes_on = open == nil and not rule and line:find("^ ? ? ?#") == nil and (para or indent < 4) and
          not (para and bare:find("^[-=]+$") ~= nil)
      end
    end
    para = goes_on
    empty = starts and item > 0 and indent < item and mark ~= nil and bare == mark:gsub("%s", "")
    table.insert(lines, made)
  end
  if open ~= nil then table.insert(lines, open) end
  return table.concat(lines, "\n")
end

--- Returns `text` as a block quote. The quote markers also contain any unclosed fence or element in `text`.
local function quoted(text: string): string
  return "> " .. text:gsub("\n", "\n> "):gsub("> \n", ">\n")
end

--- Returns `text` escaped as Markdown so it renders as typed. Leading spaces are preserved so Markdown does not
--- interpret them.
local function typed(text: string): string
  local lines: mut {string} = {}
  for line in String.lines(text) do
    -- Markdown shows two empty lines as one.
    local again = line:find("%S") == nil and lines[#lines] == ""
    local room, rest = (if again then " " else line end):match("^([ \t]*)(.*)$")
    table.insert(lines, (if room == nil or room == "" then "" else "\u{00A0}" .. room:sub(2) end) .. ((rest or ""):gsub("%s+$", ""):gsub("%p", "\\%0")))
  end
  return table.concat(lines, "\n")
end

--- Returns a tool call as a record. `result` is nil if the call has no result yet.
local function called(asked: Asked?, result: Sessions.Part?, at: integer?): Show.Record
  local call = asked and asked.part
  local given = (call and call.input) or "{}"
  local input = Json.object_of((Json.decode(given))) or {}
  local name = (call and call.name) or "?"
  local code = input["code"]
  return { kind = "call", text = if result ~= nil then safe(result.text) else "" end, at = at, model = asked and asked.model, tool = name,
    title = safe(Show.title(input) or (if name == "run" then "Ran a program" else name .. " " .. Show.input(input) end)),
    code = if code is string then safe(code) else nil end, input = if code is string then nil else given end,
    failed = result ~= nil and result.is_error == true, waits = result == nil }
end

--- Returns a reader that turns session messages into records, for a program that displays a session in its own way.
---
---     local session = Show.records()
---     print(session.read({ role = "user", content = "hi" })[1]!.text) -- hi
function Show.records(): Show.Records
  local calls: mut {Asked} = {}
  -- Takes the call `id` off the list.
  local function answered(id: string?): Asked?
    for n, one in ipairs(calls) do
      if one.part.call == id then return table.remove(calls, n) end
    end
    return nil
  end
  local function read(message: Json.Value, at?: integer, model?: string): {Show.Record}
    local out: mut {Show.Record} = {}
    for _, m in ipairs(Sessions.messages({ message })) do
      for _, p in ipairs(m.parts) do
        -- The first line keeps its indent, which may be that of code.
        local words = ("\n" .. safe(p.text)):gsub("^%s*\n", ""):gsub("%s+$", "")
        if p.kind == "text" then
          -- A note on the budget has the user's role and is not the user's.
          if words ~= "" and not (m.role == "user" and Agent.is_budget_note(p.text)) then
            table.insert(out, if m.role == "user" then { kind = "user", text = words, at = at } else
              { kind = "agent", text = words, at = at, model = model } end)
          end
        elseif p.kind == "thinking" then
          if words ~= "" then
            table.insert(out, { kind = "thought", text = words, at = at, model = model })
          end
        elseif p.kind == "tool_use" then
          table.insert(calls, { part = p, at = at, model = model })
        elseif p.kind == "tool_result" then
          table.insert(out, called(answered(p.call), p, at))
        elseif p.kind == "clear" then
          -- Calls made before a clear receive no result.
          while true do
            local one = table.remove(calls, 1)
            if one == nil then break end
            table.insert(out, called(one, nil, one.at))
          end
          table.insert(out, { kind = "clear", text = "", at = at })
        else
          table.insert(out, { kind = "other", text = safe(p.kind), at = at })
        end
      end
    end
    return out
  end
  local function waiting(): {Show.Record}
    local out: mut {Show.Record} = {}
    for _, one in ipairs(calls) do
      table.insert(out, called(one, nil, one.at))
    end
    return out
  end
  local function event(object: {string: Json.Value}): {Show.Record}
    local at, _ = Time.parse_rfc3339(Json.string_of(object["at"]) or "")
    local message = object["message"]
    if object["type"] == "clear" then
      return read({ role = "assistant", content = Json.array({ { type = "clear" } }) }, at)
    elseif object["type"] == "message" and message ~= nil then
      return read(message, at, Json.string_of(object["model"]))
    end
    return {}
  end
  return { read = read, event = event, waiting = waiting }
end

--- Returns a writer that formats each session record as Markdown and passes it to `out`, for a growing transcript.
--- User messages are block quotes. Agent messages are plain text, with their own block quotes shifted to at least two
--- levels. Each tool call is a `<details>` element with its title as summary, and its input and output cut to
--- `most_lines`. [`cosmic.markdown`] can display the result.
---
--- A divider (a rule and the RFC 3339 time in `zone`) appears before the first timed record, the first record of a
--- new day, and any record an hour or more after the previous one. When the model changes, a line notes the new
--- model.
---
---     local write = Show.transcript(function(text: string) io.write(text) end)
---     write({ kind = "user", text = "hi" }) -- writes > hi
function Show.transcript(out: function(text: string), options?: Show.TranscriptOptions): function(one: Show.Record)
  local most = options and options.most_lines
  local zone = (options and options.zone) or Time.UTC
  local begun = false
  local last: integer? = nil
  local by: string? = nil
  local function put(text: string)
    out((if begun then "\n" else "" end) .. text .. "\n")
    begun = true
  end
  local function fold(summary: string, parts: {string})
    local line = summary:gsub("%s+", " "):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
    put("<details>\n<summary>" .. line .. "</summary>\n\n" .. table.concat(parts, "\n\n") .. "\n\n</details>")
  end
  return function(one: Show.Record)
    local time, before = one.at, last
    if time ~= nil then
      if before == nil or time - before >= Clock.hours(1) or Time.format_date(before, zone) ~= Time.format_date(time, zone) then
        -- A rule at the very start would open front matter.
        if begun then put("---") end
        put("*" .. Time.format_rfc3339(time - time % Clock.seconds(1), zone) .. "*")
      end
      last = time
    end
    local model = one.model
    if model ~= nil then
      if by ~= nil and by ~= model then
        put("*From here, " .. (safe(model):gsub("[%c*_`<>%[%]\\]", "")) .. " answers.*")
      end
      by = model
    end
    if one.kind == "user" then
      put(quoted(if options ~= nil and options.typed == true then typed(one.text) else one.text end))
    elseif one.kind == "agent" then
      put(said(one.text))
    elseif one.kind == "thought" then
      fold("Thought", { quoted(one.text) })
    elseif one.kind == "call" then
      local code = one.code
      local parts: mut {string} = {}
      table.insert(parts, if code ~= nil then fence(code, "teal", most) else fence(one.input or "{}", "json", most) end)
      if one.text ~= "" then
        table.insert(parts, fence(one.text, if one.failed == true then "error" else "output" end, most))
      end
      if one.waits == true then table.insert(parts, "*No result yet.*") end
      fold(one.title or "", parts)
    elseif one.kind == "clear" then
      put("---")
      put("*The agent begins anew here.*")
    else
      put(quoted("(" .. one.text .. ")"))
    end
  end
end

return Show
