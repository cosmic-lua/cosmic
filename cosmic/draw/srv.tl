--- @public
--- The screen of a person as files, for programs that draw on it. The names are those of `draw` in Plan 9, but a program
--- sends text and its layout, not pixels: what draws them, such as a web page or an app, must let the person select, search
--- and hear the text.
---
--- In `cosmic machine`, `mount /dev/machine/draw /dev/draw` has the screen of its client ([`cosmic.machine`]). A test can be the screen itself:
---
---     Poll.run(function()
---       local screen = Draw.screen()
---       screen.draws = function(id: string, lines: {string})
---         for _, line in ipairs(lines) do print(id, line) end
---         screen:act(id, '{"path":"page/ctl","data":"press Newcol"}')
---       end
---       local files <close> = assert(Directory.serve("/dev/draw", screen:files()))
---       assert(Child.run({ "cosmic", "windows.tl" }, { timeout_ns = Child.FOREVER }))
---     end)
---
--- This module does not know what a message says. That is between the program and the screen. `README` there says what each
--- file is ([`Service.readme`]).

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local type Directory = require("cosmic.directory")
local clones = require("internal.cosmic.clones")
local shared_stream = require("internal.cosmic.shared_stream")
local type Stream = require("cosmic.stream")

--- The file `README`.
local README <const> = [[
Draws on the screen of a person, and tells what the person does there.

# Files

    clone        each open takes a new id, and opens the `ctl` of that id
    ID/ctl       a read gives the id
    ID/data      a write draws: one JSON object on each line, a message to the screen. A read waits for what the person
                 does, and gives it in the same form. It ends when the screen is gone

The screen decides which id it shows, such as the first that draws. Once no program has a file of an id open, the id is
gone. What the messages say is between the program and the screen.

# Example

Draw one message, and wait for the first answer:

    { read id; echo '{"kind":"ready"}' > $id/data; head -n 1 $id/data; } < clone
]]

--- What the person does, for the program that draws.
local class Acts is Stream.Reader
  --- The lines that it has not read.
  mut pieces: mut {string}
  --- Whether the screen is gone.
  mut over: boolean
  --- Is told of each line, and of the end.
  came: Poll.Notifier

  --- Waits for a line, and returns all that came.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    while #self.pieces == 0 do
      if self.over then return false end
      local woken, why = self.came:wait()
      if woken == nil then return nil, why end
    end
    local all = table.concat(self.pieces)
    local most = max_bytes or #all
    self.pieces = {}
    if #all > most then self.pieces[1] = all:sub(most + 1) end
    return all:sub(1, most)
  end

  --- Ends the reads.
  function close(self): true
    self.over = true
    self.came:notify_all()
    return true
  end
end

--- Returns the whole lines in `text`, and what follows the last of them. Returns nil and a Failure if a line is not a JSON object.
local function messages_of(text: string): ({string}, string) | (nil, Failure)
  local lines: mut {string} = {}
  local from = 1
  while true do
    local stop = text:find("\n", from, true)
    if stop == nil then return lines, text:sub(from) end
    local line = text:sub(from, stop - 1)
    local right, why = Json.check(line)
    if right == nil then return nil, Failure.within(why, "a line to draw") end
    if line:find("^%s*{") == nil then
      return nil, Failure.new("a line to draw must be a JSON object")
    end
    lines[#lines + 1] = line
    from = stop + 1
  end
end

--- The screen, for what shows it.
local class Screen
  --- Takes the messages that the program `id` draws, each a JSON object on one line without its line break. The write of the program waits
  --- until this returns. Raises if it is not set.
  mut draws: function(id: string, lines: {string})
  --- Is called once when the program `id` has closed its files, if it has drawn anything.
  mut gone: function(id: string)
  --- The programs that draw, by id.
  acts: mut {string: Acts}
  --- Whether the whole screen is gone.
  mut over: boolean

  --- Gives the program `id` what the person did: a JSON object on one line, without a line break. Does nothing if the
  --- program is gone.
  function act(self, id: string, line: string)
    local acts = self.acts[id]
    if acts == nil or acts.over then return end
    acts.pieces[#acts.pieces + 1] = line .. "\n"
    acts.came:notify_all()
  end

  --- Tells the program `id` that the screen is gone: its reads end.
  function leave(self, id: string)
    local acts = self.acts[id]
    if acts ~= nil then acts:close() end
  end

  --- Tells every program that the screen is gone, also each one that wants to draw later.
  function close(self)
    self.over = true
    for _, acts in pairs(self.acts) do
      acts:close()
    end
  end

  --- Returns the files, for [`Directory.serve`], in a task of [`Poll.run`].
  function files(self): Service.At
    return clones.folder(README, function(id: string, keeps: clones.Keeps): clones.One
      local its: Acts = { pieces = {}, over = self.over, came = Poll.notifier(), skip = nil }
      self.acts[id] = its
      local stream = shared_stream.new(its)
      local drew = false
      return {
        files = {
          ctl = keeps({ mode = 0x100, open = function(_: Directory.How): Directory.Open
            return { read = function(from: integer, count: integer): string
              return (id .. "\n"):sub(from + 1, from + count)
            end }
          end }),
          data = keeps({ mode = 0x180, open = function(_: Directory.How): Directory.Open
            -- The pieces of a line that has not ended.
            local pieces: mut {string} = {}
            return {
              next = shared_stream.reads(function(): shared_stream.SharedStream return stream end),
              write = function(bytes: string): (true) | (nil, Failure)
                pieces[#pieces + 1] = bytes
                if bytes:find("\n", 1, true) == nil then return true end
                local lines, rest = messages_of(table.concat(pieces))
                pieces = {}
                if lines == nil then return nil, rest end
                if rest ~= "" then pieces[1] = rest end
                drew = true
                self.draws(id, lines)
                return true
              end,
              close = function(whole: boolean): (true) | (nil, Failure)
                if whole and #pieces > 0 then
                  return nil, Failure.new("the last line to draw has no line break, so it was not drawn")
                end
                return true
              end,
            }
          end }),
        },
        close = function()
          self.acts[id] = nil
          local _ = its:close()
          if drew then self.gone(id) end
        end,
      }
    end)
  end
end

local record Draw
  type Screen = Screen
  type Acts = Acts
end

--- Returns a screen. Set its `draws`, and `gone` if you need it, before a program draws.
function Draw.screen(): Draw.Screen
  return {
    draws = function(_: string, _: {string}) error("draw: nothing shows this screen") end,
    gone = function(_: string) end,
    acts = {}, over = false,
  }
end

return Draw
