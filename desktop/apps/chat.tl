--- The window of a chat with an agent: the talk, and the box that you write in. The desktop runs it with the id of the window,
--- and it follows what is said there, the file `/dev/windows/ID/session`. It is the desktop's own; as apps/chat.tl among your files it
--- is yours, and yours shows each chat: type `edit apps/chat.tl`, change it, and save. Remove that file, and this one is back.
---
--- The box of the message is the desktop's, in yours too. What you send there is what auto mode goes by; it takes nothing else that
--- an app says for your word.
---
--- Your words are a quote with a blue line, and the agent's are plain. What it did is folded, under what it said that it is for.
local Clock = require("cosmic.clock")
local Json = require("cosmic.json")
local Show = require("cosmic.agent.show")
local String = require("cosmic.string")
local Time = require("cosmic.time")
local Ui = require("cosmic.ui")
local Url = require("cosmic.url")

local id = ... or ""

--- How many parts are shown until you ask for those before them, how many lines of a program and of what it printed, and how many notes.
local MOST <const>, LINES <const>, NOTES <const> = 100, 200, 3

--- One field of a question.
local record Field
  name: string
  kind: string
  options?: {string}
  mut value: string
end

--- A question of the agent's, which waits for you.
local record Question
  text: string
  choices: {string}
  fields: {Field}
end

--- What auto mode said, and by which number the desktop knows it.
local record Verdict
  which: integer
  text: string
end

--- Words that you put a remark on, and the number by which the desktop knows them.
local record Note
  id: integer
  words: string
  remark: string
end

--- Something that was said or done: Markdown, words of the desktop's own, or what a turn left.
local record Part
  page?: string
  note?: string
  bad?: boolean
  files?: {string}
  more?: integer
  windows?: {{string}}
  --- What auto mode refused, or what else it said in one turn.
  verdicts?: {Verdict}
  refused?: boolean
end

local parts: mut {Part} = {}
--- The parts before this one are shown only when you ask, as the agent began anew there.
local first = 1
local all = false
--- What you said that the agent does not have yet, its words as they come, and what it does now.
local sent: mut {string} = {}
local live, now = "", ""
local works, keyless = false, false
local question: Question? = nil
local asked_at = 0
local wrong = ""
--- What auto mode let by in this turn, and the parts with such that you opened.
local passed: mut {Verdict} = {}
local opened: mut {integer: boolean} = {}
--- Why the message did not go, and the notes that go with the next one.
local unsent = ""
local notes: mut {Note} = {}
local all_notes = false
--- What a press of Undo does now for a file: "Undo", "Redo", or "" where it is done.
local undoes: mut {string: string} = {}

local zone, _ = Time.local_zone()
local session = Show.records()
local page: mut {string} = {}
local write = Show.transcript(function(text: string) table.insert(page, text) end, { most_lines = LINES, zone = zone, typed = true })

--- Adds what `records` say, each a part of its own.
local function add(records: {Show.Record})
  for _, record in ipairs(records) do
    page = {}
    write(record)
    if record.kind == "clear" then first = #parts + 1 end
    table.insert(parts, { page = table.concat(page) })
  end
end

--- `text` as `kind` said it, in Markdown.
local function words(kind: Show.RecordKind, text: string): string
  local out = ""
  Show.transcript(function(more: string) out = out .. more end, { typed = true })({ kind = kind, text = text })
  return out
end

--- The texts in the list `value`.
local function texts(value?: Json.Value): {string}
  local out: mut {string} = {}
  for _, one in ipairs(Json.array_of(value) or {}) do
    if one is string then table.insert(out, one) end
  end
  return out
end

--- Begins with nothing.
local function anew()
  parts, sent, undoes, opened, passed, notes = {}, {}, {}, {}, {}, {}
  first, all, live, now, works, keyless, question, wrong = 1, false, "", "", false, false, nil, ""
  session = Show.records()
  write = Show.transcript(function(text: string) table.insert(page, text) end, { most_lines = LINES, zone = zone, typed = true })
end

--- The question that `event` has.
local function asked(event: {string: Json.Value}): Question
  local fields: mut {Field} = {}
  for _, one in ipairs(Json.array_of(event["fields"]) or {}) do
    local field = Json.object_of(one) or {}
    local kind, value = Json.string_of(field["kind"]) or "text", Json.string_of(field["value"])
    local options = if field["options"] ~= nil then texts(field["options"]) else nil end
    if kind == "yes" and options == nil then
      value = if value == "yes" or value == "true" then "yes" else "no" end
    end
    -- A field shows none that it cannot take, so it is not sent either.
    if value ~= nil and ((kind == "number" and (tonumber(value) == nil or value:find("^[%d.eE+-]+$") == nil)) or (kind == "date" and Time.parse_date(value) == nil)) then
      value = ""
    end
    table.insert(fields, { name = Json.string_of(field["name"]) or "", kind = kind, options = options, value = value or (options or {})[1] or "" })
  end
  return { text = Json.string_of(event["text"]) or "", choices = texts(event["choices"]), fields = fields }
end

--- Takes one line of the session, or of what else happens in the window.
local function line(text: string)
  local event, _ = Json.decode_object(text)
  if event == nil then return end
  local kind, said = event["type"], Json.string_of(event["text"]) or ""
  if kind == "message" or kind == "clear" then
    local message = Json.object_of(event["message"])
    if message ~= nil and message["role"] == "assistant" then live = "" end
    add(session.event(event))
  elseif kind == "anew" then
    anew()
  elseif kind == "delta" then
    live = live .. said
  elseif kind == "sent" then
    keyless, wrong = false, ""
    table.insert(sent, said)
  elseif kind == "heard" then
    for _ = 1, Json.integer_of(event["count"]) or 0 do
      table.remove(sent, 1)
    end
  elseif kind == "turn" then
    works, live, passed = event["on"] == true, "", {}
    now = if works then "Thinking" else "" end
    if not works and event["late"] ~= true then
      add(session.waiting())
      session = Show.records()
      for _, one in ipairs(sent) do
        table.insert(parts, { page = words("user", one) })
        table.insert(parts, { note = "The agent has not heard this.", bad = true })
      end
      sent = {}
    end
  elseif kind == "did" or kind == "stops" then
    now = if kind == "did" then said else "Stopping" end
  elseif kind == "judged" then
    local one: Verdict = { which = Json.integer_of(event["which"]) or 0, text = said }
    if event["refused"] == true then
      table.insert(parts, { verdicts = { one }, refused = true })
    else
      table.insert(passed, one)
      if #passed == 1 then table.insert(parts, { verdicts = passed }) end
    end
  elseif kind == "note" then
    table.insert(parts, { note = said, bad = event["bad"] == true })
  elseif kind == "notes" then
    notes = {}
    for _, one in ipairs(Json.array_of(event["notes"]) or {}) do
      local about = Json.object_of(one) or {}
      table.insert(notes, { id = Json.integer_of(about["id"]) or 0, words = Json.string_of(about["words"]) or "", remark = Json.string_of(about["remark"]) or "" })
    end
  elseif kind == "keyless" then
    keyless = true
  elseif kind == "ask" then
    question, wrong, asked_at = asked(event), "", Clock.now_ns()
  elseif kind == "asked" then
    local was = question
    if was ~= nil then table.insert(parts, { page = words("agent", was.text) }) end
    question = nil
  elseif kind == "undone" then
    undoes[Json.string_of(event["path"]) or ""] = Json.string_of(event["to"]) or ""
  elseif kind == "left" then
    local windows: mut {{string}} = {}
    for _, one in ipairs(Json.array_of(event["windows"]) or {}) do
      local window = Json.object_of(one) or {}
      table.insert(windows, { Json.string_of(window["window"]) or "", Json.string_of(window["title"]) or "" })
    end
    local files = texts(event["files"])
    for _, file in ipairs(files) do
      undoes[file] = "Undo"
    end
    table.insert(parts, { files = files, more = Json.integer_of(event["more"]), windows = windows })
  end
end

--- Opens what a link leads to: a site, or a file.
local function follow(to: string)
  if to:find("^https?:") ~= nil then return Ui.open(to) end
  local name = Url.unescape((to:gsub("^~/", ""):gsub("^[./]+", "")))
  if name ~= nil and name ~= "" and name:find("^%w+:") == nil and name:sub(1, 1) ~= "#" then
    Ui.open("./" .. name)
  end
end

--- Sends `text`, the message, with the notes. The desktop puts it back in the box where it cannot go.
local function send(text: string)
  local _, why = Ui.desk("tell", { window = id, say = text })
  unsent = if why ~= nil then why.message else "" end
end

--- The box of the message, below the notes that go with it.
local function message(): Ui.Node
  local rows: mut {Ui.Node} = {}
  local from = if all_notes then 1 else math.max(1, #notes - NOTES + 1) end
  if from > 1 then
    table.insert(rows, Ui.keyed("more", Ui.button("Show " .. tostring(from - 1) .. " more", function()
      all_notes = true
    end)))
  end
  for i = from, #notes do
    local note = notes[i]
    if note ~= nil then
      table.insert(rows, Ui.keyed("note " .. tostring(note.id), Ui.row{
        Ui.column{ Ui.text(note.words, "soft"), Ui.text(note.remark) },
        Ui.button("Leave out", function() Ui.open("unnote:" .. tostring(note.id)) end),
      }))
    end
  end
  if unsent ~= "" then table.insert(rows, Ui.keyed("why", Ui.text(unsent, "bad"))) end
  table.insert(rows, Ui.keyed("message", Ui.message(send)))
  return Ui.column(rows)
end

--- Says `text` to the agent, what you pressed and filled in in its question.
local function say(text: string)
  local _, why = Ui.desk("tell", { window = id, say = text })
  wrong = if why ~= nil then why.message else "" end
end

--- What you chose, or "", with what stands in the fields.
local function answer(of: Question, choice: string)
  -- It may have come up under a finger that meant something else.
  if Clock.now_ns() - asked_at < Clock.seconds(1) // 2 then return end
  local lines: mut {string} = if choice ~= "" then { choice } else {} end
  for _, field in ipairs(of.fields) do
    table.insert(lines, field.name .. ": " .. String.trim(field.value))
  end
  say(table.concat(lines, "\n"))
end

--- What takes the value of `field`.
local function filled(field: Field): Ui.Node
  local function change(value: string) field.value = value end
  local options = field.options
  if options ~= nil then return Ui.choice(field.name, options, field.value, change) end
  if field.kind == "yes" then
    return Ui.check(field.name, field.value == "yes", function(on: boolean)
      field.value = if on then "yes" else "no" end
    end)
  end
  return Ui.field(field.name, field.value, { long = field.kind == "long", change = change,
    takes = if field.kind == "number" then "number" elseif field.kind == "date" then "date" else nil end })
end

--- The question `of` with its buttons.
local function asks(of: Question): Ui.Node
  local rows: mut {Ui.Node} = { Ui.markdown(words("agent", of.text), follow) }
  for _, field in ipairs(of.fields) do
    table.insert(rows, filled(field))
  end
  local buttons: mut {Ui.Node} = {}
  for _, choice in ipairs(of.choices) do
    table.insert(buttons, Ui.button(choice, function() answer(of, choice) end))
  end
  if #buttons == 0 then
    buttons[1] = Ui.button("Send", function() answer(of, "") end, { main = true })
  end
  table.insert(rows, Ui.row(buttons))
  if wrong ~= "" then table.insert(rows, Ui.text(wrong, "bad")) end
  return Ui.card("", rows)
end

--- A button for each file that the agent changed and each window that it opened.
local function left(files: {string}, more: integer, windows: {{string}}): Ui.Node
  local row: mut {Ui.Node} = {}
  for _, file in ipairs(files) do
    local does = undoes[file] or ""
    local label = if does == "" then file .. " is back" else does .. " " .. file end
    table.insert(row, Ui.button(label, function() Ui.open("undo:" .. file) end, { off = does == "" }))
  end
  if more > 0 then
    table.insert(row, Ui.text(tostring(more) .. " more changed: what you had is in .old/", "soft"))
  end
  for _, window in ipairs(windows) do
    local which = window[1] or ""
    table.insert(row, Ui.button(window[2] or which, function() Ui.show(which) end))
  end
  return Ui.row(row)
end

--- What auto mode said, each with a button that tells the owner of the store that it was wrong. What was not refused is folded.
local function judged(verdicts: {Verdict}, refused: boolean, i: integer): Ui.Node
  local open = refused or opened[i] == true
  local rows: mut {Ui.Node} = {}
  if not refused then
    local count = tostring(#verdicts) .. if #verdicts == 1 then " time" else " times" end
    table.insert(rows, Ui.row{ Ui.button("Auto mode was asked " .. count, function()
      opened[i] = not open
    end) })
  end
  if not open then return Ui.column(rows) end
  for _, one in ipairs(verdicts) do
    table.insert(rows, Ui.text(one.text, "soft"))
    table.insert(rows, Ui.row{ Ui.button("Was this wrong?", function()
      Ui.open("judged:" .. tostring(one.which))
    end) })
  end
  return Ui.column(rows)
end

--- The part `i` as it is shown.
local function shown(part: Part, i: integer): Ui.Node
  local text, note = part.page, part.note
  if text ~= nil then return Ui.markdown(text, follow) end
  if note ~= nil then return Ui.text(note, if part.bad == true then "bad" else "soft" end) end
  local verdicts = part.verdicts
  if verdicts ~= nil then return judged(verdicts, part.refused == true, i) end
  return left(part.files or {}, part.more or 0, part.windows or {})
end

Ui.run{
  title = "Chat",
  follows = "/dev/windows/" .. id .. "/session",
  line = line,
  draw = function(): Ui.Node
    local rows: mut {Ui.Node} = {}
    local from = if all then 1 else math.max(first, #parts - MOST + 1) end
    if from > 1 then
      table.insert(rows, Ui.keyed("earlier", Ui.button("Show what was said before", function()
        all = true
      end)))
    end
    for i = from, #parts do
      local part = parts[i]
      if part ~= nil then table.insert(rows, Ui.keyed(tostring(i), shown(part, i))) end
    end
    if works then
      if live ~= "" then
        table.insert(rows, Ui.keyed("live", Ui.markdown(words("agent", live), follow)))
      end
      table.insert(rows, Ui.keyed("now", Ui.text(now .. "…", "soft")))
    end
    for i, text in ipairs(sent) do
      table.insert(rows, Ui.keyed("sent " .. tostring(i), Ui.markdown(words("user", text), follow)))
    end
    local open = question
    if open ~= nil then table.insert(rows, Ui.keyed("ask", asks(open))) end
    if keyless then
      table.insert(rows, Ui.keyed("keys", Ui.column{
        Ui.text("The agent asks a model of a company, which you pay. OpenRouter has the models of all, and needs no key to copy.", "soft"),
        Ui.row{ Ui.button("Sign in with OpenRouter", function() Ui.open("key:openrouter") end, { main = true }) },
        Ui.text("Or bring a key of your own. A plan of Claude or ChatGPT is no key.", "soft"),
        Ui.row{ Ui.button("Anthropic", function() Ui.open("key:anthropic") end), Ui.button("OpenAI", function()
          Ui.open("key:openai")
        end) },
      }))
    elseif #rows == 0 then
      table.insert(rows, Ui.keyed("empty", Ui.text("Say what you want. It sees this desktop, and does things on it.", "soft")))
    end
    return Ui.column{ Ui.feed(rows), message() }
  end,
}
