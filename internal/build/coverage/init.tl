--- Turns one run's collected line hits into one module's own map of
--- executable lines, hit or not. [`internal.build.test`] opens one coverage window
--- per test, plus one for each module's one-time load code, and merges
--- every window's hits into one whole-run table before calling this
--- module, which sees only that table.

local Coverage = require("cosmic.coverage")
local Sqlite = require("cosmic.sqlite")
local syntax_lines = require("internal.build.coverage.syntax_lines")
local importer = require("internal.build.importer")

local type Module = importer.Module

local record coverage
  --- One module's own executable lines, hit (true) or not (false).
  type LineHits = {integer: boolean}
end

--- Returns a map of every executable line in `m`'s own source, hit (true) or not (false), or nil and an error message
--- if the source does not parse. Callers write this form into `build.db`, where the `coverage` view has one row per
--- line, so unhit lines can be named and a percentage is a plain count over the result (`hit`/`#total`).
---
--- The lines come from [`syntax_lines.executable_cached`], keyed by `m.source_hash` in `db`'s `executable` table. The
--- build's parse of the source fills that table, so a module is not parsed again for coverage. If the source fails to
--- parse (unexpected, because `m` holds only source that compiled earlier in the run), this returns the parse failure
--- rather than a made-up count.
---
--- The lines are those of the checker's syntax tree over the text it read ([`internal.build.coverage.syntax_lines`]).
--- `db` is the working database ([`work.open`]'s `.db`). `hits` maps each module import path to its hit lines.
function coverage.lines_of(db: Sqlite.Handle, m: Module, hits: Coverage.Hits): coverage.LineHits?, string
  local executable, trouble = syntax_lines.executable_cached(db, m.source_hash, m.source, m.file)
  if executable == nil then
    return nil, trouble
  end
  local hit_lines = hits[m.path] or {}
  local out: mut {integer: boolean} = {}
  for line in pairs(executable) do
    out[line] = hit_lines[line] == true
  end
  return out, ""
end

return coverage
