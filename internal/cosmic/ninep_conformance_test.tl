--- cosmic's own server of files against the cases that any server of 9P2000.L must pass.

local Channel = require("cosmic.channel")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local ninep_conformance = require("internal.cosmic.ninep_conformance")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Returns the files that the cases need.
local function files(): function(path: string): Directory.File?
  local readers: mut {Channel.Queue<string>} = {}
  local function text(its: string): Directory.File
    return { read = function(): string return its end }
  end
  return function(path: string): Directory.File?
    if path == "" then
      return { names = function(): {string} return { "text", "big", "wait", "wake", "dir" } end }
    elseif path == "text" or path == "dir/inner" then
      return text("hello, 9P\n")
    elseif path == "big" then
      return text(("x"):rep(100000))
    elseif path == "dir" then
      return { names = function(): {string} return { "inner" } end }
    elseif path == "wake" then
      return { append = function(data: string): true
        for _, one in ipairs(readers) do
          local _, _ = one:try_send(data)
        end
        return true
      end }
    elseif path == "wait" then
      return { open = function(_: Directory.How): Directory.Open
        local queue: Channel.Queue<string> = Channel.new({ capacity = 8 })
        readers[#readers + 1] = queue
        return {
          read = function(_: integer, _: integer): (string) | (nil, Failure)
            local got, why = queue:receive()
            if got == nil then return nil, why end
            return if got == false then "" else got end
          end,
          close = function(_: boolean): true
            for i, one in ipairs(readers) do
              if one == queue then
                table.remove(readers, i)
                break
              end
            end
            return true
          end,
        }
      end }
    end
    return nil
  end
end

local function test_our_server_passes_every_case(tmp: string)
  Poll.run(function()
    local directory <close> = assert(Directory.serve(tmp .. "/w", files()))
    local wrong: mut {string} = {}
    local failed = ninep_conformance.run(directory.server!.listener.address, function(name: string, why: string?)
      if why ~= nil then wrong[#wrong + 1] = name .. ": " .. why end
    end)
    assert(failed == 0, "\n" .. table.concat(wrong, "\n"))
  end)
end
