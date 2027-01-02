--- Files a test lays out: a project to build, a tree to check.

local Fs = require("cosmic.fs")

local record files_fixture
end

--- Writes `files`, text by path, under `root`, and makes `root` and each directory on the way.
function files_fixture.write(root: string, files: {string: string})
  assert(Fs.mkdirs(root))
  for path, text in pairs(files) do
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
    assert(Fs.write(root .. "/" .. path, text))
  end
end

return files_fixture
