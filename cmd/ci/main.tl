--- The CI driver: runs one of its commands ([`internal.ci.driver_commands`]), as
--- the workflows' `cosmic-ci` does.
--- @tree
local Descriptor = require("internal.ci.descriptor")
local DriverCommands = require("internal.ci.driver_commands")
local Flags = require("cosmic.flags")

return function(argv: {string}): integer
  local dispatched: mut {string:Flags.Command} = {}
  for name, entry in pairs(DriverCommands.commands) do
    local handler = entry.handler
    local options = entry.options
    dispatched[name] = {
      about = entry.about,
      usage = entry.usage,
      spec = entry.spec,
      run = function(got: Flags.Parsed): integer
        if options then return options(got) end
        local run_words = assert(handler, "a command names a handler or options")
        return run_words(got.words)
      end,
    }
  end
  local ran, why = Flags.dispatch(argv, 1, dispatched, "cosmic-ci")
  if ran == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "cosmic-ci: " .. tostring(why) .. "\n")
    return 2
  end
  if ran.help ~= "" then
    local _, _ = Descriptor.put(Descriptor.stdout, ran.help .. "\n")
  end
  return ran.code
end
