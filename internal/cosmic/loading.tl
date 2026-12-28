--- Internal: how [`cosmic.load`] reaches the checker, which a program does not hold: `cosmic` sets `loader` where it runs a
--- file ([`internal.build.loading`]), and it is nil in any other program.

local type Failure = require("cosmic.failure")

local record Loading
  --- A file to load, and the type that what it returns must have.
  record Asked
    path: string
    --- The directory that the names in its `require` calls start from.
    root: string
    --- The type, as the program writes it, and the Teal that binds the names it is written with.
    type: string
    names: string
  end

  --- What came of it: `value`, or why there is none.
  record Loaded
    why?: Failure
    value?: any
  end

  --- Checks and runs the file, or gives what it gave before where no file that it read has changed.
  mut loader?: function(asked: Loading.Asked): Loading.Loaded
end

return Loading
