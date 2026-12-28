--- Which files may hold a marker ([`internal.build.markers`]). A marker lets a finding of the checker stand, so outside the tests it is
--- one of the few places where cosmic trusts itself: each file with one is a row of [`ROWS`], with the codes it holds and why the
--- checker cannot be shown them. Every other file has its findings fixed. A test may hold any marker: many pass a wrong
--- value on purpose. A row limits the codes and not how many markers hold them: a new one in a listed file is for the review. That each marker holds a finding is judged elsewhere ([`internal.build.ceilings`]).
local Fs = require("cosmic.fs")
local Markers = require("internal.build.markers")

local record MarkedFiles
  --- What is wrong with the markers of `text`, the source of `file` (its path under the root): a line for each marker's
  --- code that the file has no row for, and for each code of its row that no marker holds.
  refused: function(file: string, text: string): {string}

  --- A line for each file with a row that the tree at `root` does not hold: a row left behind would let a new file of that
  --- name hold markers unasked.
  absent: function(root: string): {string}
end

local record Row
  codes: {string}
  why: string
end

--- A module the C loader hands its raw C functions as the second value of `...`, which has no type.
local HANDED <const>: Row = {
  codes = { "any_use", "cast_refused" },
  why = "the loader hands it raw C functions as a value of `...`, which has no type",
}

--- A command that sets the global `arg` for the program it runs.
local ARG <const> = "writes the global `arg` of the program it runs, by a cast of `_G`"

--- The files that may hold a marker, by path.
local ROWS <const>: {string: Row} = {
  ["cmd/cosmic/dispatch.tl"] = { codes = { "cast_refused", "unchecked_binding" }, why = ARG },
  ["cmd/cosmic/invoke.tl"] = { codes = { "field_fixed" },
    why = "replaces system functions for a command that runs in this process, then restores them" },
  ["cosmic/coverage.tl"] = HANDED,
  ["cosmic/fuzz.tl"] = HANDED,
  ["cosmic/json.tl"] = { codes = { "is_on_record" },
    why = "distinguishes an object from an array in a decoded value without re-reading its items" },
  ["cosmic/load.tl"] = { codes = { "cast_refused" },
    why = "gives what a file returned the type that the checker has just checked the file against" },
  ["cosmic/shape.tl"] = { codes = { "cast_refused" }, why = "gives a value the type whose shape it has just checked" },
  ["cosmic/store.tl"] = HANDED,
  ["internal/build/artifact.tl"] = HANDED,
  ["internal/build/assertions.tl"] = { codes = { "any_use", "cast_refused", "unchecked_binding", "overload_value" },
    why = HANDED.why .. "; it keeps Lua's `assert` intact and replaces the globals `assert` and `must` by casting `_G`" },
  ["internal/build/confine.tl"] = { codes = { "field_fixed" },
    why = "wraps the process-start function to record what the worker's sandbox refused, then restores it" },
  ["internal/build/coverage_hits.tl"] = HANDED,
  ["internal/build/removed_fix.tl"] = { codes = { "is_on_record" },
    why = "checks a function by its type, whose parameters cannot be checked at run time" },
  ["internal/cosmic/volume_calls.tl"] = { codes = { "field_fixed" },
    why = "handles system calls for files on a mounted volume, then restores the system functions" },
  ["internal/build/standalone.tl"] = { codes = { "is_on_record", "cast_refused", "unchecked_binding" },
    why = ARG .. "; and checks a program's `main` by its type" },
  ["internal/build/syntax_match.tl"] = { codes = { "any_use" },
    why = "gives a parsed tree node its type based on the kind it just read" },
  ["internal/build/test_worker.tl"] = { codes = { "any_use", "cast_refused", "unchecked_binding", "is_on_record" },
    why = HANDED.why .. "; it compares globals before and after a test by casting `_G`, and checks a test by its type" },
}

--- Whether `file` is a test's, whose markers nothing limits.
local function of_tests(file: string): boolean
  return file:sub(-8) == "_test.tl" or ("/" .. file):find("/testdata/", 1, true) ~= nil
end

function MarkedFiles.refused(file: string, text: string): {string}
  local out: mut {string} = {}
  local row = ROWS[file]
  if of_tests(file) or (row == nil and not Markers.mentions(text)) then return out end
  local left: mut {string: boolean} = {}
  if row ~= nil then
    for _, code in ipairs(row.codes) do
      left[code] = true
    end
  end
  local allowed: mut {string: boolean} = {}
  for code in pairs(left) do
    allowed[code] = true
  end
  for _, mark in ipairs(Markers.read(text, file).marks) do
    for _, segment in ipairs(mark.segments) do
      for _, code in ipairs(segment.codes) do
        left[code] = nil
        if allowed[code] ~= true then
          out[#out + 1] = file .. ":" .. tostring(mark.at) .. ": a marker holds " .. code ..
            ", and this file may hold none: fix the finding (internal/build/marked_files.tl lists the files that may)"
        end
      end
    end
  end
  local unheld: mut {string} = {}
  for code in pairs(left) do
    unheld[#unheld + 1] = code
  end
  table.sort(unheld)
  for _, code in ipairs(unheld) do
    out[#out + 1] = file .. ": internal/build/marked_files.tl lets it hold " .. code .. ", and no marker does: take the code off its row"
  end
  return out
end

function MarkedFiles.absent(root: string): {string}
  local out: mut {string} = {}
  for file in pairs(ROWS) do
    local found, _ = Fs.stat(root .. "/" .. file)
    if found == nil then
      out[#out + 1] = file .. " is not in the tree: take its row out of internal/build/marked_files.tl"
    end
  end
  table.sort(out)
  return out
end

return MarkedFiles
