--- Makes a test directory reachable by the user a policy's child runs as when the runner is root ([`Child.start`]'s
--- `policy`). That user owns none of the host's files, so it can search only directories that every user can search.
--- A test's own directories are private to their owner, so a test that grants a path beneath a test directory without
--- `isolate` file opens them first.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record searchable
end

--- Adds search permission for every user to `dir` and each ancestor directory that lacks it and that this process can
--- change. Leaves other directories unchanged. Returns `dir`.
function searchable.open(dir: string): string
  local above = dir
  while above ~= "/" and above ~= "." do
    local st, _ = sys.stat(above)
    if st ~= nil and (st.mode & 1) == 0 then
      local _, _ = sys.chmod(above, (st.mode & 4095) | 5)
    end
    above = Fs.dirname(above)
  end
  return dir
end

--- Adds search permission, without read permission, for every user to `dir` alone.
function searchable.enter(dir: string)
  local st, _ = sys.stat(dir)
  if st ~= nil then
    local _, _ = sys.chmod(dir, (st.mode & 4095) | 1)
  end
end

--- Adds read and write permissions for every user to `path`, and search permission if `path` is a directory. A test
--- calls this on a path it grants as writable, because the user of a root caller's child owns nothing there. Returns
--- `path`.
function searchable.share(path: string): string
  local st, _ = sys.stat(path)
  if st ~= nil then
    local _, _ = sys.chmod(path, (st.mode & 4095) | (if st.kind == "dir" then 7 else 6 end))
  end
  return path
end

return searchable
