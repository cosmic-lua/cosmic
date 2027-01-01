--- Internal: the files of [`cosmic.proc.srv`] as a tree that each process makes for itself, so that no program serves them. The
--- module is loaded at the first call, as most programs that have the files never ask for one.

local FileTree = require("internal.cosmic.file_tree")
local sys = require("cosmic.sys")

local class ProgramTree is FileTree.Tree
  mut made?: FileTree.Tree

  function tree(self): FileTree.Tree
    local there = self.made
    if there ~= nil then return there end
    local made = require("cosmic.directory").tree(require("cosmic.proc.srv").open(), tostring(sys.getpid()))
    self.made = made
    return made
  end

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    return self:tree():look(path)
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    return self:tree():list(path)
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    return self:tree():open(path, how)
  end

  function make(self, path: string): (true) | (false, string, integer)
    return self:tree():make(path)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    return self:tree():remove(path)
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    return self:tree():rename(from, to)
  end
end

local record program_tree
end

--- Returns the tree.
function program_tree.new(): FileTree.Tree
  local tree: ProgramTree = { made = nil, disk = nil }
  return tree
end

return program_tree
