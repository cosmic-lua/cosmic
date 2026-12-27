local Fs = require("cosmic.fs")
local PlaceTree = require("internal.ci.place_tree")
local sys = require("cosmic.sys")

--- What is at `path`, a link itself among them, or "" where nothing is.
local function kind(path: string): string
  local there, _ = sys.lstat(path)
  return if there == nil then "" else there.kind end
end

--- The tree moves beside the workspace, to a name with a space, with a relative link in its place, and comes back; a
--- second restore changes nothing.
local function test_the_tree_moves_and_comes_back(tmp: string)
  local workspace = tmp .. "/cosmic"
  assert(Fs.mkdirs(workspace .. "/internal/ci"))
  assert(Fs.write(workspace .. "/internal/ci/file", "text"))
  PlaceTree.place(workspace)
  assert(kind(workspace) == "link" and (assert(Fs.readlink(workspace))) == "the tree")
  assert((assert(Fs.read(tmp .. "/the tree/internal/ci/file"))) == "text" and (assert(Fs.read(workspace .. "/internal/ci/file"))) == "text")
  PlaceTree.restore(workspace)
  assert(kind(workspace) == "dir" and kind(tmp .. "/the tree") == "")
  PlaceTree.restore(workspace)
  assert((assert(Fs.read(workspace .. "/internal/ci/file"))) == "text")
end

--- A tree already there is not moved onto.
local function test_a_tree_in_the_way_is_refused(tmp: string)
  assert(Fs.mkdirs(tmp .. "/cosmic"))
  assert(Fs.mkdirs(tmp .. "/the tree"))
  local ok, why = pcall(PlaceTree.place, tmp .. "/cosmic")
  assert(not ok and tostring(why):find("the tree exists already", 1, true) ~= nil, tostring(why))
  assert(kind(tmp .. "/cosmic") == "dir")
end
