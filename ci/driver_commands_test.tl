local DriverCommands = require("ci.driver_commands")
local Fs = require("cosmic.fs")
local Images = require("ci.images")
local Test = require("cosmic.test")

--- The workflows, actions and scripts that run the driver as `cosmic-ci`.
Test.policy{
  grants = {
    { path = ".github/", letters = "r" },
  },
}

local GITHUB <const> = ".github"

--- Each command word the files under .github/ give `cosmic-ci`, outside
--- comment lines, with the first file and line that gives it.
local function named_commands(): {string:string}
  local named: mut {string:string} = {}
  local relatives: mut {string} = {}
  for _, relative in ipairs((assert(Fs.walk(GITHUB)))) do
    relatives[#relatives + 1] = relative
  end
  table.sort(relatives)
  for _, relative in ipairs(relatives) do
    local path = GITHUB .. "/" .. relative
    if assert(Fs.stat(path)).kind == "file" then
      local number = 0
      for line in (assert(Fs.read(path)) .. "\n"):gmatch("([^\n]*)\n") do
        number = number + 1
        if line:match("^%s*#") == nil then
          for word in line:gmatch("cosmic%-ci ([%w-]+)") do
            named[word] = named[word] or (path .. ":" .. tostring(number))
          end
        end
      end
    end
  end
  return named
end

--- A command a workflow names that the driver's table lacks fails only
--- when that workflow runs, as "no such command".
local function test_every_command_a_workflow_names_is_the_drivers()
  local named = named_commands()
  assert(named["image-build"] ~= nil and named["image-publish"] ~= nil,
    "no workflow runs cosmic-ci image-build and image-publish")
  for word, where in pairs(named) do
    assert(DriverCommands.commands[word] ~= nil,
      where .. ": cosmic-ci " .. word .. " names no command of ci/driver_commands.tl")
  end
end

--- The image workflows run these two words, which only this table wires
--- to their handlers.
local function test_the_image_commands_run_the_image_handlers()
  local commands = DriverCommands.commands
  assert(commands["image-build"]!.handler == Images.build_command)
  assert(commands["image-publish"]!.handler == Images.publish_command)
end

--- An option a workflow passes that the command's spec lacks fails only
--- when that workflow runs, as "no such option" (rebaseable.yml's
--- `--refuse` did, on every run, before the command took a spec).
local function test_every_option_a_workflow_passes_is_the_commands()
  local found = 0
  for _, relative in ipairs((assert(Fs.walk(GITHUB)))) do
    local path = GITHUB .. "/" .. relative
    if assert(Fs.stat(path)).kind == "file" then
      for line in (assert(Fs.read(path)) .. "\n"):gmatch("([^\n]*)\n") do
        if line:match("^%s*#") == nil then
          for word, rest in line:gmatch("cosmic%-ci ([%w-]+)([^\"&;|]*)") do
            local command = DriverCommands.commands[word]
            for option in rest:gmatch("%s(%-%-[%w-]+)") do
              found = found + 1
              local spec = command and command.spec or {}
              assert(spec[option] ~= nil, path .. ": cosmic-ci " .. word .. " " .. option ..
                  " names no option of its command's spec in ci/driver_commands.tl")
            end
          end
        end
      end
    end
  end
  assert(found >= 2, "no workflow passes cosmic-ci an option; the scan reads nothing")
end
