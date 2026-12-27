--- The `meta` rows of a program's carried database, and of a projection
--- (`o/cosmic.db`), that a key of a test leaves out
--- ([`internal.build.declared_key`]), each with every module that reads it
--- by its quoted name and why none of those reads can turn a verdict. A
--- row not named here is held: a key of a test that runs the program, or
--- declares the projection, holds it. The tree check "left-out meta
--- readers" ([`internal.build.tree_checks.readers`]' `left_out_readers`)
--- refuses a module that quotes a row's name and is not among its
--- `readers`, and a reader that no longer quotes it, so a new reader is
--- argued here before a verdict can turn on it.
---
--- A read through a name the code computes ([`Store.meta`] of a
--- variable, a key bound as a parameter, a scan of every row) is not seen;
--- [`internal.build.tree_checks.readers`]' `meta_readers` refuses one of
--- [`Store.meta`] where it guards a held group. Tests and fixtures are no
--- readers: one reads its own fixture's row, compares a program's with the
--- same program's, or asks only whether the row is there.
---
--- A key leaves a row out whole, its presence too: a reader that asks
--- whether it is there ([`Store.booting`]) turns on
--- that. Every projection the build writes carries each of them, and
--- every tool `boot_hash` and `built_from` (internal.build.writer's
--- `carried_meta` and its signatures), so presence moves with what the
--- key holds: the writer that made it. `released_as` is in a release's
--- tool alone, and its one reader at run time only prints it.

local record meta_keys
  --- Why a row is left out of a key.
  enum Class
    --- It moves with any edit to the tree, not with what the program
    --- does: left out whole.
    "tree_wide"
    --- It names the checkout the program or projection was built in: left
    --- out but where it is "/tree", the root a sandboxed worker sees.
    "placed"
  end

  record Row
    key: string
    class: Class
    --- Each module, tests and fixtures apart, that quotes `key`: the
    --- writer, and every reader `why` covers.
    readers: {string}
    --- Why no reader turns a verdict on the row.
    why: string
  end

  --- Every left-out row, by its key's order.
  rows: {Row}
end

--- Why the readers of a tree-wide row turn no verdict on it.
local tree_wide_why <const> = "read at run time only to compare with a value the same database carries, or with " ..
  "a tree's own fingerprint -- at test time the tree the binary was built from (a stale tool rebuilds before it " ..
  "tests, or refuses); in a fixture a tree of the test's own, whose fingerprint matches only a tree holding " ..
  "every file of the tool's trees, each of which that test would declare and its key hold -- or to name a cache " ..
  "entry or a version by it, or to print it: none turns a verdict"

meta_keys.rows = {
  {
    key = "boot_hash", class = "tree_wide",
    readers = {
      "internal.ci.fixture", "cmd.cosmic.bom", "cosmic.store", "internal.build.code_hash", "internal.build.embed", "internal.build.fix",
      "internal.build.fresh_tool", "internal.build.identity",
      "internal.build.link_index", "internal.build.reboot", "internal.build.run_stamp",
      "internal.build.standalone", "internal.build.work", "internal.build.writer",
    },
    why = "a digest of every file of the tool's trees but their tests, " .. tree_wide_why ..
      ". internal.build.reboot compares it with the fingerprint of cosmic's own tree; the writer and " ..
      "the analyzer's identity (`analyzer_identity`) ask the same of the tree, and name the binary by it only " ..
      "where it carries no source for the code they name; standalone and embed, and the link index where the binary records no " ..
      "digest of its docs, name a cache entry by it, and bom a version; `Store.booting` asks only whether there is one, which moves with the writer; an unsandboxed verdict's identity (internal.build.test) names " ..
      "it, which a sandboxed key is not; internal.ci.fixture writes it into a fixture's database of its own",
  },
  {
    key = "built_from", class = "placed",
    readers = {
      "internal.ci.artifact_row", "internal.ci.fixture", "cmd.cosmic.agent_worker", "cmd.cosmic.dispatch", "cmd.cosmic.stale", "cmd.cosmic.version",
      "eval.artifact_row", "internal.build.fresh_tool", "internal.build.identity",
      "internal.build.page_tool", "internal.build.reboot", "internal.build.tree", "internal.build.writer",
    },
    why = "the checkout's own path (internal.build.identity's `record_fingerprint`). A sandboxed worker sees the " ..
      "tree at \"/tree\" and the path it was built at only through /proc mount info, which no test reads, so " ..
      "nothing a worker does turns on it but whether it is the worker's own root (internal.build.tree's " ..
      "`standing_of`), which \"/tree\" is, and which is kept; a refusal prints it, a path no test can assert on, " ..
      "since each checkout has a path of its own. An unsandboxed worker sees the real path, and its " ..
      "key holds where the tree is. internal.ci.artifact_row and eval.artifact_row set or remove it in a copy of an " ..
      "artifact, as CI and the eval place one; internal.build.page_tool sets it in the copy of its program it puts in a tree's place",
  },
  {
    key = "projected", class = "tree_wide",
    readers = {
      "internal.build.closure_store", "internal.build.fix", "internal.build.run_stamp", "internal.build.tree_checks", "internal.build.writer",
    },
    why = "the signature of the whole projection, which an edit to a test moves. The writer reads it from a " ..
      "projection it wrote, to skip writing the same one again; fix, the tree checks, run stamps and the kept basis of a " ..
      "test's store name a memo or a cache entry by it. A tool carries it only where an older writer wrote its database. " ..
      tree_wide_why,
  },
  {
    key = "projected_code", class = "tree_wide",
    readers = { "internal.build.writer" },
    why = "the identity of the code that wrote the projection, less the core's C that writes no byte of one, which " ..
      "the writer reads from a projection it wrote, to start from it after a change to that C alone. " .. tree_wide_why,
  },
  {
    key = "released_as", class = "tree_wide",
    readers = { "internal.ci.artifact_row", "internal.ci.prerelease", "cmd.cosmic.version", "eval.artifact_row", "internal.shell.commands_system" },
    why = "the name a release was published under, which moves with the commit. internal.ci.prerelease has " ..
      "internal.ci.artifact_row write it, and refuses to publish a tool that names another tag; eval.artifact_row is the same code. `uname -r` of the shell and `cosmic --version` " ..
      "prints it beside the digest of the file's bytes, a value no key holds either",
  },
}

--- The SQL condition, over a `meta` row's `key` and `value`, of the rows
--- a key holds: every row but the tree-wide ones, and `built_from` but
--- where it is "/tree".
-- TODO: hold the other fixed roots a worker sees as "/tree" is held,
-- once a nested run that shares a verdict cache with its parent is known
-- to be placed at one: today only a checkout at one of them, which CI
-- and `bin/zig build boot` never make, could key alike and behave
-- differently.
function meta_keys.held(): string
  local wide, placed: mut {string}, mut {string} = {}, {}
  for _, row in ipairs(meta_keys.rows) do
    local quoted = "'" .. row.key .. "'"
    if row.class == "tree_wide" then wide[#wide + 1] = quoted else placed[#placed + 1] = quoted end
  end
  return "key NOT IN (" .. table.concat(wide, ", ") .. ") AND NOT (key IN (" .. table.concat(placed, ", ") ..
    ") AND value <> '/tree')"
end

--- The SQL condition, over a `meta` row's `key`, of the rows that move
--- with the tool's own code: identities of its writer, checker and
--- harness, the digest of its library's docs, and its stamps. Few runs of the tool read one, and a process
--- tells each it reads by name (core/store.c's `watch_binary`), so what a
--- test read of the program can hold them apart
--- ([`internal.build.declared_key`]'s `ProgramParts`). None is one a core
--- reads before it watches (`main` and `core_sha256`, core/main.c).
function meta_keys.moving(): string
  return "key IN ('compiled_by', 'library_docs', 'stamp_analyzer', 'stamp_coded', 'stamp_extras', " ..
    "'stamp_harness', 'stamp_of', 'stamper', 'writer', 'written_by')"
end

return meta_keys
