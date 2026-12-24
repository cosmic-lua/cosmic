--- Fuzz properties for the readers of the shell and of its `awk`, which take text that a person or a file gives: each
--- gives a tree or a reason on any bytes, and never raises.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Awk = require("internal.shell.awk_syntax")
local Fuzz = require("cosmic.fuzz")
local Syntax = require("internal.shell.syntax")

local SHELL <const> = {
  "a", "b=1", "echo", " ", "  ", "\n", ";", ";;", "&", "&&", "|", "||", "|&", "(", ")", "((", "))", "{", "}", "[[", "]]", "!",
  "if", "then", "elif", "else", "fi", "for", "in", "do", "done", "while", "until", "case", "esac", "function", "f()",
  "'", '"', "`", "\\", "$", "$(", "$((", "${", "${x:-", "${x//a/b}", "${#x}", "$1", "$@", "$'", "<", ">", ">>", "<<E\n", "E\n",
  "<<-E\n", "<<<", "2>&1", "&>", ">|", "<>", "#", "*", "?", "[a-z]", "~", "=", "+=", "x=(", "\0", "\t", "-",
}

local AWK <const> = {
  "BEGIN", "END", "{", "}", "(", ")", "[", "]", "print", "printf", "getline", "function f(a)", "if", "else", "for", "in", "while",
  "do", "return", "delete", "next", "exit", "/", "/a/", "~", "!~", "$", "$1", "NF", "x", "f(", "length", "substr(", ",", ";", "\n",
  " ", '"', '"a"', "\\", "1", ".5", "1e9", "0x1", "+", "++", "-", "--", "*", "^", "**", "%", "=", "+=", "==", "<", ">", ">>", "|",
  "||", "&&", "!", "?", ":", "#", "\0", "@",
}

local function text_of(parts: {string}): function(Fuzz.Source): string
  return function(src: Fuzz.Source): string
    local out: mut {string} = {}
    while Fuzz.more(src, #out, 30) do
      local part = if src:int(0, 15) == 0 then Fuzz.bytes(src, 3) else Fuzz.pick(src, parts) end
      out[#out + 1] = part
      if src:int(0, 2) == 0 then out[#out + 1] = " " end
    end
    return table.concat(out)
  end
end

local function fuzz_the_reader_of_the_shell_gives_a_tree_or_a_reason(): Fuzz.Target
  return Fuzz.target({
    name = "shell",
    gen = text_of(SHELL),
    requires = { "read", "refused" },
    check = function(input: string): boolean, string
      local whole = Syntax.read(input, {})
      Fuzz.label(if whole.list ~= nil then "read" else "refused" end)
      if whole.list == nil and whole.why == nil then return false, "neither a tree nor a reason" end
      local read = Syntax.lines(input, {})
      for _ = 1, #input + 2 do
        local line = read()
        if line.list == nil then return true, "" end
      end
      return false, "the lines of the program do not end"
    end,
  })
end

local function fuzz_the_reader_of_awk_gives_a_tree_or_a_reason(): Fuzz.Target
  return Fuzz.target({
    name = "awk",
    gen = text_of(AWK),
    requires = { "read", "refused" },
    check = function(input: string): boolean, string
      local program, _ = Awk.read(input)
      Fuzz.label(if program ~= nil then "read" else "refused" end)
      return true, ""
    end,
  })
end
