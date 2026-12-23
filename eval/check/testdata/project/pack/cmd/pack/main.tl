--- `pack`: makes, lists and unpacks archives.
local Flags = require("cosmic.flags")
local pack = require("pack")

local function complain(why: string): integer
  Flags.std_io().err("pack: " .. why)
  return Flags.FAILED
end

--- Prints a line for each file of the archive the words name.
local function show(got: Flags.Parsed, sums: boolean): integer
  local files, why = pack.files(got.words[1] or "")
  if files == nil then return complain(why) end
  for _, line in ipairs(pack.lines(files, sums)) do
    print(line)
  end
  return 0
end

local COMMANDS <const>: {string: Flags.Command} = {
  create = { about = "archive a directory's files", usage = "<archive> <dir>", run = function(got: Flags.Parsed): integer
    local made, why = pack.create(got.words[1] or "", got.words[2] or "")
    return if made then 0 else complain(why) end
  end },
  list = { about = "print each file's size and path", usage = "<archive>", run = function(got: Flags.Parsed): integer
    return show(got, false)
  end },
  sum = { about = "print each file's SHA-256 and path", usage = "<archive>", run = function(got: Flags.Parsed): integer
    return show(got, true)
  end },
  extract = { about = "unpack an archive", usage = "<archive> <dest>", run = function(got: Flags.Parsed): integer
    local done, why = pack.extract(got.words[1] or "", got.words[2] or "")
    return if done then 0 else complain(why) end
  end },
}

return function(argv: {string}): integer
  return Flags.main(argv, COMMANDS, "pack")
end
