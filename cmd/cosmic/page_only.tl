--- The `cosmic` commands that run only in a desktop terminal ([`cmd.cosmic.help.desktop`]). The program behind the
--- desktop page handles them ([`cmd.cosmic.tabos.verbs`]). Their options live in each verb's help, so every cosmic
--- describes them.

local bare = require("internal.build.bare")

local record PageOnly
end

local COMMANDS <const>: {string: {string: boolean}} = {
  desktop = { status = true, update = true, lock = true, unlock = true, list = true, erase = true, download = true, hosts = true,
    store = true, feedback = true },
  tailscale = { up = true, down = true, logout = true, serve = true },
  wireguard = { up = true, down = true, status = true },
}

--- Whether `verb`'s command `command` is one of these.
function PageOnly.has(verb: string, command: string): boolean
  return (COMMANDS[verb] or {})[command] == true
end

--- Calls `complain` if `verb`'s command `command` runs only in the desktop and returns the exit code. Returns nil
--- otherwise.
function PageOnly.refused(verb: string, command: string, complain: function(line: string)): integer?
  if not PageOnly.has(verb, command) then return nil end
  complain(command .. ": this runs only in a terminal of the desktop; `cosmic desktop` serves one")
  return bare.undone
end

return PageOnly
