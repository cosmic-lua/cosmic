--- `cosmic codec` converts bytes to text and back, for quick checks (such as inspecting a token in hex) where writing
--- a script costs more. It reads a file or standard input and writes the encoding, or with `-d` the decoded bytes,
--- and nothing else. Like `cosmic json`, it prints no summary (its `spec` is `bare`), because its standard output is
--- data for a pipe. Its exit status is 0 when done, 2 for a refused command line, or 5 for an input or write it could
--- not use. Errors go to standard error as `cosmic: codec: ...`.
---
--- The encodings are those of [`cosmic.codec`]: hex, base64 and base64url, and no others. Decode is always `-d`,
--- because `base64 -d` and `base64 -D` differ between platforms.
---
--- Encoding writes one line and a newline. Unlike GNU base64, which wraps at 76 columns by default, it does not wrap
--- unless `--wrap N` is given, because the output is usually a token to paste or a value for `$(...)`. Empty input
--- writes only the newline.
---
--- Decoding ignores ASCII whitespace anywhere in the text (space, tab, newline, return, form feed, vertical tab), so
--- wrapped output and a trailing newline read back. Everything else is strict, as in [`cosmic.codec`]. An invalid
--- character, misplaced padding, a bad length or nonzero trailing bits exits 5 and gives the 0-based byte offset in
--- the input as given, whitespace included. That offset is the first fault, or the last character for a length or
--- trailing-bits fault. The defaults match what each encoder writes: base64 must be padded with `=`, and base64url
--- must not be (the form JSON Web Tokens use). `--lenient` accepts the other form: missing padding on base64, and `=`
--- padding on base64url. Hex has no padding, so `--lenient` with hex is refused.
---
--- The input is streamed 64 KiB at a time through the incremental coders below, which are [`Stream.Transform`]s
--- driven by [`Stream.transform_writer`]. A short read, such as from a pipe, continues reading until the chunk is
--- full or the input ends. Encoding writes each chunk's text as soon as it is made. Decoding holds one chunk's bytes
--- back (the writer's `hold`) until the next chunk has decoded, so an input of at most 64 KiB writes nothing when it
--- is refused.
---
--- A padding, length or misplaced-`=` fault shows only at the end of the input. A decoder therefore reads the whole
--- stream to find one, in bounded memory regardless of size, and for an input over 64 KiB may have written most of
--- its bytes before it refuses. A file named by `-o` is renamed into place at the end instead, so a refused input
--- leaves it unchanged. An invalid character is refused as soon as its chunk is read.

local Verb = require("cmd.cosmic.help.codec")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")
local plural = require("internal.build.plural")

--- The `cosmic codec` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The encodings, by the name a command line gives.
  enum Name
    "hex"
    "base64"
    "base64url"
  end

  --- One incremental transform, a chunk at a time: a [`Stream.Transform`] that holds nothing back (its `pending` is
  --- always false). `update(chunk)` takes bytes (or text) and returns the ready output, possibly "". [`finish()`]
  --- marks the end of input and returns what is left, or nil and a Failure when a decoder refuses the text. An
  --- encoder never fails. A decoder fails only at `finish`. It cannot tell a bad length from a bad character until
  --- the text ends, and the whole-string decoders report the length first, so it keeps the first bad character and
  --- continues. A coder holds at most three characters of an unfinished group, plus a small amount of state,
  --- regardless of input size, and returns all available output on each call. After `finish`, `update` and `finish`
  --- raise.
  interface Coder is Stream.Transform
  end

  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- Standard input, read a chunk at a time when no file is named: [`bare.stdin`].
    stdin: bare.Stdin
  end
end

-- A coder or the verb's output Writer is made as cosmic/stream.tl's "How an
-- object of this module is made" says: a record of its own per kind, its
-- methods on that record and its state in fields.

--- One base64 alphabet. `encode` and `decode` are how [`cosmic.codec`] writes and reads it whole. `class` is a
--- pattern matching a character outside the alphabet, `padded` is whether its text ends in `=`, and `name` is what
--- its refusals call it. `class`, `padded` and `name` must match the whole-string decoder's private values, so a
--- coder's refusals read the same.
local record Alphabet
  encode: function(string): string
  decode: function(string): (string) | (nil, Failure)
  class: string
  padded: boolean
  name: string
end

local STANDARD <const>: Alphabet = {
  encode = Codec.base64, decode = Codec.unbase64,
  class = "[^A-Za-z0-9+/]", padded = true, name = "base64",
}
local URL <const>: Alphabet = {
  encode = Codec.base64url, decode = Codec.unbase64url,
  class = "[^A-Za-z0-9_-]", padded = false, name = "base64url",
}

--- The hex encoder: each chunk's digits, as it comes.
local class HexEncoder is verb.Coder
  mut done: boolean

  function pending(self): boolean
    return false
  end

  function update(self, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    return Codec.hex(chunk)
  end

  function finish(self): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    self.done = true
    return ""
  end
end

--- A base64 encoder: whole groups of three bytes go out as they come,
--- and the last one or two are padded, if the alphabet pads, at `finish`.
local class Base64Encoder is verb.Coder
  alphabet: Alphabet
  mut carry: string
  mut done: boolean

  function pending(self): boolean
    return false
  end

  function update(self, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    local data = self.carry .. chunk
    local whole = #data - #data % 3
    self.carry = data:sub(whole + 1)
    if whole == 0 then return "" end
    return self.alphabet.encode(if whole == #data then data else data:sub(1, whole) end)
  end

  function finish(self): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    self.done = true
    return self.alphabet.encode(self.carry)
  end
end

--- The hex decoder.
local class HexDecoder is verb.Coder
  mut total: integer
  mut carry: string
  --- The first character that is no hex digit: where it lies and what
  --- it is.
  mut bad_at: integer?
  mut bad_byte: integer
  mut done: boolean

  function pending(self): boolean
    return false
  end

  function update(self, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    local before = self.total - #self.carry
    self.total = self.total + #chunk
    if self.bad_at ~= nil then return "" end
    local data = self.carry .. chunk
    -- Valid text decodes in one pass through the library. Only a refusal, or a bad character in the held-back byte,
    -- searches for the first bad character.
    local even = #data - #data % 2
    local tail = data:sub(even + 1)
    if not tail:find("[^0-9a-fA-F]") then
      local out, _why = Codec.unhex(if even == #data then data else data:sub(1, even) end)
      if out ~= nil then
        self.carry = tail
        return out
      end
    end
    local at = data:find("[^0-9a-fA-F]")
    assert(at ~= nil, "codec: hex text refused though every character is a digit")
    self.bad_at, self.bad_byte, self.carry = before + at, assert(data:byte(at), "the offset found is a byte of the data"), ""
    return ""
  end

  function finish(self): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    self.done = true
    if self.total % 2 ~= 0 then
      return nil, Failure.new(("codec: hex text of odd length %d"):format(self.total))
    end
    local bad_at = self.bad_at
    if bad_at ~= nil then
      return nil, Failure.new(("codec: byte 0x%02x at %d is not a hex digit"):format(self.bad_byte, bad_at))
    end
    return ""
  end
end

--- A decoder for an alphabet, as the whole-string one is: the same
--- refusals in the same order, the same words, and offsets counted from
--- the first character fed.
local class Base64Decoder is verb.Coder
  alphabet: Alphabet
  mut total: integer
  -- Characters of the group in progress, all in the alphabet.
  mut carry: string
  -- The position and byte of the first character outside the alphabet. From there on, the decoder tracks only how
  -- many characters follow and whether all of them are `=`, which decides whether it is padding.
  mut bad_at: integer?
  mut bad_byte: integer
  mut run: integer
  mut run_pad: boolean
  mut done: boolean

  function pending(self): boolean
    return false
  end

  function update(self, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    local a = self.alphabet
    local before = self.total - #self.carry
    self.total = self.total + #chunk
    if self.bad_at ~= nil then
      self.run = self.run + #chunk
      if self.run_pad and chunk:find("[^=]") ~= nil then self.run_pad = false end
      return ""
    end
    local data = self.carry .. chunk
    -- As in [`HexDecoder`]: a chunk whose whole groups the library
    -- decodes needs no search for a bad character. A group ending in
    -- `=` is left to the search below, since the library would take
    -- it for padding.
    local whole = #data - #data % 4
    if whole > 0 and data:byte(whole) ~= 61 then
      local tail = data:sub(whole + 1)
      if not tail:find(a.class) then
        local out, _why = a.decode(if whole == #data then data else data:sub(1, whole) end)
        if out ~= nil then
          self.carry = tail
          return out
        end
      end
    end
    local at = data:find(a.class)
    local usable = if at ~= nil then at - 1 else #data end
    whole = usable - usable % 4
    self.carry = data:sub(whole + 1, usable)
    if at ~= nil then
      self.bad_at, self.bad_byte = before + at, assert(data:byte(at), "the offset found is a byte of the data")
      self.run = #data - at + 1
      self.run_pad = self.bad_byte == 61 and data:find("[^=]", at) == nil
    end
    if whole == 0 then return "" end
    return (assert(a.decode(data:sub(1, whole))))
  end

  function finish(self): (string) | (nil, Failure)
    if self.done then error("codec: coder is finished", 2) end
    self.done = true
    local a = self.alphabet
    local name = a.name
    local total = self.total
    if a.padded then
      if total % 4 ~= 0 then
        return nil, Failure.new(("codec: %s text of length %d, not a multiple of 4"):format(name, total))
      end
    elseif total % 4 == 1 then
      return nil, Failure.new(("codec: %s text of length %d leaves one character over"):format(name, total))
    end
    local bad_at = self.bad_at
    if bad_at ~= nil and not (a.padded and self.run_pad and self.run <= 2) then
      if self.bad_byte == 61 then
        return nil, Failure.new(("codec: %s text has misplaced '=' padding at %d"):format(name, bad_at))
      end
      return nil, Failure.new(("codec: byte 0x%02x at %d is outside the %s alphabet"):format(
        self.bad_byte, bad_at, name))
    end
    local carry = self.carry
    if #carry < 2 then return "" end
    -- The last, partial group decodes as the whole-string decoder
    -- would see it, padded out if the alphabet is.
    local last = if a.padded then carry .. ("="):rep(4 - #carry) else carry end
    local out, why = a.decode(last)
    if out == nil then return nil, why end
    return out
  end
end

local function base64_encoder(a: Alphabet): verb.Coder
  local c: Base64Encoder = { alphabet = a, carry = "", done = false }
  return c
end

local function hex_decoder(): verb.Coder
  local c: HexDecoder = {
    total = 0, carry = "", bad_byte = 0, bad_at = nil, done = false,
  }
  return c
end

local function base64_decoder(a: Alphabet): verb.Coder
  local c: Base64Decoder = {
    alphabet = a, total = 0, carry = "", bad_byte = 0, bad_at = nil, run = 0, run_pad = false, done = false,
  }
  return c
end

--- Returns an incremental encoder for `name` (hex, base64 or base64url). `update` takes chunks of bytes and returns
--- the encoded text so far, holding back at most two bytes of an unfinished base64 group. `finish` returns the rest,
--- with the padding [`Codec.base64`] writes. The concatenated chunks match the whole-string encoder for any chunking.
function verb.encoder(name: verb.Name): verb.Coder
  if name == "hex" then
    local c: HexEncoder = { done = false }
    return c
  elseif name == "base64" then
    return base64_encoder(STANDARD)
  else
    return base64_encoder(URL)
  end
end

--- Returns an incremental decoder for `name` (hex, base64 or base64url). It is as strict as the whole-string decoders
--- ([`Codec.unhex`], [`Codec.unbase64`], [`Codec.unbase64url`]) and refuses with the same reason, with offsets
--- counted from the first character fed for any chunking. `update` returns the bytes decoded from whole groups,
--- holding back at most three characters. `finish` returns the remaining bytes, or `nil` and the reason.
function verb.decoder(name: verb.Name): verb.Coder
  if name == "hex" then
    return hex_decoder()
  elseif name == "base64" then
    return base64_decoder(STANDARD)
  else
    return base64_decoder(URL)
  end
end

--- The encodings, by the name a command line gives.
local names: {verb.Name} = { "hex", "base64", "base64url" }

local by_word: mut {string:verb.Name} = {}
for _, each in ipairs(names) do
  by_word[each] = each
end

local function known(word: string): verb.Name?
  return by_word[word]
end

--- Pattern class of refused characters for each encoding (`=` is checked separately, as padding).
local refused: {string:string} = {
  hex = "[^0-9a-fA-F]",
  base64 = "[^A-Za-z0-9+/=]",
  base64url = "[^A-Za-z0-9_=%-]",
}

--- Returns `text` without its ASCII whitespace.
local function squeezed(text: string): string
  return (text:gsub("[ \t\n\r\f\v]", ""))
end

--- Returns the 0-based offset in `text` of the `at`th character that is not ASCII whitespace (1-based), mapping a
--- fault in the squeezed text to its position in the input as given.
local function offset_of(text: string, at: integer): integer
  local seen = 0
  for i = 1, #text do
    if not text:sub(i, i):find("^[ \t\n\r\f\v]") then
      seen = seen + 1
      if seen == at then return i - 1 end
    end
  end
  return math.max(#text - 1, 0)
end

--- Bytes of input read, coded and written at a time.
local chunk_size <const> = 1 << 16

--- The whitespace `decoding` skips, as a pattern class.
local blank <const> = "[ \t\n\r\f\v]"

--- Returns `text` with a newline inserted wherever a line is full and more follows.
local function shaped(self: Encoding, text: string): string
  local wrap = self.wrap
  if wrap <= 0 then return text end
  local parts: mut {string} = {}
  local at = 1
  local column = self.column
  while at <= #text do
    if column == wrap then
      parts[#parts + 1] = "\n"
      column = 0
    end
    local take = math.min(wrap - column, #text - at + 1)
    parts[#parts + 1] = text:sub(at, at + take - 1)
    column = column + take
    at = at + take
  end
  self.column = column
  return table.concat(parts)
end

--- An encoder that writes its text in lines of `wrap` columns when `wrap` is positive, and ends with a newline at
--- `finish` (so empty input writes only the newline).
local class Encoding is verb.Coder
  inner: verb.Coder
  wrap: integer
  --- How many columns of the line in progress are written.
  mut column: integer

  function pending(self): boolean
    return false
  end

  function update(self, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
    return shaped(self, (assert(self.inner:update(chunk))))
  end

  function finish(self): (string) | (nil, Failure)
    return shaped(self, (assert(self.inner:finish()))) .. "\n"
  end
end

--- Returns an encoder for `name` that wraps lines to `wrap` columns when `wrap` is positive and ends with a newline
--- at `finish`. Empty input writes only the newline. `name` is hex, base64 or base64url; `wrap` is 0 for one line.
local function encoding(name: verb.Name, wrap: integer): verb.Coder
  local c: Encoding = { inner = verb.encoder(name), wrap = wrap, column = 0 }
  return c
end

local function fail(self: Decoding, why: string): nil, Failure
  local failure = Failure.new(why)
  self.failed = failure
  return nil, failure
end

--- Records and returns `why`, a [`cosmic.codec`] refusal, with the offset of the text's end.
local function at_end(self: Decoding, why: Failure): nil, Failure
  return fail(self, ("%s (at offset %d)"):format(tostring(why):gsub("^codec: ", ""),
    self.last or math.max(self.fed - 1, 0)))
end

--- A decoder of text with ASCII whitespace anywhere in it.
local class Decoding is verb.Coder
  inner: verb.Coder
  name: verb.Name
  --- A pattern class of what `name`'s text may not hold.
  wrong: string
  lenient: boolean
  -- Bytes fed so far, characters that are not whitespace, and the
  -- offset of the last of them.
  mut fed: integer
  mut seen: integer
  mut last: integer?
  -- The first `=`: its offset and how many `=` and other characters
  -- follow, which is all the padding rules need.
  mut pad_at: integer?
  mut pad_run: integer
  mut pad_other: boolean
  mut failed: Failure?

  function pending(self): boolean
    return false
  end

  function update(self, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local name = self.name
    local clean = squeezed(chunk)
    local bad = clean:find(self.wrong)
    if bad ~= nil then
      return fail(self, ("byte 0x%02x at offset %d is not in the %s alphabet"):format(
        assert(clean:byte(bad), "the offset found is a byte of the text"), self.fed + offset_of(chunk, bad), name))
    end
    if #clean > 0 then
      self.seen = self.seen + #clean
      self.last = self.fed + assert(chunk:find("[^ \t\n\r\f\v]" .. blank .. "*$"),
        "a chunk with a byte left after squeezing has a last one that is not blank") - 1
    end
    local body = clean
    if name ~= "hex" then
      if self.pad_at == nil then
        local pad = clean:find("=", 1, true)
        if pad ~= nil then
          self.pad_at = self.fed + offset_of(chunk, pad)
          self.pad_run = #clean - pad + 1
          self.pad_other = clean:find("[^=]", pad) ~= nil
          if name == "base64url" then body = clean:sub(1, pad - 1) end
        end
      else
        self.pad_run = self.pad_run + #clean
        if clean:find("[^=]") ~= nil then self.pad_other = true end
        if name == "base64url" then body = "" end
      end
    end
    self.fed = self.fed + #chunk
    -- The strict decoder refuses only at `finish`.
    return assert(self.inner:update(body))
  end

  function finish(self): (string) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local name, seen, pad_at = self.name, self.seen, self.pad_at
    -- Padding: `=` is only ever a run at the end, at most two long.
    local head = ""
    if pad_at ~= nil then
      if self.pad_run > 2 or self.pad_other then
        return fail(self, ("misplaced '=' padding at offset %d"):format(pad_at))
      end
      if name == "base64url" and not self.lenient then
        return fail(self, ("'=' padding at offset %d is not accepted for base64url; --lenient accepts it"):format(
          pad_at))
      end
      if name == "base64url" and seen % 4 ~= 0 then
        return fail(self, ("base64url padding at offset %d does not complete a group of four"):format(pad_at))
      end
    elseif name == "base64" and self.lenient and seen % 4 ~= 0 then
      if seen % 4 == 1 then
        return fail(self, ("base64 text of length %d leaves one character over (at offset %d)"):format(
          seen, self.last or 0))
      end
      head = assert(self.inner:update(("="):rep(4 - seen % 4)))
    end
    local out, why = self.inner:finish()
    if out == nil then return at_end(self, why) end
    return head .. out
  end
end

--- Returns a decoder for `name` that ignores ASCII whitespace anywhere in the text. `update` refuses a character
--- outside the alphabet at once. Length and padding faults wait for `finish`, because only the end of the text shows
--- whether they are faults. Both calls return `nil` and a failure naming a byte offset from 0, counted in the input
--- as given. `name` is hex, base64 or base64url. `lenient` accepts the other padding spelling.
function verb.decoding(name: verb.Name, lenient: boolean): verb.Coder
  local c: Decoding = {
    inner = verb.decoder(name), name = name, wrong = assert(refused[name], "every name has its refused bytes"), lenient = lenient,
    fed = 0, seen = 0, last = nil, pad_at = nil, pad_run = 0, pad_other = false, failed = nil,
  }
  return c
end

--- Returns `bytes` encoded with `name`, wrapped to `wrap` columns when `wrap` is positive, and always ending in a
--- newline. `name` is hex, base64 or base64url; `wrap` is 0 for one line.
function verb.encode(name: verb.Name, bytes: string, wrap: integer): string
  return (assert(Stream.run(encoding(name, wrap), bytes)))
end

--- Decodes `text` in encoding `name`, ignoring ASCII whitespace. Returns the bytes, or `nil` and a message naming a
--- byte offset. `name` is hex, base64 or base64url. `lenient` accepts the other padding spelling.
function verb.decode(name: verb.Name, text: string, lenient: boolean): string?, string
  local got, failure = Stream.run(verb.decoding(name, lenient), text)
  if got == nil then return nil, tostring(failure) end
  return got, ""
end

--- What a command line asks for.
local record Request
  name: verb.Name
  decode: boolean
  mut wrap: integer
  lenient: boolean
  mut file?: string
  --- `-o`: the file the output goes to, nil for standard output.
  mut target?: string
end

--- Returns the request for `parsed`, or nil and why it is refused.
local function arguments(parsed: Flags.Parsed): Request?, string
  local words = parsed.words
  if #words == 0 then
    return nil, "name an encoding: " .. table.concat(names, ", ")
  end
  local name = known(words[1])
  if name == nil then
    return nil, ("no such encoding: %s; use %s"):format(if words[1] == "" then "an empty word names none" else words[1] end, table.concat(names, ", "))
  end
  local request: Request = {
    name = name, decode = parsed.set["--decode"] == true,
    wrap = 0, lenient = parsed.set["--lenient"] == true,
  }
  if #words > 2 then
    return nil, "give an encoding and a file at most, not " .. plural.count(#words, "word")
  end
  request.file = words[2]
  local file = request.file
  if file == "" then return nil, bare.empty_file end
  if file == "-" then request.file = nil end
  local target = parsed.values["-o"]
  if target == "" then return nil, bare.empty_file end
  if target ~= "-" then request.target = target end
  local wrap = parsed.integers["--wrap"]
  if wrap ~= nil then
    if request.decode then
      return nil, "--wrap applies only to encoding, not -d"
    end
    request.wrap = wrap
  end
  if request.lenient then
    if not request.decode then return nil, "--lenient is for -d" end
    if request.name == "hex" then
      return nil, "--lenient has nothing to accept for hex, which has no padding"
    end
  end
  return request, ""
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  stdin = bare.stdin,
}

--- The Writer passed to [`Stream.transform_writer`]: writes to `to.out` or the staged `-o` file. `lost` records a
--- write failure message to distinguish it from a coder refusal. Closing renames the staged file into place; `abort`
--- leaves any existing file untouched.
local class OutputWriter is Stream.Writer
  out: function(text: string): boolean, string
  file: Fs.Staged?
  mut lost: string?

  function write(self, text: string): (true) | (nil, Failure)
    local file = self.file
    if file ~= nil then
      local ok, why = file:write(text)
      if ok then return true end
      self.lost = tostring(why)
      return nil, why
    end
    local ok, why = self.out(text)
    if ok then return true end
    self.lost = bare.lost(why)
    return nil, Failure.new(why)
  end

  function close(self): (true) | (nil, Failure)
    local file = self.file
    if file == nil then return true end
    local ok, why = file:close()
    if ok then return true end
    self.lost = tostring(why)
    return nil, why
  end

  function abort(self): (true) | (nil, Failure)
    local file = self.file
    if file ~= nil then return file:abort() end
    return true
  end
end

--- Runs the line Flags.dispatch read (`read`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local given = read.line
  local complain = bare.complainer("codec", to.err)
  local refuse = Flags.refuser(Verb, "cosmic codec", complain)
  local request, trouble = arguments(given)
  if request == nil then
    return refuse(trouble)
  end
  local opened, read_trouble = bare.open(request.file, to.stdin)
  if opened == nil then
    complain(read_trouble)
    return bare.undone
  end
  local reader: Stream.Reader = opened
  local file: Fs.Staged? = nil
  local target = request.target
  if target ~= nil then
    local made, make_trouble = Fs.output(target)
    if made == nil then
      complain(tostring(make_trouble))
      local _, _ = reader:close()
      return bare.undone
    end
    file = made
  end
  local decode = request.decode
  local coder = if decode then verb.decoding(request.name, request.lenient) else encoding(request.name, request.wrap) end
  local source = request.file or "standard input"
  -- A Writer over `to.out`, local because no Stream helper adapts a
  -- function to a Writer and no other verb needs one. `lost` is why a
  -- write failed, which tells it from a coder's refusal.
  local output: OutputWriter = { out = to.out, file = file, lost = nil }
  -- A decoder's output is held one chunk back, so that an input of at
  -- most one chunk that is refused writes nothing: see the head of this
  -- file.
  local sink = Stream.transform_writer(output, coder, { hold = if decode then 1 else 0 end })
  --- Complains of `line` and ends the run in failure, releasing the input.
  local function stop(line: string): integer
    complain(line)
    local _, _ = sink:abort()
    local _, _ = reader:close()
    return bare.undone
  end
  --- Returns the message for what `sink` refused: a lost write or a coder's refusal.
  local function blame(why: string): string
    local lost = output.lost
    return if lost ~= nil then lost else source .. ": " .. why end
  end
  while true do
    -- A read may come up short; fill the chunk, so that what is held
    -- back is a whole chunk of input and not the last read.
    local chunk, why = Stream.read_up_to(reader, chunk_size)
    if chunk == nil then return stop(tostring(why)) end
    local wrote, refusal = sink:write(chunk)
    if not wrote then return stop(blame(tostring(refusal))) end
    if #chunk < chunk_size then break end
  end
  local committed, last_refusal = sink:close()
  if not committed then return stop(blame(tostring(last_refusal))) end
  local closed, close_why = reader:close()
  if not closed then
    complain(tostring(close_why))
    return bare.undone
  end
  return bare.ok
end

--- Runs `cosmic codec <encoding> [options] [<file>|-]`. Writes the encoding of the input (or with `-d`, the decoded
--- bytes) to standard output or the `-o` file. Returns the exit code: 0 on success, 2 for a refused command line, or
--- 5 for an input or write failure. `argv` is the command line with `codec` at slot 1. `io` sets where text is read
--- and written, defaulting to the process streams when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("codec", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `codec` verb as [`cmd/cosmic/verb_list.tl`] lists it. Reads what it is
--- given, never the tree.
verb.spec = {
  name = "codec",
  guide = "more quick tools",
  tests = { "cmd.cosmic.codec_test", "cmd.cosmic.codec_tool_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`codec` prints its text or bytes and nothing after. It exits 0 on success, 2 for a refused command line, and 5 for a read, decode, or write failure.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/codec_test.tl)",
}

return verb
