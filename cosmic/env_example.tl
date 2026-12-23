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
  assert(Env.set("EXAMPLE_PORT", ""))
  local empty = Env.get("EXAMPLE_PORT") or "8080"
  print(port, chosen, #empty) -- 8080  9090  0
  assert(port == "8080" and chosen == "9090" and empty == "")
end

--- A variable set, then unset with nil. A name that no variable can have
--- fails.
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
  local ran, _ = pcall(function()
    assert(Env.with("EXAMPLE_NAME", "ada", function() error("a bug") end))
  end)
  assert(not ran and greeting() == "hello, stranger")
end

--- The environment to start a child with, as [`Child.Options.env`]: a copy of
--- this process's, less a secret and with a setting of the child's own.
--- Changing the copy does not change the process.
function Example.all()
  assert(Env.set("EXAMPLE_TOKEN", "s3cret"))
  local env = Env.all()
  assert(env["EXAMPLE_TOKEN"] == "s3cret")
  env["EXAMPLE_TOKEN"] = nil
  env["EXAMPLE_COLOR"] = "never"
  print(env["EXAMPLE_TOKEN"], env["EXAMPLE_COLOR"], Env.get("EXAMPLE_COLOR")) -- nil  never  nil
  assert(env["EXAMPLE_TOKEN"] == nil and env["EXAMPLE_COLOR"] == "never")
  assert(Env.get("EXAMPLE_TOKEN") == "s3cret" and Env.get("EXAMPLE_COLOR") == nil)
end

--- What a program does first with a secret it was started with: `hide` moves
--- it out of the memory where another process of the user can read it, and
--- [`Env.get`] still finds it. It is false for a variable that is not set.
--- (The example sets its own, which was never in that memory.)
function Example.hide()
  assert(Env.set("EXAMPLE_TOKEN", "s3cret"))
  assert(Env.hide("EXAMPLE_TOKEN"))
  assert(Env.get("EXAMPLE_TOKEN") == "s3cret")
  assert(Env.set("EXAMPLE_TOKEN", nil))
  print(Env.hide("EXAMPLE_TOKEN")) -- false: not set
  assert(not Env.hide("EXAMPLE_TOKEN"))
end

return Example
