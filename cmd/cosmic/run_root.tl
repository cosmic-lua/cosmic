--- The tree that a run of a file (`cosmic <file.tl>`) names the modules of the file from, and the module that the file is there.
--- `cosmic compile --pack` finds them in the same way.

local record RunRoot
  --- The tree of a file run, which its modules are named from, and why it is that one.
  record Root
    --- The tree's directory, absolute.
    dir: string
    --- Which rule chose it, as a hint names it: the working directory, or the file's own directory.
    chosen: string
    --- The file run, absolute.
    file: string
  end
end

--- Returns the tree of a file run. When the file sits under the working directory, it chooses the working
--- directory. That way, `cosmic cmd/notes` from a project's root builds the project as `test` and `build` do,
--- and the file reaches the rest of the project. Otherwise it chooses the file's own directory, so a file anywhere
--- else runs on its own. `/` holds every file and is no project's root, so a run from `/` (cron, a service) also uses
--- the file's own directory.
function RunRoot.of(file: string): RunRoot.Root?, string
  local Fs = require("cosmic.fs")
  local resolved, trouble = Fs.absolute(file)
  if resolved == nil then
    return nil, tostring(trouble)
  end
  local here, _ = Fs.absolute(".")
  if here ~= nil and here ~= "/" and Fs.within(resolved, here) then
    return { dir = here, chosen = "the working directory, which holds the file", file = resolved }, ""
  end
  return {
    dir = Fs.dirname(resolved),
    chosen = "the file's own directory, since the working directory " ..
      (if here == "/" then "is `/`" else "does not hold the file" end),
    file = resolved,
  }, ""
end

--- Returns the module name for `file` from its path relative to `root`. A directory's `init.tl` is the directory's
--- module, as the build's `inputs` view (internal/build/work.tl) names it.
function RunRoot.module_of(root: string, file: string): string?, string
  local Fs = require("cosmic.fs")
  local String = require("cosmic.string")
  local resolved, trouble = Fs.absolute(file)
  if resolved == nil then
    return nil, tostring(trouble)
  end
  -- A tree of `/` would stage the whole file system, and `root .. "/"` would check for `//`. A file run refuses `/`
  -- first, by the rule that chose it ([`cmd.cosmic.dispatch`]'s `refused_root`).
  if root == "/" then
    return nil, file .. ": cosmic does not build the tree of `/`"
  end
  if not String.starts_with(resolved, root .. "/") then
    return nil, file .. " is not inside " .. root
  end
  local relative = resolved:sub(#root + 2)
  if String.ends_with(relative, ".lua") then
    return nil, file .. " is Lua, and cosmic runs Teal, checked: rename it to " ..
      (relative:gsub("%.lua$", ".tl")) .. " and run `cosmic fix` on it to see what the checker asks of it"
  end
  if not String.ends_with(relative, ".tl") then
    return nil, file .. " is not a Teal source: cosmic runs a file that ends in .tl, or a folder that holds a main.tl"
  end
  local name = relative:gsub("/init%.tl$", ""):gsub("%.tl$", "")
  return (name:gsub("/", ".")), ""
end

return RunRoot
