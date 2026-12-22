--- A directory tree reached by path through descriptors that stay open:
--- [`cosmic.git`]'s checkout writes thousands of files, most of them
--- beside the last. Each part of a path is opened from the one above,
--- never through a link, and a directory held from an earlier path is
--- used again only while it is still the one at its name: one moved away
--- meanwhile, or replaced by a link, is not followed. The top alone is
--- not looked at again: moved away, it takes the writes with it.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

--- A directory held open, and which it is.
local record Held
  name: string
  dir: Fs.Dir
  dev: integer
  ino: integer
end

--- The most directories held beneath the top: one deeper takes the last
--- one's place, so a deep tree does not use up the descriptors.
local MOST <const> = 32

local class HeldTree
  top: Fs.Dir
  --- The directories last walked through, each in the one before.
  chain: mut {Held}

  --- The directory that holds `path`'s last part, and that part. The
  --- directory is this tree's: the caller does not close it, and asks
  --- again for the next path.
  function parent(self, path: string): (Fs.Dir, string) | (nil, Failure)
    local parts: mut {string} = {}
    for part in path:gmatch("[^/]+") do
      parts[#parts + 1] = part
    end
    local chain = self.chain
    local at = self.top
    local kept = 0
    while kept < #chain and kept < #parts - 1 do
      local h = chain[kept + 1]!
      if h.name ~= parts[kept + 1] then break end
      local st, _ = sys.fstatat(at.fd, h.name)
      if st == nil or st.kind ~= "dir" or st.dev ~= h.dev or st.ino ~= h.ino then break end
      at = h.dir
      kept = kept + 1
    end
    self:close_from(kept + 1)
    for i = kept + 1, #parts - 1 do
      local inner, trouble = at:dir(parts[i]!)
      if inner == nil then return nil, trouble end
      local st, _, errno = sys.fstat(inner.fd)
      if st == nil then
        inner:close()
        return nil, Failure.system(errno, inner.path)
      end
      self:close_from(MOST)
      local held: Held = { name = parts[i]!, dir = inner, dev = st.dev, ino = st.ino }
      chain[#chain + 1] = held
      at = inner
    end
    return at, parts[#parts] or ""
  end

  --- Closes the directories of the chain from the `first`th on.
  function close_from(self, first: integer)
    for _ = first, #self.chain do
      table.remove(self.chain)!.dir:close()
    end
  end

  function __close(self)
    self:close_from(1)
    self.top:close()
  end
end

local record held_tree
  type Tree = HeldTree
end

--- The tree beneath the directory `path`, which may be reached through
--- a link; close it with a `<close>` variable.
function held_tree.open(path: string): (HeldTree) | (nil, Failure)
  local real, why = sys.realpath(path)
  if real == nil then return nil, Failure.new(why, path) end
  local top, trouble = Fs.dir(real)
  if top == nil then return nil, trouble end
  local tree: HeldTree = { top = top, chain = {} }
  return tree
end

return held_tree
