--- `cosmic image`: displays pictures in the terminal and prints what each is. [`cosmic.image`] reads and draws them.
--- This module reads the command line and files, and writes the output. A file may come from anyone, so the terminal
--- receives a PNG made here from the pixels, not the original file.
---
--- Exit 0 means success, and exit 2 means a refused command line. Exit 5 means an unreadable file, a file that is not
--- an image or is damaged, or a failed write. Damage past the header shows only when the picture is drawn. Processing
--- continues past a file that fails. Errors go to standard error as `cosmic: image: ...`. Its `spec`
--- (cmd/cosmic/verb_spec.tl) is `bare`.

local Verb = require("cmd.cosmic.help.image")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Proc = require("cosmic.proc")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic image` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- Standard input: [`bare.stdin`].
    stdin: bare.Stdin
    --- Reads a file whole: [`Fs.read`].
    read: function(path: string): string?, string
    --- The terminal cell size for standard output, or nil when it draws no pictures.
    cells: function(): Image.TextOptions?
  end
end

--- What the formats are called.
local NAMES <const>: {Image.Format: string} = { png = "PNG", jpeg = "JPEG", gif = "GIF", webp = "WebP" }

--- Formats `why` under `name`, without the module's `image: ` prefix that the verb's error already includes.
local function said(name: string, why: Failure): string
  return name .. ": " .. (tostring(why):gsub("^image: ", ""))
end

--- The environment variable `name` as a count of at least 1, else nil.
local function counted(name: string): integer?
  local count = (Env.get(name) or ""):match("^[1-9]%d?%d?%d?$")
  return if count == nil then nil else math.tointeger(tonumber(count)) end
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  stdin = bare.stdin,
  read = function(path: string): string?, string
    local text, why = Fs.read(path)
    if text == nil then return nil, tostring(why) end
    return text, ""
  end,
  cells = function(): Image.TextOptions?
    if not Proc.draws(Fs.stdout.fd) then return nil end
    -- As in POSIX, `COLUMNS` and `LINES` take precedence over the terminal's reported size. A program in a browser
    -- has no other.
    local columns, rows = counted("COLUMNS"), counted("LINES")
    if columns == nil or rows == nil then
      local size, _ = sys.winsize(Fs.stdout.fd)
      if size == nil or size.columns < 1 or size.rows < 1 then return {} end
      columns, rows = size.columns, size.rows
    end
    -- Leave room for the picture's line and the prompt.
    return { columns = columns, rows = math.max(1, rows - 2) }
  end,
}

--- Shows the picture in `file` (`-` for standard input) in `cells`, or its line alone when `cells` is nil. Returns
--- the exit code.
local function show(file: string, to: verb.Io, complain: function(line: string), cells?: Image.TextOptions): integer
  local name = if file == "-" then "standard input" else file end
  local bytes, why = bare.input(file, to.stdin, to.read)
  if bytes == nil then
    complain(why)
    return bare.undone
  end
  local info, info_why = Image.info(bytes)
  if info == nil then
    complain(said(name, info_why))
    return bare.undone
  end
  local wrote = bare.written(complain, to.out(("%s: %s, %d x %d\n"):format(bare.escape(name), NAMES[info.format] or info.format,
    info.width, info.height)))
  if wrote ~= bare.ok or cells == nil then return wrote end
  local pixels, pixels_why = Image.decode(bytes)
  if pixels == nil then
    complain(said(name, pixels_why))
    return bare.undone
  end
  local text, text_why = Image.text(pixels, cells)
  if text == nil then
    complain(said(name, text_why))
    return bare.undone
  end
  return bare.written(complain, to.out(text))
end

--- Runs the command Flags.dispatch read (`given`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(given: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("image", to.err)
  local refuse = Flags.refuser(Verb, "cosmic image", complain)
  local files = given.line.words
  if #files == 0 then return refuse("name a file, or - for standard input") end
  local piped = 0
  for _, file in ipairs(files) do
    if file == "" then return refuse(bare.empty_file) end
    if file == "-" then piped = piped + 1 end
  end
  if piped > 1 then return refuse("- is standard input, which is read once") end
  local cells = to.cells()
  local code = bare.ok
  for _, file in ipairs(files) do
    code = math.max(code, show(file, to, complain, cells))
  end
  return code
end

--- Runs `cosmic image <file|->...`, printing what each picture is and drawing it when the terminal can. Returns the
--- exit code: 0 for success, 2 for a refused command line, or 5 for a failed file or write. `argv` is the command
--- line with `image` at slot 1. `io` is where it reads and writes, or the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("image", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `image` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree,
--- so it is never stale-checked.
verb.spec = {
  name = "image",
  guide = "more quick tools",
  tests = { "cmd.cosmic.image_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`image` prints a line for each picture, and the picture where the terminal draws them. It exits 0 when it prints them all, 2 when it refuses the command line, or 5 when it cannot read a file, a file is not an image or is damaged (past the header, only where it is drawn), or a write fails.",
  passthrough = "its output is the pictures, so its exit status is the verdict (cmd/cosmic/image_test.tl)",
}

return verb
