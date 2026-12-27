--- The checks of the tree that read its sources as text, run together over sources read once, with what they said kept in
--- the check memo ([`internal.build.check_memo`]). What the checks of one file at a time said is kept by the file's path and
--- text, so a run lexes and parses for them only the files that changed. Two are kept whole: the copied helpers, looked
--- for again in every test and fixture once one of those changed, and the Teal under `internal/ci/testdata`, all compiled again once
--- a file of it changed.
local type Sqlite = require("cosmic.sqlite")
local _ = require("internal.build.reads.all")
local MarkedFiles = require("internal.build.marked_files")
local check_memo = require("internal.build.check_memo")
local tree_ci = require("internal.build.tree_checks.ci")
local tree_common = require("internal.build.tree_checks.common")
local tree_readers = require("internal.build.tree_checks.readers")
local tree_tests = require("internal.build.tree_checks.tests")

local record tree_scans
end

local record FileCheck
  --- The word its findings are told under.
  word: string
  of: function(file: string, text: string): {string}
end

--- Each check of one file's text, in the order their findings are told.
local FILE_CHECKS: {FileCheck} = {
  { word = "package", of = function(file: string, text: string): {string}
    return tree_readers.package_readers(file, text)
  end },
  { word = "loaders", of = function(file: string, text: string): {string}
    return tree_readers.text_loaders(file, text)
  end },
  { word = "cache names", of = function(file: string, text: string): {string}
    return tree_readers.cache_names(file, text)
  end },
  { word = "sent descriptors", of = function(file: string, text: string): {string}
    return tree_readers.descriptor_senders(file, text)
  end },
  { word = "doc tags", of = function(file: string, text: string): {string}
    return tree_readers.doc_tags(file, text)
  end },
  { word = "markers", of = MarkedFiles.refused },
  { word = "early returns", of = tree_tests.test_returns },
  { word = "programs", of = tree_tests.undeclared_programs },
}

--- The kind of row that holds what the checks said.
local KIND <const> = "scan"

--- The lines `made` gives, or those `memo` holds under `key`; without a memo, they are made.
local function kept_lines(memo: Sqlite.Handle?, key: string, made: function(): {{string}}): {{string}}
  if memo == nil then return made() end
  local text = check_memo.get(memo, KIND, key)
  if text ~= nil then return check_memo.decode(text) end
  local rows = made()
  check_memo.put(memo, KIND, key, check_memo.encode(rows))
  return rows
end

--- What the checks that read the tree's sources as text find under `root`, each line after the word of its check, kept
--- in `memo` where it is given. `declared` names what the standard library declares, which the Teal under `internal/ci/testdata` is
--- compiled against; without it, that Teal is compiled each run.
function tree_scans.run(root: string, memo?: Sqlite.Handle, declared?: string): {string}
  local kept: Sqlite.Handle? = nil
  local salt = ""
  if memo ~= nil then
    local prepared, _ = check_memo.prepare(memo, KIND)
    if prepared then
      kept = memo
      salt = check_memo.salt(root, { "internal/build/tree_checks/scans.tl" }, "scan 3")
    end
  end
  local out: mut {string} = {}
  local testdata = tree_ci.testdata_of(root)
  local ci_memo = if declared ~= nil then kept else nil end
  local ci_key = check_memo.key(salt, "ci testdata", (declared or "") .. "\0" .. tree_ci.testdata_key(testdata))
  if ci_memo == nil or check_memo.get(ci_memo, KIND, ci_key) == nil then
    local found = tree_ci.ci_testdata(root, testdata)
    for _, line in ipairs(found) do
      out[#out + 1] = "ci testdata: " .. line
    end
    -- Only a pass is kept: a finding can be of the tool, one that carries no declarations, and not of the files.
    if ci_memo ~= nil and #found == 0 then check_memo.put(ci_memo, KIND, ci_key, "") end
  end
  local sources, trouble = tree_common.sources_of(root)
  if sources == nil then
    if kept ~= nil then check_memo.finish(kept, KIND, true) end
    out[#out + 1] = "reading the sources: " .. trouble
    return out
  end
  local by_check: mut {string: mut {string}} = {}
  -- The helpers of one file are compared with every other's, so what is found of them is kept for all these files at once.
  local with_helpers: mut {{string}} = {}
  local helper_keys: mut {string} = {}
  for _, entry in ipairs(sources) do
    local file, text = tree_common.nth(entry, 1), tree_common.nth(entry, 2)
    local key = if kept ~= nil then check_memo.key(salt, file, text) else "" end
    if tree_tests.holds_helpers(file, text) then
      with_helpers[#with_helpers + 1] = entry
      helper_keys[#helper_keys + 1] = key
    end
    for _, row in ipairs(kept_lines(kept, key, function(): {{string}}
      local rows: mut {{string}} = {}
      for _, check in ipairs(FILE_CHECKS) do
        for _, line in ipairs(check.of(file, text)) do
          rows[#rows + 1] = { check.word, line }
        end
      end
      return rows
    end)) do
      local word = row[1] or ""
      local lines: mut {string} = by_check[word] or {}
      by_check[word] = lines
      lines[#lines + 1] = row[2] or ""
    end
  end
  for _, check in ipairs(FILE_CHECKS) do
    for _, line in ipairs(by_check[check.word] or {}) do
      out[#out + 1] = check.word .. ": " .. line
    end
  end
  for _, row in ipairs(kept_lines(kept, check_memo.key(salt, "copied helpers", table.concat(helper_keys, "\0")),
      function(): {{string}}
        local rows: mut {{string}} = {}
        for _, line in ipairs(tree_tests.test_clones(with_helpers)) do
          rows[#rows + 1] = { line }
        end
        return rows
      end)) do
    out[#out + 1] = "copied helpers: " .. (row[1] or "")
  end
  if kept ~= nil then check_memo.finish(kept, KIND) end
  return out
end

return tree_scans
