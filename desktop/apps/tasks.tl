--- The tasks of tasks.md, a list in Markdown: `- [ ] call the plumber`, and `- [x]` for one that is done. The person, their
--- shell and their agents all write that file, and this window follows it. What else is in it stays as it is; its headings
--- part the list.
local sys = require("cosmic.sys")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Ui = require("cosmic.ui")

local TASKS <const> = "tasks.md"

--- What the window shows: which tasks, and what is typed for a new one.
local shown, typed, trouble = "Open", "", ""

--- The lines of the file; none where there is no file yet. Raises where it cannot be read, so that no change is made to it.
local function lines(): mut {string}
  local all: mut {string} = {}
  local text, why = Fs.read(TASKS)
  if text == nil and why.errno ~= sys.ENOENT then error(why) end
  for line in String.lines(text or "") do
    all[#all + 1] = line
  end
  -- What comes after the last end of a line is none.
  if all[#all] == "" then table.remove(all) end
  return all
end

--- Whether the task of `line` is done, and its words; nil where it is no task.
local function task(line: string): (boolean, string) | (nil)
  local mark, words = line:match("^%s*[-*] %[([ xX])%] (.*)$")
  if mark == nil or words == nil then return nil end
  return mark ~= " ", words
end

--- Writes the file anew, as `edit` changes its lines. It is read right before, as others write it too.
local function change(edit: function(all: mut {string}))
  local all = lines()
  edit(all)
  local _, why = Fs.write(TASKS, if #all > 0 then table.concat(all, "\n") .. "\n" else "" end)
  trouble = if why ~= nil then why.message else "" end
end

--- Puts `now` in the place of the line `was`, or takes that away where `now` is nil. One that is there no more stays gone.
local function replace(was: string, now?: string)
  change(function(all: mut {string})
    for i, line in ipairs(all) do
      if line == was then
        table.remove(all, i)
        if now ~= nil then table.insert(all, i, now) end
        return
      end
    end
  end)
end

local function add()
  local words = String.trim(typed)
  if words == "" then return end
  -- Below the last task, so a list with headings goes on where it ends.
  change(function(all: mut {string}) all[#all + 1] = "- [ ] " .. words end)
  if trouble == "" then typed = "" end
end

local function row(line: string, done: boolean, words: string, nth: integer): Ui.Node
  return Ui.keyed(line .. " " .. tostring(nth), Ui.row({
    Ui.check(words, done, function(on: boolean)
      replace(line, (line:gsub("%[[ xX]%]", if on then "[x]" else "[ ]" end, 1)))
    end, if done then "done" else nil end),
    Ui.button("Remove", function() replace(line) end),
  }))
end

local function draw(): Ui.Node
  local list: mut {Ui.Node} = {}
  local all, done, heading = 0, 0, ""
  local seen: mut {string: integer} = {}
  for _, line in ipairs(lines()) do
    local is_done, words = task(line)
    if is_done == nil then
      heading = line:match("^#+%s+(.*)$") or heading
    else
      all = all + 1
      if is_done then done = done + 1 end
      local nth = (seen[line] or 0) + 1
      seen[line] = nth
      if shown == "All" or (shown == "Done") == is_done then
        if heading ~= "" then list[#list + 1] = Ui.text(heading, "strong") end
        heading = ""
        list[#list + 1] = row(line, is_done, words, nth)
      end
    end
  end
  if #list == 0 then
    list[1] = Ui.text(if all == 0 then "No tasks yet. They are kept in tasks.md, which your agent can write too."
      elseif shown == "Done" then "None is done yet."
      else "All done." end, "soft")
  end
  return Ui.column({
    Ui.row({
      Ui.field("", typed, {
        hint = "A new task",
        change = function(text: string) typed = text end,
        enter = function(text: string)
          typed = text
          add()
        end,
      }),
      Ui.button("Add", add, { main = true, off = String.trim(typed) == "" }),
    }),
    Ui.row({
      Ui.choice("", { "Open", "Done", "All" }, shown, function(value: string) shown = value end),
      Ui.meter(("%d of %d done"):format(done, all), if all == 0 then 0 else done / all end),
    }),
    Ui.text(trouble, "bad"),
    Ui.column(list),
  })
end

Ui.run({ title = "Tasks", draw = draw })
