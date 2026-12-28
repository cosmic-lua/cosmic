--- Worked examples for [`cosmic.web.assets`], shown by `cosmic docs` under the symbol each one demonstrates and run
--- by `cosmic test` like any other test. See doc/design.md's `examples` table.

local Assets = require("cosmic.web.assets")
local Fs = require("cosmic.fs")

local record Example
end

--- A program built from a project with a `static/` directory carries its files. A program built without one, as in
--- this example, holds no files, and a lookup returns a miss with a reason instead of raising.
function Example.embedded()
  local source = Assets.embedded()
  assert(#source:paths() == 0 and source:dynamic() == false)
  local asset, why = source:get("css/app.css")
  assert(asset == nil)
  assert(tostring(why):find("no such asset", 1, true))
  print(why)
end

--- An in-memory source serves files a program generates. Each file has the hash, entity tag and type a server sends,
--- plus the subresource-integrity value for a page's `integrity` attribute.
function Example.memory()
  local source = Assets.memory({ ["app.js"] = "console.log(1)" })
  local asset = assert(source:get("app.js"))
  print(asset.type, asset.etag)
  assert(asset.type == "text/javascript; charset=utf-8")
  assert(asset:integrity():sub(1, 7) == "sha384-")
end

--- A directory source reads files from disk and reflects edits immediately for development. Paths outside the root,
--- hidden files and links leaving the directory are misses.
function Example.directory()
  local root = assert(Fs.mkdtemp("cosmic-assets-example-"))
  assert(Fs.write(root .. "/app.css", "one"))
  assert(Fs.write(root .. "/.env", "SECRET"))
  local source = Assets.directory(root)
  assert(assert(source:get("app.css")).data == "one")
  assert(Fs.write(root .. "/app.css", "two!"))
  assert(assert(source:get("app.css")).data == "two!")
  assert(source:get("../app.css") == nil)
  assert(#source:paths() == 1)
  assert(Fs.remove_tree(root))
end

--- One source from several: a program's own images under `images/` of a
--- larger source, its favicon alone from another, and the shared files
--- under both. The first layer that holds a path gives it.
function Example.layered()
  local carried = Assets.memory({ ["images/logo.png"] = "own", ["images/bg.png"] = "bg", ["app.js"] = "x" })
  local shared = Assets.memory({ ["logo.png"] = "shared", ["favicon.ico"] = "icon", ["robots.txt"] = "" })
  local source = Assets.layered({ Assets.under(carried, "images/"), Assets.only(shared, { "favicon.ico" }), shared })
  print(table.concat(source:paths(), " "))
  assert(table.concat(source:paths(), " ") == "bg.png favicon.ico logo.png robots.txt")
  assert(assert(source:get("logo.png")).data == "own")
end

return Example
