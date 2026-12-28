--- Lists the `meta` rows of a program's carried database and of a projection (`o/cosmic.db`) that a test key leaves
--- out ([`internal.build.declared_key`]). Each entry lists every module that reads the row by its quoted name and
--- explains why none of those reads can turn a verdict. Any row not listed here is held by the key of a test that
--- runs the program or declares the projection. The tree check "left-out meta readers"
--- ([`internal.build.tree_checks.readers`]' `left_out_readers`) refuses a module that quotes a row's name and is not
--- in its `readers`, and refuses a listed reader that does not quote it. A new reader must therefore be justified
--- here before a verdict can turn on it.
---
--- Reads through a computed name ([`Store.meta`] of a variable, a key bound as a parameter, or a scan of every row)
--- are not seen. [`internal.build.tree_checks.readers`]' `meta_readers` refuses such a [`Store.meta`] read where it
--- guards a held group. Tests and fixtures are not counted as readers. They read their own fixture's row, compare a
--- program's row with the same program's, or check only whether the row exists.
---
--- A key leaves out a row completely, including its presence, which affects any reader that checks whether the row
--- exists ([`Store.booting`]). Every projection the build writes carries all of these rows, and every tool carries
--- `boot_hash` and `built_from` (internal.build.writer's `carried_meta` and its signatures). Presence therefore moves
--- with the writer that made it, which the key already holds. `released_as` exists only in a release tool, and its
--- single reader at run time only prints it.

local record meta_keys
  --- Why a row is left out of a key.
  enum Class
    --- Changes with any edit to the tree rather than with what the program does. Left out whole.
    "tree_wide"
    --- Names the checkout the program or projection was built in. Left out except when it is "/tree", the root a
    --- sandboxed worker sees.
    "placed"
  end

  record Row
    key: string
    class: Class
    --- Every module that quotes `key`, except tests and fixtures: the writer and every reader `why` covers.
    readers: {string}
    --- Why no reader turns a verdict on the row.
    why: string
  end

  --- Every left-out row, by its key's order.
  rows: {Row}
end

--- Why the readers of a tree-wide row turn no verdict on it.
local tree_wide_why <const> = "read at run time only to compare with a value in the same database, or with " ..
  "a tree's fingerprint (at test time the tree the binary was built from, since a stale tool rebuilds before " ..
  "tests, or refuses); in a fixture a tree of the test's own, whose fingerprint matches only a tree holding " ..
  "every file of the tool's trees, each of which that test would declare and its key hold -- or to name a cache " ..
  "entry or version, or to print it. None turns a verdict"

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
      ". internal.build.reboot compares it with the fingerprint of cosmic's own tree. The writer and " ..
      "the analyzer's identity (`analyzer_identity`) check the same of the tree, and name the binary by it only " ..
      "where it carries no source for the code they name; standalone and embed, and the link index where the binary records no " ..
      "digest of its docs, name a cache entry by it, and bom a version; `Store.booting` asks only whether there is one, which moves with the writer; an unsandboxed verdict's identity (internal.build.test) names " ..
      "it, whereas a sandboxed key does not. internal.ci.fixture writes it into its own fixture database",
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
      "`standing_of`), which \"/tree\" is and which is kept. A refusal prints it, a path no test can assert on " ..
      "since each checkout has a path of its own. An unsandboxed worker sees the real path, and its " ..
      "key holds where the tree is. internal.ci.artifact_row and eval.artifact_row set or remove it in a copy of an " ..
      "artifact, as CI and the eval place one. internal.build.page_tool sets it in the copy of its program it puts in a tree's place",
  },
  {
    key = "projected", class = "tree_wide",
    readers = {
      "internal.build.closure_store", "internal.build.fix", "internal.build.run_stamp", "internal.build.tree_checks", "internal.build.writer",
    },
    why = "the signature of the whole projection, which an edit to a test moves. The writer reads it from a " ..
      "projection it wrote to skip writing the same one again. Fix, the tree checks, run stamps and the kept basis of a " ..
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
      "internal.ci.artifact_row write it and refuses to publish a tool that names another tag. eval.artifact_row is the same code. `uname -r` of the shell and `cosmic --version` " ..
      "print it beside the digest of the file's bytes, a value no key holds either",
  },
}

--- Returns the SQL condition over a `meta` row's `key` and `value` for the rows a key holds. It includes every row
--- except the tree-wide rows, and includes `built_from` only when its value is "/tree".
-- TODO: hold the other fixed roots a worker sees the same way "/tree" is held, once a nested run that shares a
-- verdict cache with its parent is known to be placed at one. Today only a checkout at one of those roots, which CI
-- and `bin/zig build boot` never make, could key alike and behave differently.
function meta_keys.held(): string
  local wide, placed: mut {string}, mut {string} = {}, {}
  for _, row in ipairs(meta_keys.rows) do
    local quoted = "'" .. row.key .. "'"
    if row.class == "tree_wide" then wide[#wide + 1] = quoted else placed[#placed + 1] = quoted end
  end
  return "key NOT IN (" .. table.concat(wide, ", ") .. ") AND NOT (key IN (" .. table.concat(placed, ", ") ..
    ") AND value <> '/tree')"
end

--- Returns the SQL condition over a `meta` row's `key` for the rows that move with the tool's own code: identities of
--- its writer, checker and harness, the digest of its library's docs, and its stamps. Few runs of the tool read any
--- of these rows, and a process reports each row it reads by name (core/store.c's `watch_binary`), so what a test
--- read of the program can keep them separate ([`internal.build.declared_key`]'s `ProgramParts`). None of them
--- is a row that a core reads before it watches (those are `main` and `core_sha256`, core/main.c).
function meta_keys.moving(): string
  return "key IN ('compiled_by', 'library_docs', 'stamp_analyzer', 'stamp_coded', 'stamp_extras', " ..
    "'stamp_harness', 'stamp_of', 'stamper', 'writer', 'written_by')"
end

return meta_keys
