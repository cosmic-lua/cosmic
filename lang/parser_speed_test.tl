--- The speed of the new checker's parser ([`lang.parser`]), held to counts
--- of its work and never to a clock. The
--- parser costs a small multiple of a walk of the tree it makes, and four times the
--- input costs about four times as much, for each form that could cost more than its
--- length (a long chain, a long list, a run of errors, constructs left open).
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Speed = require("lang.speed")

--- The statements of a program of the grammar, to repeat.
local SAMPLE <const> = [[
local class Counter is Resettable
  label: string
  mut count: integer
  function bump(self, by: integer): integer
    self.count = self.count + by
    return self.count
  end
end
local function count(xs: {integer}, skip: integer?): integer
  local n = 0
  for _, x in ipairs(xs) do if x == skip then continue end n = n + 1 end
  return n
end
local noun = if count({ 1, 2 }) == 1 then "item" else "items" end
match fetch(noun) do
  | string body then print(body)
  | Failure why then print("failed: " .. why)
end
]]

local function test_parsing_costs_a_small_multiple_of_walking_its_tree()
  local lexed = Lexer.lex(SAMPLE:rep(20), "t.tl")
  local parsed = Parser.parse(lexed, "t.tl", "tl")
  assert(#parsed.errors == 0, "the sample parses clean")
  local ok, why = Speed.within(function()
    Ast.walk(parsed.chunk, function(_: Ast.Node): boolean return true end)
  end, function()
    local _ = Parser.parse(lexed, "t.tl", "tl")
  end, 6)
  assert(ok, "parsing " .. why)
end

--- Asserts that four times the input `form` writes (a function of how many to write) costs about four times as
--- much to parse.
local function four_times(name: string, form: function(n: integer): string)
  local small, large = Lexer.lex(form(5), "t.tl"), Lexer.lex(form(20), "t.tl")
  local ok, why = Speed.within(function()
    local _ = Parser.parse(small, "t.tl", "tl")
  end, function()
    local _ = Parser.parse(large, "t.tl", "tl")
  end, 6)
  assert(ok, name .. ": four times the input " .. why)
end

local function test_four_times_statements_cost_about_four_times_as_much()
  four_times("statements", function(n: integer): string return SAMPLE:rep(n) end)
end

local function test_four_times_a_left_associative_chain_costs_about_four_times_as_much()
  four_times("a left-associative chain", function(n: integer): string
    return "local x = a" .. (" + a"):rep(n * 100)
  end)
end

local function test_four_times_a_table_costs_about_four_times_as_much()
  four_times("a table", function(n: integer): string
    return "local x = {" .. ("1, k = 2, [3] = f(),"):rep(n * 20) .. "}"
  end)
end

local function test_four_times_an_argument_list_costs_about_four_times_as_much()
  four_times("an argument list", function(n: integer): string
    return "f(" .. ("a, "):rep(n * 100) .. "a)"
  end)
end

local function test_four_times_an_elseif_chain_costs_about_four_times_as_much()
  four_times("an elseif chain", function(n: integer): string
    return "if a then b() " .. ("elseif c then d() "):rep(n * 25) .. "end"
  end)
end

local function test_four_times_a_record_costs_about_four_times_as_much()
  four_times("a record", function(n: integer): string
    local fields: mut {string} = {}
    for i = 1, n * 25 do
      fields[i] = "f" .. tostring(i) .. ": integer\n"
    end
    return "local record R\n" .. table.concat(fields) .. "end"
  end)
end

local function test_four_times_a_match_costs_about_four_times_as_much()
  four_times("a match", function(n: integer): string
    return "match f() do\n" .. ("| (A | B) v then g(v)\n"):rep(n * 15) .. "end"
  end)
end

local function test_four_times_a_union_costs_about_four_times_as_much()
  four_times("a union", function(n: integer): string
    return "local x: A" .. (" | B"):rep(n * 100)
  end)
end

local function test_four_times_errors_cost_about_four_times_as_much()
  four_times("errors", function(n: integer): string
    return ("local x = = 1\nlocal y: T | nil\n) ) )\n"):rep(n * 5)
  end)
end

local function test_four_times_constructs_left_open_cost_about_four_times_as_much()
  four_times("constructs left open", function(n: integer): string
    return ("do "):rep(190) .. ("x = 1\n"):rep(n * 100)
  end)
end

local function test_four_times_constructs_left_open_over_indented_locals_cost_about_four_times_as_much()
  four_times("constructs left open over indented locals", function(n: integer): string
    return ("do "):rep(190) .. ("  local y = 1\n"):rep(n * 50)
  end)
end

local function test_four_times_a_run_of_comments_before_a_declaration_costs_about_four_times_as_much()
  four_times("a run of comments before a declaration", function(n: integer): string
    return ("-- c\n"):rep(n * 1500) .. "local x = 1"
  end)
end

local function test_four_times_declarations_with_comments_cost_about_four_times_as_much()
  four_times("declarations with comments", function(n: integer): string
    return ("-- c\n-- d\nlocal x = 1\n"):rep(n * 100)
  end)
end
