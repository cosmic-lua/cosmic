--- The user names that a program puts in the 9P that it passes on.

local ninep = require("internal.cosmic.ninep")
local ninep_parts = require("internal.cosmic.ninep_parts")
local ninep_user = require("internal.cosmic.ninep_user")

--- Returns what goes on of `text`, which comes in pieces of `size` bytes; nil if it is refused.
local function passed(text: string, size: integer): string?
  local named = ninep_user.named("page-1")
  local out = ""
  for at = 1, #text, size do
    local more = named:take(text:sub(at, at + size - 1))
    if more == nil then return nil end
    out = out .. more
  end
  return out
end

local function test_each_message_that_names_a_user_has_the_name_of_the_host()
  local version = ninep.encode(ninep.Tversion, ninep.NOTAG, { ninep.MSIZE, ninep.VERSION })
  -- A write that holds the bytes of an attach is only passed on.
  local write = ninep.encode(ninep.Twrite, 3, { 1, 0, ninep.encode(ninep.Tattach, 2, { 1, 2, "root", "", 0 }) })
  local function attach(user: string, number: integer): string
    return ninep.encode(ninep.Tattach, 2, { 1, ninep.NOFID, user, "/notes", number })
  end
  -- A Tauth, and the Tattach of 9P2000, which has no number of the user.
  local function auth(user: string, number: string): string
    local body = string.pack("<BI2I4s2s2", 102, 4, 9, user, "") .. number
    return string.pack("<I4", #body + 4) .. body
  end
  local function old(user: string): string
    local body = string.pack("<BI2I4I4s2s2", ninep.Tattach, 5, 1, 2, user, "x")
    return string.pack("<I4", #body + 4) .. body
  end
  local said = version .. attach("root", 0) .. write .. auth("root", "\0\0\0\0") .. old("root") .. attach("", 1000) .. write
  local wanted = version .. attach("page-1", 0xffffffff) .. write .. auth("page-1", "\xff\xff\xff\xff") .. old("page-1") .. attach("page-1", 0xffffffff) .. write
  for _, size in ipairs({ 1, 6, 50, #said }) do
    assert(passed(said, size) == wanted, tostring(size))
  end
end

--- A client can begin with a limit of what it has, and names its user after that.
local function test_a_limit_goes_on_and_hides_no_user()
  local function attach(user: string, number: integer): string
    return ninep.encode(ninep.Tattach, 2, { 1, ninep.NOFID, user, "", number })
  end
  local limits = ninep_parts.limit({ "/notes" }) .. ninep_parts.limit({ "/notes/a", "/notes/b" })
  for _, size in ipairs({ 1, 9, 1000 }) do
    assert(passed(limits .. attach("root", 0), size) == limits .. attach("page-1", 0xffffffff), tostring(size))
  end
end

local function test_what_is_no_9p_is_refused()
  for _, text in ipairs({
      -- A size that is too small, an attach that is too long, and one whose name ends after it.
      "\3\0\0\0\0\0\0", "\0\0\0\1" .. string.char(ninep.Tattach),
      "\24\0\0\0" .. string.char(ninep.Tattach) .. "\1\0" .. ("\0"):rep(8) .. "\255\255" .. ("\0"):rep(7),
  }) do
    assert(passed(text, 100) == nil, text)
  end
end
