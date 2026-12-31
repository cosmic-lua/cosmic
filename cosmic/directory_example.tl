--- Worked examples for [`cosmic.directory`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test -- see doc/design.md's `examples` table.

local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- A note that the program holds, as a file: a read gives what it is now, and a write replaces it.
function Example.serve()
  local dir = assert(Fs.mkdtemp("directory-"))
  Poll.run(function()
    local note = "hello\n"
    local files <close> = assert(Directory.serve(dir .. "/notes", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "today" } end }
      elseif path == "today" then
        return {
          read = function(): string return note end,
          write = function(data: string): true
            note = data
            return true
          end,
        }
      end
      return nil
    end))
    assert(Fs.read(dir .. "/notes/today") == "hello\n")
    assert(Fs.write(dir .. "/notes/today", "bye\n"))
    assert(note == "bye\n")
    files:close()
  end)
  assert(Fs.remove_tree(dir))
end

--- A file of events: each read of it waits until there is one.
function Example.serve_events()
  local dir = assert(Fs.mkdtemp("directory-"))
  Poll.run(function()
    local events: Channel.Queue<string> = Channel.new({ capacity = 8 })
    local files <close> = assert(Directory.serve(dir .. "/bell", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "event" } end }
      elseif path == "event" then
        return {
          open = function(_: Directory.How): Directory.Open
            return {
              read = function(_: integer, _: integer): (string) | (nil, Failure)
                local event, why = events:receive()
                if event == nil then return nil, why end
                return if event == false then "" else event .. "\n" end
              end,
            }
          end,
        }
      end
      return nil
    end))
    local rings = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(5)))
      assert(events:send("ring"))
    end)
    local event <close> = assert(Fs.open_read(dir .. "/bell/event"))
    assert(event:read(100) == "ring\n")
    assert(rings:join())
    files:close()
  end)
  assert(Fs.remove_tree(dir))
end

--- A program serves a note at a socket. Another one, here the same, has it as a file.
function Example.listen()
  local dir = assert(Fs.mkdtemp("directory-"))
  Poll.run(function()
    local note = "hello\n"
    local socket = Net.unix(dir .. "/notes.sock")
    local server <close> = assert(Directory.listen(socket, function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "today" } end } end
      return if path == "today" then { read = function(): string return note end } else nil end
    end, { stale = "replace" }))
    local mount <close> = assert(Directory.mount(dir .. "/notes", socket))
    assert(Fs.read(dir .. "/notes/today") == "hello\n")
    mount:close()
    server:close()
  end)
  assert(Fs.remove_tree(dir))
end

--- A web server gives a note to programs on other computers. Here, the same program has it as a file.
function Example.accept()
  local dir = assert(Fs.mkdtemp("directory-"))
  local function note(path: string): Directory.File?
    if path == "" then return { names = function(): {string} return { "today" } end } end
    return if path == "today" then { read = function(): string return "hello\n" end } else nil end
  end
  local troubles = assert(Server.serving({
    handle = function(request: Server.Request): Server.Reply
      return Directory.accept(request, note)
    end,
  }, function(address: Net.Address)
    local mount <close> = assert(Directory.mount(dir .. "/notes", "ws://127.0.0.1:" .. tostring(address.port) .. "/"))
    assert(Fs.read(dir .. "/notes/today") == "hello\n")
    mount:close()
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(Fs.remove_tree(dir))
end

return Example
