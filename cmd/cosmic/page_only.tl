--- The commands of `cosmic` that run only in a terminal of the desktop ([`cmd.cosmic.help.desktop`]): the program behind its page does them
--- ([`cmd.cosmic.tabos.verbs`]). Their options are in the help of their verb, so every cosmic describes them.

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

--- Complains that `verb`'s command `command` does not run here: the exit code, or nil where it is none of these.
function PageOnly.refused(verb: string, command: string, complain: function(line: string)): integer?
  if not PageOnly.has(verb, command) then return nil end
  complain(command .. ": this runs only in a terminal of the desktop; `cosmic desktop` serves one")
  return bare.undone
end

return PageOnly
