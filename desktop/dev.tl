--- Serves the desktop from this tree while a person edits it: `bin/cosmic desktop/dev.tl [PORT]`, at http://localhost:8088.
---
--- The page comes from the files as they are, and the program is that of the tool that runs this. A saved file loads the open page again
--- ([`dev.js`]). The modules of Teal that were saved are compiled, one in half a second, and put in the program's database once all of them compile. The modules that require it are not checked
--- again, and what the tab says and checks of the standard library stays as it was: `bin/cosmic test` and a start of this look at all of it.
--- C, a template, a declaration (`.d.tl`), `_redirects` and a file that was removed need a start of this too.
---
--- A box on the page takes notes, which `desktop/notes.jsonl` keeps.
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
local Stream = require("cosmic.stream")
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
  return looked(PAGE, true, function(path: string): boolean
    -- What an editor puts beside a file while it is open.
    local name = Fs.basename(path)
    return not String.starts_with(name, ".") and not String.starts_with(name, "#") and not String.ends_with(name, "~") and name ~= "4913"
  end)
end

--- The modules of the program.
local function module_files(): {string: string}
  local out: mut {string: string} = {}
  for _, root in ipairs(ROOTS) do
    for path, was in pairs(looked(root, false, function(path: string): boolean
      return String.ends_with(path, ".tl") and not String.ends_with(path, "_test.tl") and not String.ends_with(path, ".d.tl") and path:find("/static/", 1, true) == nil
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

--- A module that was compiled.
local record Made
  name: string
  path: string
  text: string
  bytecode: string
  requires: {string}
end

--- Compiles the module in `path`, whose text `texts` has, in `built`: nil and why where it is refused.
local function compiled(path: string, built: Pipeline.Built): Made?, string
  local text = assert(assert(texts[path])[2])
  local requires, unparsed = Pipeline.requires(path, text)
  if requires == nil then return nil, unparsed end
  local name = (path:gsub("%.tl$", ""):gsub("/init$", ""):gsub("/", "."))
  local made, refused = Pipeline.generate({ path = name, file = path, kind = kinds[path] or "module", source = text, source_hash = "",
    requires = {}, tests = {}, inputs = nil }, built, false, true)
  if made == nil then return nil, refused end
  return { name = name, path = path, text = text, bytecode = made.bytecode, requires = requires }, ""
end

--- Puts `all` in the program.
local function put(all: {Made})
  assert(program:transact(function()
    for _, one in ipairs(all) do
      assert(program:run("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) VALUES (?1, ?2, ?3, CAST(?4 AS BLOB), CAST(?4 AS BLOB), ?5, '', deflate(?6)) " ..
          "ON CONFLICT (path) DO UPDATE SET source_hash = excluded.source_hash, key = excluded.key, bytecode = excluded.bytecode, source = excluded.source",
        { { text = one.name }, { text = one.path }, { text = kinds[one.path] or "module" }, { text = Hash.hex_sha256(one.text) }, { blob = one.bytecode }, { text = one.text } }))
      assert(program:run("DELETE FROM imports WHERE path = ?1", { { text = one.name } }))
    end
    -- Two that are new may require each other's names, so all are there first.
    for _, one in ipairs(all) do
      for _, needed in ipairs(one.requires) do
        assert(program:run("INSERT OR IGNORE INTO imports (path, requires) SELECT ?1, path FROM modules WHERE path = ?2", { { text = one.name }, { text = needed } }))
      end
    end
    return true
  end))
end

--- Compiles the modules in `names` together, so that each sees the others as they are now, and puts them in the program where all of them compile: "", or why not.
local function taken(names: {string}): string
  for _, path in ipairs(names) do
    texts[path], kinds[path] = { path, assert(Fs.read(path)) }, kinds[path] or "module"
  end
  local entries: mut {{string}} = {}
  for _, entry in pairs(texts) do
    entries[#entries + 1] = entry
  end
  local built = Pipeline.over(entries, kinds, options)
  local all, troubles: mut {Made}, mut {string} = {}, {}
  for _, path in ipairs(names) do
    local made, why = compiled(path, built)
    if made == nil then troubles[#troubles + 1] = why else all[#all + 1] = made end
  end
  if #troubles == 0 then put(all) end
  return table.concat(troubles, "\n\n")
end

--- What an open page compares: it loads again where `page` is another, and lays its styles anew where `css` is. `trouble` is what does not compile.
local record Now
  mut page: integer
  mut css: integer
  mut trouble: string
  --- How often `trouble` changed.
  mut troubles: integer
  mut database: string
end

--- Numbers of an earlier start of this are never those of this one.
local began = Clock.now_ns() // 1000000
local now: Now = { page = began, css = began, trouble = "", troubles = 0, database = assert(Fs.read(file)) }
local page_was, modules_were = page_files(), module_files()
--- The modules that were saved and are not in the program yet, since one of them does not compile.
local pending: mut {string: boolean} = {}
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
  for _, path in ipairs(touched) do
    pending[path] = true
  end
  local names, gone: mut {string}, mut {string} = {}, {}
  for path in pairs(pending) do
    if modules_are[path] ~= nil then names[#names + 1] = path else gone[#gone + 1] = path end
  end
  for _, path in ipairs(gone) do
    pending[path], texts[path] = nil, nil
  end
  if #touched + #gone > 0 then
    table.sort(names)
    local start = Clock.monotonic_ns()
    -- What the compiler raises is shown as what it refuses is.
    local ran, said = pcall(taken, names)
    local trouble = if ran then said else tostring(said) end
    if trouble == "" then
      pending = {}
      now.database = assert(Fs.read(file))
      again = true
    end
    if trouble ~= now.trouble then now.trouble, now.troubles = trouble, now.troubles + 1 end
    print(table.concat(names, ", ") .. ": " .. (if trouble == "" then "in the program" else "refused\n" .. trouble end) ..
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
    local known = ("page=%d&css=%d&troubles=%d"):format(now.page, now.css, now.troubles)
    if known ~= query or Clock.monotonic_ns() - since > HELD_NS then break end
    assert(Clock.sleep(EVERY_NS))
  end
  return { status = 200, headers = { ["Content-Type"] = "application/json", ["Cache-Control"] = "no-store" },
    body = assert(Json.encode({ page = tostring(now.page), css = tostring(now.css), trouble = now.trouble, troubles = now.troubles })) }
end

--- Keeps the note that the box on the page sent ([`dev.js`]): a line of JSON in `desktop/notes.jsonl`.
local function noted(request: Server.Request): Server.Reply
  if request.headers["content-type"] ~= "application/json" then
    return { status = 415, body = "a note is JSON\n" }
  end
  local body, cut = Stream.read_all(request.body)
  if body == nil then return { status = 400, body = tostring(cut) .. "\n" } end
  local note, why = Json.decode_object(body)
  if note == nil then return { status = 400, body = tostring(why) .. "\n" } end
  local kept, unkept = Fs.append("desktop/notes.jsonl", assert(Json.encode(note)) .. "\n")
  if kept == nil then return { status = 500, body = tostring(unkept) .. "\n" } end
  return { status = 204 }
end

local port = math.tointeger(tonumber(arg[1] or "8088"))
if port == nil then error("dev.tl [PORT]", 0) end
assert(Server.serve({
  listeners = { Net.tcp("127.0.0.1", port) },
  -- A page that waits for a change holds no stop up.
  grace_ns = 0,
  handle = function(request: Server.Request): Server.Reply
    if request.path == "/dev/changes" then return changes(request.query) end
    if request.path == "/dev/notes" and request.method == "POST" then return noted(request) end
    -- What was saved while no page was open.
    look()
    return answer(request)
  end,
  on_ready = function()
    print("the desktop is at http://localhost:" .. tostring(port) .. "/, from " .. assert(Fs.absolute(".")) .. " (Ctrl-C stops it)")
  end,
  on_error = print,
}))
