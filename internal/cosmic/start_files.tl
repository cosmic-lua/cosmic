--- The directory for the files that a sandbox's start makes for itself: the
--- database it seals for its relay or its program, the certificates its
--- program trusts, and the empty directory it builds a root on. They are the
--- tool's own, as its cores are, so they are kept beside those and not in
--- TMPDIR, which is the programs'.
---
--- It is `$XDG_CACHE_HOME/cosmic/starts` ([`Fs.cache_dir`]), beside the
--- cores and databases this program runs from. A root caller's is
--- [`ROOT`], as its program's user cannot search root's home. Where neither
--- can be written (no HOME, or a sandbox around this process), it is TMPDIR.
--- One that is full is no reason to go elsewhere: the start fails.
---
---     local dir = assert(StartFiles.mkdtemp("cosmic-relay-"))

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record StartFiles
end

--- A root caller's directory: root's, 0755, in /run, which only root may
--- write.
local ROOT <const> = "/run/cosmic-sandbox-starts"

--- [`ROOT`], made where it is missing; nil where it, or /run, is not a
--- directory that root alone may write.
local function roots(): string?
  local _, _ = sys.mkdir(ROOT, 0x1ed)
  for _, path in ipairs({ Fs.dirname(ROOT), ROOT }) do
    local st, _ = sys.lstat(path)
    if st == nil or st.kind ~= "dir" or st.uid ~= 0 or (st.mode & 0x12) ~= 0 then return nil end
  end
  local open, _ = sys.chmod(ROOT, 0x1ed)
  return if open then ROOT else nil end
end

--- Whether this process may make a directory in `real`: found by making one, as access(2) does not ask Landlock. Another
--- failure, such as a full file system, is left for the caller's own step to report.
local function writable(real: string): boolean
  local made, _, errno = sys.mkdtemp(real .. "/probe-XXXXXX")
  if made ~= nil then
    local _, _ = sys.rmdir(made)
    return true
  end
  if errno == sys.EACCES or errno == sys.EPERM then return false end
  -- It tells a read-only file system.
  local allowed, _ = sys.access(real, sys.W_OK | sys.X_OK)
  return allowed
end

--- The directory, by its real path, or nil where this process has none that it can write but TMPDIR.
function StartFiles.directory(): string?
  local own: string? = nil
  if sys.geteuid() == 0 then
    own = roots()
  else
    local cache, _ = Fs.cache_dir("starts")
    own = cache
  end
  if own == nil then return nil end
  local real, _ = sys.realpath(own)
  return if real ~= nil and writable(real) then real else nil end
end

--- A new directory of mode 0700 in [`StartFiles.directory`], or in TMPDIR where there is none, named with `prefix`
--- and a random suffix, by its real path. The caller removes it.
function StartFiles.mkdtemp(prefix: string): (string) | (nil, Failure)
  local parent = StartFiles.directory()
  if parent == nil then
    local shared = Fs.temp_dir()
    local real, trouble, errno = sys.realpath(shared)
    if real == nil then return nil, Failure.of_errno(errno, trouble, shared) end
    parent = if real == "/" then "" else real end
  end
  local made, trouble, errno = sys.mkdtemp(parent .. "/" .. prefix .. "XXXXXX")
  if made == nil then return nil, Failure.of_errno(errno, trouble, parent) end
  return made
end

return StartFiles
