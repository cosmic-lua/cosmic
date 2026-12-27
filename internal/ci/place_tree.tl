--- Moves the checkout beside $GITHUB_WORKSPACE, to a directory whose name holds a space, so a step or a test that leaves
--- the tree's path unquoted fails:
---
---     cosmic-ci place-tree             move it, and leave a link to it
---     cosmic-ci place-tree restore     move it back, if it moved
---
--- The link is relative, so it resolves in a job container and on its host. The tree stays as deep as it was:
--- actions/cache names a path outside the workspace relative to it (../../_temp/...), and enters the link to archive it.
---
--- The restore comes before the checkout's post step, whose git refuses a repository at another path than the one it was
--- told is safe. It can run twice.
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record PlaceTree
end

--- The name of the directory the tree moves to.
local NAME <const> = "the tree"

--- Moves the tree of `workspace`.
function PlaceTree.place(workspace: string)
  local tree = Fs.dirname(workspace) .. "/" .. NAME
  assert(not assert(Fs.status(tree)).exists, "place-tree: " .. tree .. " exists already")
  assert(Fs.rename(workspace, tree))
  assert(Fs.symlink(NAME, workspace))
end

--- Moves it back.
function PlaceTree.restore(workspace: string)
  local tree = Fs.dirname(workspace) .. "/" .. NAME
  local there, _ = sys.lstat(workspace)
  if there ~= nil and there.kind == "link" then
    assert(Fs.remove(workspace))
    there = nil
  end
  if there == nil and assert(Fs.status(tree)).exists then assert(Fs.rename(tree, workspace)) end
end

function PlaceTree.command(argv: {string}): integer
  local workspace = assert(Env.get("GITHUB_WORKSPACE"), "GITHUB_WORKSPACE is not set")
  if argv[1] == nil then
    PlaceTree.place(workspace)
  elseif argv[1] == "restore" and argv[2] == nil then
    PlaceTree.restore(workspace)
  else
    local _, _ = Descriptor.put(Descriptor.stderr, "usage: place-tree [restore]\n")
    return 2
  end
  return 0
end

return PlaceTree
