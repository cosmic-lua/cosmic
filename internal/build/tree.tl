--- Determines whether a root is cosmic's own source tree for the running tool. A tool is built from one root, by a
--- boot or a rebuild, and carries that root's canonical path ([`built_from`], in its `meta`). A root is cosmic's own
--- when its canonical path matches that recorded path. Nothing inside a root, and no directory layout, makes it
--- cosmic's own: a directory that looks like cosmic's is a project to any tool not built from it.

local build_paths = require("internal.build.paths")
local Fs = require("cosmic.fs")
local type Positions = require("lang.positions")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")

local record tree
  --- What a root is to the running tool, decided by [`tree.standing`] when a command starts. [`work.stage`] keeps it
  --- on the handle for the compile and the writer, and [`positions.check`] takes it whole. Whether the tree may
  --- define `cosmic.*` is part of what it says.
  type Standing = Positions.Standing
end

--- Returns the canonical path of `root`, which a tool built from it records as its [`built_from`]
--- ([`internal.build.identity.record_fingerprint`]). Returns nil and an error message if `root` cannot be resolved.
function tree.built_from(root: string): string?, string
  local canonical, trouble = sys.realpath(root)
  if canonical == nil then return nil, root .. ": " .. trouble end
  return canonical, ""
end

--- Returns true if the running binary is in the build directory of `root` ([`internal.build.paths`]), such as the
--- tool or the checked suite's sanitized binary written by a boot or rebuild of `root`. Only such a tool rebuilds
--- itself when stale. A rebuild writes the tree's tool over the path it was started as, so any other cosmic binary
--- run here (a release, one from the bootstrap cache, or one on PATH) would be overwritten. The path is judged by its
--- location: its directory is resolved, but not its filename. A file renamed or removed while running is still judged
--- by where it was. A link into the build directory from elsewhere counts as elsewhere, because a rebuild would
--- replace the link, not the tool. A root with no build directory yet holds no tool, and a directory this process
--- cannot resolve is not in any build directory it can see. `executable` defaults to the path this process was
--- started as. A host-built tool whose file was removed while running is refused: with no started-as path,
--- [`Proc.executable`] falls back to /proc/self/exe, which reads ".../cosmic (deleted)", and a rebuild would write a
--- file with that name.
function tree.own_tool(root: string, executable?: string): boolean?, string
  local running = executable
  if running == nil then
    -- A program in a page has no file it was started from, so it is in no build directory.
    local found, trouble, errno = sys.executable()
    if found == nil then
      if errno == sys.ENOSYS then return false, "" end
      return nil, tostring(trouble)
    end
    running = found
  end
  -- A sandboxed worker, say, cannot see the directory of the tool it was started from.
  local directory, _ = Fs.absolute(Fs.dirname(running))
  if directory == nil then
    return false, ""
  end
  local named, named_trouble = build_paths.optional(root)
  if named == nil then
    if named_trouble ~= "" then return nil, named_trouble end
    return false, ""
  end
  local outputs, _ = Fs.absolute(named)
  if outputs == nil then
    return false, ""
  end
  local inside = Fs.within(directory .. "/" .. Fs.basename(running), outputs)
  -- Refuse a tool in the build directory that was removed while running, because a rebuild would write the name
  -- /proc/self/exe reads. A tool elsewhere (such as a release replaced while running) is treated like any other tool,
  -- and an unreadable status does not prove the file is gone.
  local suffix = " (deleted)"
  if inside and running:sub(-#suffix) == suffix then
    local there, _ = Fs.status(running)
    if there ~= nil and not there.exists then
      return nil, "this tool's file " .. running:sub(1, -#suffix - 1) .. " was removed while running; " ..
        "run bin/cosmic again to boot a new one"
    end
  end
  return inside, ""
end

--- Computes [`tree.standing`] once `here` (the canonical path of `root`) and `built` (what the tool records) are
--- known.
local function decided(root: string, here: string, built: string?, executable?: string): tree.Standing?, string
  local core_status, core_trouble = Fs.status(root .. "/core")
  if core_status == nil then return nil, tostring(core_trouble) end
  local core = core_status.is_dir
  if built == here and core then return { own = true }, "" end
  local inside, inside_trouble = tree.own_tool(root, executable)
  if inside == nil then return nil, inside_trouble end
  if not inside then return { own = false }, "" end
  if built == here then
    return nil, here .. ": this tool was built from this path, which has no core/ now; " ..
      "restore the checkout or run bin/zig build boot in another"
  end
  if built == nil then
    return nil, here .. ": this tool is in the build directory of this checkout but records no checkout it " ..
      "was built from; run bin/zig build boot"
  end
  return nil, here .. ": this tool was built from " .. built .. "; run bin/zig build boot"
end

--- Returns the standing of `root` for a tool that records `built` as the tree it was built from (nil if the tool
--- records none, such as a release). [`tree.standing`] calls this for the running tool; tests can call it for any
--- tool. Returns nil and an error message if `root` cannot be read or the tool cannot be held to it. A tool in the
--- build directory of `root` that records another root, or none, is cosmic's own tool of a tree it was not built
--- from, and no command continues as if the tree were a project. The same applies to such a tool built from `root` if
--- `root` has no `core/`. A tool outside the build directory is a project's tool (including a release): it is built
--- from no checkout. `executable` is the path the tool was started as, and defaults to this process's path
--- ([`tree.own_tool`]).
function tree.standing_of(root: string, built: string?, executable?: string): tree.Standing?, string
  local here, trouble = tree.built_from(root)
  if here == nil then return nil, trouble end
  return decided(root, here, built, executable)
end

--- Returns the standing of `root` for the running tool by calling [`tree.standing_of`] with the [`built_from`]
--- carried by the binary ([`cosmic.store.meta`]), or `carried` if a test provides another. `carried` is the tool's
--- [`built_from`], and defaults to the binary's value. `executable` is the path the tool was started as, and defaults
--- to this process's path.
function tree.standing(root: string, carried?: string, executable?: string): tree.Standing?, string
  local built = carried
  if built == nil then built = Store.meta("built_from") end
  return tree.standing_of(root, built, executable)
end

--- Returns the standing of `built` (the checkout a tool records) when the tool holds itself to that checkout from a
--- tree that is not cosmic's own: the tool is that checkout's own ([`tree.own_tool`]), and the checkout is still
--- cosmic's own tree. Returns nil if either cannot be seen, or for any other tool (which runs on in a project as it
--- is): a release that records no checkout, a copy run from outside the checkout's build directory (which a rebuild
--- would not replace), or a process that cannot see that directory (such as a sandboxed process). `built` is the
--- tool's [`built_from`], or nil if it records none. `executable` is the path the tool was started as, and defaults
--- to this process's path.
function tree.checkout(built: string?, executable?: string): tree.Standing?
  if built == nil then return nil end
  local own, _ = tree.own_tool(built, executable)
  if own ~= true then return nil end
  local standing, _ = tree.standing(built, built, executable)
  if standing == nil or not standing.own then return nil end
  return standing
end

--- Returns the standing of `root` for the tool that a boot of `root` is writing, which will record `root` as its
--- [`built_from`]. The tool running the boot is the one being replaced, so the row it carries does not apply. Returns
--- nil and an error message if `root` cannot be read or has no `core/`.
function tree.booted(root: string): tree.Standing?, string
  local here, trouble = tree.built_from(root)
  if here == nil then return nil, trouble end
  local standing, why = decided(root, here, here)
  if standing == nil then return nil, why end
  if not standing.own then return nil, here .. ": a boot needs the checkout's core/" end
  return standing, ""
end

return tree
