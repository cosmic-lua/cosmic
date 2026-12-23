--- Worked examples for [`cosmic.env`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Env = require("cosmic.env")

local record Example
end

--- A setting read from the environment, its default at the call: a variable
--- that is not set is nil, and one set to "" is not.
function Example.get()
  assert(Env.set("EXAMPLE_PORT", nil))
  local port = Env.get("EXAMPLE_PORT") or "8080"
  assert(Env.set("EXAMPLE_PORT", "9090"))
  local chosen = Env.get("EXAMPLE_PORT") or "8080"
  print(port, chosen) -- 8080  9090
  assert(port == "8080" and chosen == "9090")
end

--- A variable set, then unset with nil. A name no variable can have fails,
--- and changes nothing.
function Example.set()
  assert(Env.set("EXAMPLE_MODE", "fast"))
  assert(Env.get("EXAMPLE_MODE") == "fast")
  assert(Env.set("EXAMPLE_MODE", nil))
  assert(Env.get("EXAMPLE_MODE") == nil)
  local ok, why = Env.set("EXAMPLE=MODE", "fast")
  print(ok, why)
  assert(ok == nil)
end

--- A variable set for one call, and put back after it, though the call
--- raises: how a test runs code that reads its environment.
function Example.with()
  local function greeting(): string
    return "hello, " .. (Env.get("EXAMPLE_NAME") or "stranger")
  end
  assert(Env.set("EXAMPLE_NAME", nil))
  local said = ""
  assert(Env.with("EXAMPLE_NAME", "ada", function() said = greeting() end))
  print(said, greeting()) -- hello, ada  hello, stranger
  assert(said == "hello, ada" and greeting() == "hello, stranger")
end

--- The environment to start a child with: a copy of this process's, less a
--- secret and with a setting of the child's own. Changing the copy does not
--- change the process.
function Example.all()
  assert(Env.set("EXAMPLE_TOKEN", "s3cret"))
  local env = Env.all()
  env["EXAMPLE_TOKEN"] = nil
  env["EXAMPLE_COLOR"] = "never"
  print(env["EXAMPLE_COLOR"], Env.get("EXAMPLE_COLOR"), Env.get("EXAMPLE_TOKEN")) -- never  nil  s3cret
  assert(Env.get("EXAMPLE_TOKEN") == "s3cret" and Env.get("EXAMPLE_COLOR") == nil)
end

--- A secret handed over in the environment, moved out of the memory where
--- other processes of the user can read it. This process still reads it.
function Example.hide()
  assert(Env.set("EXAMPLE_TOKEN", "s3cret"))
  assert(Env.hide("EXAMPLE_TOKEN"))
  assert(Env.get("EXAMPLE_TOKEN") == "s3cret")
  assert(Env.set("EXAMPLE_TOKEN", nil))
  print(Env.hide("EXAMPLE_TOKEN")) -- false: not set
  assert(not Env.hide("EXAMPLE_TOKEN"))
end

return Example
