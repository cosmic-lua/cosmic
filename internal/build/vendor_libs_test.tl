--- What internal/build/vendor_libs.tl keys, packs and reads: the libraries and
--- trees it names are internal/build/vendor_libs.zig's, its key moves with what the libraries
--- are compiled from and with nothing else, and the bundles it packs are
--- the same bytes each time.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Test = require("cosmic.test")
local VendorLibs = require("internal.build.vendor_libs")

Test.policy{ grants = { { path = "build.zig", letters = "r" }, { path = "internal/build/vendor_libs.zig", letters = "r" }, { path = "internal/build/aws_lc.zig", letters = "r" }, { path = "core", letters = "r" } } }

local build_file <const> = "internal/build/vendor_libs.zig"

--- The text of vendor_libs.zig's function `name`.
local function function_source(name: string): string
  local source = assert(Fs.read(build_file))
  local from = assert(source:find("fn " .. name .. "(", 1, true))
  local to = assert(source:find("\n}\n", from, true))
  return source:sub(from, to)
end

--- The text of `vendorLibraries`, the function that compiles the libraries.
local function vendor_libraries_source(): string
  return function_source("vendorLibraries")
end

--- What the libraries compile from and with is in the files the key reads: vendor_libs.zig imports no other of the
--- tree's and reads no build option and no environment, and build.zig makes the release libraries with
--- `releaseLibraries` alone, which takes the patched trees and a target's id and gives back files. Nor does build.zig name a
--- search prefix, which every compile takes, or the graph's list of the files its steps make. These rules read the text:
--- they find an edit that forgets the key, not every way zig has to change a step.
local function test_the_libraries_compile_from_keyed_files_alone()
  local source = assert(Fs.read(build_file))
  local imports: mut {string} = {}
  for name in source:gmatch('@import%("([^"]+)"%)') do
    imports[#imports + 1] = name
  end
  assert(table.concat(imports, " ") == "std aws_lc.zig", table.concat(imports, " "))
  local lists = assert(Fs.read("internal/build/aws_lc.zig"))
  assert(lists:find("@import", 1, true) == nil and lists:find("@embedFile", 1, true) == nil, "aws_lc.zig reads another file")
  for _, reader in ipairs({ "b%.option%(", "standardTargetOptions", "standardOptimizeOption", "@embedFile", "readFile", "cwd%(%)", "environ", "b%.release" }) do
    assert(source:find(reader) == nil, build_file .. " reads " .. reader)
  end
  local build = assert(Fs.read("build.zig"))
  assert(build:find("vendor_libs.releaseLibraries(b, trees, t.id)", 1, true) ~= nil)
  assert(source:find("pub fn releaseLibraries(b: *std.Build, trees: []const u8, id: u32) []const std.Build.LazyPath {", 1, true) ~= nil,
    "releaseLibraries takes or gives more than the key covers")
  for _, way in ipairs({ "addSearchPrefix", "search_prefixes", "generated_files", "sysroot" }) do
    assert(build:find(way, 1, true) == nil, "build.zig reaches the release libraries by " .. way .. ", which no key reads")
  end
  local _, named = build:gsub("vendor_libs%.vendorLibraries", "")
  assert(named == 1, "build.zig names vendorLibraries " .. tostring(named) .. " times: the checked core's alone is not keyed")
  for call in build:gmatch("vendorLibraries%(([^\n]*)") do
    assert(call:find("^b, checked_target, sanitized_configuration, ") ~= nil, "a release library not of releaseLibraries: " .. call)
  end
end

--- The libraries are vendor_libs.zig's `vendor_library_names`, in its order,
--- which it holds `vendorLibraries` to.
local function test_the_libraries_are_vendor_libs_zigs()
  local source = assert(Fs.read(build_file))
  local from = assert(source:find("const vendor_library_names = ", 1, true))
  local to = assert(source:find("};", from, true))
  local names: mut {string} = {}
  for name in source:sub(from, to):gmatch('"([^"]+)"') do
    names[#names + 1] = name
  end
  assert(table.concat(names, " ") == table.concat(VendorLibs.libraries, " "), table.concat(names, " "))
end

--- Each patched tree `vendorLibraries` compiles from is one the key names, and so is each vendor_libs.zig reads.
local function test_the_trees_are_those_the_libraries_compile_from()
  local named: mut {string:boolean} = {}
  for _, tree in ipairs(VendorLibs.trees) do
    named[tree] = true
  end
  local count = 0
  for field in vendor_libraries_source():gmatch("sources%.([%w_]+)") do
    if field ~= "config" then
      count = count + 1
      local tree = field:gsub("_", "-")
      assert(named[tree] == true, "vendorLibraries compiles from " .. tree .. ", which the key does not name")
    end
  end
  assert(count >= #VendorLibs.trees, tostring(count))
  local read = 0
  for tree in assert(Fs.read(build_file)):gmatch('patched%(b, trees, "([^"]+)"%)') do
    read = read + 1
    assert(named[tree] == true, build_file .. " reads " .. tree .. ", which the key does not name")
  end
  assert(read == #VendorLibs.trees, tostring(read))
end

--- The files and directories under core/ that vendor_libs.zig names are those the key reads, all of them and no other,
--- but core/checked-libc/, as the next test holds.
local function test_the_core_files_the_libraries_read_are_keyed()
  local text = assert(Fs.read(build_file))
  local seen: mut {string:boolean} = { ["core/checked-libc"] = true }
  local named: mut {string} = {}
  for path in text:gmatch('"(core[^"]*)"') do
    if seen[path] == nil then
      seen[path] = true
      named[#named + 1] = path
    end
  end
  -- A path that no quoted text names is not seen below: `configFile`'s own parameter alone.
  local _, unseen = text:gsub('%f[%w_]b%.path%([^"]', "")
  assert(unseen == 1, tostring(unseen) .. " paths of the tree are named by a variable")
  -- A list of C files is read from a patched tree, its `root`. Without one zig reads it from the tree's own.
  local lists = 0
  for list in text:gmatch("addCSourceFiles(%b())") do
    lists = lists + 1
    assert(list:find(".root = ", 1, true) ~= nil, "a list of C files names no root: " .. list:sub(1, 80))
  end
  assert(lists > 0, build_file .. " adds no list of C files")
  local _, outside = text:gsub("cwdRelativePath", "")
  assert(outside == 1, build_file .. " names a path outside the tree beside a patched tree's")
  assert(text:find("src_path", 1, true) == nil and text:find("cwd_relative", 1, true) == nil, build_file .. " names a path by its parts, unseen below")
  for _, call in ipairs({ "configFile%(b, ", "b%.path%(" }) do
    for path in text:gmatch(call .. '"([^"]*)"') do
      assert(path:sub(1, 5) == "core/", path .. " is compiled into a library but not keyed")
    end
  end
  table.sort(named)
  assert(table.concat(named, " ") == table.concat(VendorLibs.core, " "):gsub("/%f[ \0]", ""), table.concat(named, " "))
end

--- core/checked-libc/ reaches the checked core's libraries alone, which no bundle holds: `harden` adds it before it
--- returns for the checked core, and nothing else that makes a library does.
local function test_the_checked_libc_reaches_no_release_library()
  local harden = function_source("harden")
  local checked = assert(harden:match("if %(configuration%.sanitize%) {.-\n    }\n"))
  assert(checked:find("config.checked_libc", 1, true) ~= nil and checked:find("return;", 1, true) ~= nil, checked)
  local _, uses = (harden .. vendor_libraries_source() .. function_source("vendorPart")):gsub("config%.checked_libc", "")
  assert(uses == 1, "core/checked-libc/ is used " .. tostring(uses) .. " times, but not keyed")
end

--- A core file that a keyed one includes is keyed too.
local function test_what_a_keyed_core_file_includes_is_keyed()
  local keyed: mut {string:boolean} = {}
  for _, path in ipairs(VendorLibs.core) do
    keyed[path] = true
  end
  local count = 0
  for _, path in ipairs(VendorLibs.core) do
    if path:sub(-1) ~= "/" then
      for name in assert(Fs.read(path)):gmatch('#%s*include%s*"([^"]+)"') do
        local status = Fs.status("core/" .. name)!
        if status.exists then
          count = count + 1
          assert(keyed["core/" .. name] == true, path .. " includes core/" .. name .. ", which the key does not name")
        end
      end
    end
  end
  assert(count >= 1, "no keyed file includes another of core/")
end

--- A tree with each of the key's inputs, and its manifest.
local function tree(tmp: string): string, string
  local root = tmp .. "/tree"
  for _, dir in ipairs({ "/bin", "/internal/build", "/core/darwin-compat/SystemConfiguration", "/core/xz_config",
      "/patch/zig-lib/std" }) do
    assert(Fs.mkdirs(root .. dir))
  end
  assert(Fs.write(root .. "/build.zig", "build"))
  assert(Fs.write(root .. "/internal/build/vendor_libs.zig", "flags"))
  assert(Fs.write(root .. "/internal/build/aws_lc.zig", "sources"))
  assert(Fs.write(root .. "/build.zig.zon", "zon"))
  assert(Fs.write(root .. "/bin/zig.pin", "zig"))
  for _, path in ipairs(VendorLibs.core) do
    local file = if path:sub(-1) == "/" then path .. "some.h" else path end
    assert(Fs.write(root .. "/" .. file, "#define A 1\n"))
  end
  assert(Fs.write(root .. "/core/socket.h", "#define S 1\n"))
  assert(Fs.write(root .. "/core/main.c", "int main(void) { return 0; }\n"))
  assert(Fs.write(root .. "/core/boot.tl", "return {}\n"))
  assert(Fs.write(root .. "/patch/zig-lib/std/x.zig.patch", "patch"))
  local lines: mut {string} = {}
  for _, name in ipairs(VendorLibs.trees) do
    lines[#lines + 1] = name .. "\t/cache/" .. name .. "-aaaa\n"
  end
  return root, table.concat(lines)
end

--- The key moves with a configuration header, a patched tree, vendor_libs.zig,
--- AWS-LC's file lists and the zig library's patches, and stands across an edit of build.zig or of the core's
--- own C, Teal or headers, which the libraries are not compiled from.
local function test_the_key_moves_with_the_libraries_inputs_only(tmp: string)
  local root, manifest = tree(tmp)
  local key = assert(VendorLibs.key(root, manifest))
  assert(#key == 64, key)
  assert(Fs.write(root .. "/core/main.c", "int main(void) { return 1; }\n"))
  assert(Fs.write(root .. "/core/boot.tl", "return { 1 }\n"))
  assert(Fs.write(root .. "/core/socket.h", "#define S 2\n"))
  assert(Fs.write(root .. "/core/new.h", "#define N 1\n"))
  assert(VendorLibs.key(root, manifest) == key, "an edit of the core's own C moved the key")
  assert(Fs.write(root .. "/build.zig", "build 2"))
  assert(VendorLibs.key(root, manifest) == key, "an edit of build.zig moved the key")
  local function moves(what: string)
    local moved = assert(VendorLibs.key(root, manifest))
    assert(moved ~= key, what .. " did not move the key")
    key = moved
  end
  for _, path in ipairs(VendorLibs.core) do
    local file = if path:sub(-1) == "/" then path .. "some.h" else path end
    assert(Fs.write(root .. "/" .. file, "#define A 2\n"))
    moves(file)
  end
  manifest = manifest:gsub("zstd%-aaaa", "zstd-bbbb")
  moves("a patched tree")
  assert(Fs.write(root .. "/internal/build/vendor_libs.zig", "flags 2"))
  moves("vendor_libs.zig")
  assert(Fs.write(root .. "/internal/build/aws_lc.zig", "sources 2"))
  moves("AWS-LC's file lists")
  assert(Fs.write(root .. "/patch/zig-lib/std/x.zig.patch", "patch 2"))
  moves("a zig library patch")
  local missing, why = VendorLibs.key(root, (manifest:gsub("cares\t[^\n]*\n", "")))
  assert(missing == nil and why == "the manifest names no patched cares", why)
end

--- A pin is a key line and a line per bundle; any other line is refused.
local function test_a_pin_reads_a_key_and_its_bundles()
  local sha = string.rep("a", 64)
  local pin = assert(VendorLibs.read_pin("key " .. sha .. "\n" ..
      "x86_64-linux-musl https://example.com/v-x.tar.zst " .. string.rep("b", 64) .. "\n"))
  assert(pin.key == sha)
  local bundle = assert(pin.bundles["x86_64-linux-musl"])
  assert(bundle.url == "https://example.com/v-x.tar.zst" and bundle.sha256 == string.rep("b", 64))
  for _, text in ipairs({
      "x86_64-linux-musl https://example.com/v " .. sha .. "\n",
      "key " .. sha .. "\nx86_64-linux-musl http://example.com/v " .. sha .. "\n",
      "key " .. sha .. "\nx86_64-linux-musl https://example.com/v abc\n",
      "key abc\n",
  }) do
    local refused, why = VendorLibs.read_pin(text)
    assert(refused == nil and why ~= "", text)
  end
end

--- Packing writes one bundle a target, the same bytes each time, and a
--- pin that names each by its sha256 under the base.
local function test_packing_writes_the_same_bundles_each_time(tmp: string)
  local root, manifest = tree(tmp)
  local libs = tmp .. "/libs"
  for line in VendorLibs.records:gmatch("[^\n]+") do
    local target = assert(line:match("^([^\t]+)"))
    assert(Fs.mkdirs(libs .. "/" .. target))
    for _, library in ipairs(VendorLibs.libraries) do
      assert(Fs.write(libs .. "/" .. target .. "/libcosmic-" .. library .. ".a", target .. " " .. library))
    end
  end
  local texts: mut {string} = {}
  for i = 1, 2 do
    local out = tmp .. "/out" .. tostring(i)
    assert(Fs.mkdirs(out))
    local text = assert(VendorLibs.pack(root, manifest, libs, out, "https://example.com/r"))
    local pin = assert(VendorLibs.read_pin(text))
    assert(pin.key == assert(VendorLibs.key(root, manifest)))
    for target, bundle in pairs(pin.bundles) do
      local name = "vendor-libs-" .. target .. ".tar.zst"
      assert(bundle.url == "https://example.com/r/" .. name, bundle.url)
      assert(bundle.sha256 == assert(Hash.hex_file("sha256", out .. "/" .. name)), target)
    end
    texts[i] = text
  end
  assert(texts[1] == texts[2], "two packs of the same archives differ")
end

--- Packing refuses a libraries directory that holds anything but the
--- release targets, which a stale build directory would.
local function test_packing_refuses_a_stray_target(tmp: string)
  local root, manifest = tree(tmp)
  local libs = tmp .. "/libs"
  for line in VendorLibs.records:gmatch("[^\n]+") do
    assert(Fs.mkdirs(libs .. "/" .. assert(line:match("^([^\t]+)"))))
  end
  assert(Fs.mkdirs(libs .. "/riscv64-linux-musl"))
  local text, why = VendorLibs.pack(root, manifest, libs, tmp .. "/out", "https://example.com/r")
  assert(text == nil and why:find("riscv64-linux-musl", 1, true) ~= nil, why)
end

--- A bundle in the cache is unpacked once; an unpacked directory that
--- holds is kept as it is (a boot's zig may be reading it), and one whose
--- bytes differ from the bundle's, even at the same sizes, is unpacked again.
local function test_the_cache_keeps_what_holds_and_mends_what_does_not(tmp: string)
  local root, manifest = tree(tmp)
  local libs = tmp .. "/libs"
  for line in VendorLibs.records:gmatch("[^\n]+") do
    local target = assert(line:match("^([^\t]+)"))
    assert(Fs.mkdirs(libs .. "/" .. target))
    for _, library in ipairs(VendorLibs.libraries) do
      assert(Fs.write(libs .. "/" .. target .. "/libcosmic-" .. library .. ".a", target .. " " .. library))
    end
  end
  local text = assert(VendorLibs.pack(root, manifest, libs, tmp .. "/out", "https://example.invalid/r"))
  local pin = assert(VendorLibs.read_pin(text))
  local bundle = assert(pin.bundles["x86_64-linux-musl"])
  local cache = tmp .. "/cache"
  assert(Fs.mkdirs(cache))
  assert(Fs.write(cache .. "/" .. bundle.sha256 .. ".tar.zst",
    assert(Fs.read(tmp .. "/out/vendor-libs-x86_64-linux-musl.tar.zst"))))
  local dir = assert(VendorLibs.fetched(bundle, cache))
  local archive = dir .. "/libcosmic-sqlite.a"
  assert(assert(Fs.read(archive)) == "x86_64-linux-musl sqlite")
  local first = assert(Fs.stat(archive))
  assert(VendorLibs.fetched(bundle, cache) == dir)
  assert(assert(Fs.stat(archive)).ino == first.ino, "a directory that holds was unpacked again")
  local same_size = ("x"):rep(#"x86_64-linux-musl sqlite")
  assert(Fs.write(archive, same_size))
  assert(VendorLibs.fetched(bundle, cache) == dir)
  assert(assert(Fs.read(archive)) == "x86_64-linux-musl sqlite", "bytes that differ were kept")
end

--- Packing writes the pin beside the bundles, and names them under the
--- release of the key where no base is given.
local function test_packing_names_the_release_of_the_key(tmp: string)
  local root, manifest = tree(tmp)
  local libs = tmp .. "/libs"
  for line in VendorLibs.records:gmatch("[^\n]+") do
    local target = assert(line:match("^([^\t]+)"))
    assert(Fs.mkdirs(libs .. "/" .. target))
    for _, library in ipairs(VendorLibs.libraries) do
      assert(Fs.write(libs .. "/" .. target .. "/libcosmic-" .. library .. ".a", target .. " " .. library))
    end
  end
  local text = assert(VendorLibs.pack(root, manifest, libs, tmp .. "/out"))
  assert(assert(Fs.read(tmp .. "/out/vendor-libs.pin")) == text)
  local key = assert(VendorLibs.key(root, manifest))
  local base = VendorLibs.base(key)
  assert(base == "https://github.com/cosmic-lua/cosmic/releases/download/vendor-libs-" .. key, base)
  for target, bundle in pairs(assert(VendorLibs.read_pin(text)).bundles) do
    assert(bundle.url == base .. "/vendor-libs-" .. target .. ".tar.zst", bundle.url)
  end
end

--- `pin` writes bin/vendor-libs.pin from the release of the tree's key
--- once each bundle it names holds, and writes nothing where no release
--- holds the key, where its pin names another key, or where a bundle's
--- bytes are not its sha256's.
local function test_pinning_takes_the_release_of_the_key_once_it_holds(tmp: string)
  local root, manifest = tree(tmp)
  local libs = tmp .. "/libs"
  for line in VendorLibs.records:gmatch("[^\n]+") do
    local target = assert(line:match("^([^\t]+)"))
    assert(Fs.mkdirs(libs .. "/" .. target))
    for _, library in ipairs(VendorLibs.libraries) do
      assert(Fs.write(libs .. "/" .. target .. "/libcosmic-" .. library .. ".a", target .. " " .. library))
    end
  end
  local base = "https://example.invalid/release"
  local release = tmp .. "/release"
  local text = assert(VendorLibs.pack(root, manifest, libs, release, base))
  local function download(url: string, path: string, options: Http.DownloadOptions): (true) | (nil, Failure)
    local name = url:match("^https://example%.invalid/release/(.+)$")
    if name == nil then return nil, Failure.new(url .. ": no such release") end
    local bytes, _ = Fs.read(release .. "/" .. name)
    if bytes == nil then return nil, Failure.new(url .. ": HTTP 404") end
    local want = options.digests and options.digests["sha256"]
    if want ~= nil and Hash.hex_sha256(bytes) ~= want then
      return nil, Failure.new(url .. ": sha256 differs")
    end
    assert(Fs.write(path, bytes))
    return true
  end
  local function pinned(cache: string, from: string): string?, string
    local called, written, why = pcall(VendorLibs.pin, root, manifest, cache, from, download)
    if not called then return nil, tostring(written) end
    return written, why
  end
  local missing, missing_why = pinned(tmp .. "/cache0", "https://example.invalid/none")
  local written, why = pinned(tmp .. "/cache1", base)
  local wrong_key = text:gsub("^key %x+", "key " .. string.rep("c", 64))
  assert(Fs.write(release .. "/vendor-libs.pin", wrong_key))
  local stale, stale_why = pinned(tmp .. "/cache2", base)
  assert(Fs.write(release .. "/vendor-libs.pin", text))
  assert(Fs.write(release .. "/vendor-libs-aarch64-macos.tar.zst", "other bytes"))
  local broken, broken_why = pinned(tmp .. "/cache3", base)
  assert(missing == nil and missing_why:find("no release holds the bundles of key", 1, true) ~= nil, missing_why)
  assert(written == text, why)
  assert(assert(Fs.read(root .. "/bin/vendor-libs.pin")) == text)
  assert(stale == nil and stale_why:find("names key " .. string.rep("c", 64), 1, true) ~= nil, stale_why)
  assert(broken == nil and broken_why:find("aarch64-macos", 1, true) ~= nil, broken_why)
end
