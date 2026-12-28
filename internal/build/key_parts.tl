--- The parts of a verdict key that a worker also uses: how a contribution is framed ([`key_part`]), how a path names
--- the tree ([`tree_name`]), and which modules read a `meta` row a worker is not always given (`meta_readers`,
--- [`reads_meta`]), including the compiler's identity ([`reads_compiler`]). internal.build.declared_key computes a
--- key from these parts and exports the compiler's readers as its own, so callers do not need to know they live here.
--- A worker (internal.build.test_worker) imports them from here, avoiding the other dependencies needed to compute a
--- full key: the artifact, the core image, the launcher, and SQLite.
---
--- Nothing here is called through a table that a test can replace after this module loads (which happens before any
--- test loads). Both [`Fs.relative`] and the core's hexadecimal helpers are captured as locals at load time.

local Fs = require("cosmic.fs")
local raw_text = require("internal.cosmic.text")

local relative = Fs.relative

local record key_parts
  mut hex: function(data: string): string
  mut unhex: function(text: string): string?, string

  --- An entry in the reader map listing the modules that read a group of `meta` rows ([`Store.meta`]), which a worker
  --- receives only if its closure includes a reader.
  record MetaReaders
    --- The rows in the group. A module that reads one of these rows is listed in `readers` or `carriers`.
    keys: {string}
    --- The modules whose tests need the row's value. A test whose closure includes one of these modules receives the
    --- row, and its key includes the row's value.
    readers: {string}
    --- The modules that read the row only to pass it on, such as copying a database a worker created. They pass on
    --- whatever the worker received, so a test that runs one of these modules does not need the row and is keyed only
    --- by the store's own bytes.
    carriers: {string}
  end
end

--- Encodes bytes as lowercase hexadecimal (two digits per byte), matching [`cosmic.codec`]'s `hex`.
local hex = raw_text.hex
key_parts.hex = hex

local text_unhex = raw_text.unhex

--- Decodes hexadecimal `text` (in either case) and returns the bytes. Returns nil and an error message if `text` has
--- an odd number of digits or contains a non-hexadecimal character.
local function unhex(text: string): string?, string
  local bytes, at = text_unhex(text)
  if bytes ~= nil then return bytes, "" end
  if at == 0 then
    return nil, ("hex text of odd length %d"):format(#text)
  end
  -- `at` is the position where the core found a non-hex byte, so it is inside `text`.
  local byte = assert(text:byte(at), "unhex returned a position outside the text")
  return nil, ("byte 0x%02x at %d is not a hex digit"):format(byte, at)
end
key_parts.unhex = unhex

--- Returns one framed contribution to a verdict key.
function key_parts.key_part(kind: string, path: string, answer: string): string
  return kind .. " " .. hex(path) .. " " .. hex(answer)
end

--- The prefix for the tree's root in [`tree_name`]. It starts with a NUL byte, which no path can contain, so a path
--- outside the tree never collides with one inside.
local tree_marker <const> = "\0tree"

--- Returns `path` normalized for a verdict key so it is the same in every checkout of the tree. If `path` climbs with
--- `".."`, it is returned as written. Otherwise:
---
--- - A path under `output` (the tree's build directory) is placed under `o` after a marker no path can contain.
--- - A path under `tree` is placed by its relative path after that marker.
--- - Any other path is returned unchanged.
---
--- The tree's location is not an input to what a test does, so two checkouts of the same content produce the same key
--- for the same read.
---
--- This is a rule, not an accident of keying: a test must not depend on where the tree is located (such as a path
--- length limit, or a path it prints and compares). Captured values that name the tree (the working directory, a
--- realpath, a readlink, or a path under the tree that is read or given) are keyed with [`tree_name`] in the shared
--- key, and in full only in a checkout's own key. The artifact path returned by [`Proc.relaunch`] and the process
--- table's `relaunch` is never keyed.
---
--- The same rule applies to where the running program is located: the path returned by [`Proc.executable`] is never
--- keyed, only the fact that it returned (internal.build.declared_key's `program_answer`).
---
--- Nothing here can detect a test that breaks either rule. Before building the tool it runs, CI moves its checkout to
--- a path containing a space (internal/ci/place_tree.tl), which catches tests that break under such a path whenever
--- those tests run.
function key_parts.tree_name(path: string, tree: string, output?: string): string
  if ("/" .. path .. "/"):find("/%.%./") ~= nil then return path end
  -- Map the build directory (outside the tree) to `o`, matching the name declarations and sandboxes use regardless of
  -- its host path.
  if output ~= nil then
    local built, _ = relative(path, output)
    if built ~= nil then
      return tree_marker .. "/o" .. (if built == "." then "" else "/" .. built end)
    end
  end
  local rest, _ = relative(path, tree)
  if rest == nil then return path end
  if rest == "." then return tree_marker end
  return tree_marker .. "/" .. rest
end

--- Modules that read what compiled the running tool ([`Store.meta`]'s `compiled_by`). A closure store does not carry
--- this row, and a worker reads it from the running tool's own `meta`, so a test whose closure includes one of these
--- modules is keyed by the tool's compiler (internal.build.declared_key's [`Spec.compiler`]).
local compiler_readers <const>: {string} = {
  "internal.build.fresh_tool", "internal.build.reboot", "internal.build.test_key",
}

--- The `meta` rows a worker receives only if its closure includes a module that reads them, organized by group. Each
--- group has one entry, so adding a row to the map adds an entry instead of a separate rule.
--- [`internal.build.tree_checks`] refuses the tree if a module reads a group's row (via [`Store.meta`] with its name
--- or a non-literal name, or with its name quoted beside a use of [`Store.databases`]) without being listed in either
--- `readers` or `carriers`.
---
--- - `compiler`: held in the key by the running tool's own value (`compiler`).
--- - `image_hash`: the digest of the core's inputs and the compiler's seed files ([`internal.build.identity`]). An
---   edit to a seed file's code (not its comments) changes it, unless that file is part of the standard library. A
---   closure store carries it, and a sealed database copies it, only for a closure that includes a reader
---   ([`internal.build.closure_store`]'s `address`).
---   The store's value comes from the projection and the sealed database's value comes from the running tool. They
---   are equal because a tool whose core differs from the tree's boots before running tests. A sealed worker reads
---   the sealed database's value, while the store's bytes in the key hold the projection's value. A store whose
---   closure has no reader stores a `withheld_meta` row naming the key instead. [`Store.meta`] raises on that row, so
---   a read missed by the map fails loudly instead of returning nil (which a caller could mistake for a missing row)
---   or an unkeyed value. [`internal.build.reboot`] compares the tool's value with the tree's. [`cosmic.store`]'s
---   `seal` and [`internal.build.test_key`]'s sealed database pass on whatever they find (including the marker in a
---   store that withholds the row), so they are carriers. Tests that temporarily swap [`Store.meta`] for a stand-in
---   are also carriers for both groups, because they do not read any row of the store. [`internal.build.writer`] is
---   also a carrier for both groups, because it names the rows in SQL over the working database and the projection it
---   writes, not through a store handle.
local meta_readers <const>: {string:key_parts.MetaReaders} = {
  compiler = {
    keys = { "compiled_by" }, readers = compiler_readers, carriers = {
      "internal.build.importer_boot_test", "internal.build.shared_parses_test", "cosmic.web.assets_test", "internal.build.writer",
    },
  },
  image_hash = {
    keys = { "image_hash" }, readers = { "internal.build.code_hash", "internal.build.fresh_tool", "internal.build.reboot", "internal.build.run_stamp" },
    carriers = { "internal.build.importer_boot_test", "internal.build.shared_parses_test", "internal.build.rebuild_test", "internal.build.test_key",
      "cosmic.store", "cosmic.web.assets_test", "internal.build.writer" },
  },
}

--- Returns the `meta_readers` entry for `group`, or nil if `group` is not in the map.
function key_parts.meta_group(group: string): key_parts.MetaReaders?
  return meta_readers[group]
end

--- Returns true if `closure` (a list of module names) includes a module that reads the meta rows of `group` (a key of
--- `meta_readers`).
function key_parts.reads_meta(closure: {string}, group: string): boolean
  local entry = meta_readers[group]
  if entry == nil then
    error("key_parts: reads_meta: no group " .. group .. " among the meta readers", 2)
  end
  local readers: mut {string:boolean} = {}
  for _, name in ipairs(entry.readers) do
    readers[name] = true
  end
  for _, name in ipairs(closure) do
    if readers[name] == true then return true end
  end
  return false
end

--- Returns true if `closure` includes a module that reads the compiler's identity (`meta_readers`'s `compiler`).
function key_parts.reads_compiler(closure: {string}): boolean
  return key_parts.reads_meta(closure, "compiler")
end

return key_parts
