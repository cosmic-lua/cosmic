--- Cleans up the writing of a source tree with a Gemini model. It finds the prose of the files, asks the model for
--- clearer words, and puts them in the place of the old ones:
---
---     bin/cosmic cmd/polish/main.tl list                         # how many words each file has, by kind
---     bin/cosmic cmd/polish/main.tl ask -o edits.jsonl doc       # the model's edits, one JSON object a line
---     bin/cosmic cmd/polish/main.tl apply edits.jsonl            # writes them
---
--- Read the edits, or the diff, before you commit: the tool keeps code spans, links and numbers, but it cannot tell
--- whether a sentence still means the same. To drop an edit, delete its line. `ask` needs GEMINI_API_KEY. With
--- `--via agy` it runs Google's Antigravity CLI instead, on the subscription of the person who is signed in to it, and
--- stops when a tenth of the weekly limit is left.
--- @tree

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Gemini = require("cosmic.agent.gemini")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local Signal = require("cosmic.signal")
local String = require("cosmic.string")
local Text = require("internal.polish.text")

local type Edit = Text.Edit
local EDIT <const> = Shape.record_of("Edit")

--- The rules of this tree's writing, sent with each request.
local RULES <const> = "doc/writing.md"

local TASK <const> = [[
You edit the writing of a software project. Make it clear, direct and easy to understand, in the one voice that the rules below describe. They are the project's own rules for all of its prose.

- Keep every fact, condition, limit, reason and warning. Do not add a fact. If you do not understand a text, leave it alone.
- Copy each code span, link, number, file name and command exactly. Keep Markdown list markers and their indent.
- When you split a sentence, keep each condition, "only", "else", "must" and exception with the clause it belongs to. Keep the subject of each verb, and which one takes and which one returns.
- Read the source near the text before you replace "it", "one", "that", "none" or "answers for". Do not swap a plain word for a term that means something else ("iterator", "arrival order").
- After a list, keep the blank line before a sentence that is not part of the last item.
- Keep what a function returns when it fails ("nil and why", "or why not"), also for a private function. Do not turn a noun phrase that names a thing ("where X listens") into an action that the function does not do ("Creates", "Configures").
- "Returns ..." must keep every special case of the old text: nil, an empty list, an error, the order "X, else Y".
- A comment inside a function body describes the code after it. Do not begin it with "Returns", "Keeps" or another verb form that describes a function.
- Keep a condition a condition, and a "would" clause that explains why something is done a reason. Do not turn either into a statement of fact. Do not turn "is not" into "cannot", or "may have" into "has".
- Do not add a link that the old text does not state ("because", "since", "so", "otherwise", "starting with"). When you split a sentence, keep the reason with the fact that it explains.
- After a split, check that "it", "this" and "that" still point to the right thing. If they do not, repeat the noun.
- Keep exact limits, names of constants and plurals. Do not write "what fits" or "need" for them.
- Do not let a line begin with a number and a period, because it reads as a list item.
- Put an empty comment line before a list. Do not break a line inside a code span or a quoted string.
- If one comment describes two functions, leave it as it is.
- Leave a text alone if it already follows the rules. Do not change words for the sake of change.

Each text has an id, a kind and the source near it, which is only for you to understand the text.
- doc: Markdown text. You may split a paragraph, or make a list of it.
- comment: a comment in source code, without its dashes. Keep it as short as it can be. The source after it is what it describes.
- message: a string in source code. Change it only if a person reads it: an error, a help text, a label. Leave alone a string that a program reads (a protocol, a key, a query, a test's data). It may be one part of a longer message, joined to the parts near it, so the whole message must still read well. Keep its spaces at both ends, its escapes and its % directives. Keep it on one line and about as short as it is.

Return only the texts that you change, each with its id and its full new text. The rules follow.

]]

--- About how many words of prose go in one request, and how many requests run at once: fewer where each is a process.
local BATCH_WORDS <const> = 1500
local AT_ONCE <const> = 16
local AGY_AT_ONCE <const> = 8
local TIMEOUT_NS <const> = Clock.seconds(900)

--- How long a request waits after status 429, and how many times: three hours in all.
local WAIT_NS <const> = Clock.seconds(60)
local MOST_WAITS <const> = 180

--- What part of each limit of the subscription `--via agy` leaves to the person. While the five-hour limit is below
--- that, a request looks again after so many sleeps.
local LEFT_OVER <const> = 0.1
local LOOKS <const> = 150
local LOOK_NS <const> = Clock.seconds(2)

--- What is not this tree's own prose, or is tested as it stands.
local SKIPPED <const> = { "^vendor/", "^testdata/", "/testdata/", "^internal/ci/fixtures/", "^eval/task/" }

local function say(text: string)
  local _, _ = Fs.stdout:write(text .. "\n")
end

local function complain(text: string)
  local _, _ = Fs.stderr:write("polish: " .. text .. "\n")
end

--- Each file under `words`, or under the current directory, that may hold prose.
local function files_of(words: {string}): {string}
  local out: mut {string} = {}
  local function add(path: string)
    for _, pattern in ipairs(SKIPPED) do
      if path:find(pattern) ~= nil then return end
    end
    if String.ends_with(path, ".md") or String.ends_with(path, ".tl") then out[#out + 1] = path end
  end
  for _, word in ipairs(if #words > 0 then words else { "." } end) do
    -- As the tree names its files, so that [`SKIPPED`] knows them.
    word = word:gsub("^%./+([^/])", "%1"):gsub("(.)/+$", "%1")
    local st = assert(Fs.stat(word))
    if st.kind == "dir" then
      for _, name in ipairs(assert(Fs.walk(word))) do
        add(if word == "." then name else word .. "/" .. name end)
      end
    else
      add(word)
    end
  end
  return out
end

--- A unit and the file it is in.
local record Found
  path: string
  unit: Text.Unit
  --- Why the rewrite of an earlier reply was refused; nil for a text asked for the first time.
  refused?: string
end

--- The units of `files`: of `kind` alone where it is given. A test's strings are its data, so they are left out.
local function found_in(files: {string}, kind?: string): {Found}
  local out: mut {Found} = {}
  for _, path in ipairs(files) do
    local is_test = path:find("_test%.tl$") ~= nil
    for _, unit in ipairs(Text.units(path, assert(Fs.read(path)))) do
      if (kind == nil or unit.kind == kind) and not (is_test and unit.kind == "message") then
        out[#out + 1] = { path = path, unit = unit }
      end
    end
  end
  return out
end

local function list(got: Flags.Parsed): integer
  local names: mut {string} = {}
  local counts: mut {string: integer} = {}
  local totals: mut {string: integer} = {}
  for _, one in ipairs(found_in(files_of(got.words), got.values["--kind"])) do
    local name = one.unit.kind .. "\t" .. one.path
    local count = Text.words(one.unit.text)
    if counts[name] == nil then names[#names + 1] = name end
    counts[name] = (counts[name] or 0) + count
    totals[one.unit.kind] = (totals[one.unit.kind] or 0) + count
  end
  table.sort(names, function(a: string, b: string): boolean
    local x, y = counts[a] or 0, counts[b] or 0
    if x ~= y then return x > y end
    return a < b
  end)
  for _, name in ipairs(names) do
    say(tostring(counts[name]) .. "\t" .. name)
  end
  for _, kind in ipairs({ "doc", "message", "comment" }) do
    say(tostring(totals[kind] or 0) .. "\t" .. kind .. "\tin all")
  end
  return 0
end

--- One `ask`: what it used, in tokens, and how the account stands.
local record Used
  mut input: integer
  mut output: integer
  --- Whether requests wait at a limit now.
  mut waiting: boolean
  --- Whether a limit or a signal ended the run: then no other request is sent.
  mut limited: boolean
end

--- One of the model's rewrites.
local record Rewrite
  id: integer
  text: string
end
local REWRITE <const> = Shape.record_of("Rewrite")

--- Asks the model for a batch: its rewrites, or nil and what went wrong. It raises for a reply that is cut or no JSON.
local type Send = function(batch: {Found}): ({Rewrite}) | (nil, string)

--- The texts of `batch`, as the model reads them.
local function texts_of(batch: {Found}): string
  local texts: mut {string} = {}
  for id, one in ipairs(batch) do
    texts[#texts + 1] = ("<text id=%d kind=%s file=%s>\n%s\n</text>\n<near id=%d>\n%s\n</near>"):format(id,
      one.unit.kind, one.path, one.unit.text, id, one.unit.near)
    if one.refused ~= nil then
      texts[#texts + 1] = ("<refused id=%d>\nYour earlier rewrite was refused: %s.\n</refused>"):format(id, one.refused)
    end
  end
  return table.concat(texts, "\n\n")
end

--- The rewrites in `items`, decoded from the model's JSON.
local function rewrites_of(items: {Json.Value}): {Rewrite}
  local rewrites: mut {Rewrite} = {}
  for _, item in ipairs(items) do
    rewrites[#rewrites + 1] = assert(REWRITE:into(item))
  end
  return rewrites
end

--- The request of the Gemini API for `batch`.
local function body_of(batch: {Found}, rules: string, effort: string): string
  return assert(Json.encode({
    systemInstruction = { parts = { { text = TASK .. rules } } },
    contents = { { role = "user", parts = { { text = texts_of(batch) } } } },
    generationConfig = {
      thinkingConfig = { thinkingLevel = effort:upper() },
      responseMimeType = "application/json",
      responseSchema = { type = "ARRAY", items = { type = "OBJECT", required = { "id", "text" },
        properties = { id = { type = "INTEGER" }, text = { type = "STRING" } } } },
    },
  }))
end

--- The rewrites in a reply, and what it used.
local function read_reply(body: string, used: Used): {Rewrite}
  local reply = assert(Json.decode_object(body))
  local usage = Json.object_of(reply["usageMetadata"]) or {}
  local function count(name: string): integer
    local value = usage[name]
    return if value is integer then value else 0 end
  end
  used.input = used.input + count("promptTokenCount")
  used.output = used.output + count("candidatesTokenCount") + count("thoughtsTokenCount")
  local candidate = Json.object_of((Json.array_of(reply["candidates"]) or {})[1]) or {}
  local content = Json.object_of(candidate["content"]) or {}
  local said: mut {string} = {}
  for _, part in ipairs(Json.array_of(content["parts"]) or {}) do
    local text = (Json.object_of(part) or {})["text"]
    if text is string then said[#said + 1] = text end
  end
  return rewrites_of(assert(Json.decode_array(table.concat(said))))
end

--- Asks through the Gemini API, with the key of the environment.
local function by_api(model: string, effort: string, rules: string, used: Used): (Send) | (nil, string)
  local url = Gemini.base_url(Env.get) .. "/models/" .. (Gemini.MODELS[model] or model) .. ":generateContent"
  local sign, no_key = Gemini.sign(Env.get)
  if sign == nil then return nil, tostring(no_key) end
  return function(batch: {Found}): ({Rewrite}) | (nil, string)
    local headers: mut {string: string} = { ["Content-Type"] = "application/json" }
    for name, value in pairs(assert(sign())) do
      headers[name] = value
    end
    local body = body_of(batch, rules, effort)
    local function post(): (Http.Reply) | (nil, Failure)
      return Http.request("POST", url, { headers = headers, body = body, timeout_ns = TIMEOUT_NS, low_speed_bytes = 0 })
    end
    local reply, why = post()
    -- 429 is the account's rate limit: wait until Google takes requests again.
    for _ = 1, MOST_WAITS do
      if reply == nil or reply.status ~= 429 then break end
      if not used.waiting then complain("the rate limit is reached; waiting") end
      used.waiting = true
      local _, _ = Clock.sleep(WAIT_NS)
      reply, why = post()
    end
    if reply == nil then return nil, tostring(why) end
    used.waiting = reply.status == 429
    -- It waited to the end, or the account has no credit (402).
    used.limited = used.limited or used.waiting or reply.status == 402
    if reply.status ~= 200 then
      return nil, "status " .. tostring(reply.status) .. ": " .. reply.body:sub(1, 400)
    end
    return read_reply(reply.body, used)
  end
end

--- The agent that `agy` runs, before its instructions. With no tool but `finish`, which returns the answer, it can
--- neither read nor change a file.
local AGENT <const> = [[
---
name: polish
description: Rewrites text.
excludeDefaultComponents: true
tools: [finish]
mainAgent: true
subagent: false
---
]]

--- The JSON Schema of its answer.
local ANSWER <const> = [[{"type":"object","required":["edits"],"properties":{"edits":{"type":"array","items":{"type":"object","required":["id","text"],"properties":{"id":{"type":"integer"},"text":{"type":"string"}}}}}}]]

--- The last line that `agy` prints: how the run went, as an object.
local function result_of(output: string): {string: Json.Value}
  local last = ""
  for line in output:gmatch("[^\n]+") do
    last = line
  end
  local event = assert(Json.decode_object(last))
  return Json.object_of(event["result"]) or event
end

--- Asks through the Antigravity CLI. Each batch is a process of its own, since the prompts of one process share a
--- conversation. `dir` is an empty directory for it to run in, and `guard` catches the signal that ends the run.
local function by_agy(model: string, effort: string, rules: string, used: Used, dir: string, guard: Signal.Guard): (Send) | (nil, string)
  local agy, missing = Proc.find("agy")
  if agy == nil then return nil, "the Antigravity CLI is not on PATH: " .. tostring(missing) end
  assert(Fs.mkdirs(dir .. "/.agents/agents"))
  assert(Fs.write(dir .. "/.agents/agents/polish.md", AGENT .. TASK .. rules))
  local id = (Gemini.MODELS[model] or model) .. "-" .. effort

  local function run(argv: {string}, input: string): (Child.Result) | (nil, Failure)
    return Child.run(argv, { cwd = dir, input = input, stdout = "capture", stderr = "capture", timeout_ns = TIMEOUT_NS })
  end

  --- What is left of the five-hour and the weekly limit of the Gemini models, from 0 to 1.
  local function left(): number, number
    local ran = assert(run({ agy, "usage", "--json" }, ""))
    -- Google's service of the limits often fails with an internal error, and then `agy` prints no result.
    for _ = 1, 10 do
      if ran.ok or guard:cancelled() ~= 0 then break end
      local _, _ = Clock.sleep(Clock.seconds(5))
      ran = assert(run({ agy, "usage", "--json" }, ""))
    end
    if not ran.ok then error("agy usage: " .. (ran.stderr or ""):sub(1, 400), 0) end
    local command = Json.object_of(assert(Json.decode_object(ran.stdout or ""))["command"]) or {}
    local five_hours, week: number?, number?
    for _, group in ipairs(Json.array_of((Json.object_of(command["data"]) or {})["groups"]) or {}) do
      for _, one in ipairs(Json.array_of((Json.object_of(group) or {})["buckets"]) or {}) do
        local bucket = Json.object_of(one) or {}
        local fraction = bucket["remaining_fraction"]
        if fraction is number then
          if bucket["id"] == "gemini-5h" then five_hours = fraction end
          if bucket["id"] == "gemini-weekly" then week = fraction end
        end
      end
    end
    return assert(five_hours, "agy usage names no five-hour limit"), (assert(week, "agy usage names no weekly limit"))
  end

  --- Ends the run, for `why`.
  local function stop(why: string): (nil, string)
    used.limited = true
    return nil, why
  end

  return function(batch: {Found}): ({Rewrite}) | (nil, string)
    while true do
      if guard:cancelled() ~= 0 then return stop("stopped by a signal") end
      if used.limited then return nil, "the run ended" end
      local five_hours, week = left()
      if week < LEFT_OVER then return stop("a tenth of the weekly limit is left") end
      if five_hours >= LEFT_OVER then break end
      if not used.waiting then
        complain("a tenth of the five-hour limit is left; waiting for the next five hours")
      end
      used.waiting = true
      -- In short sleeps, so that a signal ends the wait.
      for _ = 1, LOOKS do
        if guard:cancelled() ~= 0 then return stop("stopped by a signal") end
        local _, _ = Clock.sleep(LOOK_NS)
      end
    end
    used.waiting = false
    if guard:cancelled() ~= 0 then return stop("stopped by a signal") end
    local prompt = assert(Json.encode({ event = "user", message = { content = texts_of(batch) } })) .. "\n"
    local ran, why = run({ agy, "--agent", "polish", "--model", id, "--input-format", "stream-json", "--output-format",
      "stream-json", "--json-schema", ANSWER }, prompt)
    -- A signal ends every run, and the batches that they had are lost.
    if guard:cancelled() ~= 0 then used.limited = true end
    if ran == nil then return nil, tostring(why) end
    if ran.timed_out then return nil, "agy: no answer in time" end
    local printed = ran.stdout or ""
    if printed == "" then return nil, "agy: " .. (ran.stderr or ""):sub(1, 400) end
    local result = result_of(printed)
    local usage = Json.object_of(result["usage"]) or {}
    local input, output = usage["input_tokens"], usage["output_tokens"]
    if input is integer then used.input = used.input + input end
    if output is integer then used.output = used.output + output end
    local answer = Json.object_of(result["structured_output"])
    if not ran.ok or answer == nil then
      local fault = result["error"]
      return nil, "agy: " .. (if fault is string then fault:sub(1, 400) else "the reply has no structured output" end)
    end
    return rewrites_of(assert(Json.array_of(answer["edits"])))
  end
end

--- `all` in requests of about [`BATCH_WORDS`] words.
local function batches_of(all: {Found}): {{Found}}
  local batches: mut {{Found}} = {}
  local batch: mut {Found} = {}
  local count = 0
  for _, one in ipairs(all) do
    batch[#batch + 1] = one
    count = count + Text.words(one.unit.text)
    if count >= BATCH_WORDS then
      batches[#batches + 1] = batch
      batch, count = {}, 0
    end
  end
  if #batch > 0 then batches[#batches + 1] = batch end
  return batches
end

--- Rewrites the files that `got` names: through the Antigravity CLI where `dir` and `guard` are given ([`by_agy`]).
local function ask_with(got: Flags.Parsed, dir?: string, guard?: Signal.Guard): integer
  local model, effort = got.values["--model"] or "neon", got.values["--effort"] or "medium"
  local rules = assert(Fs.read(RULES))
  local output = assert(got.values["-o"])
  local used: Used = { input = 0, output = 0, waiting = false, limited = false }
  local send, unable: Send?, string?
  if dir ~= nil and guard ~= nil then
    send, unable = by_agy(model, effort, rules, used, dir, guard)
  else
    send, unable = by_api(model, effort, rules, used)
  end
  if send == nil then
    complain(tostring(unable))
    return 3
  end
  local batches = batches_of(found_in(files_of(got.words), got.values["--kind"]))
  -- Before any request is paid for: a path that cannot be written fails here.
  assert(Fs.write(output, ""))
  local next_batch, failed, refused, made = 1, 0, 0, 0

  --- Asks for `batch`, and once more for each text whose rewrite was refused, with the reason.
  local function rewrite(index: integer, batch: {Found}, again: boolean): string?
    local rewrites, why = send(batch)
    if rewrites == nil then return why end
    local out: mut {string} = {}
    local rest: mut {Found} = {}
    local seen: mut {integer: boolean} = {}
    for _, one in ipairs(rewrites) do
      local source = batch[one.id]
      if source == nil then
        complain(("request %d: the reply has a text that was not sent"):format(index))
        continue
      end
      local unit = source.unit
      if seen[one.id] == true then
        complain(("%s:%d: the reply has it twice; the first holds"):format(source.path, unit.line))
        continue
      end
      seen[one.id] = true
      local refusal = Text.refusal(unit, one.text)
      if refusal ~= nil and not again then
        rest[#rest + 1] = { path = source.path, unit = unit, refused = refusal }
      elseif refusal ~= nil then
        refused = refused + 1
        complain(("%s:%d: left as it is: %s"):format(source.path, unit.line, refusal))
      elseif one.text ~= unit.text then
        out[#out + 1] = assert(Json.encode({ path = source.path, line = unit.line, kind = unit.kind, old = unit.text,
          new = one.text })) .. "\n"
      end
    end
    -- At once, so that a run that is stopped keeps what it paid for.
    if #out > 0 then assert(Fs.append(output, table.concat(out))) end
    made = made + #out
    if #rest > 0 then
      local ok, trouble = pcall(rewrite, index, rest, true)
      if not ok or trouble ~= nil then
        refused = refused + #rest
        complain(("request %d, again: %s"):format(index, tostring(trouble)))
      end
    end
    return nil
  end

  Poll.run(function()
    for _ = 1, if dir ~= nil then AGY_AT_ONCE else AT_ONCE end do
      Poll.spawn(function()
        while next_batch <= #batches and not used.limited do
          local index = next_batch
          next_batch = next_batch + 1
          local batch = assert(batches[index])
          -- A reply that is cut or no JSON raises; one more try is cheap.
          for try = 1, 2 do
            local ok, why = pcall(rewrite, index, batch, false)
            if ok and why == nil then break end
            complain(("request %d of %d, try %d: %s"):format(index, #batches, try, tostring(why)))
            if try == 2 or used.limited then
              failed = failed + 1
              break
            end
          end
        end
      end)
    end
  end)

  failed = failed + #batches - next_batch + 1
  complain(("%d edits, %d refused, %d of %d requests failed; %d input and %d output tokens"):format(made, refused,
    failed, #batches, used.input, used.output))
  return if failed > 0 then 1 else 0 end
end

local function ask(got: Flags.Parsed): integer
  if got.values["--via"] ~= "agy" then return ask_with(got) end
  -- The guard closes last, and the signal it caught then ends this process: after the directory is gone.
  local guard <close> = assert(Signal.guard())
  local dir = assert(Fs.mkdtemp("polish-"))
  local ok, code = pcall(ask_with, got, dir, guard)
  local gone, why = Fs.remove_tree(dir)
  if gone == nil then complain(tostring(why)) end
  if not ok then error(code, 0) end
  return code
end

local function apply(got: Flags.Parsed): integer
  local by_path: mut {string: mut {Edit}} = {}
  local paths: mut {string} = {}
  for _, name in ipairs(got.words) do
    for line in assert(Fs.read(name)):gmatch("[^\n]+") do
      local edit = assert(EDIT:into(assert(Json.decode_object(line))))
      local edits = by_path[edit.path]
      if edits == nil then
        by_path[edit.path] = { edit }
        paths[#paths + 1] = edit.path
      else
        edits[#edits + 1] = edit
      end
    end
  end
  local lost = 0
  for _, path in ipairs(paths) do
    local done = Text.applied(path, assert(Fs.read(path)), by_path[path] or {})
    for _, why in ipairs(done.left) do
      complain(why)
    end
    lost = lost + #done.left
    assert(Fs.write(path, done.text))
  end
  return if lost > 0 then 1 else 0 end
end

local KIND <const>: Flags.Option = { value = "kind", about = "only prose of this kind", choices = { "doc", "message", "comment" } }

local commands: {string: Flags.Command} = {
  list = {
    about = "list the files with prose, the most words first",
    usage = "[--kind <kind>] [<path> ...]",
    spec = { ["--kind"] = KIND },
    run = list,
  },
  ask = {
    about = "ask the model for clearer words, and write its edits to a file",
    usage = "-o <file> [options] [<path> ...]",
    spec = {
      ["--kind"] = KIND,
      ["-o"] = { value = "file", about = "where to write the edits, one JSON object a line", required = true },
      ["--via"] = { value = "way", about = "the Gemini API (default), or the Antigravity CLI on your subscription",
        choices = { "api", "agy" } },
      ["--model"] = { value = "name", about = "the Gemini model (default: neon)" },
      ["--effort"] = { value = "level", about = "how hard the model thinks (default: medium)",
        choices = { "low", "medium", "high" } },
    },
    run = ask,
  },
  apply = {
    about = "write the edits of a file in place of the old text",
    usage = "<file> ...",
    run = apply,
  },
}

return function(argv: {string}): integer
  local ran, why = Flags.dispatch(argv, 1, commands, "polish")
  if ran == nil then
    complain(tostring(why))
    return 2
  end
  if ran.help ~= "" then say(ran.help) end
  return ran.code
end
