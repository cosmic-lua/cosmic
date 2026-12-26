--- The "-" convention over every verb ([`cmd.cosmic.cli`]): an option whose value is a file or a path takes "-" for
--- standard input or output ([`Flags.Option`]'s `dash`), and a usage that names a file word says `|-` beside it,
--- unless the tables below say why it cannot. A new option or word that reads or writes a file meets the
--- convention, or gives its reason here.

local Cli = require("cmd.cosmic.cli")
local Flags = require("cosmic.flags")
local sys = require("cosmic.sys")

--- Each option that names a file or a path and takes no "-", as "<verb> [<subcommand>...] <option>", with why.
local no_dash <const>: {string:string} = {
  ["agent ask --mcp"] = "the agent reads its prompt from standard input",
  ["agent ask --transcript"] = "standard output holds the reply; the file is written beside it",
  ["agent ask --run-text"] = "the agent reads its prompt from standard input",
  ["agent chat --mcp"] = "chat reads its prompts from standard input",
  ["agent chat --transcript"] = "standard output holds the replies; the file is written beside them",
  ["agent prompt --mcp"] = "a session reads the same file, from none of its input",
  ["agent prompt --run-text"] = "a session reads the same file, from none of its input",
  ["agent resume --mcp"] = "the agent reads its prompt from standard input",
  ["agent resume --transcript"] = "standard output holds the reply; the file is written beside it",
  ["agent rpc --mcp"] = "rpc speaks over standard input and output",
  ["agent rpc --transcript"] = "rpc speaks over standard input and output",
  ["agent serve --mcp"] = "serve passes its options to an rpc session, which speaks over standard input and output",
  ["agent serve --transcript"] = "serve passes its options to an rpc session, which speaks over standard input and output",
  ["lsp --socket"] = "a Unix socket to listen on, not a file to read",
  ["release get -o"] = "an executable, renamed into place once verified",
  ["release launcher -o"] = "an executable, renamed into place once verified",
  ["release pin -o"] = "an executable, renamed into place once verified",
  ["tailscale browse --password-file"] = "a secret, read with its mode checked, never from a pipe",
  ["tailscale proxy --password-file"] = "a secret, read with its mode checked, never from a pipe",
  ["tailscale proxy --wireguard"] = "a secret, read with its mode checked, never from a pipe",
  ["sql --at"] = "a path into a JSON document, not a file",
  ["test --mutate"] = "a source of the tree, which the run writes in place and puts back",
  ["tailscale cert --socket"] = "the daemon's Unix socket",
  ["tailscale file get --socket"] = "the daemon's Unix socket",
  ["tailscale file list --socket"] = "the daemon's Unix socket",
  ["tailscale file send --socket"] = "the daemon's Unix socket",
  ["tailscale file targets --socket"] = "the daemon's Unix socket",
  ["tailscale ping --socket"] = "the daemon's Unix socket",
  ["tailscale status --socket"] = "the daemon's Unix socket",
  ["tailscale whois --socket"] = "the daemon's Unix socket",
  ["wireguard proxy --password-file"] = "a secret, read with its mode checked, never from a pipe",
  ["wireguard relay --token-file"] = "a secret, read with its mode checked, never from a pipe",
}

--- Each command whose usage names a file word with no `|-` beside it, as "<verb> [<subcommand>...]", with why.
local no_dash_word <const>: {string:string} = {
  ["release launcher"] = "it writes its pin beside the launcher, as <file>.pin",
  ["standalone"] = "`cosmic -` runs standard input, with no tree, as --standalone runs a file",
  ["json"] = "its path is a JSONPath into the value, not a file",
  ["build"] = "paths of the tree, which it builds",
  ["check"] = "paths of the tree, which it checks",
  ["fix"] = "paths of the tree, laid out in place",
  ["repl"] = "standard input holds the entries",
  ["uses"] = "paths of the tree, searched",
  ["todos list"] = "paths of the tree, searched",
  ["todos index"] = "a SQLite database, written in place",
  ["wireguard proxy"] = "a secret, read with its mode checked, never from a pipe",
  ["cache trim compiles"] = "a SQLite database, changed in place",
  ["cache trim verdicts"] = "SQLite databases, changed in place",
  ["git add"] = "paths of the repository, staged",
  ["git diff"] = "paths of the repository, compared",
  ["archive create"] = "the archive's kind is read from its name, and its paths are packed as a tree",
}

--- Whether an option's value names a file or a path.
local function names_a_file(value: string): boolean
  return value == "file" or value == "path" or value == "PATH"
end

--- Each command of `command`, itself first, by its name ("tailscale file send").
local function walk(name: string, command: Flags.Command, out: mut {string:Flags.Command})
  out[name] = command
  for sub, inner in pairs(command.subcommands or {}) do
    walk(name .. " " .. sub, inner, out)
  end
end

local function commands(): {string:Flags.Command}
  local out: mut {string:Flags.Command} = {}
  for _, verb in ipairs(Cli.order) do
    local command = Cli.verbs[verb]
    if command ~= nil then walk(verb, command, out) end
  end
  return out
end

local function test_every_file_option_takes_a_dash_or_says_why_not()
  local seen: mut {string:boolean} = {}
  for name, command in pairs(commands()) do
    for option, entry in pairs(command.spec or {}) do
      if entry is Flags.Option and entry.value ~= nil and names_a_file(assert(entry.value)) then
        local key = name .. " " .. option
        seen[key] = true
        assert(entry.dash ~= nil or no_dash[key] ~= nil, key .. " names a " .. tostring(entry.value) ..
            ": give it `dash`, reading or writing it with Flags.read or Flags.write, or say why not in no_dash")
        assert(entry.dash == nil or no_dash[key] == nil, key .. " takes \"-\", so no_dash should not name it")
      end
    end
  end
  for key in pairs(no_dash) do
    assert(seen[key] == true, "no_dash names " .. key .. ", which is no option of a file or path")
  end
end

--- Whether a usage word, its marks taken off, names a file: "file", "file.tl", "path", "PATH", "sums", or an
--- output's name ("out.tar.gz").
local function file_word(first: string): boolean
  return first == "file" or first:match("^file%.") ~= nil or first == "path" or first == "PATH" or first == "sums" or
    first:match("^out%.") ~= nil
end

local function test_every_file_word_takes_a_dash_or_says_why_not()
  local seen: mut {string:boolean} = {}
  for name, command in pairs(commands()) do
    local before = ""
    for raw in (command.usage or ""):gmatch("%S+") do
      -- The value of an option is the option's, which the test above holds.
      local valued = before:gsub("^[%[%(]+", ""):sub(1, 1) == "-" and before:find("[%]%)]$") == nil
      local bare = raw:gsub("[%[%]<>%(%)]", ""):gsub("%.%.%.$", "")
      local first = assert(bare:match("^[^|]*"), "a match at worst empty")
      if not valued and file_word(first) and raw:find("|-", 1, true) == nil then
        seen[name] = true
        assert(no_dash_word[name] ~= nil, name .. "'s usage names " .. raw .. " with no |-: take \"-\" " ..
            "for it, or say why not in no_dash_word")
      end
      before = raw
    end
  end
  for name in pairs(no_dash_word) do
    assert(seen[name] == true, "no_dash_word names " .. name .. ", whose usage names no file without |-")
  end
end

local function test_help_says_what_a_dash_is()
  local rows = Flags.options({
    ["--in"] = { value = "file", about = "read it", dash = "input" },
    ["--out"] = { value = "file", about = "write it", dash = "output" },
  })
  assert(rows:find("read it (-: standard input)", 1, true) ~= nil, rows)
  assert(rows:find("write it (-: standard output)", 1, true) ~= nil, rows)
end

local function test_two_dashes_are_refused()
  assert(Flags.one_stdin({ ["--a"] = "-", ["--b"] = "x" }, { "--a", "--b", "--c" }) == "")
  local why = Flags.one_stdin({ ["--a"] = "-", ["--b"] = "-" }, { "--b", "--a" })
  assert(why == "--a and --b both read standard input, which is read once; give one of them a file", why)
  local three = Flags.one_stdin({ ["--a"] = "-", ["--b"] = "-", ["--c"] = "-" }, { "--a", "--b", "--c" })
  assert(three:find("^%-%-a, %-%-b and %-%-c all read") ~= nil, three)
end

local function test_names_say_which_stream()
  assert(Flags.input_name("-") == "standard input")
  assert(Flags.output_name("-") == "standard output")
  assert(Flags.input_name("a.txt") == "a.txt")
end

local function test_read_and_write_a_file(tmp: string)
  local path = tmp .. "/x.txt"
  local wrote, why = Flags.write(path, "hello")
  assert(wrote, tostring(why))
  local text, _ = Flags.read(path)
  assert(text == "hello", tostring(text))
  local none, trouble = Flags.read(tmp .. "/missing")
  assert(none == nil and trouble.errno == sys.ENOENT and trouble.path == tmp .. "/missing", tostring(trouble))
  local unwritten, refused = Flags.write(tmp .. "/missing/out", "x")
  assert(unwritten == nil and refused.errno == sys.ENOENT, tostring(refused))
end

--- A spool that cannot be written says so of standard input first, and keeps the errno.
local function test_a_spool_that_fails_names_standard_input_and_keeps_the_errno()
  local spool, why = Flags.spool("bytes", "none/stdin.db")
  assert(spool == nil and why.errno == sys.ENOENT, tostring(why))
  assert(tostring(why):find("^standard input: /.*/none/stdin%.db: No such file or directory$") ~= nil, tostring(why))
end

local function test_a_spool_keeps_standard_input_in_a_file_until_closed()
  local kept: string
  do
    local spool <close> = assert(Flags.spool("bytes", "stdin.db"))
    kept = spool.path
    assert(kept:find("/stdin.db$") ~= nil, kept)
    local text, _ = Flags.read(kept)
    assert(text == "bytes", tostring(text))
  end
  local Fs = require("cosmic.fs")
  local status = assert(Fs.status(kept))
  assert(not status.exists, kept .. " is left after the spool closed")
end
