--- Worked examples for [`cosmic.proc`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other
--- test -- see doc/design.md's `examples` table.

local Fs = require("cosmic.fs")
local Highlight = require("cosmic.highlight")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

-- The account file a lookup reads here. On Darwin it consults the host's
-- directory service too, which an unsandboxed worker reaches undeclared.
Test.policy{ grants = { { path = "/etc/passwd", letters = "r" } } }

local Example = {} -- checked: literal_needs_type

--- Colour and progress lines are for a person at a terminal: when
--- standard output is a pipe or a file, write plain lines instead.
function Example.tty()
  if Proc.tty(Fs.stdout.fd) then
    print("\27[1mbold, for a terminal\27[0m")
  else
    print("plain, for a pipe or a file")
  end
end

--- Colour is for a terminal whose person has not asked for none with
--- `NO_COLOR`.
function Example.color()
  local text = '{"port": 8080}'
  print(if Proc.color(Fs.stdout.fd) then Highlight.terminal(text, "json") else text end)
end

--- A command dispatcher chooses shell status 126 or 127 from the
--- failure's errno, leaving its words for a person. Resolution of an
--- explicit path only selects its spelling: starting that path can still
--- fail.
function Example.find()
  local dir = assert(Fs.mkdtemp("cosmic-proc-example-"))
  assert(Fs.write(dir .. "/blocked", "", 0x180))
  local function status(name: string): integer
    local found, why = Proc.find(name, dir)
    if found ~= nil then
      print("selected", found)
      return 0
    end
    print(tostring(why))
    return if why.errno == sys.EACCES then 126 else 127 end
  end
  assert(status("blocked") == 126)
  assert(status("missing") == 127)
  assert(status(dir .. "/missing") == 0)
  assert(Fs.remove_tree(dir))
end

--- Resolve an explicit account with [`Proc.user`] before configuring a
--- child's numeric identity. Missing and failed lookups are different.
function Example.user()
  local user, trouble = Proc.user("nobody")
  if user ~= nil then
    print("uid", user.uid, "gid", user.gid)
  elseif trouble.message == Proc.NO_ACCOUNT then
    print("no account named nobody")
  else
    error(tostring(trouble))
  end
end

return Example -- checked: export_not_declared
