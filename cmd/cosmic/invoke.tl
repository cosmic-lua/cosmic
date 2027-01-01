--- Runs cosmic's command line in this process for a test that would otherwise start the binary only to check what a
--- verb prints and exits with. This avoids a process start and keeps the verb's coverage in the caller's test. Either
--- form can stand on its declared inputs ([`internal.build.test`]). A process is needed when the isolation below
--- demands it.
---
--- The run calls [`cmd.cosmic.dispatch`]'s `main` with the given command line in the requested directory. Descriptors
--- 1 and 2 point to files for the length of the run, so output from C and `print` is captured too. Only the binary's
--- own database is searched ([`Store.alone`]), matching a started binary rather than the test's tree attached by its
--- worker. An uncaught error is written as the binary writes one, `cosmic: <message>` with [`cosmic.errors`] output
--- beneath it, and exits 1. If `main` does not return an exit status from 0 to 255, the run exits 2, as the core
--- refuses it.
---
--- When an in-process run cannot match a started binary, the caller gets an error instead of a differing run. A file
--- run and `--standalone` load a file's modules into this process, so they are refused before anything runs. A call
--- that would end this process ([`sys.exit`]), replace it ([`sys.execve`], as a stale tool rebuilding itself does),
--- or attach a database raises to the caller once everything is restored, however the verb handles it. A test that
--- needs any of those starts the binary.
---
--- Some state stays shared: a module the verb requires stays loaded afterward, and a global set by `-e` stays set, as
--- in any process that runs two chunks. The given environment is what a verb reads through [`cosmic.env`]. C code
--- that reads the process environment directly (the core's startup, coverage) sees this process's environment.
--- Nothing times the run out except the test's own limit.

local Errors = require("cosmic.errors")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Store = require("cosmic.store")
local dispatch = require("cmd.cosmic.dispatch")
local exit_status = require("internal.build.exit_status")
local raw_errors = require("internal.cosmic.errors")
local sys = require("cosmic.sys")
local logger = require("internal.build.logger")

local record invoke
  --- How to run.
  record Options
    --- The working directory the command line runs in. Always one of
    --- the caller's own: a verb that checks the tool is fresh stages the
    --- tree it runs in, and a test's own tree is held by the run testing
    --- it.
    mut cwd: string
    --- The environment it reads, name to value; this process's when nil.
    mut env?: {string:string}
    --- The bytes standard input holds for the run, read from a file of their own; this process's own
    --- standard input when nil.
    mut stdin?: string
  end

  --- What a run ended with, as a started binary's would be.
  record Result
    code: integer
    stdout: string
    stderr: string
  end
end

--- Returns true if the first word runs a file in `cwd`, as [`cmd.cosmic.dispatch`] decides it.
local function runs_a_file(first: string?, cwd: string): boolean
  if first == nil then return false end
  if first == "--standalone" then return true end
  return first:sub(1, 1) ~= "-" and (first:find("/", 1, true) ~= nil or
    first:match("%.tl$") ~= nil or (require("internal.build.program_folder").main_of(first, cwd) ~= nil and
      first ~= "help" and require("cmd.cosmic.verb_list").find(first) == nil))
end

--- Reads the whole of what a run wrote to `fd`.
local function drained(fd: integer): string
  local out: mut {string} = {}
  local at = 0
  while true do
    local chunk, _ = sys.pread(fd, 65536, at)
    if chunk == nil then break end
    if chunk == "" then break end
    out[#out + 1] = chunk
    at = at + #chunk
  end
  return table.concat(out)
end

--- What [`invoke.run`] records as the command line runs: the first refused call and the exit status.
local record Run
  mut refused: string?
  mut code: integer
end

--- Runs `args` (the words after `cosmic`, without the program name) in this process, as the binary would. Returns
--- what the command exited with and wrote. Raises for a command line that only a separate process can run, or when a
--- descriptor or the working directory cannot be set up or put back.
function invoke.run(args: {string}, opts: invoke.Options): invoke.Result
  if runs_a_file(args[1], opts.cwd) then
    error("invoke: `" .. tostring(args[1]) .. "` runs a file, which loads its " ..
        "modules into the process: start the binary instead", 2)
  end
  local argv: mut {string} = {}
  for _, word in ipairs(args) do
    argv[#argv + 1] = word
  end

  local dir = assert(Fs.mkdtemp("cosmic-invoke-"))
  local held: mut {integer} = {}
  local function release()
    for _, fd in ipairs(held) do
      local _, _ = sys.close(fd)
    end
    local _, _ = Fs.remove_tree(dir)
  end
  local function hold(fd: integer?, trouble: string?, what: string): integer
    if fd == nil then
      release()
      error("invoke: " .. what .. ": " .. (trouble or "no reason given"), 3)
    end
    held[#held + 1] = fd
    return fd
  end
  local flags = sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC
  local out_fd, out_trouble = sys.open(dir .. "/stdout", flags, 0x180)
  local out = hold(out_fd, out_trouble, "a file for standard output")
  local err_fd, err_trouble = sys.open(dir .. "/stderr", flags, 0x180)
  local err = hold(err_fd, err_trouble, "a file for standard error")
  local saved_out_fd, saved_out_trouble = sys.dup(1)
  local saved_out = hold(saved_out_fd, saved_out_trouble, "standard output")
  local saved_err_fd, saved_err_trouble = sys.dup(2)
  local saved_err = hold(saved_err_fd, saved_err_trouble, "standard error")
  local input: integer? = nil
  local saved_in: integer? = nil
  local given_in = opts.stdin
  if given_in ~= nil then
    -- Saved first so the file opened next never takes descriptor 0 if descriptor 0 is closed.
    local saved_in_fd, saved_in_trouble = sys.dup(0)
    saved_in = hold(saved_in_fd, saved_in_trouble, "standard input")
    local wrote, write_trouble = Fs.write(dir .. "/stdin", given_in)
    if not wrote then
      release()
      error("invoke: standard input: " .. tostring(write_trouble), 2)
    end
    local in_fd, in_trouble = sys.open(dir .. "/stdin", sys.O_RDONLY)
    input = hold(in_fd, in_trouble, "a file for standard input")
  end
  local working, here_trouble = sys.getcwd()
  if working == nil then
    release()
    error("invoke: the working directory: " .. here_trouble, 2)
  end
  local here: string = working

  local getenv, environ = sys.getenv, sys.environ
  local exit, execve, attach = sys.exit, sys.execve, Store.attach
  -- What the run leaves: the first call it was refused, and its status.
  local run: Run = { refused = nil, code = 1 }
  local function refuse(what: string): never
    run.refused = run.refused or ("invoke: the command line called " .. what ..
      ", which only a process of its own can: start the binary instead")
    error(run.refused, 0)
  end

  local ran, trouble = pcall(function(): string
    assert(sys.dup2(out, 1))
    assert(sys.dup2(err, 2))
    if input ~= nil then assert(sys.dup2(input, 0)) end
    assert(sys.chdir(opts.cwd))
    local env = opts.env
    if env ~= nil then
      local given_env: {string:string} = env
      sys.getenv = function(name: string): string? return given_env[name] end -- checked: field_fixed
      sys.environ = function(): {string:string} -- checked: field_fixed
        local copy: mut {string:string} = {}
        for name, value in pairs(given_env) do
          copy[name] = value
        end
        return copy
      end
    end
    sys.exit = function(_?: integer) refuse("sys.exit") end -- checked: field_fixed
    sys.execve = function(_: string, _: {string}, _: {string:string}, _?: {integer:integer}): -- checked: field_fixed
        false, string, integer
      refuse("sys.execve")
    end
    Store.attach = function(_: string, _?: Store.AttachOptions): (true) | (nil, Failure) -- checked: field_fixed
      refuse("Store.attach")
    end
    Store.alone(function()
      local raised: string? = nil
      local called, answer = xpcall(function(): number | string return dispatch.main(argv) end, function(e: any): any
        raised = raw_errors.raised()
        return e
      end)
      if not called then
        -- For any other error value, `__tostring` (such as on a [`cosmic.failure`]) gives its text, as core/main.c's
        -- `failed` reads it. A value without `__tostring` formats as its address, which says nothing.
        local text = tostring(answer)
        local message = if answer is string or answer is number then text
          elseif text:find("^%a+: 0x%x+$") == nil then text else "failed" end
        logger.log:complain(message)
        -- Each alone, as the core asks for them, so one that raises leaves the other.
        local function beneath(ask: function(): string?)
          local asked, said = pcall(ask)
          if asked and said ~= nil then
            local _, _ = Fs.stderr:write(said)
          end
        end
        beneath(function(): string? return Errors.position(message, raised) end)
        beneath(function(): string? return Errors.guidance(message) end)
        return
      end
      local status = exit_status.status(answer)
      if status == nil then
        logger.log:complain("the main function returned no exit status from 0 to 255: " ..
            "cmd.cosmic.main")
        run.code = 2
      else
        run.code = status
      end
    end)
    return ""
  end)

  sys.getenv, sys.environ = getenv, environ -- checked: field_fixed*2
  sys.exit, sys.execve, Store.attach = exit, execve, attach -- checked: field_fixed*3
  local out_back, out_back_trouble = sys.dup2(saved_out, 1)
  local err_back, err_back_trouble = sys.dup2(saved_err, 2)
  local in_back, in_back_trouble: boolean, string = true, ""
  if saved_in ~= nil then
    local put, put_trouble = sys.dup2(saved_in, 0)
    in_back, in_back_trouble = put, tostring(put_trouble)
  end
  local back, back_trouble = sys.chdir(here)
  local result: invoke.Result = { code = run.code, stdout = drained(out), stderr = drained(err) }
  -- A descriptor that could not be put back is left open. Closing it would lose what it stood for.
  local keep: mut {integer:boolean} = {}
  if not out_back then keep[saved_out] = true end
  if not err_back then keep[saved_err] = true end
  if not in_back and saved_in ~= nil then keep[saved_in] = true end
  local closing: mut {integer} = {}
  for _, fd in ipairs(held) do
    if keep[fd] ~= true then closing[#closing + 1] = fd end
  end
  held = closing
  release()
  if not out_back then
    error("invoke: standard output could not be put back: " .. out_back_trouble)
  end
  if not err_back then
    error("invoke: standard error could not be put back: " .. err_back_trouble)
  end
  if not in_back then
    error("invoke: standard input could not be put back: " .. in_back_trouble)
  end
  if not back then
    error("invoke: the working directory could not be put back: " .. back_trouble)
  end
  if not ran then error(trouble, 0) end
  local run_refused = run.refused
  if run_refused ~= nil then error(run_refused, 0) end
  return result
end

return invoke
