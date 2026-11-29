--- @public
--- Checks a file you wrote by its type, so that what reads it next finds it sound: a data file is read as its
--- module reads it, and nothing runs.
---
---     local Check = require("cosmic.check")
---     assert(Fs.write("rows.csv", "name,count\nwidget,3\n"))
---     assert(Check.file("rows.csv"))
---
--- The type is the extension, in any case: `.json` is one value ([`Json.check`]); `.jsonl` and `.ndjson` a value a
--- line ([`Json.decode_lines`]); `.csv` and `.tsv` records each as wide as the header ([`Csv.table`]), where a header
--- alone or no text passes. A `.tl` file is for the checker of whoever calls: this library holds none, so it is
--- checked by the function [`Check.Options`] gives as `teal`, and fails without one. Any other type is refused before
--- it is read.

local Csv = require("cosmic.csv")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")

local record Check
  --- What checks the Teal text of a file: the checker's lines, none where it passes.
  type Teal = function(path: string, text: string): {string}

  --- How [`Check.file`] reads a `.tl` file.
  record Options
    --- Checks a `.tl` file's text; a `.tl` file fails without it.
    teal?: Check.Teal
  end
end

--- true where `text` is JSON values a line each, as [`Json.decode_lines`] reads them; else nil and why.
local function json_lines(text: string): (true) | (nil, Failure)
  local _, why = Json.decode_lines(text)
  if why ~= nil then return nil, why end
  return true
end

--- What reads a data file's text, by its type in lower case: true, or nil and why, as its module reads it.
local readers: {string: function(text: string): (true) | (nil, Failure)} = {
  json = function(text: string): (true) | (nil, Failure) return Json.check(text) end,
  jsonl = json_lines,
  ndjson = json_lines,
  csv = function(text: string): (true) | (nil, Failure)
    local _, why = Csv.table(text)
    if why ~= nil then return nil, why end
    return true
  end,
  tsv = function(text: string): (true) | (nil, Failure)
    local _, why = Csv.table(text, { delimiter = "\t" })
    if why ~= nil then return nil, why end
    return true
  end,
}

--- true where `path` passes the check of its type, as its module says; else nil and why: the one reason the module
--- gives, with `path`, or the checker's lines for a `.tl` path. It fails too where the type has no check (before any
--- bytes are taken), where `path` cannot be opened, or for `.tl` where `options` give no checker.
function Check.file(path: string, options?: Check.Options): (true) | (nil, Failure)
  local kind = (path:match("%.([%w]+)$") or ""):lower()
  local teal: Check.Teal? = nil
  if options ~= nil then teal = options.teal end
  local read = readers[kind]
  if kind ~= "tl" and read == nil then
    return nil, Failure.new("check: " .. path .. ": no check for this type; it checks .tl, .json, .jsonl, .ndjson, .csv " ..
        "and .tsv files")
  end
  if kind == "tl" and teal == nil then
    return nil, Failure.new("check: " .. path .. ": no checker answers here: a .tl file is checked by the checker its " ..
        "caller gives")
  end
  local text, why = Fs.read(path)
  if text == nil then return nil, Failure.new("check: " .. tostring(why)) end
  if teal ~= nil and kind == "tl" then
    local lines = teal(path, text)
    if #lines > 0 then
      return nil, Failure.new("check: " .. path .. " does not pass:\n" .. table.concat(lines, "\n"))
    end
    return true
  end
  if read == nil then return nil, Failure.new("check: " .. path .. ": no check for this type") end
  local _, bad = read(text)
  if bad ~= nil then
    return nil, Failure.new("check: " .. path .. " does not pass: " .. tostring(bad))
  end
  return true
end

return Check
