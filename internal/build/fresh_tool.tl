--- Checks whether the running tool matches the checkout it was built from, without loading internal.build.reboot.
--- Checks before a verb that holds the tool to no tree (`--version`, `-e`, `-`) and before a run in a project
--- ([`cmd.cosmic.stale`]) load reboot and the modules it requires only when the tool may be stale. This module only
--- reads: it reads the checkout's working database without writing it ([`work.tool_read_unwritten`]) and takes no
--- lock.

local Store = require("cosmic.store")
local tree = require("internal.build.tree")

local record fresh_tool
  --- Describes the running tool for a test that cannot run the tree's own tool. `tool` is the path it runs as
  --- ([`tree.own_tool`]'s `executable`). `environment` holds variables that control booting ([`reboot.auto_boot`])
  --- and whether a reboot entered it (`COSMIC_REBOOTED`). `meta` overrides the running binary's database `meta`
  --- values by key (`boot_hash`, `image_hash`, and `written_by`, `writer` and `compiled_by`, which determine whether
  --- the tool is [`fresh_tool.unsettled`]).
  record Seen
    tool: string
    environment: {string:string}
    meta: {string:string}
  end

  --- The meta key a lean tool's database carries ([`writer.lean_key`], which writer_test holds to this).
  lean_key: string
end

fresh_tool.lean_key = "lean"

--- Returns the running binary's `meta` value for `key`, or the override in `seen` if present ([`fresh_tool.Seen`]).
function fresh_tool.meta_of(key: string, seen?: fresh_tool.Seen): string?
  if seen ~= nil then
    local given = seen.meta[key]
    if given ~= nil then return given end
  end
  return Store.meta(key)
end

local meta_of = fresh_tool.meta_of

--- Returns true if the running binary's database carries stamps of its own rows ([`internal.build.stamp`]), or if
--- `seen` provides a non-empty `stamp_of` value. A stale tool whose stamping code the tree moved writes no stamps
--- ([`internal.build.stamps`]). This check only verifies that the row exists ([`internal.build.stamp`]'s `written`),
--- because a build writes the database whole (stamps and rows together) and every start in a tree runs this check.
--- Checking the digest that binds stamps and rows is left to reading a stamp (its `read`).
function fresh_tool.stamped(seen?: fresh_tool.Seen): boolean
  local Stamp = require("internal.build.stamp")
  if seen ~= nil then
    local given = seen.meta[Stamp.of]
    if given ~= nil then return given ~= "" end
  end
  return Stamp.written(Stamp.of) ~= nil
end

--- Returns true if the running binary's database was compiled or written by code other than the compiler
--- ([`internal.build.code_identity`]) and writer ([`identity.Identities`]) it carries, or if it carries no stamps of
--- its rows (`stamped`). A rebuild uses the stale tool's compiler, writer and stamping code, so the rebuilt tool
--- compiles and writes its database once more itself; then it matches what a boot writes. A database that records
--- neither identity is unsettled too. The compiler identity ([`code_identity.coded_as_written`]) is checked last
--- because it is the most expensive.
function fresh_tool.unsettled(seen?: fresh_tool.Seen): boolean
  local written_by = meta_of("written_by", seen)
  local compiled_by = meta_of("compiled_by", seen)
  if written_by == nil or written_by ~= meta_of("writer", seen) or meta_of(fresh_tool.lean_key, seen) ~= nil or
      compiled_by == nil or not fresh_tool.stamped(seen) then
    return true
  end
  return compiled_by ~= require("internal.build.code_identity").coded_as_written()
end

--- Returns the checkout the running tool holds itself to from a tree that is not cosmic's own, using `seen` if given
--- ([`tree.checkout`]). Returns nil for a release or a copy.
function fresh_tool.checkout(seen?: fresh_tool.Seen): string?
  local tool: string? = nil
  if seen ~= nil then tool = seen.tool end
  local built = meta_of("built_from", seen)
  if tree.checkout(built, tool) == nil then return nil end
  return built
end

--- Returns the current commit of the checkout the running tool holds itself to, as `YYYYMMDD-<commit>+checkout`: the
--- checkout's files may hold changes no commit does. Returns nil if there is no such checkout
--- ([`fresh_tool.checkout`]) or if git cannot report the commit. cosmic.git is loaded only if the checkout has a
--- `.git`, so a test's child that sees none loads nothing for it.
function fresh_tool.commit(seen?: fresh_tool.Seen): string?
  local home = fresh_tool.checkout(seen)
  if home == nil then return nil end
  local found, _ = require("cosmic.fs").status(home .. "/.git")
  if found == nil or not found.exists then return nil end
  local head = require("internal.build.commit_stamp").head(home)
  return if head ~= nil then head .. "+checkout" else nil end
end

--- Returns true if the working database of `home` (the checkout the tool was built from) records the tool as it
--- stands: its inputs are unmoved and its boot hash matches the tool's own, read without writing
--- ([`work.tool_read_unwritten`]).
function fresh_tool.reads_fresh(home: string, seen?: fresh_tool.Seen): boolean
  return require("internal.build.work").tool_read_unwritten(home, meta_of("boot_hash", seen) or "") == "fresh"
end

--- Returns a warning note for a run that does not rebuild the tool (`cosmic --version`, `-e`, `-`) if the tool is
--- older than the checkout it was built from, or nil otherwise. Such a run uses the tool's own library and compiler,
--- so after an edit to the checkout it runs old code. ([`reboot.stale_exit`] holds a run in a project to the
--- checkout; these runs are held to none, by design.)
---
--- This check only reads: it reads the checkout's working database without writing it ([`work.tool_read_unwritten`]),
--- takes or waits for no lock, and rebuilds nothing. It returns nil for a release or a copy of a tool, which record
--- no checkout ([`tree.checkout`]), and when the tool matches the database. If the database cannot say (it is
--- missing, has another schema, or the tool moved on), the tool may be stale, and the note says "may". `seen` lets a
--- test override how the check sees the running tool ([`fresh_tool.Seen`]).
function fresh_tool.stale_note(seen?: fresh_tool.Seen): string?
  local home = fresh_tool.checkout(seen)
  if home == nil then return nil end
  if fresh_tool.reads_fresh(home, seen) then return nil end
  return "this tool may be older than " .. home .. ", the checkout it was built from, so it may run " ..
    "old code; `bin/cosmic fix <file>` there rebuilds it"
end

return fresh_tool
