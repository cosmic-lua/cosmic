--- Lays out the site of the desktop, from the root of the tree, once programs.sh made the programs:
---
--- - `bin/cosmic desktop/site.tl lay DIR [PAGE]` makes in DIR the files that go up, from the page (or the one in the folder PAGE), with Cloudflare's rules for
---   them, and prints the version;
--- - `bin/cosmic desktop/site.tl keep DIR SITE` adds the version that the page at SITE has now, for who has it open;
--- - `bin/cosmic desktop/site.tl digest` says what the programs are, so that the site takes those that were tested.
---
--- Everything but the pages lies in a folder named by what it holds, its version, so that a cache never mixes two. `files.json` there lists every
--- file of it with its size. A folder that is there already stays, and what was laid out before may be in DIR.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")

--- Where programs.sh puts what it makes, from the root of the tree.
local OUT <const> = "desktop/out"
--- The most bytes that Cloudflare takes in a file.
local FILE_MOST <const> = 25 * 1024 * 1024
--- What browsers ask for at the root alone, and what they never ask a version for.
local AT_ROOT <const>: {string: boolean} = {
  ["app.webmanifest"] = true, ["icon-192.png"] = true, ["icon-512.png"] = true, ["icon-mask.png"] = true, ["sw.js"] = true,
}
local APART <const>: {string: boolean} = { ["_redirects"] = true, ["index.html"] = true, ["sw-off.js"] = true }
--- `no-transform`: Cloudflare writes nothing of its own into a page. A version's files never change, and it may pack them.
local HEADERS <const> = [[
/*
  X-Content-Type-Options: nosniff
  Content-Security-Policy: frame-ancestors 'self'
https://cosmic-desktop.cosmic-as.workers.dev/*
  X-Robots-Tag: noindex
]]
local PAGES <const>: {string} = { "/", "/index.html", "/invite", "/invite.html", "/your", "/your/*", "/your-*", "/try/*", "/docs*", "/errors*", "/guides*", "/help*" }

--- The files under `root`, each with the hash of what it holds: one text for the same files.
local function held(root: string, names: {string}): string
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    out[#out + 1] = Hash.hex_sha256(assert(Fs.read(root .. "/" .. name))) .. "  " .. name
  end
  return table.concat(out, "\n")
end

local function put(path: string, data: string)
  assert(Fs.mkdirs(Fs.dirname(path)))
  assert(Fs.write(path, data))
end

--- Makes in `dir` the folder of the version that the page `page` is, unless it is there: its name.
local function version_in(dir: string, page: string): string
  local ours = assert(Fs.walk(page, { follow = true, skip = function(_: string, name: string): boolean
    return String.starts_with(name, ".")
  end }))
  local made = assert(Fs.walk(OUT))
  -- The names count too, since the parts of a program are told apart by theirs.
  local version = Hash.hex_sha256(held(page, ours) .. "\n" .. held(OUT, made)):sub(1, 10)
  local to = dir .. "/" .. version
  if assert(Fs.status(to)).exists then return version end
  -- Whole, or not there: a run that is cut off leaves nothing that the next one takes for a version.
  local making = dir .. ".making"
  assert(Fs.remove_tree(making))
  local sizes: mut {string: integer} = {}
  local function take(root: string, name: string)
    local data = assert(Fs.read(root .. "/" .. name))
    assert(#data <= FILE_MOST, name .. " is too large for Cloudflare")
    put(making .. "/" .. name, data)
    -- The service worker does not keep launcher.bin, which `cosmic desktop download` alone asks for.
    if name ~= "launcher.bin" then sizes[name] = #data end
  end
  for _, name in ipairs(ours) do
    if AT_ROOT[name] == nil and APART[name] == nil then take(page, name) end
  end
  for _, name in ipairs(made) do
    if not String.starts_with(name, "pages/") then take(OUT, name) end
  end
  put(making .. "/files.json", assert(Json.encode(sizes)))
  assert(Fs.rename(making, to))
  return version
end

--- Writes Cloudflare's rules for the headers of the site in `dir`, with each version that is there.
local function write_headers(dir: string)
  local out: mut {string} = { HEADERS }
  for _, page in ipairs(PAGES) do
    out[#out + 1] = page .. "\n  Cache-Control: public, max-age=0, must-revalidate, no-transform\n"
  end
  for _, name in ipairs((assert(Fs.list(dir)))) do
    if name:find("^" .. ("%x"):rep(10) .. "$") ~= nil then
      out[#out + 1] = "/" .. name .. "/*\n  Cache-Control: public, max-age=31536000, immutable\n"
      -- In place of the line above, not joined to it. sw.js keeps no version whose files have another size than files.json says.
      out[#out + 1] = "/" .. name .. "/frame.html\n  ! Cache-Control\n  Cache-Control: public, max-age=31536000, immutable, no-transform\n"
    end
  end
  assert(Fs.write(dir .. "/_headers", table.concat(out)))
end

--- Lays out in `dir` the site of the page in `page`: its version.
local function lay(dir: string, page: string): string
  assert(Fs.mkdirs(dir))
  local version = version_in(dir, page)
  --- `html` with the files of the version where it names them at the root.
  local function placed(html: string): string
    return (html:gsub('="/([%w.]+)"', function(name: string): string
      return if name:find("^%w+%.css$") ~= nil or name:find("^%w+%.js$") ~= nil then '="/' .. version .. "/" .. name .. '"' else '="/' .. name .. '"' end
    end))
  end
  for name in pairs(AT_ROOT) do
    put(dir .. "/" .. name, assert(Fs.read(page .. "/" .. name)))
  end
  local index = placed(assert(Fs.read(page .. "/index.html")))
  put(dir .. "/index.html", index)
  -- What the host answers any other address with: the page itself, which knows what to say to it (`spoken` in app.js).
  put(dir .. "/404.html", index)
  for _, name in ipairs((assert(Fs.walk(OUT .. "/pages")))) do
    local data = assert(Fs.read(OUT .. "/pages/" .. name))
    put(dir .. "/" .. name, if String.ends_with(name, ".html") then placed(data) else data end)
  end
  -- The addresses that have a preview of their own have a page of their own.
  local drawn = assert(Child.run({ assert(Proc.find("node")), "desktop/cards.mjs", dir, dir .. "/index.html" }, { stdout = "inherit", stderr = "inherit", timeout_ns = Clock.seconds(300) }))
  assert(drawn.code == 0, "the previews were not drawn")
  local rules: mut {string} = {}
  local own = { "invite" }
  for _, name in ipairs((assert(Fs.list(dir .. "/your")))) do
    own[#own + 1] = "your/" .. name:gsub("%.html$", "")
  end
  for _, name in ipairs(own) do
    rules[#rules + 1] = "/" .. name .. " /" .. name .. ".html 200\n"
  end
  -- The first that fits counts, and Cloudflare takes no second rule of one address.
  put(dir .. "/_redirects", table.concat(rules) .. assert(Fs.read(page .. "/_redirects")):gsub("\n/invite [^\n]*", "", 1))
  write_headers(dir)
  return version
end

--- Adds to `dir` the version that the site at `site` has now, for who has it open: its name.
local function keep(dir: string, site: string): string
  local function got(name: string): string
    local reply = assert(Http.get(site .. name, { timeout_ns = Clock.seconds(60) }))
    assert(reply.status == 200, name .. ": " .. tostring(reply.status))
    return reply.body
  end
  local version = assert(got(""):match('src="/(%x%x%x%x%x%x%x%x%x%x)/app%.js"'), "the page at " .. site .. " names no version")
  local to, making = dir .. "/" .. version, dir .. ".before"
  if assert(Fs.status(to)).exists then return version end
  assert(Fs.remove_tree(making))
  local list = got(version .. "/files.json")
  -- What files.json does not list.
  put(making .. "/files.json", list)
  put(making .. "/launcher.bin", got(version .. "/launcher.bin"))
  local sizes = assert(Shape.decode_into(list, Shape.map(Shape.integer)))
  local left: mut {string} = {}
  for name in pairs(sizes) do
    left[#left + 1] = name
  end
  Poll.within(function()
    local tasks: mut {Poll.Task} = {}
    for _ = 1, 8 do
      tasks[#tasks + 1] = Poll.spawn(function()
        for name in function(): string? return table.remove(left) end do
          local data = got(version .. "/" .. name)
          assert(#data == sizes[name], name .. " did not come whole")
          assert(Fs.within(making .. "/" .. name, making) and name:find("..", 1, true) == nil, name .. " is out of the folder")
          put(making .. "/" .. name, data)
        end
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
  end)
  assert(Fs.rename(making, to))
  write_headers(dir)
  return version
end

--- What the programs are: of the whole folder, and of what does not differ from one build to the next. The order in which the parts of the
--- database lie may.
local function digest(): string
  local all = assert(Fs.walk(OUT))
  local same: mut {string} = {}
  for _, name in ipairs(all) do
    if not String.starts_with(name, "cosmic/") then same[#same + 1] = name end
  end
  local database = assert(Json.string_of(assert(Json.decode_object(assert(Fs.read(OUT .. "/cosmic/index.json"))))["sha256"]))
  return "program=" .. Hash.hex_sha256(held(OUT, same) .. "\n" .. database) .. "\nwhole=" .. Hash.hex_sha256(held(OUT, all))
end

local what, dir, from = arg[1], arg[2], arg[3]
if what == "lay" and dir ~= nil then
  print(lay(dir, from or "cmd/cosmic/static/desktop"))
elseif what == "keep" and dir ~= nil and from ~= nil then
  print(keep(dir, from))
elseif what == "digest" then
  print(digest())
else
  error("site.tl lay DIR [PAGE] | keep DIR SITE | digest", 0)
end
