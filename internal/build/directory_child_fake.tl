--- The child of cosmic/directory_test.tl, a main for [`Fake.build`]: "read", "write", "append" or "follow", and the file; or "upper",
--- which copies its input in capitals.

local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
-- What a program must hold to have its parent's directories.
local _ = require("cosmic.volume")

local function main(words: {string}): integer
  local verb, path, data = words[1] or "", words[2] or "", words[3] or ""
  if verb == "read" then
    local text, why = Fs.read(path)
    print(text or tostring(why))
  elseif verb == "write" then
    local ok, why = Fs.write(path, data)
    if ok == nil then print(tostring(why)) end
  elseif verb == "append" then
    local ok, why = Fs.append(path, data)
    if ok == nil then print(tostring(why)) end
  elseif verb == "upper" then
    assert(Fs.stdout:write(assert(Stream.read_all(Stream.from_fd(0))):upper()))
  else
    local file <close> = assert(Fs.open_read(path))
    for line in Stream.lines(Stream.from_fd(file.fd)):each() do
      print(line)
      if line == data then break end
    end
  end
  return 0
end

return main
