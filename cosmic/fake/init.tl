--- Fake programs for tests that need an external executable, such as a fake `git`, `zig` or `cosmic`, a background
--- process, or a child to sandbox. A fake runs a module from the tree as its main, without a system shell. It is a
--- host program of the running core, laid out like `cosmic build --host` ([`Store.host_program`]): a static core
--- executable and a small database that the kernel runs directly and that reads only itself. A caller can start it
--- with an empty environment and no descriptors, whereas a shell script needs /bin/sh and a source program needs its
--- launcher.
---
--- The main module must be in the test's import closure (required by the test) and return a
--- `function(argv: {string}): integer`, just like a `cosmic build` entry module. `build` creates the fake and `place`
--- copies it where the test needs it, with text that the copy reads via [`Fake.given`]:
---
---     -- my.git_fake is a module whose main prints Fake.given() and returns 0
---     local Fake = require("cosmic.fake")
---     local _ = require("my.git_fake")
---     local program = assert(Fake.build(tmp .. "/fake", "my.git_fake"))
---     assert(Fake.place(program, tmp .. "/bin/git", "abc1234"))
---     local ran = assert(Child.run({ tmp .. "/bin/git", "rev-parse", "HEAD" },
---       { timeout_ns = Child.FOREVER, stdout = "capture" }))
---     print(ran.stdout) -- abc1234
---
--- A fake that only responds to its first argument needs no module of its own: [`Fake.reply`] places [`Fake.REPLY`]
--- with a table of replies. A main that does more can use the steps of
--- [`cosmic.fake.steps`]: read a file, write one, start a child, test a
--- descriptor.
---
--- `build` takes a few milliseconds beyond reading the core. A test that builds a fake needs no extra [`Test.policy`]
--- grants: `build` starts no processes and reads only the running core and the fake's modules (which are in the
--- test's import closure). It writes to `dir` and to a [`Store.seal`] scratch directory under `TMPDIR`, which
--- `cosmic test` points to the test's own directory.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
-- Required (not just named) so [`Fake.reply`]'s main and its dependencies enter the import closure of any module that
-- requires this one, ensuring `build` finds their rows in the store.
local _ = require("internal.cosmic.fake_reply")
local Json = require("cosmic.json")
-- The core requires [`cosmic.errors`] for uncaught error locations and guidance (`ask_errors` in core/main.c).
-- Required here so it enters the import closure.
local type _ = require("cosmic.errors")

local record Fake
  --- One reply for a reply fake ([`Fake.reply`]): exact stdout and stderr text, and the exit status (0 when nil).
  record Reply
    --- Written to stdout as it is.
    stdout?: string
    --- Written to stderr as it is.
    stderr?: string
    --- The exit status; 0 when nil.
    code?: integer
  end

  --- The `main` module name for [`Fake.build`] when building a reply fake. Build one fake with it, then give each
  --- copy its replies using [`Fake.reply`].
  REPLY: string
end

Fake.REPLY = "internal.cosmic.fake_reply"

--- Extra modules the core requires of any program it runs, bundled alongside the fake's main closure (see the
--- requires above).
local core_requires <const>: {string} = { "cosmic.errors" }

--- Builds a fake for `main` under `dir` (creating `dir` if needed) and returns the executable path (`dir/` plus
--- `main`), so one `dir` can hold fakes for multiple modules. `main` names a module in this process's import closure
--- (required by the test). The fake runs it as a `cosmic build` program: the module returns a
--- `function(argv: {string}): integer` that receives the arguments after the program name and returns the exit
--- status.
---
--- Returns nil and a Failure if `dir` cannot be created or written, `main` is not in the test's closure, or this
--- process has no artifact of its own to take the core from. A `main` that does not return a function is not rejected
--- here; the built fake reports the error when started and exits with a failing status.
function Fake.build(dir: string, main: string): (string) | (nil, Failure)
  local made, trouble = Fs.mkdirs(dir)
  if not made then return nil, trouble end
  local roots: mut {string} = { main }
  for _, name in ipairs(core_requires) do
    roots[#roots + 1] = name
  end
  local found, names = pcall(Store.closure, roots)
  if not found then
    local why = tostring(names)
    if why:find(main, 1, true) ~= nil then
      why = why .. ": require " .. main .. " from the test (a value require, not `local type`), " ..
        "so the test's closure carries it"
    end
    return nil, Failure.new("building the fake: " .. why)
  end
  local database = dir .. "/" .. main .. ".db"
  local sealed, seal_trouble = Store.seal(names, database, { main = main, data = false })
  if sealed == nil then
    return nil, Failure.new("building the fake: " .. tostring(seal_trouble))
  end
  local bytes, read_trouble = Fs.read(database)
  local _, _ = Fs.remove(database)
  if bytes == nil then
    return nil, Failure.new("building the fake: " .. tostring(read_trouble))
  end
  local program, program_trouble = Store.host_program(bytes)
  if program == nil then
    return nil, Failure.new("building the fake: " .. tostring(program_trouble))
  end
  local out = dir .. "/" .. main
  local written, write_trouble = Fs.write(out, program, 0x1ed)
  if not written then return nil, write_trouble end
  return out
end

--- Copies the fake `program` (from [`Fake.build`]) to `path` as an executable. It copies rather than symlinks because
--- the fake looks beside its resolved path for its data. If `text` is given, writes it to `path .. ".do"` for
--- [`Fake.given`] to read. Otherwise removes any existing `.do` file. Returns nil and a Failure if either file cannot
--- be read or written.
-- TODO: make a hard link to `program` where one can be made (the same
-- file system), falling back to this copy, once cosmic.sys carries
-- link: a checked core's program is 39.5 MB, about 0.2 s a copy.
function Fake.place(program: string, path: string, text?: string): (true) | (nil, Failure)
  local bytes, trouble = Fs.read(program)
  if bytes == nil then return nil, trouble end
  local written, write_trouble = Fs.write(path, bytes, 0x1ed)
  if not written then return nil, write_trouble end
  if text ~= nil then
    local wrote, written_why = Fs.write(path .. ".do", text)
    if not wrote then return nil, written_why end
  else
    local _, _ = Fs.remove(path .. ".do")
  end
  return true
end

--- Places a copy of the reply fake `program` (built with [`Fake.REPLY`] as its main) at `path`. The fake responds to
--- its first argument with `replies[that argument]`. The key "" is for a call with no argument. The key "*" is for
--- any key that `replies` lacks, "" included. If no reply matches, or if a reply's code is outside 0 to 255, the fake
--- reports that on stderr and exits with status 127. Replies travel as JSON, so their text must be UTF-8. Returns nil
--- and a Failure if a reply's text is not UTF-8 or the copy cannot be written.
---
---     local program = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
---     assert(Fake.reply(program, tmp .. "/bin/git", {
---       ["rev-parse"] = { stdout = "abc1234\n" },
---       ["*"] = { stderr = "git: not faked\n", code = 1 },
---     }))
function Fake.reply(program: string, path: string, replies: {string: Fake.Reply}): (true) | (nil, Failure)
  local text, trouble = Json.encode_any(replies)
  if text == nil then return nil, trouble end
  return Fake.place(program, path, text)
end

--- Returns the text [`Fake.place`] wrote beside the running copy, such as words, a number, or a reply. It reads the
--- `.do` file beside this process's executable. Returns nil if `place` wrote nothing for the copy, or for a program
--- that was never placed.
function Fake.given(): string?
  local self, _ = Proc.executable()
  if self == nil then return nil end
  local text, _ = Fs.read(self .. ".do")
  return text
end

return Fake
