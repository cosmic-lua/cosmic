--- `cosmic desktop`: the page it serves, and the modules of the tab's own node, are in this program, so it needs `tool`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, grants = { { path = "o/bin", letters = "rx" }, { path = "core/wasm/host.mjs", letters = "r" }, { path = "desktop/apps/files.tl", letters = "r" } } }

--- `cosmic desktop` at a port that was free a moment ago, and where it is once it says that it is there.
local function served(): Child.Handle, string
  for _ = 1, 5 do
    local probe = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local at = "127.0.0.1:" .. tostring(assert(probe.address.port))
    assert(probe:close())
    local program = Test.cosmic({ "desktop", "--listen", at }, { timeout_ns = Child.FOREVER, stdout = "null", stderr = "stream" })
    local child = assert(Child.start(program.argv, program.options))
    local said = ""
    while said:find("\n", 1, true) == nil do
      local part = child.stderr_stream!:read(4096)
      if part == nil or part == false or part == "" then break end
      said = said .. part
    end
    if said:find("the desktop is at " .. at:gsub("^[%d.]+", "http://localhost") .. "/", 1, true) ~= nil then
      return child, "http://" .. at
    end
    assert(child:close())
    if said:find("no core for a browser", 1, true) ~= nil then
      Test.skip("this cosmic was booted without its core for wasm")
    end
    assert(said:find("in use", 1, true) ~= nil, said)
  end
  error("no port stayed free")
end

local function test_the_page_is_in_the_program()
  local child <close>, at = served()
  local function get(path: string): Http.Reply
    return assert(Http.get(at .. path, { headers = { Host = "localhost" }, timeout_ns = Clock.seconds(30) }))
  end
  -- A page at an address of numbers can have no passkey, so a browser is sent to the name.
  local sent = assert(Http.get(at .. "/your/database?plain", { follow = false, timeout_ns = Clock.seconds(30) }))
  assert(sent.status == 307 and sent.headers["location"] == at:gsub("127.0.0.1", "localhost", 1) .. "/your/database?plain")
  local page = get("/")
  assert(page.status == 200 and page.headers["content-type"]!:find("text/html", 1, true) ~= nil and page.body:find("app.js", 1, true) ~= nil)
  for _, path in ipairs({ "/your", "/your/", "/your/database", "/your/time-machine", "/your-database", "/invite", "/try/cosmic.csv.decode" }) do
    assert(get(path).body == page.body, path)
  end
  local script = get("/app.js")
  assert(script.status == 200 and script.headers["content-type"]!:find("javascript", 1, true) ~= nil)
  assert(get("/fonts/IBMPlexMono-Regular.woff2").status == 200)
  assert(get("/host.mjs").body == assert(Fs.read("core/wasm/host.mjs")), "the page has the host of core/wasm, by a link")
  assert(get("/apps/files.tl").body == assert(Fs.read("desktop/apps/files.tl")), "and the apps of its own")
  -- The page of an agent runs its scripts in a frame that the browser connects to nothing, and in no other.
  local held, plain = get("/frame.html?held"), get("/frame.html")
  assert(held.headers["connection-allowlist"] == "(response-origin)" and held.body:find('<meta name="held">', 1, true) ~= nil)
  assert(plain.headers["connection-allowlist"] == nil and plain.body:find('<meta name="held">', 1, true) == nil)
  assert(get("/core.wasm").body:sub(1, 4) == "\0asm")
  -- This cosmic carries nobody's desktop, and gives the page what one that does is made of.
  assert(page.body:find("data-carries", 1, true) == nil)
  assert(get("/launcher.bin").body:sub(1, 9) == "#!/bin/sh")
  for _, path in ipairs({ "/state.sealed", "/cosmic/99999.wasm", "/fonts/none.woff2", "/../cosmic.db", "/yours", "/elsewhere" }) do
    assert(get(path).status == 404, path)
  end
  -- What cosmic says of itself, to read without the desktop.
  local module, code, lost = get("/docs/cosmic.csv"), get("/errors/nil_not_allowed.md"), get("/docs/Csv.decode")
  assert(module.status == 200 and module.body:find('<h2 id="Csv.decode">', 1, true) ~= nil)
  assert(code.status == 200 and code.headers["content-type"]!:find("text/markdown", 1, true) ~= nil)
  assert(lost.status == 404 and lost.body == get("/docs").body, "a name with no page has the list, whose script looks for it")
  assert(get("/try/cosmic.csv.decode.txt").body:find("Csv.decode", 1, true) ~= nil and get("/try/none.txt").status == 404)
  assert(get("/pages.js").status == 200 and get("/names.json").body:find('"Csv.decode"', 1, true) ~= nil)
  local size = get("/cosmic/index.json").body:match('"size":(%d+)')
  assert(size ~= nil and math.tointeger(tonumber(size))! > 1000000)
  local part = get("/cosmic/0.wasm").body
  assert(#part == 64 * 4096 and part:sub(1, 15) == "SQLite format 3")
  assert(child:stop(sys.SIGTERM))
  assert(assert(child:wait(Clock.seconds(20))).code == 0)
end
