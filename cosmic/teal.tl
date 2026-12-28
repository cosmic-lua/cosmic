--- @public
--- Checks Teal text while the program runs, as `cosmic check` checks a file: an editor, a tool that writes code or a
--- service that takes rules can tell its user what is wrong, and where, without a program of its own for it.
---
---     local Teal = require("cosmic.teal")
---
---     for _, problem in ipairs(Teal.check('local n: integer = "one"\nprint(n)\n', { file = "rule.tl" })) do
---       print(problem.line, problem.column, problem.code)   -- 1  20  not_assignable
---     end
---
--- Nothing of the text runs: [`cosmic.load`] checks a file and runs it.
---
--- In the text, `require` finds the standard library, each module that the program itself requires, with the text it was
--- built from, and then the files below [`Options.root`]. The findings are of the text and of those files.
---
--- This works in any program. One that requires this module carries the checker and the whole standard library, so
--- `cosmic build` writes a larger file.

local record Teal
  --- What [`Teal.check`] takes beside the text.
  record Options
    --- The file that the problems name: `text.tl` where not given. It is not read.
    file?: string
    --- The directory that the names in the text's `require` calls start from: `require("lib.parts")` is `lib/parts.tl` in
    --- it. The working directory where not given.
    root?: string
  end

  --- One thing that `cosmic check` would refuse.
  record Problem
    --- The file it is in: the text's own, or one that the text requires.
    file: string
    --- The line it is on, from 1.
    line: integer
    --- The byte of that line where it begins, from 1.
    column: integer
    --- Which rule it is of, as `not_assignable`: the word that ends the line `cosmic check` prints.
    code: string
    --- What is wrong, and how to put it right.
    message: string
  end
end

--- The problems of `text`, the Teal of a file, by file and place: none where it is sound. Raises where the
--- program does not hold what the checker reads, as in a test that has not declared it.
function Teal.check(text: string, opts?: Teal.Options): {Teal.Problem}
  -- The checker is read when the program first checks a text.
  local Alone = require("lang.alone")
  local ProgramModules = require("internal.cosmic.program_modules")
  local file, root = "text.tl", "."
  if opts ~= nil then
    file, root = opts.file or file, opts.root or root
  end
  local options, trouble = Alone.options()
  if options == nil then error("teal: check: " .. trouble, 2) end
  local near: mut {string: Alone.Nearby} = {}
  options.nearby = near
  options.contracts = true
  options.standard = ProgramModules.provider(root, Alone.carried(), near, {})
  local out: mut {Teal.Problem} = {}
  local made = Alone.checked(file, text, options, nil, true)
  for _, told in ipairs(made.told) do
    local problem = told.problem
    if problem ~= nil then
      out[#out + 1] = { file = told.file, line = problem.y, column = problem.x, code = problem.code,
        message = problem.msg .. (if problem.fix ~= "" then ": " .. problem.fix else "" end) }
    end
  end
  -- A refusal that has no place, as of a file that another tool generates, is one of the text as a whole.
  if made.code == nil and #out == 0 then
    out[1] = { file = file, line = 1, column = 1, code = "refused", message = table.concat(made.lines, "\n") }
  end
  table.sort(out, function(a: Teal.Problem, b: Teal.Problem): boolean
    if a.file ~= b.file then return a.file < b.file end
    if a.line ~= b.line then return a.line < b.line end
    if a.column ~= b.column then return a.column < b.column end
    return a.code .. a.message < b.code .. b.message
  end)
  return out
end

return Teal
