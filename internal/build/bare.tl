--- Shared helpers for bare verbs (`json`, `codec`, `archive`, `fetch`, `time`, `qr`, `image`, `acme`, `tailscale`:
--- the specs with `bare = true` in cmd/cosmic/verb_spec.tl). Provides standard output and error, the
--- `cosmic: <verb>: ` error prefix, shared exit codes, refusing to read a terminal, escaping names and headers so
--- they cannot control the terminal, redacting passwords in URLs, and the [`Io`] every verb writes through. Each verb
--- defines the rest: any extra fields on its own [`Io`] (which tests replace) and what it prints. Tests run a verb
--- with [`bare_fixture.capture`] (internal/build/bare_fixture.tl).

local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local TerminalText = require("cosmic.terminal_text")
local type Json = require("cosmic.json")
local type Stream = require("cosmic.stream")

--- The pieces of a bare verb.
local record bare
  --- Output sinks for a verb run, which tests replace. A verb that needs more (standard input, the network, the
  --- clock) declares `record Io is bare.Io` with those fields.
  interface Io
    --- Writes `text` to standard output as given. The caller adds newlines. Returns false and an error message if not
    --- all bytes were written, so the run can report the failure because its exit status is its only verdict.
    out: function(text: string): boolean, string
    --- Writes one complaint line, without its newline.
    err: function(line: string)
  end

  --- Function that returns standard input as a Reader, or nil and an error message on failure. Used as the type of a
  --- verb's `stdin` ([`bare.stdin`]).
  type Stdin = function(): Stream.Reader?, string

  --- How `escape` writes what it finds.
  type EscapeOptions = TerminalText.Options

  --- The exit code of a run that did what was asked.
  mut ok: integer
  --- The exit code of a run whose answer is no: a checksum that did not match, or a path or member that does not
  --- exist.
  mut failed: integer
  --- The exit code of a command line refused as it was typed: an option, a value or a word that the
  --- line alone shows is wrong.
  mut refused: integer
  --- The exit code of a run that could not do what was asked: a file it could not read or write, a
  --- write to standard output that was lost, a network request that failed, or input data it refused.
  mut undone: integer
  --- What every bare verb says of an empty file argument.
  mut empty_file: string

  --- [`TerminalText.spoofing`].
  mut spoofing: function(c: integer): boolean
  --- [`TerminalText.escape`].
  mut escape: function(text: string, options?: TerminalText.Options): string
end

bare.ok = 0
bare.failed = Flags.FAILED
bare.refused = Flags.REFUSED
bare.undone = Flags.UNDONE
bare.empty_file = "an empty file name"

--- Writes `text` to standard output as given. Returns false and an error message if not all bytes were written, so a
--- run can report the failure because its exit status is its only verdict.
function bare.out(text: string): boolean, string
  local wrote, why = Fs.stdout:write(text)
  if not wrote then return false, tostring(why) end
  return true, ""
end

--- Writes one complaint line to standard error, adding its newline.
function bare.err(line: string)
  local _, _ = Fs.stderr:write(line .. "\n")
end

--- Returns a function that reports errors for a run of the verb `name`. It passes `line` to `err` as
--- `cosmic: <name>: <line>`, escaping what a terminal would act on with [`TerminalText.lines`]. A line often names a
--- path or repeats what a file or a server said. `err` receives each line without its newline.
function bare.complainer(name: string, err: function(line: string)): function(line: string)
  return function(line: string)
    err("cosmic: " .. name .. ": " .. TerminalText.lines(line))
  end
end

--- Returns the complaint message for a failed write to standard output, for runs that report the failure later. `why`
--- is the write error.
function bare.lost(why: string): string
  return "standard output: " .. why
end

--- Returns `word` for display in a refusal message, or `""` if `word` is empty, which would otherwise end the refusal
--- after "not".
function bare.shown(word: string): string
  return if word == "" then "\"\"" else word end
end

--- Returns true if a write to standard output succeeded. Otherwise calls `complain` with `standard output: <why>` and
--- returns false. Takes the values returned by `out`: `ok` is whether all bytes were written, and `why` is the error
--- when they were not. `complain` is the run's complaint function.
function bare.delivered(complain: function(line: string), ok: boolean, why: string): boolean
  if ok then return true end
  complain(bare.lost(why))
  return false
end

--- Returns the exit code for a write to standard output: 0 on success, or [`bare.undone`] after calling `complain` on
--- failure, because output lost to a full disk or a closed pipe is not a success. Takes the values returned by `out`.
function bare.written(complain: function(line: string), ok: boolean, why: string): integer
  if bare.delivered(complain, ok, why) then return bare.ok end
  return bare.undone
end

--- Writes `value` to standard output as JSON followed by a newline, and returns the exit code from [`bare.written`].
--- If `value` cannot be encoded as JSON, writes nothing, reports the reason through `complain`, and returns
--- [`bare.undone`]. `out` is the run's `out` ([`bare.Io`]). `complain` is the run's complaint function. `value` is
--- any value [`Json.encode_any`] accepts. `layout` sets the JSON layout and defaults to compact when nil.
function bare.print_json(out: function(text: string): boolean, string, complain: function(line: string), value: any, layout?: Json.TextLayout): integer
  local text, why = require("cosmic.json").encode_any(value, { layout = layout })
  if text == nil then
    complain("the value cannot be written as JSON: " .. tostring(why))
    return bare.undone
  end
  return bare.written(complain, out(text .. "\n"))
end

--- Returns standard input as a Reader via [`Flags.reader`] for "-", or nil and an error message if it cannot be
--- opened (including when standard input is a terminal, where nothing would end the stream). Used as `stdin` in every
--- verb's [`Io`] that reads standard input, so it is the one place a verb's "-" reaches standard input.
function bare.stdin(): Stream.Reader?, string
  local reader, why = Flags.reader("-")
  if reader == nil then return nil, tostring(why) end
  return reader, ""
end

--- Reads and returns all bytes from `open` (a verb's `stdin`), for verbs that read their input whole rather than
--- streaming it. Returns nil and an error message if opening or reading fails.
function bare.read_all(open: bare.Stdin): string?, string
  local reader, why = open()
  if reader == nil then return nil, why end
  local text, trouble = require("cosmic.stream").read_all(reader)
  if text == nil then return nil, "standard input: " .. tostring(trouble) end
  return text, ""
end

--- Reads and returns the entire file at `path`, or standard input (`stdin`) if `path` is "-" or nil. This is the
--- single way a verb that reads its input whole handles "-". Returns nil and an error message naming the file if it
--- cannot be read. `read` is the file-reading function (which tests can replace), defaulting to [`Fs.read`] when nil.
function bare.input(path: string?, stdin: bare.Stdin, read?: function(path: string): string?, string): string?, string
  if path == nil or path == "-" then return bare.read_all(stdin) end
  if read ~= nil then return read(path) end
  local text, failure = Fs.read(path)
  if text == nil then return nil, tostring(failure) end
  return text, ""
end

--- Returns a Reader for the file at `path`, or for standard input (`stdin`) if `path` is "-" or nil. This is the
--- single way a verb that streams its input opens "-". Returns nil and an error message naming the file if it cannot
--- be opened.
function bare.open(path: string?, stdin: bare.Stdin): Stream.Reader?, string
  if path == nil or path == "-" then return stdin() end
  local reader, failure = require("cosmic.stream").open(path)
  if reader == nil then return nil, tostring(failure) end
  return reader, ""
end

--- Returns a `stdin` function for tests that provides `text`, or fails if `text` is nil. `text` is the input bytes,
--- or nil for no input.
function bare.stdin_of(text?: string): bare.Stdin
  return function(): Stream.Reader?, string
    if text == nil then return nil, "standard input: none in this test" end
    return require("cosmic.stream").from_string(text), ""
  end
end

bare.spoofing = TerminalText.spoofing
bare.escape = TerminalText.escape

--- Returns `url` with any userinfo replaced by `***`. Use this wherever a verb prints a URL, because a password in a
--- URL must not reach a log.
function bare.redact_url(url: string): string
  local scheme, authority, rest = url:match("^(%a+://)([^/?#]*)(.*)$")
  if scheme == nil then return url end
  assert(authority ~= nil and rest ~= nil, "a match sets every capture")
  if not authority:find("@", 1, true) then return url end
  local host = assert(authority:match("([^@]*)$"), "the pattern matches an empty tail at worst")
  return scheme .. "***@" .. host .. rest
end

return bare
