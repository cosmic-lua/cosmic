--- Internal: the changes of a disk, as [`FileTree.Disk.counted`] tells of them: how many there were, and the last of them, for
--- who asks what changed since.

local type FileTree = require("internal.cosmic.file_tree")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

--- How many of the last changes are kept. Who asks for more is told that all can have changed.
local KEPT <const> = 4096

local class Count
  --- How many there were.
  mut count: integer
  --- What the last ones were, by their number: false for one that is not known.
  last: mut {integer: {FileTree.Change} | false}
  --- Where a task waits for the next.
  news: Poll.Notifier

  --- Counts one more. nil is for a change of anything.
  function add(self, what?: {FileTree.Change})
    self.count = self.count + 1
    self.last[self.count] = if what ~= nil then what else false end
    self.last[self.count - KEPT] = nil
    self.news:notify_all()
  end

  --- Waits until the count is another than `seen`. Returns it and what changed since, nil if that is not known; nil and EINTR if the
  --- calling task is cancelled.
  function since(self, seen: integer): (integer, {FileTree.Change}?) | (nil, integer)
    while self.count == seen do
      if self.news:wait() == nil then return nil, sys.EINTR end
    end
    if seen < 0 or seen > self.count or self.count - seen > KEPT then return self.count, nil end
    local all: mut {FileTree.Change} = {}
    local told: mut {string: boolean} = {}
    for number = seen + 1, self.count do
      local what = self.last[number]
      if what == nil or what == false then return self.count, nil end
      for _, change in ipairs(what) do
        local name = change.what .. change.path
        if told[name] == nil then
          told[name] = true
          all[#all + 1] = change
        end
      end
    end
    return self.count, all
  end
end

local record changes
  type Count = Count
end

--- Returns the changes of a disk that had none yet.
function changes.new(): Count
  return { count = 0, last = {}, news = Poll.notifier() }
end

return changes
