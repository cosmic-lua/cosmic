--- Internal: the bytes of a 9P client, with the name of its user put in by the program that passes them on. So a service
--- behind that program can tell who calls, whatever the client says ([`./internal/cosmic/ninep.tl`]).

local ninep = require("internal.cosmic.ninep")
local ninep_parts = require("internal.cosmic.ninep_parts")

--- The number of a Tauth, which names a user too.
local TAUTH <const> = 102
--- The number of a user of whom only the name is known.
local NOBODY <const> = "\xff\xff\xff\xff"
--- The most bytes of a message that names a user: it has two strings.
local MOST <const> = 1 << 18

--- Returns the message `frame`, a Tattach or a Tauth, with the name `user`. nil if it is none.
local function named(frame: string, user: string): string?
  -- After the fids: one more in a Tattach. 9P2000 has no number of the user at the end.
  local at = if frame:byte(5) == ninep.Tattach then 16 else 12 end
  local whole, _, place, after = pcall(string.unpack, "<s2s2", frame, at)
  if not whole or not (place is string) or not (after is integer) then return nil end
  local number = frame:sub(after)
  if #number ~= 0 and #number ~= 4 then return nil end
  local body = frame:sub(5, at - 1) .. string.pack("<s2s2", user, place) .. (if number == "" then "" else NOBODY end)
  return string.pack("<I4", #body + 4) .. body
end

--- What passes the bytes of one client on.
local class Named
  user: string
  --- Bytes that came and are not passed on yet.
  mut rest: string
  --- How many bytes of the current message are still to come.
  mut left: integer
  --- Whether the limits that the client may begin with have passed ([`./internal/cosmic/ninep_parts.tl`]).
  mut begun: boolean

  --- Takes the next bytes of the client. Returns those that can go on, "" where more must come first, or nil for what is no
  --- 9P: nothing after it can go on.
  function take(self, bytes: string): string?
    local rest, at = self.rest .. bytes, 1
    local out: mut {string} = {}
    while not self.begun do
      local size = ninep_parts.size(rest:sub(at))
      if size == nil then return nil end
      if size == false then
        self.rest = rest:sub(at)
        return table.concat(out)
      end
      self.begun = size == 0
      out[#out + 1] = rest:sub(at, at + size - 1)
      at = at + size
    end
    while true do
      if self.left > 0 then
        local piece = rest:sub(at, at + self.left - 1)
        if piece == "" then break end
        out[#out + 1] = piece
        at, self.left = at + #piece, self.left - #piece
        continue
      end
      if #rest < at + 4 then break end
      local size, kind = string.unpack("<I4B", rest, at)
      if size < 7 then return nil end
      if kind ~= ninep.Tattach and kind ~= TAUTH then
        self.left = size
        continue
      end
      if size > MOST then return nil end
      if #rest < at + size - 1 then break end
      local frame = named(rest:sub(at, at + size - 1), self.user)
      if frame == nil then return nil end
      out[#out + 1] = frame
      at = at + size
    end
    self.rest = rest:sub(at)
    return table.concat(out)
  end
end

local record ninep_user
  type Named = Named
end

--- Returns what puts the name `user` in each message of one client that names a user.
function ninep_user.named(user: string): Named
  return { user = user, rest = "", left = 0, begun = false }
end

return ninep_user
