--- The codes of what the build refuses beside the checker, and the rule behind each: the error-slot discipline
--- ([`internal.build.syntax_contracts`]), what a project's program may not say ([`internal.build.project_refusals`]),
--- the calls the build completes ([`internal.build.syntax_record_calls`]), the policy of a test module
--- ([`internal.build.syntax_analyzer`], and [`internal.build.plans`] for one that stands in another module) and what a module
--- that only computes may use ([`internal.build.computes`]).
---
--- A refusal is a problem as an error of the checker is ([`internal.build.source_parse`]'s `Problem`): a place, a code, what is
--- wrong and the change that fixes it. `cosmic docs <code>` shows the row ([`internal.build.error_catalog`]).
local Lexer = require("lang.lexer")
local type SourceParse = require("internal.build.source_parse")

local record BuildCodes
  enum Code
    -- the error-slot discipline, in the order of its rules
    "call_ignored" "failure_unread" "failure_dropped"
    "reason_not_string" "failure_extra_result" "failure_with_value" "failure_never"
    "reason_parsed"
    "cast_unproved"
    "type_stutter"
    "modes_as_strings"
    "results_not_a_record"
    "binding_failure_dropped"
    -- a call no rule of the discipline judged: the one code of the stage `untyped` of the markers
    "call"
    -- what a project's program may not say
    "project_refusal"
    -- a call the build completes from a declaration, and cannot
    "call_not_completed"
    -- a policy the build cannot read as data, or one outside a test or example
    "policy_unread"
    -- a module that says it only computes, and does more
    "more_than_computes"
  end

  --- A code and the rule behind it, as [`lang.check_codes`] holds one.
  record Row
    code: Code
    rule: string
    why: string
    fix: string
  end

  --- The refusal `code` at the place `at`: `msg` says what is wrong and `fix` what to write.
  placed: function(code: Code, at: Lexer.Place, msg: string, fix: string): SourceParse.Problem

  --- The refusal `code` at the tokens `first` to `last` of `tokens`: `msg` says what is wrong and `fix` what to write.
  problem: function(code: Code, tokens: Lexer.Tokens, first: integer, last: integer, msg: string, fix: string): SourceParse.Problem

  --- The row of each code, in the order of [`Code`].
  mut catalog: {Row}
  --- The codes, in the order of `catalog`.
  mut codes: {Code}
end

--- Why the failure of a call is read where it is met.
local LOST <const> = "a failure nobody reads is lost: the program goes on as if the call had worked, and stops later, far from " ..
  "the cause"

--- Why a function that can fail has one form.
local ONE_FORM <const> = "a caller reads every function that can fail in one way, so what stands in each slot must be known without " ..
  "reading the function"

BuildCodes.catalog = {
  {
    code = "call_ignored", rule = "a call that can fail does not stand alone as a statement", why = LOST,
    fix = "handle the failure, or discard it on purpose: `local _, _ = <call>`, or `local _ = <call>` where the call answers " ..
      "a `Failure?` alone",
  },
  {
    code = "failure_unread", rule = "the nil of `(T) | (nil, Failure)` is tested before it is given to an `any` or passed over by an `or`",
    why = LOST, fix = "bind both results and test the failure, or discard it on purpose: `local v, _ = <call>`",
  },
  {
    code = "failure_dropped", rule = "a call that can fail is not used where only its first result is kept", why = LOST,
    fix = "bind both results, wrap the call in `assert(<call>)`, or return it whole",
  },
  {
    code = "reason_not_string", rule = "the second result of a function that can fail is exactly a `string`", why = ONE_FORM,
    fix = "declare the second result `string`, and return \"\" for it on success",
  },
  {
    code = "failure_extra_result", rule = "a function that can fail answers a value and a reason, and nothing after them",
    why = ONE_FORM, fix = "put what the third result says in the reason, or in a record that describes the error",
  },
  {
    code = "failure_with_value", rule = "a failure answers nil (or false, for an effect) beside its reason", why = ONE_FORM,
    fix = "return nil beside the reason, and \"\" as the reason of a success",
  },
  {
    code = "failure_never", rule = "a function that never fails does not declare a failure",
    why = "each caller would have to handle a failure that cannot happen", fix = "declare and return the value alone",
  },
  {
    code = "reason_parsed", rule = "the words of a failure are for a person, and no code reads what they say",
    why = "a message that is worded anew would then change what the program does",
    fix = "answer what the caller must know as a value, a field or a record beside the message",
  },
  {
    code = "cast_unproved", rule = "a cast (`as`) stands only in a function listed with its reason",
    why = "the checker takes a cast at its word, so a wrong one is found when the program runs",
    fix = "tighten the declaration, or narrow the value with `is`",
  },
  {
    code = "type_stutter", rule = "a type does not repeat the name of its module",
    why = "each use says the module's name already", fix = "name the type by what it is: `Zip.Reader`, not `Zip.ZipReader`",
  },
  {
    code = "modes_as_strings", rule = "an option compared with two or more literal strings is an enum",
    why = "the checker refuses a misspelled value of an enum, and takes any string for a string",
    fix = "declare an enum of the values, and give the field that type",
  },
  {
    code = "results_not_a_record", rule = "an exported function answers one result, or a value or an effect and its reason",
    why = "results that are told apart by their order alone are easy to swap, and one more breaks each caller",
    fix = "answer a record with a field for each result",
  },
  {
    code = "binding_failure_dropped", rule = "an exported function that calls a binding of C answers why it failed",
    why = "the binding knows the reason, and a bare boolean loses it", fix = "answer the failure too: `boolean, string`",
  },
  {
    code = "call", rule = "the checker knows the function each call calls",
    why = "a call of a value with no type is held to none of the rules of failures", fix = "give a type to what the call goes through",
  },
  {
    code = "project_refusal", rule = "a project does not reach what the tool keeps from it: raw bindings, bytecode, the table of " ..
      "globals and the loaded modules",
    why = "code that no checker read could reach the program that way",
    fix = "require a module by a literal name, and use the globals by their names",
  },
  {
    code = "call_not_completed", rule = "a call the build completes from a declaration (`Shape.record_of`, `Schema.message_of`, " ..
      "`Schema.enum_of`) names it with a literal, and the build can read that declaration",
    why = "the build writes the check or the codec where the call stands, and a call left without it raises when it runs",
    fix = "write the call as `Shape.record_of(\"Name\")`, `Schema.message_of(\"Name\", { field = 1 })` or " ..
      "`Schema.enum_of(\"Name\", { value = 1 })`, with a declaration that the module can name",
  },
  {
    code = "policy_unread", rule = "a test or example module, and no other, declares its policy once, as one table written out as a " ..
      "literal, whose fields are those of `Test.Policy`",
    why = "the build reads the policy as data, before the module runs, to key its tests and to hold them to it",
    fix = "write `Test.policy { ... }` as a statement at the module's top level, each field a literal; a module that is no test has none, " ..
      "and each test module that requires it declares what it reads",
  },
  {
    code = "more_than_computes", rule = "a module that says `--- @computes` requires only modules that say it too, calls a " ..
      "method of a record only where it requires the record's module, and uses no global that prints, loads code, reaches the " ..
      "loaded modules or seeds the random numbers",
    why = "a reader of untrusted bytes that can only compute has no file, process or network to misuse, and that holds only " ..
      "where everything it reaches is held to it",
    fix = "take the value or the function as a parameter, or move the code that does more to a module of its own",
  },
}

function BuildCodes.placed(code: BuildCodes.Code, at: Lexer.Place, msg: string, fix: string): SourceParse.Problem
  return {
    kind = "error", stage = "build", code = tostring(code), msg = msg, fix = fix, y = at.y, x = at.x,
    offset = at.offset, length = at.length, removed = false,
  }
end

function BuildCodes.problem(code: BuildCodes.Code, tokens: Lexer.Tokens, first: integer, last: integer, msg: string,
                            fix: string): SourceParse.Problem
  return BuildCodes.placed(code, Lexer.span(tokens, first, last), msg, fix)
end

local codes: mut {BuildCodes.Code} = {}
for _, row in ipairs(BuildCodes.catalog) do
  codes[#codes + 1] = row.code
end
BuildCodes.codes = codes

return BuildCodes
