--- The calls into the host that the driver's modules make through one
--- record, so that a test can put another in their place for as long as
--- it needs and restore them: the new checker holds a library's functions
--- fixed, and a test cannot assign [`Fs.append`] itself. A module that a
--- test stands a call in for takes that call from [`Seams.calls`], and
--- nothing else is routed through it.
local Child = require("cosmic.child")
local Descriptor = require("ci.descriptor")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")

local record Seams
  --- Each call, named for the library function it starts as.
  record Calls
    mut child_run: function(argv: {string}, options?: Child.Options): Child.Result?, string
    mut env_all: function(): {string:string}
    mut env_get: function(name: string): string?
    mut fs_absolute: function(path: string): string?, string
    mut fs_append: function(path: string, data: string, mode?: integer): boolean, string
    mut fs_status: function(path: string): (Fs.Status) | (nil, Failure)
    mut fs_put: function(fd: integer, bytes: string): boolean, string
    fs_read: function(path: string): string?, string
    proc_user: function(name: string): Proc.User?, string
    mut signal_guard: function(): Signal.Guard?, string
    sys_getuid: function(): integer
    sys_mkdtemp: function(template: string): (string) | (nil, string, integer)
    sys_pread: function(fd: integer, count: integer, offset: integer): (string) | (nil, string, integer)
  end
  --- The calls in force: the library's, until a test assigns its own to a
  --- field of the record, and puts the library's back.
  calls: function(): Calls
end

local current: Seams.Calls = {
  child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    -- In words, as the pinned release's Child.run returns them too.
    local result, why = Child.run(argv, options or { timeout_ns = Child.FOREVER })
    if result == nil then return nil, tostring(why) end
    return result, ""
  end,
  env_all = Env.all,
  env_get = Env.get,
  fs_absolute = function(path: string): string?, string
    local real, why = Fs.absolute(path)
    if real == nil then return nil, tostring(why) end
    return real, ""
  end,
  fs_append = function(path: string, data: string, mode?: integer): boolean, string
    local appended, why = Fs.append(path, data, mode)
    if not appended then return false, tostring(why) end
    return true, ""
  end,
  fs_status = Fs.status,
  fs_put = function(fd: integer, data: string): boolean, string
    local wrote, why = Descriptor.put(fd, data)
    if not wrote then return false, tostring(why) end
    return true, ""
  end,
  fs_read = function(path: string): string?, string
    local text, why = Fs.read(path)
    if text == nil then return nil, tostring(why) end
    return text, ""
  end,
  -- Words on both checkers: the pinned release returns a string, this checkout a Failure.
  proc_user = function(name: string): Proc.User?, string
    local account, why = Proc.user(name)
    if account == nil then return nil, tostring(why) end
    return account, ""
  end,
  signal_guard = function(): Signal.Guard?, string
    local guard, why = Signal.guard()
    if guard == nil then return nil, tostring(why) end
    return guard, ""
  end,
  sys_getuid = sys.getuid,
  -- Bound and given back, on both checkers: the pinned release declares one list `string?, string, integer`, this
  -- checkout two, the string alone or the failure.
  sys_mkdtemp = function(template: string): (string) | (nil, string, integer)
    local path, why, errno = sys.mkdtemp(template)
    if path == nil then return nil, why, errno end
    return path
  end,
  sys_pread = function(fd: integer, count: integer, offset: integer): (string) | (nil, string, integer)
    local read, why, errno = sys.pread(fd, count, offset)
    if read == nil then return nil, why, errno end
    return read
  end,
}

function Seams.calls(): Seams.Calls
  return current
end

return Seams
