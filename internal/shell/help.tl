--- What `help` prints: the shell's commands in groups.

local Applets = require("internal.shell.applets")
local Array = require("cosmic.array")
local Commands = require("internal.shell.command")
local Machine = require("internal.shell.machine")
local String = require("cosmic.string")
local type Shells = require("internal.shell.shell")

local record Help
end

local GROUPS <const>: {{string}} = {
  { "Files", "ls", "cp", "mv", "rm", "mkdir", "rmdir", "touch", "ln", "chmod", "chown", "chgrp", "stat", "du", "tree", "find", "mktemp", "install", "truncate", "basename", "dirname", "realpath", "readlink", "file", "cmp", "diff", "patch", "dd", "split", "mkfifo", "unlink" },
  { "Text", "cat", "head", "tail", "less", "more", "grep", "egrep", "fgrep", "sed", "awk", "sort", "uniq", "cut", "tr", "wc", "tee", "paste", "join", "comm", "nl", "fold", "expand", "unexpand", "column", "tac", "rev", "shuf", "seq", "yes", "strings", "od", "hexdump", "hd", "xxd", "base64", "base32" },
  { "Archives and digests", "tar", "gzip", "gunzip", "zcat", "bzip2", "bunzip2", "bzcat", "xz", "unxz", "xzcat", "zstd", "unzstd", "zstdcat", "zip", "unzip", "cksum", "md5sum", "sha1sum", "sha256sum", "sha384sum", "sha512sum", "sha3sum" },
  { "Running", "xargs", "env", "timeout", "watch", "sleep", "usleep", "nohup", "sh", "os", "expr", "printenv", "date", "cal", "wget" },
  { "The machine", "uname", "hostname", "whoami", "id", "groups", "arch", "nproc", "uptime", "free", "ps", "tty", "sync", "clear", "reset", "help" },
}

--- `help`: every command, or how to use one.
function Help.run(shell: Shells.Shell, command: Commands.Command): integer
  local name = command.args[1]
  if name == nil or name == "all" then
    local width = math.min(command:columns() or 80, 100)
    local function list(title: string, names: {string})
      if #names == 0 then return end
      command.out:write(title .. "\n")
      local line = " "
      for _, one in ipairs(names) do
        if #line + #one + 1 > width - 2 then
          command.out:write(line .. "\n")
          line = " "
        end
        line = line .. " " .. one
      end
      command.out:write(line .. "\n\n")
    end
    for _, group in ipairs(GROUPS) do
      local names: mut {string} = {}
      for _, one in ipairs(Commands.after(group, 1)) do
        if Applets.table[one] ~= nil then names[#names + 1] = one end
      end
      list(Array.at(group, 1), names)
    end
    local own: mut {string} = {}
    for one in pairs(shell.builtins) do
      own[#own + 1] = one
    end
    table.sort(own)
    list("The shell itself", own)
    local page = Machine.page_programs()
    if page ~= "" then
      local names: mut {string} = {}
      for one in page:gmatch("%S+") do
        if one ~= "cosmic" then names[#names + 1] = one end
      end
      list("This desktop", names)
    end
    -- A phone shows some forty columns.
    local last = ""
    for word in ("`help COMMAND` shows how to use a command, `cosmic help` lists cosmic commands, and `cosmic docs` searches its library."):gmatch("%S+") do
      if last ~= "" and #last + #word + 1 > math.max(width, 20) then
        command.out:write(last .. "\n")
        last = ""
      end
      last = if last == "" then word else last .. " " .. word end
    end
    command.out:write(last .. "\n")
    return 0
  end
  local applet = Applets.find(name)
  if applet ~= nil then
    command.out:write("usage: " .. name .. " " .. applet.usage .. "\n" .. name .. ": " .. applet.about .. "\n")
    return 0
  end
  if shell.builtins[name] ~= nil then
    local usage = shell.session.usages[name]
    if usage ~= nil then
      command.out:write("usage: " .. name .. (if usage == "" then "" else " " .. usage end) .. "\n")
    end
    command.out:write(name .. " is a command of the shell itself: `cosmic help sh` describes the language\n")
    return 0
  end
  if name ~= "cosmic" and String.contains(" " .. Machine.page_programs() .. " ", " " .. name .. " ") then
    return shell:invoke({ name, "--help" }, true)
  end
  command:stop("no command `" .. name .. "`; `help` alone lists them")
end

return Help
