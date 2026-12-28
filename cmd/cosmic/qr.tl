--- `cosmic qr` encodes text as a QR code, drawn as text for the terminal or as an SVG image. Its main use is to show
--- an address to a phone. [`cosmic.qr`] makes and draws the code. This module reads the command line and the text,
--- and writes the drawing.
---
--- The text drawing assumes light text on a dark terminal. `--invert` suits a light terminal. `--color` paints the
--- code black on white with ANSI escapes, so it is clear on either.
---
--- The text is the words joined by spaces. With no words, it reads standard input without one trailing newline
--- (`echo url | cosmic qr`), since a shell's line ending is not part of the text. Empty text is refused because its
--- code would show nothing.
---
--- `cosmic qr read [file|-]` reads a code back. It takes the text or SVG that `cosmic qr` drew, from the file or
--- standard input ([`Qr.decode_text`]), and prints the decoded text followed by a newline.
---
--- Like `cosmic json`, it prints no summary; standard output is only the code or the decoded text. Errors go to
--- standard error as `cosmic: qr: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.
---
--- Exit codes:
---
--- - 0: ok.
--- - 1: text too large for a code at the level, or a drawing that holds no readable code.
--- - 2: refused command line.
--- - 5: unreadable input or failed write.

local Verb = require("cmd.cosmic.help.qr")
local type Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Qr = require("cosmic.qr")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic qr` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- Standard input: [`bare.stdin`].
    stdin: bare.Stdin
    --- Writes a file whole: [`Flags.write`].
    write: function(path: string, data: string): (true) | (nil, Failure)
    --- Reads a file whole: [`Fs.read`].
    read: function(path: string): string?, string
  end
end

local LEVELS <const>: {string: Qr.Level} = { L = "L", M = "M", Q = "Q", H = "H" }

--- What the command line asks for.
local record Request
  mut level: Qr.Level
  mut quiet: integer
  mut invert: boolean
  mut ascii: boolean
  mut color: boolean
  mut svg: boolean
  mut scale: integer
  --- `-o`: the file the drawing goes to, nil for standard output.
  mut out?: string
  mut text?: string
  --- `read`: the drawing to read, "-" for standard input.
  mut reading?: string
end

--- Returns what `qr`'s `command` (`draw`, with no subcommand word, or `read`) asks for in `parsed` (from
--- Flags.dispatch), or nil and why it is refused.
local function arguments(command: string, parsed: Flags.Parsed): Request?, string
  if command == "read" then
    if #parsed.words > 1 then
      return nil, ("takes one file at most, not %d"):format(#parsed.words)
    end
    local file = parsed.words[1] or "-"
    if file == "" then return nil, bare.empty_file end
    return { level = "M", quiet = 4, invert = false, ascii = false, color = false, svg = false, scale = 8,
      reading = file }, ""
  end
  -- The spec's choices, bounds and defaults hold these: Flags.parse refused any other value.
  local request: Request = { level = assert(LEVELS[assert(parsed.values["--level"])]),
    quiet = assert(parsed.integers["--border"]),
    invert = parsed.set["--invert"] == true, ascii = parsed.set["--ascii"] == true,
    color = parsed.set["--color"] == true, scale = assert(parsed.integers["--scale"]),
    svg = parsed.set["--svg"] == true, out = parsed.values["-o"] }
  if request.out == "" then return nil, bare.empty_file end
  local first = parsed.words[1] or ""
  if not request.svg then
    -- `all` holds what the line gave; `values` holds --scale's default too.
    if parsed.all["--scale"] ~= nil then return nil, "--scale is for --svg" end
    if (request.out or ""):match("%.svg$") ~= nil then
      return nil, "-o " .. tostring(request.out) .. " names an SVG image: add --svg to draw one"
    end
  elseif request.out == nil and (first == "-" or first:match("%.svg$") ~= nil) then
    -- Catches `--svg <file>` when the first word looks like an output file; any other word reads as text.
    return nil, "--svg takes no file: -o " .. first .. " names the output, and -o - prints a code of all the words"
  else
    for _, name in ipairs({ "--invert", "--ascii", "--color" }) do
      if parsed.set[name] == true then return nil, name .. " is for text, not --svg" end
    end
  end
  if request.color and request.invert then
    return nil, "--invert is for a drawing without --color, which paints its own background"
  end
  if #parsed.words > 0 then request.text = table.concat(parsed.words, " ") end
  return request, ""
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  stdin = bare.stdin,
  write = Flags.write,
  read = function(path: string): string?, string
    local text, why = Fs.read(path)
    if text == nil then return nil, tostring(why) end
    return text, ""
  end,
}

--- `cosmic qr read`: prints the text of the code drawn in `file` ("-":
--- standard input), and returns the exit code.
local function read_back(to: verb.Io, complain: function(line: string), file: string): integer
  local drawing, why = bare.input(file, to.stdin, to.read)
  if drawing == nil then
    complain(why)
    return bare.undone
  end
  if drawing:match("^%s*$") ~= nil then
    complain("there is nothing to read")
    return bare.undone
  end
  local read, read_why = Qr.decode_text(drawing)
  if read == nil then
    complain((read_why.message:gsub("^qr: ", "")))
    return bare.failed
  end
  return bare.written(complain, to.out(read.text .. "\n"))
end

--- Runs the command Flags.dispatch read (`given`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(given: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("qr", to.err)
  local refuse = Flags.refuser(Verb, "cosmic qr", complain)
  local command = assert(given.path[1], "qr runs draw or read")
  local found, trouble = arguments(command, given.line)
  if found == nil then
    if command == "read" then return refuse("read: " .. trouble, "read") end
    return refuse(trouble)
  end
  local request: Request = found
  local reading = request.reading
  if reading ~= nil then return read_back(to, complain, reading) end
  local text = request.text
  if text == nil then
    local read, why = bare.read_all(to.stdin)
    if read == nil then
      complain(why)
      return bare.undone
    end
    text = read:gsub("\r?\n$", "", 1)
  end
  if text == "" then
    -- An empty word is the command line's; an empty standard input is the data's.
    if request.text ~= nil then
      return refuse("the text is empty; give the text or pipe it in")
    end
    complain("the text is empty; give the text or pipe it in")
    return bare.undone
  end
  local code, why = Qr.encode(text, { level = request.level })
  if code == nil then
    complain((why.message:gsub("^qr: ", "")))
    return bare.failed
  end
  local drawing = if request.svg then Qr.svg(code, { quiet = request.quiet, scale = request.scale }) .. "\n" else
    Qr.text(code, { quiet = request.quiet, invert = request.invert, ascii = request.ascii, color = request.color }) end
  local out = request.out
  if out == nil or out == "-" then return bare.written(complain, to.out(drawing)) end
  local ok, write_why = to.write(out, drawing)
  if not ok then
    complain(tostring(write_why))
    return bare.undone
  end
  return bare.ok
end

--- Runs `cosmic qr [options] [text...]`. Prints or writes the text's QR code or SVG, or with `read` prints the
--- decoded text of a drawn code. `argv` is the command line with `qr` at slot 1. `io` is where text is read and
--- written, defaulting to the process's own when nil. Returns the exit code: 0 ok, 1 for text too large or an
--- unreadable drawing, 2 for a refused command line, 5 for an input or write failure.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("qr", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `qr` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree,
--- so it is never stale-checked.
verb.spec = {
  name = "qr",
  guide = "more quick tools",
  tests = { "cmd.cosmic.qr_test", "cmd.cosmic.qr_tool_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`qr` prints the code, its SVG or the text it read, and nothing after; it exits 0 when it prints or writes, 1 when the text is too large for a code or a drawing holds no readable code, 2 when it refuses its command line, and 5 when it cannot read its input or a write fails.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/qr_test.tl)",
}

return verb
