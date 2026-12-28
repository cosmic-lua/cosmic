--- @public
--- Loads a Teal file while the program runs, as a value of a type that the program names: a view, a rule or a command that
--- a person may change without a new start of the program.
---
---     local Load = require("cosmic.load")
---
---     local VIEW <const> = Load.file_of("function(text: string): string")
---     local view, why = VIEW:load("views/chart.tl")
---     if view == nil then print(why) else print(view("Monday 12")) end
---
--- The file is checked first, as a file of a project is, and what it returns must have the type. So `view` is such a
--- function with no cast. [`Load.file_of`] also takes a type of a module, as `"Parts.View"`. Where the checker refuses the
--- file, nothing of it runs, and the failure names each file, line and column.
---
--- Call [`File.load`] each time the value is needed. It reads the file, and the files that this one requires, and gives the
--- same value while none of them has changed. After a change it checks and runs the new text. What a program holds of the
--- older version goes on as it was.
---
--- `require` still takes only a fixed name. In the loaded file, a name is looked for in this order:
---
--- - `cosmic.*` is the standard library of the program;
--- - a module that the program itself requires, directly or through another, is the one the program has, with its state. If
---   its file has changed since the program started, the program still has the older one. One that the program asks for by
---   `pcall(require, ...)` and was started without is missing in the loaded file too;
--- - any other name is a file below [`Options.root`]. It is loaded with the file, and again when it changes.
---
--- As in a project, files that require one another in a circle are refused.
---
--- A loaded file runs in the program, with all that the program may do, and as long as it wants: a loop that never ends
--- stops the program too. Run code that you do not trust as a program of its own, by [`cosmic.child`].
---
--- This works in any program: one that `cosmic main.tl` runs, one that `cosmic build` wrote, a test and `cosmic -e`. A
--- program that requires this module carries the checker and the whole standard library, so `cosmic build` writes a larger
--- file. A test that loads a file grants what it reads ([`Test.policy`]).

local Failure = require("cosmic.failure")

local record Load
  --- How [`File.load`] finds what the file requires.
  record Options
    --- The directory that the names in the file's `require` calls start from: `require("lib.parts")` is
    --- `lib/parts.tl` in it. The working directory where not given.
    root?: string
  end

  --- Loads files that return a `T`.
  record File<T is Some>
    --- What the file at `path` returns, or nil and why: the file cannot be read, the checker refuses it, it returns
    --- another type, or it raises as it runs.
    load: function(self: File<T>, path: string, opts?: Options): (T) | (nil, Failure)
  end
end

--- `value` as the `T` that the checker found it to be, when it checked the file against the type.
local function trust<T>(value: any): T
  return value as T -- checked: cast_refused
end

--- What loads files that return the type `name`, a string literal that holds the type as the program would write it
--- there: `Load.file_of("Parts.View")`, or `Load.file_of("function(text: string): string")`. Each module it names is
--- one that the calling module requires at its top level. A type that the calling module declares itself has no name in
--- another file, so put it in a module that both require. In a loaded file, each module it names is also one that the
--- program itself has.
---
--- The build, not the program, completes the call: it puts `names` and `same` after `name`. Write neither. So the module
--- is bound at the top level, as `local Load = require("cosmic.load")`, and used for nothing but these calls and its types.
function Load.file_of<T is Some>(name: string, names?: string, same?: function(value: T): T): Load.File<T>
  if names == nil or same == nil then
    error(("load: file_of(%q) was not completed by the build: call it as Load.file_of(\"Name\") on the name that the " ..
      "module binds cosmic.load to at its top level"):format(name), 2)
  end
  -- The type is no field: a program could put it beside a `T` that it is not the text of.
  return {
    load = function(_self: Load.File<T>, path: string, opts?: Load.Options): (T) | (nil, Failure)
      -- The checker is read when the program first loads a file.
      local Loading = require("internal.cosmic.loading")
      local root = if opts ~= nil then opts.root or "." else "." end
      local answer = Loading.load({ path = path, root = root, type = name, names = names })
      local why = answer.why
      if why ~= nil then return nil, Failure.within(why, "load") end
      return (trust(answer.value))
    end,
  }
end

return Load
