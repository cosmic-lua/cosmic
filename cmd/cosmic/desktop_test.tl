local Codec = require("cosmic.codec")
local Desktop = require("cmd.cosmic.desktop")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local Embed = require("internal.build.embed")

local record Got
  status: integer
  type: string
  body: string
end

--- What the desktop says for each of `paths`, and the lines it said.
local function asked(paths: {string}): {string: Got}, string
  local got: mut {string: Got} = {}
  local said: mut {string} = {}
  local code = Desktop.serve({ address = Net.tcp("127.0.0.1", 0), shown = "here" }, function(line: string)
    said[#said + 1] = line
  end,
    function(address: Net.Address, server: Net.Server)
      for _, path in ipairs(paths) do
        local reply = assert(Http.get(("http://127.0.0.1:%d%s"):format(address.port!, path), { timeout_ns = 30000000000 }))
        got[path] = { status = reply.status, type = tostring(reply.headers["content-type"]), body = reply.body }
      end
      server:stop()
    end)
  assert(code == 0, table.concat(said, "\n"))
  return got, table.concat(said, "\n")
end

local function test_the_page_and_its_programs()
  -- A tool booted for its own system alone has no core for a page.
  local core, _ = Embed.arch_core("wasi-wasm32")
  if core == nil then Test.skip("this tool carries no core for wasm") end
  local got, said = asked({ "/", "/fonts/IBMPlexMono-Regular.woff2", "/your-database", "/app.js", "/fonts/none.woff2", "/core.wasm", "/tabos/index.json", "/tabos/0.wasm",
    "/tabos/9999.wasm", "/cosmic/0.wasm", "/../cosmic.db" })
  assert(said:find("the desktop is at http://here/", 1, true) ~= nil, said)
  assert(got["/"]!.status == 200 and got["/"]!.type:find("text/html", 1, true) ~= nil and got["/your-database"]!.body == got["/"]!.body)
  assert(got["/app.js"]!.status == 200 and got["/app.js"]!.type:find("javascript", 1, true) ~= nil)
  assert(got["/fonts/IBMPlexMono-Regular.woff2"]!.status == 200)
  assert(got["/fonts/none.woff2"]!.status == 404 and got["/tabos/9999.wasm"]!.status == 404)
  assert(got["/core.wasm"]!.body == core!.bytes)
  local size = got["/tabos/index.json"]!.body:match('"size":(%d+)')
  assert(size ~= nil and math.tointeger(tonumber(size))! > 1000000, got["/tabos/index.json"]!.body)
  for _, name in ipairs({ "/tabos/0.wasm", "/cosmic/0.wasm" }) do
    assert(#got[name]!.body == 64 * 4096 and got[name]!.body:sub(1, 15) == "SQLite format 3", Codec.hex(got[name]!.body:sub(1, 16)))
  end
end
