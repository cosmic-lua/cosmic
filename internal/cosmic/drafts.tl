--- Internal: new files that a program service gives no place to until a rename gives their bytes to one of its files. So
--- [`Fs.write`], which writes a file beside the one that it replaces, can write a file of a service
--- ([`./internal/cosmic/served_files.tl`], [`./internal/cosmic/disk_files.tl`]).

local FileTree = require("internal.cosmic.file_tree")
local ninep_client = require("internal.cosmic.ninep_client")

--- A new file. It is open as any other is, but nobody else sees it.
local class Draft is FileTree.Open
  is_dir: boolean
  mode: integer
  bytes: FileTree.Bytes

  function look(self): (FileTree.Look) | (nil, string, integer)
    return { kind = "file", mode = self.mode, size = self.bytes.size, steady = true }
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    return self.bytes:read(at, count)
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    return self.bytes:write(at, data)
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    return self.bytes:resize(size)
  end

  function sync(self): (true) | (false, string, integer)
    return true
  end

  function close(self, _: boolean): (true) | (false, string, integer)
    return true
  end
end

local record drafts
  type Draft = Draft
end

--- Returns a new file with the permission bits `mode`.
function drafts.new(mode: integer): Draft
  return { is_dir = false, mode = mode, bytes = FileTree.bytes(""), set = nil, asked = nil, where = nil, locks = nil }
end

--- Gives the bytes of `draft` to the file at `to` of `tree`.
function drafts.give(draft: Draft, tree: FileTree.Tree, to: string): (true) | (false, string, integer)
  local done, why, errno: boolean, string?, integer? = false, nil, nil
  -- The file is emptied by the open, so a cancel must not come between that and the close.
  ninep_client.wholly(function()
    local open, open_why, open_errno = tree:open(to, { reads = false, writes = true, appends = false, empties = true })
    if open == nil then
      why, errno = open_why, open_errno
      return
    end
    local text = draft.bytes:whole()
    local wrote, write_why, write_errno: boolean, string?, integer? = true, nil, nil
    if text ~= "" then wrote, write_why, write_errno = open:write(0, text) end
    done, why, errno = open:close(wrote)
    if not wrote then done, why, errno = false, write_why, write_errno end
  end)
  if not done then return false, why!, errno! end
  return true
end

return drafts
