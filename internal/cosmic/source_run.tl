--- The file a source run (`cosmic <file.tl>`) runs, which cmd/cosmic/dispatch.tl's `start` sets before it loads the file and
--- [`Proc.relaunch`] returns as its `script`, and the module it is, by which [`cosmic.web.assets`] knows the program a
--- `cmd/<name>/main.tl` run from its source is; and, in a test worker, the test module it runs. It is kept here, not in cosmic.proc's record, so the tool's write stays
--- out of the public module's surface.
local record source_run
  --- The file's absolute path, also where `cosmic <file.tl>` runs the file with no build of its
  --- tree; nil in any other run: a built program, a test, `-e` or `--standalone` typed.
  mut script?: string
  --- The directory of the file's tree, absolute, which the files of its modules are named from; nil where `script` is.
  mut root?: string
  --- The module the file is, by its path from the tree's root (`cmd.spam.main` for `cmd/spam/main.tl`); nil where
  --- `script` is.
  mut main?: string
  --- The project's last build the run attaches, by its absolute path, which [`cosmic.doc`] opens a connection of
  --- its own to, to scope a program's documentation to it (the store's are read-only); nil where
  --- `script` is, and in a run with no build of its tree.
  mut projection?: string
  --- The module the program names as its pages ([`Flags.Documented`]), once [`Flags.dispatch`] is handed one, which
  --- [`cosmic.errors`] reads an error's guidance from as the program's build carries it; nil before, and in any run
  --- that is no source run.
  mut pages?: string
  --- The test module a test worker runs (its module name, `notes_test` for `notes_test.tl`), set before it loads it; nil in any other run.
  --- A test's database records a `main` (its closure store the project's program's, where the project has one), though
  --- the test is no built program: [`cosmic.web.assets`] reads its static files from disk all the same.
  mut test?: string

  --- What a chunk of `cosmic -e` has of the working directory's tree, or a file that runs without a build of its tree.
  record Chunk
    --- A module of the tree: its file and its text, as the chunk was checked with them.
    record Module
      file: string
      text: string
      --- Whether it is a declaration.
      declared: boolean
      --- Whether there was none as the chunk was checked, which asks for it by `pcall(require, ...)`.
      absent?: boolean
    end
    --- The modules that the chunk requires, directly or through another, by name: those of the tree, those of the tool's own, and those that are absent.
    modules: {string: Module}
    --- The chunk's own `require`, which gives those with their state.
    require: any
    --- The file that runs, by its name on the command line; nil for a chunk.
    main?: Module
  end
  --- The chunk or the file that runs, where no build of its tree holds its modules; nil in any other run.
  mut chunk?: Chunk
end

local state: source_run = {}

return state
