--- A failure as a value of its own: what a call returns in place of a
--- value, `(T) | (nil, Failure)`, where a `string` would carry only the
--- words. A failure keeps the words (`message`), the path it concerns
--- (`path`) and the errno that says why (`errno`) apart, so a caller tests
--- the cause (`why.errno == sys.ENOENT`) and does not match the words.
---
---     local function read_config(path: string): (string) | (nil, Failure)
---       local fd, _, errno = sys.open(path, sys.O_RDONLY)
---       if fd == nil then
---         return nil, Failure.system(errno, path)
---       end
---       return read_all(fd) -- which closes fd
---     end
---
--- `tostring` gives the text a person reads, `path: message`, and so do
--- `print`, `error` and `assert` with a failure nothing catches. `..`
--- takes strings alone: write `tostring(why)` where text is wanted.
--- @computes

local errnos = require("internal.cosmic.errnos")

--- What went wrong, where, and why, returned by [`Failure.new`],
--- [`Failure.at`], [`Failure.system`], [`Failure.broken`],
--- [`Failure.coded`], [`Failure.timeout`], [`Failure.cancelled`], [`Failure.mismatch`] or
--- [`Failure.closed`].
local class Failure
  --- What kind of failure it is, for a caller that acts on the cause
  --- rather than the words: `if why.kind == "timeout" then retry() end`.
  --- Each constructor says which kind it gives.
  enum Kind
    --- Nothing more is known than the words ([`Failure.new`]).
    "other"
    --- A system call failed; `errno` says why ([`Failure.system`] except for `ETIMEDOUT`, and [`Failure.broken`]).
    "system"
    --- A text was refused at a place; `line` says where ([`Failure.at`]).
    "parse"
    --- A library returned its own code; `code` holds it
    --- ([`Failure.coded`]).
    "library"
    --- A wait ran past its time limit ([`Failure.timeout`], or
    --- [`Failure.system`] of `ETIMEDOUT`).
    "timeout"
    --- A wait was stopped from outside before it ended: a cancelled task
    --- of [`Poll.run`], or a signal the caller's [`Signal.guard`] holds
    --- ([`Failure.cancelled`]).
    "cancelled"
    --- What was read is not what was wanted: a download whose digest
    --- differs from the one given ([`Failure.mismatch`]).
    "mismatch"
    --- What was waited on is closed for good, so no later wait gives
    --- more: a listener closed, a passage whose starter closed it
    --- ([`Failure.closed`]).
    "closed"
  end

  --- What kind of failure it is.
  kind: Kind
  --- What went wrong, in words: `No such file or directory`.
  message: string
  --- The path the failure concerns, nil when it concerns none.
  path?: string
  --- The errno that says why, as [`cosmic.sys`] names them
  --- ([`sys.ENOENT`]), or 0 where no system call failed.
  errno: integer
  --- The line of the text the failure is at, from 1, nil when it is at
  --- no place in a text: a decoder's refusal names one.
  line?: integer
  --- The column of that line, a byte from 1, nil when only the line is
  --- known.
  column?: integer
  --- The library's own code for the failure, as the library names it
  --- ([`Sqlite.BUSY`]), nil where no library returned one.
  code?: integer
  --- The detail the library gives beside `code` ([`cosmic.sqlite`]'s
  --- extended result code), nil where it gives none.
  extended_code?: integer

  --- Returns the text a person reads. With a path, it gives `path: message`, or `path:line:column: message` when the
  --- failure is at a place, as a compiler prints it. With no path, it gives the message, followed by
  --- ` at line N, column M` when the failure is at a place.
  function __tostring(self): string
    local path, line, column = self.path or "", self.line, self.column
    local has_path = path ~= ""
    if line == nil then
      if has_path then return path .. ": " .. self.message end
      return self.message
    end
    if has_path then
      local place = path .. ":" .. tostring(line)
      if column ~= nil then place = place .. ":" .. tostring(column) end
      return place .. ": " .. self.message
    end
    local place = "line " .. tostring(line)
    if column ~= nil then place = place .. ", column " .. tostring(column) end
    return self.message .. " at " .. place
  end
end

--- Returns a failure with `message`, about `path` when given, for a failure that no system call returned. Its errno
--- is 0.
function Failure.new(message: string, path?: string): Failure
  return { kind = "other", message = message, path = path, errno = 0, line = nil, column = nil, code = nil, extended_code = nil }
end

--- Returns a parse failure with `message` at `line` (and byte `column`, from 1, when given), about `path` when given.
--- Decoders return this for input they refuse. Its errno is 0.
function Failure.at(message: string, line: integer, column?: integer, path?: string): Failure
  return { kind = "parse", message = message, path = path, errno = 0, line = line, column = column, code = nil, extended_code = nil }
end

--- Returns the failure for `errno` from a system call, about `path` when given. Its message is `message` if given, or
--- the message for `errno` ([`sys.errno_message`]), which is the same on every OS. Its kind is "timeout" for
--- `ETIMEDOUT`, so a caller can check for timeouts by kind, and "system" otherwise. For a read or write that ends a
--- stream, use [`Failure.broken`]. `errno` must not be 0; use [`Failure.new`] when no system call failed, or
--- [`Failure.of_errno`] when `errno` may be 0.
---
---     local fd, _, errno = sys.open(path, sys.O_RDONLY)
---     if fd == nil then return nil, Failure.system(errno, nil, "config: open " .. path) end
function Failure.system(errno: integer, path?: string, message?: string): Failure
  local kind: Failure.Kind = if errnos.name(errno) == "ETIMEDOUT" then "timeout" else "system" end
  return { kind = kind, message = message or errnos.message(errno), path = path, errno = errno, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- Returns a failure with `message` and a library's own `code` (and `extended_code` if given), about `path` if given,
--- as [`cosmic.sqlite`] returns. Its kind is `kind` if given, or "library" otherwise. Use "cancelled" when a caught
--- signal stops a call, and "timeout" when a call passes its time limit. Its errno is 0.
function Failure.coded(message: string, code: integer, extended_code?: integer, kind?: Failure.Kind, path?: string): Failure
  return { kind = kind or "library", message = message, path = path, errno = 0,
    line = nil, column = nil, code = code, extended_code = extended_code }
end

--- Returns a timeout failure for a wait that passed its time limit, about `path` when given. `message` says which
--- wait, or defaults to "timed out". Its errno is 0.
---
---     return nil, Failure.timeout("connect to " .. host)
function Failure.timeout(message?: string, path?: string): Failure
  return { kind = "timeout", message = message or "timed out", path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- Returns a cancelled failure for a wait stopped from outside before it ended, about `path` when given. `message`
--- says which wait, or defaults to "cancelled". Its errno is 0.
function Failure.cancelled(message?: string, path?: string): Failure
  return { kind = "cancelled", message = message or "cancelled", path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- Returns a closed failure when what was waited on is closed for good, so waiting again fails the same way.
--- `message` says what closed (or defaults to "closed"), about `path` when given. Its errno is 0.
function Failure.closed(message?: string, path?: string): Failure
  return { kind = "closed", message = message or "closed", path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- Returns a mismatch failure when what was read is not what was expected, such as a download with the wrong digest.
--- `message` says how it differs, about `path` when given. Its errno is 0.
function Failure.mismatch(message: string, path?: string): Failure
  return { kind = "mismatch", message = message, path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- Returns a new failure that wraps `why` with `context`. The new failure keeps the kind, path, errno, place and code
--- of `why`, and sets the message to `context: message`. A caller can add what it was doing while keeping the cause
--- that callers act on. `tostring` returns `context: message`, after `path: ` when `why` has a path. The call leaves
--- `why` unchanged.
---
---     if not ok then return nil, Failure.within(why, "tar: add_file") end
function Failure.within(why: Failure, context: string): Failure
  return { kind = why.kind, message = context .. ": " .. why.message, path = why.path, errno = why.errno,
    line = why.line, column = why.column, code = why.code, extended_code = why.extended_code }
end

--- Returns a copy of `why` with `path` set, or `why` itself if it already has a path. Use this when a caller knows
--- the file for a failure that did not record one.
---
---     if not ok then return nil, Failure.about(why, path) end
function Failure.about(why: Failure, path: string): Failure
  if why.path ~= nil then return why end
  return { kind = why.kind, message = why.message, path = path, errno = why.errno, line = why.line, column = why.column,
    code = why.code, extended_code = why.extended_code }
end

--- Returns a failure with message `words`, about `path` when given, for turning a wait's or C binding's message into
--- a failure in one place. Its kind is "timeout" for "timed out" ([`Poll.TIMEOUT`]), "cancelled" for "cancelled"
--- ([`Poll.CANCELLED`]) or "interrupted" (a signal caught by [`Signal.guard`]), and "other" otherwise.
---
---     local ok, why = sys.wait(fd, deadline)
---     if not ok then return nil, Failure.of_words(why) end
function Failure.of_words(words: string, path?: string): Failure
  if words == "timed out" then return Failure.timeout(words, path) end
  if words == "cancelled" or words == "interrupted" then return Failure.cancelled(words, path) end
  return Failure.new(words, path)
end

--- Returns the failure for a system call that returned `errno` and `why`, as [`cosmic.sys`] calls do, about `path`
--- when given. When `errno` is not 0, it calls [`Failure.system`]. When `errno` is 0 (the binding failed before
--- calling the OS), it calls [`Failure.of_words`] with `why`.
---
---     local fd, why, errno = sys.open(path, sys.O_RDONLY)
---     if fd == nil then return nil, Failure.of_errno(errno, why, path) end
function Failure.of_errno(errno: integer, why: string, path?: string): Failure
  if errno ~= 0 then return Failure.system(errno, path) end
  return Failure.of_words(why, path)
end

--- Returns the failure for a read or write that ended its stream, with message `why` and `errno`. Its kind is
--- "system", or "other" when `errno` is 0. Unlike [`Failure.system`], `ETIMEDOUT` also has kind "system". In that
--- case the OS gave up on an unresponsive peer and the stream is over, whereas kind "timeout" is the caller's own
--- time limit after which the caller may read again.
---
---     local data, why, errno = sys.read(fd, 4096)
---     if data == nil then return nil, Failure.broken(errno, why) end
function Failure.broken(errno: integer, why: string): Failure
  return { kind = if errno ~= 0 then "system" else "other" end, message = why, path = nil, errno = errno, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- Returns a function that refuses for a module named `prefix`. Calling it returns nil and a failure with message
--- `prefix: why`, about `path` when given, so a module writes its prefix once.
---
---     local refuse = Failure.refuser("tar")
---     if size < 0 then return refuse("negative size") end
function Failure.refuser(prefix: string): function(why: string, path?: string): nil, Failure
  local lead = prefix .. ": "
  return function(why: string, path?: string): nil, Failure
    return nil, Failure.new(lead .. why, path)
  end
end

return Failure
