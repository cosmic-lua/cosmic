-- The common tokens of Teal source, read by the core for [`lang.lexer`], whose declaration says what each array holds.
--- @kind binding

local record lexer
  -- Appends to `tokens` the tokens of `source` from byte `pos`, which is on line `line`, whose first byte is at
  -- `line_start`, each with the comments before it, and returns where the first byte is that it does not read, as the
  -- same three: `#source + 1` for none. `words` holds the reserved words. It stops at a string with an escape or that its
  -- line ends, a number that is no decimal integer of up to 18 digits, a long bracket, `::`, `!` and a byte that begins
  -- no token.
  -- `T` is [`lang.lexer`]'s `Tokens`, which requires this module, so it is not named here: the core refuses a table
  -- without its arrays.
  run: function<T>(source: string, tokens: T, words: {string: boolean}, pos: integer, line: integer,
                   line_start: integer): integer, integer, integer
end

return lexer
