--- @public
--- Loads a Teal file while the program runs, as a value of a type that the program names: a view, a rule or a command that
--- a person may change without a new start of the program.
---
---     local Load = require("cosmic.load")
---     local Parts = require("lib.parts")
---
---     local VIEW <const> = Load.file_of("Parts.View")
---     local view, why = VIEW:load("views/chart.tl")
---     if view == nil then print(why) else print(view("Monday 12")) end
---
--- The file is checked first, as a file of a project is, and what it returns must have the type. So `view` is a
--- `Parts.View` with no cast. Where the checker refuses the file, nothing of it runs, and the failure names each file, line
--- and column.
---
--- Call [`File.load`] each time the value is needed. It reads the file, and the files that this one requires, and gives the
--- same value while none of them has changed. After a change it checks and runs the new text. What a program holds of the
--- older version goes on as it was.
---
--- `require` still takes only a fixed name. In the loaded file, a name is looked for in this order:
---
--- - `cosmic.*` is the standard library of the program;
--- - a module that the program itself requires, directly or through another, is the one the program has, with its state. If
---   its file has changed since the program started, the program still has the older one;
--- - any other name is a file below [`Options.root`]. It is loaded with the file, and again when it changes.
---
--- A loaded file runs in the program, with all that the program may do, and as long as it wants: a loop that never ends
--- stops the program too. Run code that you do not trust as a program of its own, by [`cosmic.child`].
---
--- The checker is part of `cosmic`, so this works in a program that `cosmic main.tl` runs, on a machine or in a page. In a
--- program that `cosmic build` wrote, in a test and in `cosmic -e`, [`File.load`] returns a failure that says so.

local Failure = require("cosmic.failure")
local Loading = require("internal.cosmic.loading")

local record Load
  --- How [`File.load`] finds what the file requires.
  record Options
    --- The directory that the names in the file's `require` calls start from: `require("lib.parts")` is
    --- `lib/parts.tl` in it. The working directory where not given.
    root?: string
  end

  --- Loads files that return a `T`.
  record File<T is Some>
    --- The type, as [`file_of`] was given it.
    type: string
    --- The Teal that binds the names in it.
    names: string
    --- What the file at `path` returns, or nil and why: the file cannot be read, the checker refuses it, it returns
    --- another type, or it raises as it runs.
    load: function(self: File<T>, path: string, opts?: Options): (T) | (nil, Failure)
  end
end

--- `value` as the `T` that the checker found it to be, when it checked the file against the type.
local function trust<T>(value: any): T
  return value as T -- checked: cast_refused
end

local function loaded<T is Some>(self: Load.File<T>, path: string, opts?: Load.Options): (T) | (nil, Failure)
  local loader = Loading.load
  if loader == nil then
    return nil, Failure.new("load: " .. path .. ": this program has no checker: run it from its source, as `cosmic main.tl`")
  end
  local root = if opts ~= nil then opts.root or "." else "." end
  local answer = loader({ path = path, root = root, type = self.type, names = self.names })
  if answer.why ~= "" then return nil, Failure.new("load: " .. answer.why) end
  return (trust(answer.value))
end

--- What loads files that return the type `name`, a string literal that holds the type as the program would write it
--- there: `Load.file_of("Parts.View")`, or `Load.file_of("function(text: string): string")`. Each module it names is
--- one that the calling module requires at its top level. A type that the calling module declares itself has no name in
--- another file, so put it in a module that both require.
---
--- The build, not the program, completes the call: it puts `names` and `same` after `name`. Write neither.
function Load.file_of<T is Some>(name: string, names?: string, same?: function(value: T): T): Load.File<T>
  if names == nil or same == nil then
    error(("load: file_of(%q) was not completed by the build: call it as Load.file_of(\"Name\") on the name that the " ..
      "module binds cosmic.load to at its top level"):format(name), 2)
  end
  return { type = name, names = names, load = loaded }
end

return Load
