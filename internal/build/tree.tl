--- What a root is to the running tool: whether it is cosmic's own source
--- tree. A tool is built from one root, by a boot or a rebuild, and
--- carries that root's canonical path ([`built_from`], in its `meta`); a
--- root is cosmic's own when that path is its own. Nothing a root holds
--- can say so, and no layout does: a directory that looks like cosmic's
--- is a project to any tool not built from it.

local build_paths = require("internal.build.paths")
local Fs = require("cosmic.fs")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")

local record tree
  --- What a root is to the running tool, decided by [`tree.standing`] where a
  --- command starts. [`work.stage`] keeps it on the handle for the compile and the
  --- writer, and [`positions.check`] takes it whole: whether the tree may define
  --- `cosmic.*` is a part of what it says.
  record Standing
    --- Whether the root is cosmic's own tree.
    own: boolean
  end
end

--- The canonical path of `root`, which a tool built from it records as
--- its [`built_from`] ([`internal.build.identity.record_fingerprint`]). Nil and why
--- where the root cannot be resolved.
function tree.built_from(root: string): string?, string
  local canonical, trouble = sys.realpath(root)
  if canonical == nil then return nil, root .. ": " .. trouble end
  return canonical, ""
end

--- Whether the running binary is in the build directory of `root`
--- ([`internal.build.paths`]), as the tool and the checked suite's sanitized one
--- are: a tool a boot or a rebuild of `root` wrote. Only such a tool
--- rebuilds itself when stale. A rebuild writes the tree's tool over the
--- path it was started as, so any other cosmic run here (a release, the
--- bootstrap cache's, one on PATH) would be overwritten.
--- The path is judged where it names: its directory is resolved but not
--- its name. A file renamed or removed while it runs is still judged by
--- where it was, and a link into the build directory from elsewhere is
--- elsewhere, since a rebuild would replace the link, not the tool. A root
--- with no build directory yet holds no tool, and a directory this process
--- cannot resolve is in none it can see. `executable` is the path this
--- process was started as, by default. A host-built tool whose file was removed while it runs is refused: with no
--- started-as path, [`Proc.executable`] falls back to /proc/self/exe, which then reads ".../cosmic (deleted)", and a
--- rebuild would write a file of that name.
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
  -- A tool of the build directory removed while it runs: refused, since a rebuild would write the name /proc/self/exe
  -- reads. One elsewhere (a release replaced while it runs) is a tool like any other, and a status that cannot be read
  -- proves no file gone.
  local suffix = " (deleted)"
  if inside and running:sub(-#suffix) == suffix then
    local there, _ = Fs.status(running)
    if there ~= nil and not there.exists then
      return nil, "this tool's file " .. running:sub(1, -#suffix - 1) .. " was removed while it runs; " ..
        "run bin/cosmic again, which boots a new one"
    end
  end
  return inside, ""
end

--- [`tree.standing`] once `here`, the canonical path of `root`, and `built`, what the tool records, are known.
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

--- What `root` is to a tool that records `built` as the tree it was built from, nil for one that records none
--- (a release). [`tree.standing`] is this for the running tool; a test asks it of any tool. Nil and why where the
--- root cannot be read or the tool cannot be held to it: a tool in the build directory of `root` that records
--- another root, or none, is cosmic's own tool of a tree it was not built from, and no command goes on as if the
--- tree were a project. So is such a tool built from this root where the root has no `core/`. A tool outside the
--- build directory is a project's tool, a release among them: it is built from no checkout. `executable` is the
--- path the tool was started as, or nil for this process's ([`tree.own_tool`]).
function tree.standing_of(root: string, built: string?, executable?: string): tree.Standing?, string
  local here, trouble = tree.built_from(root)
  if here == nil then return nil, trouble end
  return decided(root, here, built, executable)
end

--- What `root` is to the running tool: [`tree.standing_of`] for the [`built_from`] the binary carries
--- ([`cosmic.store.meta`]), or `carried` where a test gives another. `carried` is the tool's
--- [`built_from`], or nil to read the binary's. `executable` is the path the tool was started as, or
--- nil for this process's.
function tree.standing(root: string, carried?: string, executable?: string): tree.Standing?, string
  local built = carried
  if built == nil then built = Store.meta("built_from") end
  return tree.standing_of(root, built, executable)
end

--- The standing of `built`, the checkout a tool records, where the tool
--- holds itself to it from a tree that is not cosmic's own: the tool is
--- that checkout's own ([`tree.own_tool`]), and the checkout is still
--- cosmic's own tree. Nil where either cannot be seen, and for any other
--- tool, which runs on in a project as it is: a release, which records no
--- checkout; a copy run from outside the checkout's build directory, which
--- a rebuild would not replace; a process that cannot see that directory,
--- as a sandboxed one. `built` is the tool's [`built_from`], nil for one that
--- records none. `executable` is the path the tool was started as, or nil for
--- this process's.
function tree.checkout(built: string?, executable?: string): tree.Standing?
  if built == nil then return nil end
  local own, _ = tree.own_tool(built, executable)
  if own ~= true then return nil end
  local standing, _ = tree.standing(built, built, executable)
  if standing == nil or not standing.own then return nil end
  return standing
end

--- What `root` is to the tool a boot of it is writing, which will record
--- `root` as its [`built_from`]: the tool running the boot is the one it
--- replaces, so the row it carries says nothing. Nil and why where the root
--- cannot be read or holds no `core/`.
function tree.booted(root: string): tree.Standing?, string
  local here, trouble = tree.built_from(root)
  if here == nil then return nil, trouble end
  local standing, why = decided(root, here, here)
  if standing == nil then return nil, why end
  if not standing.own then return nil, here .. ": a boot needs the checkout's core/" end
  return standing, ""
end

return tree
