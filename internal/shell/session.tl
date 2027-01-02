--- A run of the shell: where its commands come from (a line, a file, a terminal), what Ctrl-C does, and what a page asks.

local Applets = require("internal.shell.applets")
local Builtins = require("internal.shell.builtins")
local Clock = require("cosmic.clock")
local Complete = require("internal.shell.complete")
local Defer = require("cosmic.defer")
local Descriptor = require("internal.shell.descriptor")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Help = require("internal.shell.help")
local Json = require("cosmic.json")
local type LineEditor = require("internal.build.line_editor")
local Machine = require("internal.shell.machine")
local Namespace = require("internal.shell.namespace")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Programs = require("internal.shell.programs")
local Shells = require("internal.shell.shell")
local Signal = require("cosmic.signal")
local String = require("cosmic.string")
local Syntax = require("internal.shell.syntax")
local TerminalText = require("cosmic.terminal_text")
local type Words = require("internal.shell.words")
local sys = require("cosmic.sys")

local type Shell = Shells.Shell

local record Session
  --- What was read of an entry at the prompt.
  record Entry
    --- Whether it may be whole once more text follows, and the line that a here-document of it then waits for.
    more: boolean
    until_line?: string
    --- Why it cannot be read.
    why?: string
    --- Runs it. The shell's `status` is its status then.
    run?: function()
  end
  --- The language that is typed at a prompt, where it is not that of `cosmic sh`.
  record Language
    --- What the prompt runs before its first line.
    begin: function()
    prompt: function(more: boolean): string
    read: function(text: string): Session.Entry
    --- How the last word of a line may go on.
    words: function(line: string): Complete.Answer
  end
  record Apart
    cwd: string
    vars: {string: string}
    fds: {integer: Flow.Open}
  end
  --- What a line of `cosmic sh` asks for.
  record Request
    --- The commands to run, or nil to read them.
    text?: string
    --- The file to read them from, or nil for the standard input.
    file?: string
    --- `$0`, and `$1` and on.
    name: string
    args: {string}
    --- Whether to prompt, and go on after an error.
    interactive: boolean
    --- Whether the process is the shell and no more, so that its last program may take its place.
    whole?: boolean
    --- The options of `set` that begin on, by their letters.
    options: {string: boolean}
    --- What a shell apart from the process has in place of the process's own: its directory, variables and streams.
    apart?: Apart
    --- The commands of the shell itself, where they are not those of `cosmic sh`.
    builtins?: {string: Shells.Builtin}
    --- What runs in the shell in place of its own language: the status it ends with.
    body?: function(Shell): integer
    language?: function(Shell): Session.Language
  end
end

--- One of the process's own streams.
local function standard(fd: integer): Flow.Open
  -- A page takes what it is sent and never says stop, so after each 64 KB this waits until the page has drawn it.
  local drawn = if fd > 0 then Programs.page("drawn:" .. tostring(fd)) else nil end
  local ahead = 0
  local asking = false
  local function paced(sent: integer)
    ahead = ahead + sent
    if drawn == nil or asking or ahead < 65536 then return end
    ahead, asking = 0, true
    local _ <close> = Defer.new(function() asking = false end)
    drawn.output:write("\n")
    drawn.output:flush()
    drawn.input:read()
  end
  -- A page's Ctrl-D is the byte 4, and it ends one command's input, as a terminal's does.
  local held = ""
  local function part(text: string): string | false
    local stop = if Machine.in_page() then text:find("\4", 1, true) else nil end
    if stop == nil then
      held = ""
      return text
    end
    held = text:sub(if stop == 1 then 2 else stop end)
    return if stop == 1 then false else text:sub(1, stop - 1) end
  end
  local function fill(): (string | false) | (nil, Failure)
    while true do
      if held ~= "" then return part(held) end
      Flow.rest()
      local ready, late = Poll.readable(fd)
      if ready == nil then return nil, late end
      local text, _, errno = sys.read(fd, 65536)
      if text == "" then return false end
      if text ~= nil then return part(text) end
      if errno ~= sys.EAGAIN and errno ~= sys.EINTR then return nil, Failure.system(errno) end
    end
  end
  local function put(text: string): (true) | (nil, Failure)
    local before = 1
    return Descriptor.write(fd, text, function(at: integer)
      paced(at - before)
      before = at
    end)
  end
  if fd == 0 then return Flow.reader(Flow.input(fill), fd) end
  return Flow.writer(Flow.output(put), fd)
end

--- The directory the shell starts in: what `PWD` says where that is where the process is, so that a link keeps its name.
local function here(): string
  local said = Env.get("PWD")
  local at, _ = sys.getcwd()
  -- A directory that is bound to another name is the same one in the system, so the names are compared and not the directories.
  if said ~= nil and said:sub(1, 1) == "/" and at ~= nil then
    local real, _ = sys.realpath(said)
    if real == at then return Builtins.normal(said) end
  end
  return at or "/"
end

--- The shell that `request` asks for, which has run nothing yet.
function Session.new(request: Session.Request): Shell
  Machine.outlive_readers()
  local apart = request.apart
  local vars: mut {string: Shells.Variable} = {}
  for name, value in pairs(if apart ~= nil then apart.vars else Env.all() end) do
    -- What the page tells its shell is no variable of the person's.
    if name:find("^COSMIC_SHELL_") ~= nil then continue end
    vars[name] = { value = value, exported = true, fixed = false }
  end
  local cwd = if apart ~= nil then apart.cwd else here() end
  vars["PWD"] = { value = cwd, exported = true, fixed = false }
  vars["IFS"] = { value = " \t\n", exported = false, fixed = false }
  vars["OPTIND"] = { value = "1", exported = false, fixed = false }
  if vars["PATH"] == nil then
    vars["PATH"] = { value = "/usr/local/bin:/usr/bin:/bin", exported = true, fixed = false }
  end
  local options: mut {string: boolean} = {}
  for letter, on in pairs(request.options) do
    options[letter] = on
  end
  local builtins: mut {string: Shells.Builtin} = { help = Help.run }
  for name, builtin in pairs(Builtins.table) do
    builtins[name] = builtin
  end
  local mask = Machine.umask()
  return Shells.new({ launch = Programs.launch, find = Programs.find, usages = Builtins.usages, alone = Programs.served, marked = not Machine.in_page(), shells = 0, mask = mask, jobs = {}, last_job = 0, made = 0,
    began = Clock.monotonic_ns(), history = {}, over = 0, ends = {}, ended = false, interrupted = false }, {
      builtins = request.builtins or builtins, commands = builtins, applet = Applets.find, vars = vars, options = options, args = request.args, name = request.name, cwd = cwd,
      fds = if apart ~= nil then apart.fds else { [0] = standard(0), [1] = standard(1), [2] = standard(2) } end, interactive = request.interactive, pid = Proc.pid(), parent = Machine.parent(), mask = mask,
    })
end

--- What `text`, an entry at the prompt of `cosmic sh`, says.
local function read_entry(shell: Shell, text: string): Session.Entry
  local read = Syntax.read(text, shell.aliases)
  local list <const> = read.list
  return {
    more = read.more, until_line = read.until_line, why = read.why,
    run = if list ~= nil then function() shell:run(list) end else nil end,
  }
end

--- What the shell prints before it reads a command: `PS1`, or the directory.
local function prompt(shell: Shell, more: boolean): string
  if more then return shell:get("PS2") or "> " end
  local home = shell:get("HOME") or ""
  local cwd = TerminalText.escape(shell.cwd, { strict_utf8 = true })
  if home ~= "" and home ~= "/" and (cwd == home or cwd:sub(1, #home + 1) == home .. "/") then
    cwd = "~" .. cwd:sub(#home + 1)
  end
  local given = shell:get("PS1")
  if given == nil then return cwd .. " $ " end
  local marks: {string: string} = {
    w = cwd, W = cwd:match("[^/]+$") or cwd, u = shell:get("USER") or "", h = Programs.host(),
    ["$"] = "$", n = "\n", e = "\27", ["["] = "", ["]"] = "", ["\\"] = "\\", s = "sh",
  }
  return (given:gsub("\\(.)", marks))
end

--- Runs `body` as the task that Ctrl-C ends. It returns whether it was ended so, and why the shell is to end, where it is.
local function attended(shell: Shell, body: function()): boolean, Flow.Quit?
  local session = shell.session
  -- Ctrl-C can come between two tasks, and a task that never waits ends as if it had not come.
  if session.interrupted then
    session.interrupted = false
    return true, nil
  end
  local quit: Flow.Quit? = nil
  local task = Flow.spawn(body, function(by: Flow.Quit) quit = by end)
  shell.tasks[1] = task
  local ok = task:join()
  while #shell.tasks > 0 do table.remove(shell.tasks) end
  local cut = ok == nil or session.interrupted
  session.interrupted = false
  return cut, quit
end

--- Ends what runs in the foreground.
local function interrupt(shell: Shell)
  shell.session.interrupted = true
  for i = #shell.tasks, 1, -1 do
    local task = shell.tasks[i]
    if task ~= nil then task:cancel() end
  end
end

--- Goes on below the `^C` that a terminal shows; a page has done so itself.
local function newline(shell: Shell)
  if Machine.in_page() then return end
  shell:writes(2):write("\n")
  shell:writes(2):flush()
end

local function plain(text: string): string return text end

--- Reads commands and runs each once it is whole, until the input ends: the status of the last, or of what ended the shell.
local function converse(shell: Shell, input: Flow.Input, language: Session.Language?): integer
  local entry = ""
  -- The line that a here-document of `entry` waits for, and those it has had; joined once it is there.
  local until_line: string? = nil
  local waits: mut {string} = {}
  local interactive = shell.interactive
  -- A terminal's line is typed with keys to change it, and Tab to go on; a page has a field of its own for it.
  local typing: LineEditor.History? = nil
  local terminal = shell.fds[0]
  if interactive and not Machine.in_page() and terminal ~= nil and terminal.fd == 0 and require("internal.build.line_editor").fits(0, 2) then
    typing = { lines = shell.session.history, ahead = "" }
  end
  local talk: Words.Prompt? = if typing ~= nil and language == nil then require("internal.shell.words").new(shell) else nil end
  -- Whether the hint of it was shown.
  local hinted = false
  local function finish(left: string): integer, {string}
    local answer = if language ~= nil then language.words(left) else Complete.words(shell, left) end
    return answer.kept, answer.words
  end
  local function sign(more: boolean): string
    return if language ~= nil then language.prompt(more) else prompt(shell, more) end
  end
  local function read_text(text: string): Session.Entry
    return if language ~= nil then language.read(text) else read_entry(shell, text) end
  end
  if interactive and Machine.in_page() then
    -- A page logs nobody in, so its shell greets as a login does.
    local text, _ = Fs.read("/etc/motd")
    if text ~= nil then shell:writes(1):write(text) end
  end
  -- What runs here may print any mark of a prompt, so a page is also told by a stream, which it opens once, for the shell:
  -- `A` and the status before a prompt, with `more` where what was typed is not whole yet,
  -- `B` after it, and `L` and all that is to run, with `\r` for each end of a line, before it does.
  local told = if interactive then Programs.page("prompt:") else nil end
  local function tell(mark: string)
    if told == nil then return end
    told.output:write(mark .. "\n")
    told.output:flush()
  end
  if language ~= nil then
    local stopped, quit = attended(shell, language.begin)
    if stopped or (quit ~= nil and quit.status == 130) then
      if not interactive or shell.session.ended then return 130 end
      newline(shell)
    elseif quit ~= nil then
      return quit.status
    end
  end
  while true do
    local line: string | false = false
    local runs: (function())? = nil
    local wrong: string? = nil
    -- Whether Ctrl-C gave the line up, which the terminal shows already.
    local dropped = false
    -- What runs, for the agent to hear of; nil where it is the agent itself.
    local ran: string? = nil
    local asked: string? = nil
    local stopped, quit = attended(shell, function()
      -- What a command read ahead of the terminal is taken before anything more is typed.
      local keys = if typing ~= nil and shell.fds[0] == terminal and input.at > #input.held then typing else nil end
      if keys ~= nil then
        shell:writes(1):flush()
        shell:writes(2):flush()
        local other: LineEditor.Other? = nil
        if talk ~= nil and entry == "" and until_line == nil then
          talk!:look()
          if talk!.on then
            other = { sign = "\u{2726} ", takes = function(text: string): boolean
              return talk!:takes(text)
            end }
            if not hinted then
              hinted = true
              shell:writes(2):write(require("internal.shell.words").HINT .. "\n")
              shell:writes(2):flush()
            end
          end
        end
        -- The editor draws the last line of the prompt again and again, and those above it stand.
        local above, last = sign(entry ~= ""):match("^(.-)([^\n]*)$")
        if above ~= nil and above ~= "" then
          shell:writes(2):write(above)
          shell:writes(2):flush()
        end
        local read, why = require("internal.build.line_editor").read(0, 2, last or "", plain, keys, finish, other)
        if read == nil then Flow.give_up(why) end
        dropped = read.outcome == "interrupted"
        line = if read.outcome == "line" then read.text else false end
        if read.words then
          line = ""
          asked = read.text
          return
        end
      elseif interactive then
        shell:writes(1):flush()
        shell:writes(2):flush()
        local text = sign(entry ~= "")
        tell("A " .. tostring(shell.status) .. (if entry ~= "" then " more" else "" end))
        -- A page is told where a prompt begins and ends, in the marks that terminals know (OSC 133).
        if Machine.in_page() then
          text = "\27]133;A;" .. tostring(shell.status) .. "\7" .. text .. "\27]133;B\7"
        end
        shell:writes(2):write(text)
        shell:writes(2):flush()
        tell("B")
      end
      -- What ended a command's input did not end the shell's.
      if interactive then input.ended = false end
      if keys == nil then line = input:line() end
      if dropped then return end
      local typed = line
      if typed == false then
        entry = entry .. table.concat(waits)
        waits, until_line = {}, nil
        if entry ~= "" then wrong = read_text(entry).why end
        return
      end
      if interactive and keys == nil and typed:find("%S") ~= nil then
        shell.session.history[#shell.session.history + 1] = typed
      end
      waits[#waits + 1] = typed .. "\n"
      if until_line ~= nil and typed:gsub("^\t+", "") ~= until_line then return end
      entry = entry .. table.concat(waits)
      waits, until_line = {}, nil
      local read = read_text(entry)
      if read.more then
        until_line = read.until_line
        return
      end
      local whole = entry
      entry = ""
      if read.run == nil then
        wrong = read.why
        return
      end
      tell("L " .. (whole:gsub("\n", "\r")))
      ran, runs = whole, read.run
    end)
    if stopped or dropped or (quit ~= nil and quit.status == 130) then
      if not interactive or shell.session.ended then return 130 end
      if not dropped then newline(shell) end
      entry, waits, until_line = "", {}, nil
      -- A line that was there already may have been read all the same.
      runs, asked, ran = nil, nil, nil
      shell.status = 130
      -- The editor took the key, and no signal came of it.
      if dropped and shell.traps["INT"] ~= nil then shell.caught[#shell.caught + 1] = "INT" end
    elseif quit ~= nil then
      return quit.status
    elseif wrong ~= nil then
      shell:say("syntax: " .. wrong!)
      shell.status = 2
      if not interactive then return 2 end
    elseif line == false then
      if interactive and typing == nil then
        shell:writes(2):write("\n")
        shell:writes(2):flush()
      end
      return shell.status
    end
    if runs ~= nil or asked ~= nil or dropped then
      local ended, left = attended(shell, function()
        if asked ~= nil then
          -- A turn that Ctrl-C ended is left by an error, and the shell's own trap for it runs all the same.
          local answered, trouble = pcall(function() shell.status = talk!:ask(asked!) end)
          if #shell.caught > 0 then
            if not answered then shell.status = 130 end
            shell:trapped()
          end
          if not answered then error(trouble, 0) end
        elseif runs ~= nil then
          runs!()
        else
          shell:trapped()
        end
        shell:writes(1):flush()
      end)
      if ended and left == nil then left = Flow.stopped() end
      if left ~= nil then
        if left.why ~= nil then
          local why <const> = left.why
          attended(shell, function() shell:say(why) end)
        end
        -- Only `exit` ends a shell with someone at it.
        if not interactive or (left.whole and left.why == nil and left.status ~= 130) or shell.session.ended then
          return left.status
        end
        if left.status == 130 then newline(shell) end
        shell.status = left.status
        shell.leaving, shell.loops, shell.calls, shell.tested, shell.locals = nil, 0, 0, 0, nil
      end
      if talk ~= nil and ran ~= nil then talk!:heard(ran!, shell.status) end
    end
  end
end

--- How many units of UTF-16 `text` is, as a page counts them.
local function units(text: string): integer
  local count = 0
  for ch in text:gmatch("[^\x80-\xbf]") do
    count = count + (if ch:byte()! >= 0xf0 then 2 else 1 end)
  end
  return count
end

--- Answers what a page asks while its shell runs: Ctrl-C, what runs beside the prompt and its end, how a word may go on, and
--- whether a line is an agent's.
local function attend_page(shell: Shell, language: Session.Language?): {Poll.Task}
  local tasks: mut {Poll.Task} = {}
  local function serve(url: string, body: function(Programs.Served))
    local served = Programs.page(url)
    if served == nil then return end
    local task = Flow.spawn(function() body(served) end)
    tasks[#tasks + 1] = task
  end
  serve("interrupt:", function(served: Programs.Served)
    while served.input:read() ~= false do interrupt(shell) end
  end)
  -- A line of the shell's lists its jobs, each time that one begins or ends, and a line of the page's ends them all.
  serve("jobs:", function(served: Programs.Served)
    local session = shell.session
    local function running(): mut {Shells.Job}
      local out: mut {Shells.Job} = {}
      for id = 1, session.made do
        local job = session.jobs[id]
        if job ~= nil and job.status == nil and job.signal == nil then out[#out + 1] = job end
      end
      return out
    end
    session.changed = function()
      local texts: mut {string} = {}
      for i, job in ipairs(running()) do
        texts[i] = String.as_utf8(job.text)
      end
      served.output:write(Json.encode(Json.array(texts))! .. "\n")
      served.output:flush()
    end
    while served.input:line() ~= false do
      for _, job in ipairs(running()) do
        shell:end_job(job, 15)
      end
    end
  end)
  serve("complete:", function(served: Programs.Served)
    while true do
      local line = served.input:line()
      if line == false then return end
      local asked, _ = Json.decode_object(line)
      local text = if asked ~= nil then Json.string_of(asked["line"]) else nil end
      if asked ~= nil and text ~= nil then
        local given = asked["id"]
        local id = if given == nil then 0 else given end
        local reply: string?
        if asked["whose"] == true then
          reply = Json.encode({ id = id, agent = language == nil and Complete.whose(shell, asked["replies"] == true)(text) })
        else
          local answer = if language ~= nil then language.words(text) else Complete.words(shell, text) end
          reply = Json.encode({ id = id, from = units(text:sub(1, answer.kept)), words = Json.array(answer.words) })
        end
        if reply ~= nil then
          served.output:write(reply .. "\n")
          served.output:flush()
        end
      end
    end
  end)
  return tasks
end

--- Runs the shell that `request` asks for and returns its status.
function Session.run(request: Session.Request): integer
  local status = 0
  local ending = 0
  local guard = if Machine.in_page() then nil else Signal.guard() end
  Poll.run(function()
    local shell = Session.new(request)
    if request.whole == true then
      shell.session.yields = function()
        if guard == nil then return end
        local signal, _ = guard:release()
        -- One that came and was not yet heard ends the shell now.
        if signal ~= nil and signal ~= 0 then local _, _ = sys.kill(sys.getpid(), signal) end
      end
    end
    local language = if request.language ~= nil then request.language(shell) else nil end
    local tasks: mut {Poll.Task} = {}
    if guard ~= nil then
      tasks[1] = Poll.spawn(function()
        while true do
          local signal = guard:wait()
          if signal == nil then return end
          local name = if signal == sys.SIGINT then "INT" elseif signal == sys.SIGTERM then "TERM" else "HUP" end
          if shell.traps[name] ~= nil then
            shell.caught[#shell.caught + 1] = name
          elseif signal == sys.SIGTERM and shell.interactive then
            -- A prompt goes on, as those of other shells do.
            continue
          elseif signal ~= sys.SIGINT then
            ending = signal
            shell.session.ended = true
            interrupt(shell)
          elseif Programs.foreground == 0 then
            -- A program at the terminal is sent it too, and what it does with it says how the shell goes on.
            interrupt(shell)
          end
        end
      end)
    else
      for _, task in ipairs(attend_page(shell, language)) do
        tasks[#tasks + 1] = task
      end
    end
    status = shell:finish(function(): integer
      -- A line of the file can wait for a server.
      local cut, left = attended(shell, function() Namespace.begin(shell) end)
      local ends = if left ~= nil then left.status elseif cut then 130 else nil end
      if ends == 130 and request.interactive and not shell.session.ended then
        newline(shell)
      elseif ends ~= nil then
        return ends
      end
      local text = request.text
      local body = request.body
      if body == nil and text == nil and request.file ~= nil then
        local found, why = Fs.read(shell:place(request.file))
        if found == nil then Flow.leave(127, request.file .. ": " .. why.message) end
        text = found
      end
      if body == nil and text == nil then return converse(shell, shell:reads(), language) end
      local whole <const> = text or ""
      local result = 0
      local stopped, quit = attended(shell, function()
        result = if body ~= nil then body(shell) else shell:source(whole, not request.interactive) end
      end)
      if quit ~= nil then
        if quit.why ~= nil then shell:say(quit.why) end
        return quit.status
      end
      return if stopped then 130 else result end
    end)
    for _, job in pairs(shell.session.jobs) do
      -- A script's jobs go on after it, and this process is where they run.
      if not request.interactive and not shell.session.ended and status ~= 130 then
        local _, _ = job.task:join()
      elseif job.status == nil then
        for _, task in ipairs(job.tasks) do
          task:cancel()
        end
        job.task:cancel()
      end
    end
    for _, task in ipairs(tasks) do
      task:cancel()
    end
  end)
  if guard ~= nil then
    local _, _ = guard:release()
    if ending ~= 0 then
      -- It ends as a program that the signal ended does.
      local _, _ = sys.kill(sys.getpid(), ending)
    end
  end
  return status
end

return Session
