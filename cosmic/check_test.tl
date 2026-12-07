--- [`cosmic.check`]: a file is checked by its type, as its module reads it.
local Check = require("cosmic.check")
local Fs = require("cosmic.fs")

local function test_data_files_pass_and_fail_by_type(tmp: string)
  local function put(name: string, text: string): string
    local path = tmp .. "/" .. name
    assert(Fs.write(path, text))
    return path
  end
  assert(Check.file(put("good.json", "{\"a\": [1, 2]}")))
  local _, bad = Check.file(put("bad.json", "{\"a\": "))
  assert(tostring(bad):find("bad.json does not pass: ", 1, true) ~= nil, tostring(bad))
  assert(Check.file(put("rows.jsonl", "{\"a\":1}\n{\"a\":2}\n")))
  assert(Check.file(put("rows.ndjson", "{\"a\":1}\n")))
  local _, badlines = Check.file(put("bad.ndjson", "{\"a\":1}\n{\n"))
  assert(badlines ~= nil)
  assert(Check.file(put("good.csv", "name,count\nwidget,3\n")))
  assert(Check.file(put("head.csv", "name,count\n")))
  local _, short = Check.file(put("short.csv", "name,count\nwidget\n"))
  assert(tostring(short):find("short.csv does not pass: ", 1, true) ~= nil, tostring(short))
  assert(Check.file(put("good.TSV", "a\tb\n1\t2\n")))
  local _, wide = Check.file(put("wide.tsv", "a\tb\n1\n"))
  assert(wide ~= nil)
end

local function test_other_types_are_refused_before_a_read(tmp: string)
  local _, why = Check.file(tmp .. "/missing.txt")
  assert(tostring(why):find("missing.txt: no check for this type; it checks .tl, .json", 1, true) ~= nil, tostring(why))
  local _, none = Check.file(tmp .. "/none.json")
  assert(tostring(none):find("check: ", 1, true) == 1, tostring(none))
end

local function test_a_named_type_stands_in_for_the_extension(tmp: string)
  local path = tmp .. "/answer.txt"
  assert(Fs.write(path, "a,b\n1,2\n"))
  assert(Check.file(path, { kind = "csv" }))
  assert(Check.file(path, { kind = ".CSV" }))
  local _, bad = Check.file(path, { kind = "json" })
  assert(tostring(bad):find("answer.txt does not pass: ", 1, true) ~= nil, tostring(bad))
  local json = tmp .. "/rows.json"
  assert(Fs.write(json, "a\tb\n1\t2\n"))
  assert(Check.file(json, { kind = "tsv" }))
end

local function test_an_unknown_type_fails_listing_the_types(tmp: string)
  local _, none = Check.file(tmp .. "/missing.txt", { kind = "yaml" })
  assert(tostring(none):find("no type yaml; the types are tl, json, jsonl, ndjson, csv and tsv", 1, true) ~= nil,
    tostring(none))
  local _, why = Check.file(tmp .. "/missing")
  assert(tostring(why):find("or name the type: Check.file(path, { kind = \"json\" })", 1, true) ~= nil, tostring(why))
end

local function test_has_says_which_paths_have_a_check()
  assert(Check.has("a.json"))
  assert(Check.has("dir/b.TSV"))
  assert(Check.has("c.tl"))
  assert(not Check.has("answer.txt"))
  assert(not Check.has("noext"))
  assert(Check.has("answer.txt", "csv"))
  assert(Check.has("answer.txt", ".NDJSON"))
  assert(Check.has("answer", "tl"))
  assert(not Check.has("a.json", "yaml"))
end

local function test_a_tl_file_is_checked_by_the_hook(tmp: string)
  local path = tmp .. "/x.tl"
  assert(Fs.write(path, "local x = 1\n"))
  local _, without = Check.file(path)
  assert(tostring(without):find("no checker answers here", 1, true) ~= nil, tostring(without))
  local seen = ""
  assert(Check.file(path, { teal = function(p: string, text: string): {string}
    seen = p .. ":" .. text
    return {}
  end }))
  assert(seen == path .. ":local x = 1\n", seen)
  local _, lines = Check.file(path, { teal = function(_p: string, _t: string): {string}
    return { "1: bad", "2: worse" }
  end })
  assert(tostring(lines):find("x.tl does not pass:\n1: bad\n2: worse", 1, true) ~= nil, tostring(lines))
end
