--- The words that Lua 5.5 reserves, as a set. None of them can name a variable, a function or a type. This module
--- is separate from [`lang.lexer`], so that a module of the standard library can read the words without loading the
--- language.
--- @computes

local reserved_words: {string: boolean} = {
  ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true, ["elseif"] = true, ["end"] = true, ["false"] = true,
  ["for"] = true, ["function"] = true, ["global"] = true, ["goto"] = true, ["if"] = true, ["in"] = true, ["local"] = true,
  ["nil"] = true, ["not"] = true, ["or"] = true, ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
  ["until"] = true, ["while"] = true,
}

return reserved_words
