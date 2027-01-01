--- Internal: a folder of things that programs make by opening its file `clone`, as the folders of Plan 9's /net are
--- ([`cosmic.service.commands`], [`cosmic.service.unix`]). Each thing has an id, and a folder with that name. It is gone once no
--- program has a file of it open.

local type Directory = require("cosmic.directory")
local type Failure = require("cosmic.failure")
local Rand = require("cosmic.rand")
local Service = require("cosmic.service")

local record clones
  --- What a thing is made of.
  record One
    --- Its files. An open of `clone` is one of the file `ctl`.
    files: {string: Service.At}
    --- Ends it. Called once.
    close: function()
  end

  --- Returns `file`, which has an `open`, as one that keeps the thing while it is open.
  type Keeps = function(file: Directory.File): Service.At
end

--- Returns the folder, with `readme` as its README. `make` makes the thing with the id that it is given. A file that did not go through its `keeps` does
--- not keep the thing. `name` is the name of the file that makes one, `clone` if nil.
function clones.folder(readme: string, make: function(id: string, keeps: clones.Keeps): clones.One, name?: string): Service.At
  local all: mut {string: clones.One} = {}

  local function new(): (clones.One) | (nil, Failure)
    local id, why = Rand.id()
    if id == nil then return nil, why end
    local users = 0
    local made = make(id, function(file: Directory.File): Service.At
      local open = assert(file.open)
      return Service.file({ mode = file.mode, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
        local its, unopened = open(how)
        if its == nil then return nil, unopened end
        users = users + 1
        return { read = its.read, write = its.write, close = function(whole: boolean): (true) | (nil, Failure)
          local close = its.close
          local trouble: Failure? = nil
          if close ~= nil then
            local closed, unclosed = close(whole)
            if closed == nil then trouble = unclosed end
          end
          users = users - 1
          local one = all[id]
          if users == 0 and one ~= nil then
            all[id] = nil
            one.close()
          end
          if trouble ~= nil then return nil, trouble end
          return true
        end }
      end })
    end)
    all[id] = made
    return made
  end

  local clone: Directory.File = { mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
    local made, why = new()
    if made == nil then return nil, why end
    return assert(assert(made.files["ctl"])("", "")).open!(how)
  end }

  return Service.folder({ README = Service.readme(readme), [name or "clone"] = Service.file(clone) }, {
    names = function(): {string}
      local names: mut {string} = {}
      for id in pairs(all) do
        names[#names + 1] = id
      end
      table.sort(names)
      return names
    end,
    find = function(id: string): Service.At?
      local one = all[id]
      return if one ~= nil then Service.folder(one.files) else nil end
    end,
  })
end

return clones
