--- Fuzz properties for [`Text.Buffer`]: whatever two writers and a program do in any order, the text says what the changes said, a writer that is behind loses nothing of the
--- others, all undone and made again is the same text, and a text from [`Text.restore`] goes on as the first one does.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Array = require("cosmic.array")
local Fuzz = require("cosmic.fuzz")
local Test = require("cosmic.test")
local Text = require("cosmic.text")

Test.policy{}

local PIECES <const> = { "a", "b", "\n", "a\n", "é", "😀", "ab\nb\n" }
local WRITERS <const> = { "will", "agent" }

local function gen_text(src: Fuzz.Source, max: integer): string
  local out: mut {string} = {}
  while Fuzz.more(src, #out, max) do
    out[#out + 1] = Fuzz.pick(src, PIECES)
  end
  return table.concat(out)
end

--- A text, and then four fields for each act: what it is, two numbers, and a text.
local function gen_acts(src: Fuzz.Source): string
  local out: mut {string} = { gen_text(src, 10) }
  while Fuzz.more(src, #out // 4, 24) do
    out[#out + 1] = tostring(src:int(0, 11))
    out[#out + 1] = tostring(src:int(0, 40))
    out[#out + 1] = tostring(src:int(0, 6))
    out[#out + 1] = gen_text(src, 4)
  end
  return Fuzz.pack(out)
end

--- `body` with the parts of `change` made in order, or nil where one does not fit.
local function replayed(body: string, change: Text.Change): string?
  for _, part in ipairs(change.parts) do
    if body:sub(part.start, part.start + #part.was - 1) ~= part.was then return nil end
    body = body:sub(1, part.start - 1) .. part.now .. body:sub(part.start + #part.was)
  end
  return body
end

--- Makes one act, and returns the change, or nil where nothing was left to take back.
local function act(text: Text.Buffer, how: integer, one: integer, two: integer, now: string, version: integer, size: integer): Text.Change?
  local writer = Array.at(WRITERS, how % 2 + 1)
  if how < 4 then
    local start = one % (size + 1) + 1
    local stop = math.min(start + two - 1, size)
    -- A writer without a name has just the text of the version.
    if version < text:version() then
      return text:replace(start, stop, now, { version = version })!
    end
    return text:replace(start, stop, now, { by = writer, typed = two < 2 })!
  elseif how < 6 then
    return text:replace(1, 0, now)!
  elseif how < 8 then
    if two >= 3 then return text:set(now, { by = writer })! end
    -- One who named a later version is refused.
    local change, _ = text:set(now, { by = writer, version = version })
    return change
  end
  return if how < 10 then text:undo(writer) else text:redo(writer) end
end

local function fuzz_changes_hold_together(): Fuzz.Target
  return Fuzz.target({
    name = "text changes",
    gen = gen_acts,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local text = Text.new(Array.at(fields, 1))
      local bodies: mut {string} = { text:body() }
      local mark = text:mark(2, 4)
      for i = 2, #fields - 3, 4 do
        local how, one, two = math.tointeger(tonumber(fields[i]))!, math.tointeger(tonumber(fields[i + 1]))!, math.tointeger(tonumber(fields[i + 2]))!
        local before = text:body()
        local version = math.max(text:version() - one % 4, 0)
        local copy = Text.restore(text:save())!
        local change = act(text, how, one, two, Array.at(fields, i + 3), version, #Array.at(bodies, version + 1))
        if change ~= nil and #change.parts > 0 then
          local body = text:body()
          bodies[#bodies + 1] = body
          if replayed(before, change) ~= text:body() then
            return false, "the parts do not make the change"
          end
        elseif text:body() ~= before then
          return false, "a change is not told"
        end
        if how >= 8 then
          act(copy, how, one, two, "", 0, 0)
          if copy:body() ~= text:body() then
            return false, "a saved text does not go on as the first"
          end
        elseif how >= 6 and two >= 3 and text:body() ~= Array.at(fields, i + 3) then
          return false, "set does not make the text"
        end
        if mark.start < 1 or mark.stop < mark.start - 1 or mark.stop > #text:body() then
          return false, "a mark is out of the text"
        end
      end
      for _, writer in ipairs(WRITERS) do
        while text:redo(writer) ~= nil do end
        local whole = text:body()
        local steps = 0
        while text:undo(writer) ~= nil do steps = steps + 1 end
        for _ = 1, steps do
          text:redo(writer)
        end
        if text:body() ~= whole then return false, "all undone and made again is another text" end
      end
      return true, ""
    end,
  })
end

--- A text, and for each of two writers at the same version what they make of it.
local function gen_two(src: Fuzz.Source): string
  return Fuzz.pack({ gen_text(src, 10), gen_text(src, 10), gen_text(src, 10) })
end

local function fuzz_an_undo_leaves_only_the_work_of_the_other(): Fuzz.Target
  return Fuzz.target({
    name = "text undo beside another",
    gen = gen_two,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local base, ours, theirs = Array.at(fields, 1), Array.at(fields, 2), Array.at(fields, 3)
      local text = Text.new(base)
      local _, ours_why = text:set(ours, { by = "will" })
      local _, theirs_why = text:set(theirs, { by = "agent", version = 0 })
      if ours_why ~= nil or theirs_why ~= nil then return false, "a change is refused" end
      local both = text:body()
      text:undo("agent")
      if text:body() ~= ours then
        return false, "the text without the agent is not that of the person"
      end
      text:redo("agent")
      if text:body() ~= both then return false, "the change made again is another one" end
      text:undo("agent")
      text:undo("will")
      if text:body() ~= base then return false, "the person cannot take their work back" end
      return true, ""
    end,
  })
end

--- A text, and what an editor makes of it in steps while an agent changes the same text.
local function fuzz_an_editor_that_does_not_wait_loses_nothing(): Fuzz.Target
  return Fuzz.target({
    name = "text editor that does not wait",
    gen = function(src: Fuzz.Source): string
      local out: mut {string} = { gen_text(src, 8) }
      while Fuzz.more(src, #out, 12) do
        out[#out + 1] = tostring(src:int(0, 3)) .. gen_text(src, 8)
      end
      return Fuzz.pack(out)
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local base = Array.at(fields, 1)
      -- The other text gets what the editor does alone. The agent takes back each thing it does, so both end as the same text.
      local text, alone = Text.new(base), Text.new(base)
      local version = 0
      for i = 2, #fields do
        local how, body = Array.at(fields, i):sub(1, 1), Array.at(fields, i):sub(2)
        if how == "0" then
          -- Now and then it hears what there is.
          version = text:version()
          if text:body() ~= alone:body() then return false, "the texts differ" end
        elseif how == "1" then
          text:replace(1, 0, body, { by = "agent" })!
          text:undo("agent")
        end
        text:set(body, { by = "will", version = version })!
        alone:set(body, { by = "will" })!
        if text:body() ~= alone:body() then return false, "the texts differ" end
      end
      while alone:undo("will") ~= nil do text:undo("will") end
      if text:body() ~= base or alone:body() ~= base then
        return false, "the undo does not give the first text"
      end
      return true, ""
    end,
  })
end

--- The person changes a text of the agent and takes all of that back, while the agent undoes and redoes. Then the agent has the steps that they had before.
local function fuzz_an_undo_gives_all_steps_back(): Fuzz.Target
  return Fuzz.target({
    name = "text steps come back",
    gen = gen_acts,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local text = Text.new(Array.at(fields, 1))
      -- What `writer` has in both lists, as the texts that they lead to.
      local function had(writer: string): string
        local copy = Text.restore(text:save())!
        local out: mut {string} = { copy:body() }
        while copy:undo(writer) ~= nil do out[#out + 1] = copy:body() end
        copy = Text.restore(text:save())!
        while copy:redo(writer) ~= nil do out[#out + 1] = copy:body() end
        return table.concat(out, "\0")
      end
      for i = 2, #fields - 3, 4 do
        local how, one, two = math.tointeger(tonumber(fields[i]))!, math.tointeger(tonumber(fields[i + 1]))!, math.tointeger(tonumber(fields[i + 2]))!
        local before = had("agent")
        -- `will` makes some changes, and takes them back. The agent may undo and redo in between.
        local count = two % 3 + 1
        for n = 1, count do
          text:set(text:body():sub(n + 1) .. tostring(one), { by = "will", typed = one % 2 == 0 })!
          if n == 1 and one % 3 == 0 and text:undo("agent") ~= nil then text:redo("agent")! end
        end
        local whole = text:body()
        while text:undo("will") ~= nil do end
        if had("agent") ~= before then return false, "the steps are other ones" end
        while text:redo("will") ~= nil do end
        if text:body() ~= whole then return false, "the change made again is another one" end
        while text:undo("will") ~= nil do end
        if had("agent") ~= before then return false, "the steps are other ones the second time" end
        if how < 8 then
          local size = #text:body()
          local start = one % (size + 1) + 1
          text:replace(start, math.min(start + two - 1, size), Array.at(fields, i + 3), { by = "agent" })!
        elseif how < 10 then
          text:undo("agent")
        else
          text:redo("agent")
        end
      end
      return true, ""
    end,
  })
end
