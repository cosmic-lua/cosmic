--- Serves the desktop from this tree while a person edits it: `bin/cosmic desktop/dev.tl [PORT]`, at http://localhost:8088.
---
--- The page comes from the files as they are, and the program is that of the tool that runs this. A saved file loads the open page again
--- ([`dev.js`]). A module of Teal is compiled by itself and put in the program's database, which takes a second where a build of the tool takes
--- some more: the modules that require it are not checked again, and the docs stay as they were. `bin/cosmic test` and a start of this look at all of it.
--- C, a template, and a file that was removed need a start of this too.
---
--- [`dev.js`]: dev.js

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local DesktopSite = require("cmd.cosmic.desktop_site")
local Embed = require("internal.build.embed")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Mime = require("cosmic.mime")
local Net = require("cosmic.net")
local ParseDerive = require("internal.build.parse_derive")
local Pipeline = require("internal.build.pipeline")
local Server = require("cosmic.http.server")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local paths = require("internal.build.paths")

local PAGE <const> = "cmd/cosmic/static/desktop"
--- Where the modules of the program lie.
local ROOTS <const>: {string} = { "cmd", "cosmic", "internal", "lang" }
--- How often the files are looked at, and how long a page's question waits for a change.
local EVERY_NS <const>, HELD_NS <const> = Clock.ms(200), Clock.seconds(20)

--- What each file under `root` was when it was looked at.
local function looked(root: string, follow: boolean, wanted: function(string): boolean): {string: string}
  local out: mut {string: string} = {}
  for _, name in ipairs(assert(Fs.walk(root, { follow = follow }))) do
    local path = root .. "/" .. name
    if wanted(path) then
      local found = Fs.stat(path)
      if found ~= nil then
        out[path] = ("%d:%d.%09d"):format(found.size, found.mtime, found.mtime_ns)
      end
    end
  end
  return out
end

--- The files of the page.
local function page_files(): {string: string}
  return looked(PAGE, true, function(_: string): boolean return true end)
end

--- The modules of the program.
local function module_files(): {string: string}
  local out: mut {string: string} = {}
  for _, root in ipairs(ROOTS) do
    for path, was in pairs(looked(root, false, function(path: string): boolean
      return String.ends_with(path, ".tl") and not String.ends_with(path, "_test.tl") and path:find("/static/", 1, true) == nil
    end)) do
      out[path] = was
    end
  end
  return out
end

--- The files that are new or another in `now`.
local function moved(before: {string: string}, now: {string: string}): {string}
  local out: mut {string} = {}
  for path, is in pairs(now) do
    if before[path] ~= is then out[#out + 1] = path end
  end
  table.sort(out)
  return out
end

--- The tree as the build of this tool staged it.
local function staged(): ParseDerive.Staged
  local file = paths.resolve(".").directory .. "/build.db"
  local db <close> = assert(Sqlite.open(file, { create = false }))
  local found, why = ParseDerive.entries(db, true)
  return (assert(found, why))
end

local folder = assert(Fs.mkdtemp("cosmic-desktop-dev-"))
local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(folder) end)
local file = folder .. "/cosmic.db"
assert(Fs.write(file, assert(Store.own_database())))
local program <close> = assert(Sqlite.open(file, { create = false, writable = true }))
local core, coreless = Embed.arch_core("wasi-wasm32")
if core == nil then
  error("this cosmic has no core for a browser (" .. coreless .. "): run bin/zig build boot -Dboot-cores=all", 0)
end
local options, unread = Pipeline.options(".", true)
if options == nil then error(unread, 0) end
local tree = staged()
--- What the build knows of each file of the tree, and what kind each is.
local texts, kinds: mut {string: {string}}, mut {string: string} = {}, {}
for _, entry in ipairs(tree.entries) do
  texts[assert(entry[1])] = entry
end
for path, kind in pairs(tree.kinds) do
  kinds[path] = kind
end

--- Compiles the module in `path` and puts it in the program: "", or why not.
local function put(path: string): string
  local text, why = Fs.read(path)
  if text == nil then return tostring(why) end
  texts[path], kinds[path] = { path, text }, kinds[path] or "module"
  local entries: mut {{string}} = {}
  for _, entry in pairs(texts) do
    entries[#entries + 1] = entry
  end
  local requires, unparsed = Pipeline.requires(path, text)
  if requires == nil then return unparsed end
  local built = Pipeline.over(entries, kinds, options)
  local name = (path:gsub("%.tl$", ""):gsub("/init$", ""):gsub("/", "."))
  local hash = Hash.hex_sha256(text)
  local made, refused = Pipeline.generate({ path = name, file = path, kind = kinds[path] or "module", source = text, source_hash = hash,
    requires = {}, tests = {}, inputs = nil }, built, false, true)
  if made == nil then return refused end
  local done, undone = program:transact(function()
    assert(program:run("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) VALUES (?1, ?2, ?3, CAST(?4 AS BLOB), CAST(?4 AS BLOB), ?5, '', deflate(?6)) " ..
        "ON CONFLICT (path) DO UPDATE SET source_hash = excluded.source_hash, key = excluded.key, bytecode = excluded.bytecode, source = excluded.source",
      { { text = name }, { text = path }, { text = kinds[path] or "module" }, { text = hash }, { blob = made.bytecode }, { text = text } }))
    assert(program:run("DELETE FROM imports WHERE path = ?1", { { text = name } }))
    for _, needed in ipairs(requires) do
      assert(program:run("INSERT OR IGNORE INTO imports (path, requires) SELECT ?1, path FROM modules WHERE path = ?2", { { text = name }, { text = needed } }))
    end
    return true
  end)
  return if done == nil then tostring(undone) else "" end
end

--- What an open page compares: it loads again where `page` is another, and lays its styles anew where `css` is. `trouble` is what does not compile.
local record Now
  mut page: integer
  mut css: integer
  mut trouble: string
  mut database: string
end

--- Numbers of an earlier start of this are never those of this one.
local began = Clock.now_ns() // 1000000
local now: Now = { page = began, css = began, trouble = "", database = assert(Fs.read(file)) }
local page_was, modules_were = page_files(), module_files()
--- The files that do not compile.
local broken: mut {string} = {}
local last = Clock.monotonic_ns()

--- Takes what was saved since the last look.
local function look()
  if Clock.monotonic_ns() - last < EVERY_NS then return end
  local page_is, modules_are = page_files(), module_files()
  local changed, touched = moved(page_was, page_is), moved(modules_were, modules_are)
  page_was, modules_were = page_is, modules_are
  local again = false
  for _, path in ipairs(changed) do
    if String.ends_with(path, ".css") then now.css = now.css + 1 else again = true end
  end
  if #touched > 0 then
    local start = Clock.monotonic_ns()
    -- One that did not compile may do so now that another changed.
    local todo: mut {string: boolean} = {}
    for _, path in ipairs(touched) do
      todo[path] = true
    end
    for _, path in ipairs(broken) do
      todo[path] = true
    end
    local names: mut {string} = {}
    for path in pairs(todo) do
      names[#names + 1] = path
    end
    table.sort(names)
    local troubles: mut {string} = {}
    broken = {}
    for _, path in ipairs(names) do
      local why = put(path)
      if why ~= "" then broken[#broken + 1], troubles[#troubles + 1] = path, why end
    end
    now.trouble = table.concat(troubles, "\n\n")
    if #troubles == 0 then
      now.database = assert(Fs.read(file))
      again = true
    end
    print(table.concat(names, ", ") .. ": " .. (if #troubles == 0 then "in the program" else "refused\n" .. now.trouble end) ..
        " (" .. tostring((Clock.monotonic_ns() - start) // 1000000) .. " ms)")
  end
  if again then now.page = now.page + 1 end
  last = Clock.monotonic_ns()
end

local source: DesktopSite.Source = {
  core = core.bytes,
  database = function(): (string) | (nil, Failure) return now.database end,
  file = function(path: string): (DesktopSite.File) | (nil, Failure)
    local data, why = Fs.read(if path == "dev.js" then "desktop/dev.js" else PAGE .. "/" .. path end)
    if data == nil then return nil, why end
    if path == "index.html" then
      local script = ('<script type="module" src="/dev.js?page=%d&amp;css=%d"></script>\n'):format(now.page, now.css)
      data = data:gsub("<main ", script .. "%0", 1)
    end
    return { type = Mime.of(path), data = data }
  end,
}
local answer = DesktopSite.answering(source, print)

--- Answers `/dev/changes` once something is another than the page knows, or after a while.
local function changes(query: string): Server.Reply
  local since = Clock.monotonic_ns()
  while true do
    look()
    local known = ("page=%d&css=%d&trouble=%d"):format(now.page, now.css, #now.trouble)
    if known ~= query or Clock.monotonic_ns() - since > HELD_NS then break end
    assert(Clock.sleep(EVERY_NS))
  end
  return { status = 200, headers = { ["Content-Type"] = "application/json", ["Cache-Control"] = "no-store" },
    body = assert(Json.encode({ page = tostring(now.page), css = tostring(now.css), trouble = now.trouble })) }
end

local port = math.tointeger(tonumber(arg[1] or "8088"))
if port == nil then error("dev.tl [PORT]", 0) end
assert(Server.serve({
  listeners = { Net.tcp("127.0.0.1", port) },
  handle = function(request: Server.Request): Server.Reply
    if request.path == "/dev/changes" then return changes(request.query) end
    -- What was saved while no page was open.
    look()
    return answer(request)
  end,
  on_ready = function()
    print("the desktop is at http://localhost:" .. tostring(port) .. "/, from " .. assert(Fs.absolute(".")) .. " (Ctrl-C stops it)")
  end,
  on_error = print,
}))
