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
    --- A system call failed; `errno` says why ([`Failure.system`], but
    --- for `ETIMEDOUT`, and [`Failure.broken`]).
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

  --- The text a person reads. With a path: `path: message`, or
  --- `path:line:column: message` where the failure is at a place, as a
  --- compiler says it. With no path: the message, then ` at line N,
  --- column M` where it is at a place.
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

--- A failure of `message`, about `path` when one is given, that no
--- system call returned: its errno is 0.
function Failure.new(message: string, path?: string): Failure
  return { kind = "other", message = message, path = path, errno = 0, line = nil, column = nil, code = nil, extended_code = nil }
end

--- A failure of `message` at `line` (and `column`, a byte from 1, when
--- given) of a text, about `path` when one is given: what a decoder
--- returns for what it refuses. Its errno is 0.
function Failure.at(message: string, line: integer, column?: integer, path?: string): Failure
  return { kind = "parse", message = message, path = path, errno = 0, line = line, column = column, code = nil, extended_code = nil }
end

--- The failure for `errno` from a system call, about `path` when one
--- is given: its message is `message` where given, else the errno's,
--- the same words on every OS ([`sys.errno_message`]). Its kind is
--- "timeout" for `ETIMEDOUT`, so a caller tells a timeout by its kind
--- wherever it came from, else "system"; a read's or a write's of a
--- stream is [`Failure.broken`]'s. `errno` is not 0: a failure
--- no system call gave is [`Failure.new`]'s ([`Failure.of_errno`]).
---
---     local fd, _, errno = sys.open(path, sys.O_RDONLY)
---     if fd == nil then return nil, Failure.system(errno, nil, "config: open " .. path) end
function Failure.system(errno: integer, path?: string, message?: string): Failure
  local kind: Failure.Kind = if errnos.name(errno) == "ETIMEDOUT" then "timeout" else "system" end
  return { kind = kind, message = message or errnos.message(errno), path = path, errno = errno, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- A failure of `message` that a library returned with its own `code`,
--- and `extended_code` where it gives one, about `path` when one is
--- given: what [`cosmic.sqlite`] returns. Its kind is `kind` where
--- given: "cancelled" for a call a caught signal stopped, "timeout" for
--- one past its time limit; else "library". Its errno is 0.
function Failure.coded(message: string, code: integer, extended_code?: integer, kind?: Failure.Kind, path?: string): Failure
  return { kind = kind or "library", message = message, path = path, errno = 0,
    line = nil, column = nil, code = code, extended_code = extended_code }
end

--- A wait that ran past its time limit, `message` saying which wait
--- ("timed out" when nil), about `path` when one is given. Its errno is 0.
---
---     return nil, Failure.timeout("connect to " .. host)
function Failure.timeout(message?: string, path?: string): Failure
  return { kind = "timeout", message = message or "timed out", path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- A wait stopped from outside before it ended, `message` saying which
--- ("cancelled" when nil), about `path` when one is given. Its errno is 0.
function Failure.cancelled(message?: string, path?: string): Failure
  return { kind = "cancelled", message = message or "cancelled", path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- What was waited on is closed for good, `message` saying what ("closed"
--- when nil), about `path` when one is given: a wait again fails the
--- same. Its errno is 0.
function Failure.closed(message?: string, path?: string): Failure
  return { kind = "closed", message = message or "closed", path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- What was read is not what was wanted, `message` saying how, about
--- `path` when one is given: a digest a download does not have. Its
--- errno is 0.
function Failure.mismatch(message: string, path?: string): Failure
  return { kind = "mismatch", message = message, path = path, errno = 0, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- `why`, met while doing what `context` says: a new failure of its
--- kind, path, errno, place and code, whose message is
--- `context: message`, so a caller that adds what it was doing keeps
--- the cause a caller acts on. `tostring` gives `context: message`,
--- after `path: ` when `why` has a path; `why` is left as it is.
---
---     if not ok then return nil, Failure.within(why, "tar: add_file") end
function Failure.within(why: Failure, context: string): Failure
  return { kind = why.kind, message = context .. ": " .. why.message, path = why.path, errno = why.errno,
    line = why.line, column = why.column, code = why.code, extended_code = why.extended_code }
end

--- `why`, about `path`: a new failure like it whose path is `path`, or
--- `why` itself where it names a path already. For a call that knows
--- which file it was at, of a failure from below that did not.
---
---     if not ok then return nil, Failure.about(why, path) end
function Failure.about(why: Failure, path: string): Failure
  if why.path ~= nil then return why end
  return { kind = why.kind, message = why.message, path = path, errno = why.errno, line = why.line, column = why.column,
    code = why.code, extended_code = why.extended_code }
end

--- The failure a wait's words name: kind "timeout" for "timed out"
--- ([`Poll.TIMEOUT`]), "cancelled" for "cancelled" ([`Poll.CANCELLED`])
--- or "interrupted" (a signal a [`Signal.guard`] caught), else "other".
--- Its message is `words`, about `path` when one is given. For the code that turns a wait's or a C
--- binding's words into a failure in one place.
---
---     local ok, why = sys.wait(fd, deadline)
---     if not ok then return nil, Failure.of_words(why) end
function Failure.of_words(words: string, path?: string): Failure
  if words == "timed out" then return Failure.timeout(words, path) end
  if words == "cancelled" or words == "interrupted" then return Failure.cancelled(words, path) end
  return Failure.new(words, path)
end

--- The failure of a system call that returned `why` and `errno`, as
--- [`cosmic.sys`] calls do: [`Failure.system`] where `errno` is set, else
--- [`Failure.of_words`] of `why` (0: the binding failed before any
--- system call did). About `path` when one is given.
---
---     local fd, why, errno = sys.open(path, sys.O_RDONLY)
---     if fd == nil then return nil, Failure.of_errno(errno, why, path) end
function Failure.of_errno(errno: integer, why: string, path?: string): Failure
  if errno ~= 0 then return Failure.system(errno, path) end
  return Failure.of_words(why, path)
end

--- The failure of a read or a write that ended its stream, the system
--- call having returned `why` and `errno`: its message is `why`, and its
--- kind "system", or "other" where `errno` is 0. For `ETIMEDOUT` too,
--- where [`Failure.system`]'s is "timeout": there the system gave up on
--- a peer that answers no more, so the stream is over, where a "timeout"
--- is the caller's own time limit, after which it may read again.
---
---     local data, why, errno = sys.read(fd, 4096)
---     if data == nil then return nil, Failure.broken(errno, why) end
function Failure.broken(errno: integer, why: string): Failure
  return { kind = if errno ~= 0 then "system" else "other" end, message = why, path = nil, errno = errno, line = nil, column = nil,
    code = nil, extended_code = nil }
end

--- A function that refuses for a module named `prefix`: it returns
--- nil and a failure of `prefix: why`, about `path` when one is given,
--- so a module writes its prefix once and each refusal is one return.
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
