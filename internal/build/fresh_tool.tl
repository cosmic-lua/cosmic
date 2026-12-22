--- Whether the running tool stands as the checkout it was built from records it, worked out without
--- internal.build.reboot: the checks before a verb that holds the tool to no tree (`--version`, `-e`, `-`) and
--- before a run in a project ([`cmd.cosmic.stale`]) load reboot, and the modules it requires, only where the tool
--- may be stale. Reads only: the checkout's working database is read without writing it
--- ([`work.tool_read_unwritten`]), and no lock is taken.

local Store = require("cosmic.store")
local tree = require("internal.build.tree")

local record fresh_tool
  --- How a test has a check see the running tool, where it
  --- cannot run the tree's own: the path it runs as ([`tree.own_tool`]'s
  --- `executable`), the environment that says whether it boots
  --- ([`reboot.auto_boot`]) and whether a reboot entered it (`COSMIC_REBOOTED`),
  --- and what its database's `meta` says, by key, in place of the running
  --- binary's (`boot_hash`, `image_hash`, and `written_by`, `writer`,
  --- `compiled_by` and `compiler`, which say whether it is [`fresh_tool.unsettled`]).
  record Seen
    tool: string
    environment: {string:string}
    meta: {string:string}
  end

  --- The meta key a lean tool's database carries ([`writer.lean_key`], which writer_test holds to this).
  lean_key: string
end

fresh_tool.lean_key = "lean"

--- The running binary's `meta` value of `key`, or what `seen` says in
--- its place ([`fresh_tool.Seen`]).
function fresh_tool.meta_of(key: string, seen?: fresh_tool.Seen): string?
  if seen ~= nil then
    local given = seen.meta[key]
    if given ~= nil then return given end
  end
  return Store.meta(key)
end

local meta_of = fresh_tool.meta_of

--- Whether the running binary's database carries stamps of its own rows
--- ([`internal.build.stamp`]), or `seen` says a `stamp_of` in its place. A stale
--- tool whose stamping code the tree moved writes none ([`internal.build.stamps`]). That the row is there is all
--- this asks ([`internal.build.stamp`]'s `written`): a build writes the database whole, stamps and rows in one, and every start in a
--- tree asks it, so the digest that binds the two is left to a read of a stamp (its `read`).
function fresh_tool.stamped(seen?: fresh_tool.Seen): boolean
  local Stamp = require("internal.build.stamp")
  if seen ~= nil then
    local given = seen.meta[Stamp.of]
    if given ~= nil then return given ~= "" end
  end
  return Stamp.written(Stamp.of) ~= nil
end

--- Whether the running binary's database was compiled or written by
--- code other than the compiler and writer it carries
--- ([`identity.Identities`]), or carries no stamps of its rows (`stamped`).
--- A rebuild uses the stale tool's compiler, writer and stamping code, so
--- the rebuilt tool compiles and writes its database once
--- more itself; then it matches what a boot writes. A database that
--- records neither identity is unsettled too. What it was compiled by
--- is the tool string the new checker keys its compiles by, over the code of the checker the binary carries
--- ([`code_identity.coded_as_written`]), worked out last, as the dearest.
function fresh_tool.unsettled(seen?: fresh_tool.Seen): boolean
  local written_by = meta_of("written_by", seen)
  local compiled_by = meta_of("compiled_by", seen)
  local carried = meta_of("compiler", seen)
  if written_by == nil or written_by ~= meta_of("writer", seen) or meta_of(fresh_tool.lean_key, seen) ~= nil or
      compiled_by == nil or carried == nil or not fresh_tool.stamped(seen) then
    return true
  end
  local GrammarMode = require("internal.build.grammar_mode")
  return compiled_by ~= require("internal.build.code_identity").coded_as_written(GrammarMode.tool(carried))
end

--- The checkout the running tool holds itself to from a tree that is not
--- cosmic's own, as `seen` has the tool ([`tree.checkout`]); nil for a release or a copy.
function fresh_tool.checkout(seen?: fresh_tool.Seen): string?
  local tool: string? = nil
  if seen ~= nil then tool = seen.tool end
  local built = meta_of("built_from", seen)
  if tree.checkout(built, tool) == nil then return nil end
  return built
end

--- The commit the checkout the running tool holds itself to is at now, `YYYYMMDD-<commit>+checkout`: the checkout's
--- files may hold changes no commit does. Nil where there is no such checkout ([`fresh_tool.checkout`]) or git cannot
--- say. cosmic.git is loaded only where the checkout has a `.git`: a test's child, which sees none, loads nothing for it.
function fresh_tool.commit(seen?: fresh_tool.Seen): string?
  local home = fresh_tool.checkout(seen)
  if home == nil then return nil end
  local found, _ = require("cosmic.fs").status(home .. "/.git")
  if found == nil or not found.exists then return nil end
  local head = require("internal.build.commit_stamp").head(home)
  return if head ~= nil then head .. "+checkout" else nil end
end

--- Whether the working database of `home`, the checkout the tool was built from, records the tool as it stands:
--- its inputs unmoved and its boot hash the tool's own, read without writing ([`work.tool_read_unwritten`]).
function fresh_tool.reads_fresh(home: string, seen?: fresh_tool.Seen): boolean
  return require("internal.build.work").tool_read_unwritten(home, meta_of("boot_hash", seen) or "") == "fresh"
end

--- What a run that does not rebuild the tool (`cosmic --version`, `-e`, `-`) says where the tool is older than the
--- checkout it was built from, or nil. Such a run uses the tool's own library and compiler, so after an edit to the
--- checkout it answers from old code ([`reboot.stale_exit`] holds a run in a project to the checkout; these runs
--- are held to none, by design). It only reads: the checkout's working database is read without writing it
--- ([`work.tool_read_unwritten`]), no lock is taken or waited for and nothing is rebuilt. Nil for a release or a
--- copy of a tool, which record no checkout ([`tree.checkout`]), and where the tool stands as the database
--- records it. Where the database cannot say (it is missing, of another schema, or the tool moved on), the tool may
--- be stale, and the note says "may".
--- @param seen how a test has the check see the running tool ([`fresh_tool.Seen`])
function fresh_tool.stale_note(seen?: fresh_tool.Seen): string?
  local home = fresh_tool.checkout(seen)
  if home == nil then return nil end
  if fresh_tool.reads_fresh(home, seen) then return nil end
  return "this tool may be older than " .. home .. ", the checkout it was built from, so it may answer from " ..
    "old code; `bin/cosmic fix <file>` there rebuilds it"
end

return fresh_tool
