--- @public
--- Checks a file you wrote by its type so that what reads it next finds it sound. A data file is read as its module
--- reads it, and nothing runs.
---
---     local Check = require("cosmic.check")
---     assert(Fs.write("rows.csv", "name,count\nwidget,3\n"))
---     assert(Check.file("rows.csv"))
---
--- The type comes from the file extension, ignoring case:
---
--- - `.json`: one JSON value ([`Json.check`]).
--- - `.jsonl` and `.ndjson`: one JSON value per line ([`Json.decode_lines`]).
--- - `.csv` and `.tsv`: records each as wide as the header ([`Csv.table`]). A header alone or empty text passes.
--- - `.tl`: checked by the `teal` function in [`Check.Options`], and fails without one, so that a program that checks
---   only data does not carry the checker ([`cosmic.teal`]).
---
--- Any other type is refused before the file is read. [`Check.Options`] can set `kind` to name the type instead of
--- using the extension. [`Check.has`] reports whether a path or type has a check.

local Csv = require("cosmic.csv")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")

local record Check
  --- Checks the Teal text of a file and returns the checker's lines, or none when it passes.
  type Teal = function(path: string, text: string): {string}

  --- How [`Check.file`] reads a `.tl` file.
  record Options
    --- Checks a `.tl` file's text; a `.tl` file fails without it.
    teal?: Check.Teal
    --- The type to check as, in place of the path's extension: "tl", "json", "jsonl", "ndjson", "csv" or "tsv".
    kind?: string
  end
end

--- Returns true when `text` is one JSON value per line, as [`Json.decode_lines`] reads them, or nil and a Failure.
local function json_lines(text: string): (true) | (nil, Failure)
  local _, why = Json.decode_lines(text)
  if why ~= nil then return nil, why end
  return true
end

--- Readers for each data file type, keyed by lower-case type name. Each returns true, or nil and a Failure.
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

--- Returns whether `path` has a check, using its extension or `kind` as [`Check.file`] takes it (ignoring a leading
--- dot and case). Returns true for tl, json, jsonl, ndjson, csv and tsv. Reads nothing; a tl file still needs the
--- caller's checker.
function Check.has(path: string, kind?: string): boolean
  local k = (path:match("%.([%w]+)$") or ""):lower()
  if kind ~= nil then k = kind:lower():gsub("^%.", "") end
  return k == "tl" or readers[k] ~= nil
end

--- Checks `path` according to its type and returns true if it passes. Otherwise returns nil and a Failure with `path`
--- and the module's reason, or the checker's lines for a `.tl` file. Also fails if:
---
--- - the type has no check, or `opts` gives a `kind` that names none (checked before reading any bytes)
--- - `path` cannot be opened
--- - the type is `.tl` and `opts` gives no checker
function Check.file(path: string, opts?: Check.Options): (true) | (nil, Failure)
  local kind = (path:match("%.([%w]+)$") or ""):lower()
  local teal: Check.Teal? = nil
  if opts ~= nil then
    teal = opts.teal
    local given = opts.kind
    if given ~= nil then
      kind = given:lower():gsub("^%.", "")
      if kind ~= "tl" and readers[kind] == nil then
        return nil, Failure.new("check: " .. path .. ": no type " .. given .. "; the types are tl, json, jsonl, ndjson, csv and tsv")
      end
    end
  end
  local read = readers[kind]
  if kind ~= "tl" and read == nil then
    return nil, Failure.new("check: " .. path .. ": no check for this type; it checks .tl, .json, .jsonl, .ndjson, .csv " ..
        "and .tsv files, or name the type: Check.file(path, { kind = \"json\" })")
  end
  if kind == "tl" and teal == nil then
    return nil, Failure.new("check: " .. path .. ": no checker is set: a .tl file uses the checker its " ..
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
