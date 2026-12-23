--- What the bare verbs (`json`, `hash`, `codec`, `archive`, `fetch`,
--- `time`, `rand`, `qr`, `acme`, `tailscale`: the specs with `bare = true`, cmd/cosmic/verb_spec.tl) share:
--- the standard output and error a run writes to, the complaint line's
--- `cosmic: <verb>: ` prefix, the exit codes every one of them uses,
--- the refusal to read a terminal, the escape that keeps a name or a
--- header from moving the terminal, and the URL with its password taken
--- out, and the [`Io`] every verb writes through. A verb keeps the rest:
--- the fields its own [`Io`] adds, which a test stands in for, and what it
--- prints. A test runs a verb with [`bare_fixture.capture`] (internal/build/bare_fixture.tl).

local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local type Stream = require("cosmic.stream")

--- The pieces of a bare verb.
local record bare
  --- Where a verb's run writes: what a test stands in for. A verb whose
  --- run reads more (standard input, the network, the clock) declares
  --- `record Io is bare.Io` with those fields.
  interface Io
    --- Writes to standard output, as given: the caller adds newlines.
    --- False and why when the bytes did not all go, so the run can say
    --- so: its exit status is its only verdict.
    out: function(text: string): boolean, string
    --- Writes one complaint line, without its newline.
    err: function(line: string)
  end

  --- What gives standard input as a Reader, or nil and why: the one type of a verb's `stdin`
  --- ([`bare.stdin`]).
  type Stdin = function(): Stream.Reader?, string

  --- How `escape` writes what it finds.
  record EscapeOptions
    --- Write a backslash as `\\`, and tab, newline and return as `\t`,
    --- `\n` and `\r`, so the escaped text can be read back; any other
    --- control byte is `\xHH` either way. Overrides `keep_tab_newline`.
    named?: boolean
    --- Leave a tab and a newline as they are, escaping every other
    --- control byte (a header line, whose lines the caller joins with
    --- newlines, keeps its tabs). `fetch` uses it, so a carriage return
    --- is what it escapes.
    keep_tab_newline?: boolean
    --- Escape too each byte that is not part of valid UTF-8, and the
    --- bytes of each C1 control (U+0080 to U+009F, which a UTF-8
    --- terminal obeys) and of each invisible format character that
    --- reorders or hides text ([`bare.spoofing`]): text another party
    --- chose, as a tailnet peer's name, then passes only as characters
    --- a terminal prints in the order they are written.
    strict_utf8?: boolean
  end

  --- The exit code of a run that did what was asked.
  mut ok: integer
  --- The exit code of a run that ran and found a fault in what it
  --- looked for: a checksum that did not match, a path or a member that
  --- is not there, a value that cannot be printed.
  mut failed: integer
  --- The exit code of a command line refused as it was typed: an option, a value or a word that the
  --- line alone shows is wrong.
  mut refused: integer
  --- The exit code of a run that could not do what was asked: a file it could not read or write, a
  --- write to standard output that was lost, a network request that failed, or input data it refused.
  mut undone: integer
  --- What every bare verb says of an empty file argument.
  mut empty_file: string
end

bare.ok = 0
bare.failed = Flags.FAILED
bare.refused = Flags.REFUSED
-- TODO: give acme, agent and mcp `undone` for a read or a request that failed, and release for a failed listing
-- of its releases; then the verbs that are not bare, whose `cosmic help exit` text still counts a failed read or
-- write as 1, and a file run's missing file.
bare.undone = Flags.UNDONE
bare.empty_file = "an empty file name"

--- Writes `text` to standard output, as given. False and why when the
--- bytes did not all go, so a run can say so: its exit status is its
--- only verdict.
function bare.out(text: string): boolean, string
  local wrote, why = Fs.put(Fs.stdout, text)
  if not wrote then return false, tostring(why) end
  return true, ""
end

--- Writes one complaint line to standard error, adding its newline.
function bare.err(line: string)
  local _, _ = Fs.put(Fs.stderr, line .. "\n")
end

--- The function a run of the verb `name` complains through: `line` goes
--- to `err` as `cosmic: <name>: <line>`, what a terminal would act on in it
--- escaped ([`bare.escape`]): a line often names a path, or repeats what a
--- file or a server said.
--- @param name the verb's name
--- @param err where a complaint line goes, without its newline
function bare.complainer(name: string, err: function(line: string)): function(line: string)
  return function(line: string)
    err("cosmic: " .. name .. ": " .. bare.escape(line, { keep_tab_newline = true, strict_utf8 = true }))
  end
end

--- The complaint for a write to standard output that did not go, for a
--- run that reports its complaint later than it makes it.
--- @param why what stopped the bytes
function bare.lost(why: string): string
  return "standard output: " .. why
end

--- `word`, a word or an option's value a refusal repeats: `""` where it is empty, which would else end the refusal
--- after its "not".
function bare.shown(word: string): string
  return if word == "" then "\"\"" else word end
end

--- Whether a write to standard output went: true, or false after a
--- complaint of `standard output: <why>`. Takes what `out` returns.
--- @param complain the run's complaint function
--- @param ok whether the bytes all went
--- @param why what stopped them, when they did not
function bare.delivered(complain: function(line: string), ok: boolean, why: string): boolean
  if ok then return true end
  complain(bare.lost(why))
  return false
end

--- What a write to standard output returns as an exit code: 0, or
--- [`bare.undone`] and a complaint, since a value lost to a full disk or a closed pipe
--- is no success. Takes what `out` returns.
function bare.written(complain: function(line: string), ok: boolean, why: string): integer
  if bare.delivered(complain, ok, why) then return bare.ok end
  return bare.undone
end

--- Standard input as a Reader: [`Flags.reader`]'s for "-", which refuses a terminal, where nothing would
--- end the bytes. The `stdin` of every verb's [`Io`] that reads standard input, and so the one place a
--- verb's "-" reaches it.
function bare.stdin(): Stream.Reader?, string
  local reader, why = Flags.reader("-")
  if reader == nil then return nil, why end
  return reader, ""
end

--- The whole of what `open` gives (a verb's `stdin`), or nil and why: for a verb that reads its input
--- whole rather than as it streams.
--- @param open what gives the Reader, or nil and why
function bare.read_all(open: bare.Stdin): string?, string
  local reader, why = open()
  if reader == nil then return nil, why end
  local text, trouble = require("cosmic.stream").read_all(reader)
  if text == nil then return nil, "standard input: " .. tostring(trouble) end
  return text, ""
end

--- The whole of the file `path` names, or of standard input (`stdin`) for "-" or no file at all: the one
--- way a verb that reads its input whole reads "-". Nil and why, naming the file, where it cannot be read.
--- @param path the file, "-", or nil for none named
--- @param stdin what gives standard input
--- @param read what reads a file whole, which a test stands in for; [`Fs.read`] when nil
function bare.input(path: string?, stdin: bare.Stdin, read?: function(path: string): string?, string): string?, string
  if path == nil or path == "-" then return bare.read_all(stdin) end
  if read ~= nil then return read(path) end
  local text, failure = Fs.read(path)
  if text == nil then return nil, tostring(failure) end
  return text, ""
end

--- The Reader over the file `path` names, or over standard input (`stdin`) for "-" or no file at all: the
--- one way a verb that streams its input opens "-". Nil and why, naming the file, where it cannot be
--- opened.
--- @param path the file, "-", or nil for none named
--- @param stdin what gives standard input
function bare.open(path: string?, stdin: bare.Stdin): Stream.Reader?, string
  if path == nil or path == "-" then return stdin() end
  local reader, failure = require("cosmic.stream").open(path)
  if reader == nil then return nil, tostring(failure) end
  return reader, ""
end

--- A `stdin` that gives `text`, or refuses where it is nil: what a verb's test stands in for standard
--- input with.
--- @param text the bytes, or nil for none
function bare.stdin_of(text?: string): bare.Stdin
  return function(): Stream.Reader?, string
    if text == nil then return nil, "standard input: none in this test" end
    return require("cosmic.stream").from_string(text), ""
  end
end

--- Whether code point `c` is a C1 control or a format character that
--- reorders or hides the text around it: a zero-width space, joiner or
--- mark (U+200B to U+200F), a line or paragraph separator or a bidi
--- embedding or override (U+2028 to U+202E), a bidi isolate (U+2066 to
--- U+2069), the Arabic letter mark, U+061C, or the byte order mark, U+FEFF. A peer could otherwise show
--- a name that reads as another's.
function bare.spoofing(c: integer): boolean
  return (c >= 0x80 and c <= 0x9F) or (c >= 0x200B and c <= 0x200F) or (c >= 0x2028 and c <= 0x202E) or
    (c >= 0x2066 and c <= 0x2069) or c == 0x061C or c == 0xFEFF
end

--- `text` with each byte from 0x80 on as `\xHH`, unless it starts a
--- valid UTF-8 character that is not [`bare.spoofing`], which passes
--- whole. An escaped character comes out as one escape per byte.
local function strict_utf8(text: string): string
  local out: mut {string} = {}
  local i = 1
  while true do
    local at = text:find("[\128-\255]", i)
    if at == nil then
      out[#out + 1] = text:sub(i)
      return table.concat(out)
    end
    out[#out + 1] = text:sub(i, at - 1)
    local lead = assert(text:byte(at), "find answers a byte's index")
    -- The lead byte gives the length, never utf8.offset, which steps past
    -- any continuation bytes that follow the character as well.
    local width = if utf8.len(text, at, at) ~= 1 then 1 elseif lead < 0xE0 then 2 elseif lead < 0xF0 then 3 else 4 end
    if width > 1 and not bare.spoofing((assert(utf8.codepoint(text, at), "a valid character has one"))) then
      out[#out + 1] = text:sub(at, at + width - 1)
    else
      for k = at, at + width - 1 do
        out[#out + 1] = string.format("\\x%02X", (assert(text:byte(k), "the character's bytes are there")))
      end
    end
    i = at + width
  end
end

--- `text` with each byte a terminal would act on -- 0x00 through 0x1f
--- and 0x7f -- as `\xHH`, so a name, a cell or a header never moves the
--- terminal or starts a line of its own. Bytes from 0x80 on, valid UTF-8
--- or not, pass through as they are unless `options.strict_utf8`.
--- `options` chooses the spellings of backslash, tab, newline and return.
--- @param text the text to make safe to print
--- @param options `named`, `keep_tab_newline` and `strict_utf8`; all off when nil
function bare.escape(text: string, options?: bare.EscapeOptions): string
  local named = options ~= nil and options.named == true
  local keep_tab_newline = options ~= nil and options.keep_tab_newline == true
  local pattern = "[\0-\31\127]"
  if named then
    pattern = "[\0-\31\127\\]"
  elseif keep_tab_newline then
    pattern = "[\0-\8\11-\31\127]"
  end
  local safe = text:gsub(pattern, function(byte: string): string
    if named then
      if byte == "\\" then return "\\\\" end
      if byte == "\t" then return "\\t" end
      if byte == "\n" then return "\\n" end
      if byte == "\r" then return "\\r" end
    end
    return string.format("\\x%02X", (assert(byte:byte(), "gsub hands over one byte")))
  end)
  if options == nil or options.strict_utf8 ~= true then return safe end
  return strict_utf8(safe)
end

--- `url` with any userinfo replaced by `***`, for every place a verb
--- prints one: a password in a URL must not reach a log.
function bare.redact_url(url: string): string
  local scheme, authority, rest = url:match("^(%a+://)([^/?#]*)(.*)$")
  if scheme == nil then return url end
  assert(authority ~= nil and rest ~= nil, "a match sets every capture")
  if not authority:find("@", 1, true) then return url end
  local host = assert(authority:match("([^@]*)$"), "the pattern matches an empty tail at worst")
  return scheme .. "***@" .. host .. rest
end

return bare
