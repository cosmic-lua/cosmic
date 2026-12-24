local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local bom = require("internal.build.bom")
local schema = require("internal.build.schema")
local support = require("internal.build.test_support_fixture")

--- What the bill of materials describes: every vendored tree, the patches
--- to it and the pins it came by.
Test.policy{
  grants = {
    { path = "bin/zig.pin", letters = "r" },
    { path = "internal/build/bom/", letters = "r" },
    { path = "patch/", letters = "r" },
    { path = "vendor/", letters = "r" },
  },
}

--- An empty database of the shipped shape.
local function database(): schema.Build
  local db = assert(schema.hold(assert(Sqlite.memory())))
  return db
end

local function test_a_record_names_its_license()
  local component = assert(bom.parse("lua", table.concat({
    "version 5.5.1",
    "url https://www.lua.org/ftp/lua-5.5.1.tar.gz",
    "sha256 ABC",
    "strip lua-5.5.1/",
    "keep src/*.c",
    "license MIT AND APSL-2.0",
    "notice LICENSE",
    "notice src/lua.h:524-543",
  }, "\n")))
  assert(component.license == "MIT AND APSL-2.0", component.license)
  assert(component.kind == "library")
  assert(component.sha256 == "abc", "a digest is kept in lower case")
  assert(component.sha3_256 == "")
  assert(#component.notices == 2)
  assert(component.notices[1].file == "LICENSE" and component.notices[1].first == nil)
  assert(component.notices[2].file == "src/lua.h" and component.notices[2].first == 524 and
      component.notices[2].last == 543)
end

--- Every key but `notice` is read once, the first line winning, as
--- [`bin/vendor`] reads a PIN: a second `url` names no other archive.
local function test_the_first_line_naming_a_key_wins()
  local component = assert(bom.parse("a", "version 1\nurl first\nurl second\n" ..
      "license MIT\nlicense GPL-3.0\nnotice A\nnotice B\n"))
  assert(component.url == "first" and component.license == "MIT")
  assert(#component.notices == 2)
end

--- A key that names nothing is a malformed record, not a blank version
--- a later read trips over.
local function test_a_key_without_a_value_is_refused()
  local component, trouble = bom.parse("zlib", "version \nurl https://zlib.net/\nlicense Zlib\n")
  assert(component == nil, "a version naming nothing was accepted")
  assert(trouble:find("version has no value", 1, true) ~= nil, trouble)
end

--- A bare key, with no space after it, names nothing as a key with
--- a space does: refused, not skipped, so a record cannot lose its checksum.
local function test_a_bare_key_is_refused_like_one_with_no_value()
  for _, key in ipairs({ "sha256", "sha3-256", "version", "url" }) do
    local component, trouble = bom.parse("zlib",
      key .. "\nversion 1.3\nurl https://zlib.net/\nlicense Zlib\n")
    assert(component == nil, key .. " with no value was accepted")
    assert(trouble:find(key .. " has no value", 1, true) ~= nil, trouble)
  end
end

--- A blank line of a row's patches text is refused by both renderers,
--- naming the component and the line.
local function test_a_patches_line_naming_no_path_is_refused()
  local rows: {bom.Row} = { { name = "zlib", kind = "library", version = "1", license = "Zlib", url = "u",
    sha256 = "", sha3_256 = "", patches = "a.tl abc\n  \nb.tl def" } }
  local lines, why = bom.lines(rows)
  assert(lines == nil and why:find("zlib: a line of its patches names no path", 1, true) ~= nil, tostring(why))
  local document, document_why = bom.cyclonedx(rows, "cosmic", "1")
  assert(document == nil and document_why:find("zlib: a line of its patches names no path", 1, true) ~= nil,
    tostring(document_why))
end

local function test_a_record_without_a_license_is_refused()
  local component, trouble = bom.parse("zlib", "version 1.3\nurl https://zlib.net/\n")
  assert(component == nil and trouble == "zlib: its record names no license", trouble)
end

local function test_a_notice_range_must_hold_a_line()
  local _, backwards = bom.parse("a", "version 1\nurl u\nlicense MIT\nnotice f:9-3\n")
  assert(backwards:find("the range is empty", 1, true), backwards)
  local _, half = bom.parse("a", "version 1\nurl u\nlicense MIT\nnotice f:9\n")
  assert(half:find("file:first-last", 1, true), half)
  local _, kind = bom.parse("a", "version 1\nurl u\nlicense MIT\nkind tool\n")
  assert(kind:find("none of library, data and test", 1, true), kind)
end

--- The binary carries the checker's declarations of the standard library, not tl's own source, so they are listed
--- with tl as the code that is not upstream's as published.
local function test_the_standard_librarys_declarations_are_listed_with_tl(tmp: string)
  assert(Fs.mkdirs(tmp .. "/internal/build/bom"))
  assert(Fs.mkdirs(tmp .. "/lang"))
  assert(Fs.write(tmp .. "/internal/build/bom/tl.pin", "version 0.24.8\nurl https://tl.example/t\nlicense MIT\n"))
  assert(Fs.write(tmp .. "/lang/stdlib.d.tl", "a declaration"))
  local db = database()
  assert(bom.fill(db, tmp, "main."))
  local rows = assert(bom.rows(db))
  assert(#rows == 1 and rows[1].patches == "lang/stdlib.d.tl " .. Hash.hex_sha256("a declaration"),
    "the declarations are not listed: " .. tostring(rows[1] and support.nth(rows, 1).patches))
  local lines = assert(bom.lines(rows))
  local line = support.nth(lines, 1)
  assert(line:find("(modified: lang/stdlib.d.tl)", 1, true) ~= nil and not line:find("patch", 1, true),
    "the declarations are a modified descendant, not a patch: " .. line)
  local document = assert(bom.cyclonedx(rows, "cosmic", "1"))
  assert(document:find("modified by cosmic", 1, true) ~= nil and not document:find("patched by cosmic", 1, true),
    document)
  -- Declarations that are there and cannot be read (a directory in their place, for root too) are told, not left out.
  assert(Fs.remove(tmp .. "/lang/stdlib.d.tl"))
  assert(Fs.mkdirs(tmp .. "/lang/stdlib.d.tl"))
  local filled, why = bom.fill(database(), tmp, "main.")
  assert(not filled and why:find("lang/stdlib.d.tl", 1, true) ~= nil, why)
  assert(db:close())
end

local function test_fill_reads_every_record_and_its_notices(tmp: string)
  assert(Fs.mkdirs(tmp .. "/vendor/zlib"))
  assert(Fs.mkdirs(tmp .. "/vendor/unpinned"))
  assert(Fs.mkdirs(tmp .. "/internal/build/bom"))
  assert(Fs.mkdirs(tmp .. "/patch/zlib"))
  assert(Fs.write(tmp .. "/vendor/zlib/PIN", "version 1.3\nurl https://zlib.net/z.tar.gz\n" ..
      "sha256 00ff\nsha3-256 11EE\nlicense Zlib\nnotice zlib.h:2-3\n"))
  assert(Fs.write(tmp .. "/vendor/zlib/zlib.h", "/*\n (C) Jean-loup Gailly\n Mark Adler\n*/\n"))
  assert(Fs.write(tmp .. "/patch/zlib/01-fix.txt", "a patch"))
  assert(Fs.write(tmp .. "/patch/zlib/.01-fix.txt.swp", "an editor's"))
  assert(Fs.write(tmp .. "/patch/zlib/README", "not a patch"))
  assert(Fs.mkdirs(tmp .. "/vendor/roots"))
  assert(Fs.write(tmp .. "/vendor/roots/PIN", "version 7\nurl https://roots.example/r.pem\n" ..
      "kind data\nlicense MPL-2.0\n"))
  assert(Fs.mkdirs(tmp .. "/vendor/wpt"))
  assert(Fs.write(tmp .. "/vendor/wpt/PIN", "version 1\nurl https://wpt.example/d.json\n" ..
      "kind test\nlicense BSD-3-Clause\n"))
  assert(Fs.write(tmp .. "/internal/build/bom/libc.pin", "version 2\nurl https://libc.example/\n" ..
      "license MIT\nnotice libc.COPYRIGHT\n"))
  assert(Fs.write(tmp .. "/internal/build/bom/libc.COPYRIGHT", "(C) libc\r\nMIT"))
  local db = database()
  assert(bom.fill(db, tmp, "main."))
  local rows = assert(bom.rows(db))
  assert(#rows == 3, "a directory with no PIN, or a PIN of kind test, is no component")
  assert(rows[1].name == "libc" and rows[1].sha256 == "" and rows[1].patches == "")
  assert(rows[2].name == "roots" and rows[2].kind == "data")
  assert(rows[3].name == "zlib" and rows[3].sha256 == "00ff" and rows[3].sha3_256 == "11ee")
  assert(rows[3].patches == "patch/zlib/01-fix.txt " .. Hash.hex_sha256("a patch"),
    "only a patch record counts, not a file beside one: " .. support.nth(rows, 3).patches)
  local notices = assert(bom.notices(db))
  assert(notices:find(" (C) Jean-loup Gailly\n Mark Adler\n", 1, true),
    "a range keeps those lines of the file: " .. notices)
  assert(notices:find("(C) libc\nMIT\n", 1, true),
    "a notice's CRLFs are LFs, and its last line ends: " .. notices)
  assert(notices:find("https://roots.example/r.pem", 1, true),
    "a component with no notice still names where its source is: " .. notices)
  assert(db:close())
end

local function test_fill_refuses_a_notice_past_the_file_s_end(tmp: string)
  assert(Fs.mkdirs(tmp .. "/vendor/zlib"))
  assert(Fs.mkdirs(tmp .. "/internal/build/bom"))
  assert(Fs.write(tmp .. "/vendor/zlib/PIN", "version 1\nurl u\nlicense Zlib\nnotice zlib.h:2-9\n"))
  assert(Fs.write(tmp .. "/vendor/zlib/zlib.h", "one\ntwo\n"))
  local db = database()
  local filled, trouble = bom.fill(db, tmp, "main.")
  assert(not filled and trouble:find("has 2 lines, not 9", 1, true) ~= nil, trouble)
  assert(db:close())
end

local function test_two_records_may_not_name_one_component(tmp: string)
  assert(Fs.mkdirs(tmp .. "/vendor/zlib"))
  assert(Fs.mkdirs(tmp .. "/internal/build/bom"))
  assert(Fs.write(tmp .. "/vendor/zlib/PIN", "version 1\nurl u\nlicense Zlib\n"))
  assert(Fs.write(tmp .. "/internal/build/bom/zlib.pin", "version 2\nurl v\nlicense Zlib\n"))
  local db = database()
  local filled, trouble = bom.fill(db, tmp, "main.")
  assert(not filled and trouble == "two records name zlib", trouble)
  assert(db:close())
end

--- The parts of a CycloneDX document that [`bom.cyclonedx`] writes and
--- these tests read.
local record Checksum
  alg: string
  content: string
end
local record Reference
  hashes: {Checksum}?
end
local record License
  expression: string
end
local record Pedigree
  notes: string
end
local record Component
  type: string
  name: string
  purl: string
  licenses: {License}
  externalReferences: {Reference}
  pedigree: Pedigree?
end
local record Document
  bomFormat: string
  specVersion: string
  components: {Component}
end
local DOCUMENT <const> = Shape.record_of("Document")

local function test_the_json_is_a_cyclonedx_document()
  local document = assert(bom.cyclonedx({
    { name = "zlib", kind = "library", version = "1.3", license = "Zlib",
      url = "https://zlib.net/z 1.tar.gz", sha256 = "00ff", sha3_256 = "", patches = "patch/zlib/a 01" },
    { name = "roots", kind = "data", version = "1", license = "MPL-2.0",
      url = "https://example.com/r.pem", sha256 = "", sha3_256 = "", patches = "" },
    { name = "sqlite", kind = "library", version = "3", license = "blessing",
      url = "https://sqlite.org/s.zip", sha256 = "", sha3_256 = "11ee", patches = "" },
  }, "cosmic", "abc"))
  local decoded, why = DOCUMENT:decode_into(document)
  assert(decoded ~= nil, tostring(why))
  assert(decoded.bomFormat == "CycloneDX" and decoded.specVersion == "1.6")
  local components = decoded.components
  local zlib = support.nth(components, 1)
  assert(zlib.purl == "pkg:generic/zlib@1.3?download_url=https%3A%2F%2Fzlib.net%2Fz%201.tar.gz",
    zlib.purl)
  assert(support.nth(zlib.licenses, 1).expression == "Zlib")
  local pedigree = zlib.pedigree
  assert(pedigree ~= nil and pedigree.notes == "patched by cosmic:\npatch/zlib/a 01")
  local hashes = support.nth(zlib.externalReferences, 1).hashes
  assert(hashes ~= nil and support.nth(hashes, 1).alg == "SHA-256" and support.nth(hashes, 1).content == "00ff")
  local roots = support.nth(components, 2)
  assert(roots.type == "data" and roots.pedigree == nil)
  assert(support.nth(roots.externalReferences, 1).hashes == nil, "no digest is named when the record has none")
  local sqlite = support.nth(support.nth(components, 3).externalReferences, 1).hashes
  assert(sqlite ~= nil and #sqlite == 1 and sqlite[1].alg == "SHA3-256" and sqlite[1].content == "11ee")
end

--- The zig record's version is the pinned compiler's, and Lua's notice
--- is the license block at the end of lua.h, not lines a new release
--- moved: each is a fact the record repeats, held to its source here.
local function test_the_tree_s_records_match_what_they_describe()
  local root = assert(Fs.absolute("."))
  local zig_pin = assert(Fs.read(root .. "/bin/zig.pin"))
  local zig = assert(bom.parse("zig", (assert(Fs.read(root .. "/internal/build/bom/zig.pin")))))
  assert(zig_pin:match("^version (%S+)") == zig.version,
    "internal/build/bom/zig.pin names the version bin/zig.pin pins")
  local lua = assert(bom.parse("lua", (assert(Fs.read(root .. "/vendor/lua/PIN")))))
  local db = database()
  assert(bom.fill(db, root, "main."))
  local rows = assert(db:rows("SELECT text FROM notices WHERE component = 'lua'"))
  assert(db:close())
  assert(#lua.notices == 1 and #rows == 1)
  local notice = rows[1]:text(1)
  assert(notice:match("^%* Copyright %(C%) 1994%-%d+ Lua%.org, PUC%-Rio%.\n"), notice)
  assert(notice:match("SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE%.\n$"), notice)
end

--- The words of an SPDX expression that name a license. An operator
--- is matched in either case, as SPDX allows: s2n-bignum tags its
--- LICENSE "Apache-2.0 OR ISC or MIT-0".
local function ids_of(expression: string): {string:boolean}
  local ids: mut {string:boolean} = {}
  for word in expression:gmatch("[^%s()]+") do
    local upper = word:upper()
    if upper ~= "AND" and upper ~= "OR" and upper ~= "WITH" then
      ids[word] = true
    end
  end
  return ids
end

--- Every `SPDX-License-Identifier` tag a vendored tree's own files
--- carry names a license its PIN's expression names too: a file under
--- another license than the tree's is one whose notice the tree's own
--- license file does not hold. A file whose text is under a license its
--- tag does not name, or that has no tag -- c-ares' ISC files tagged
--- MIT, Apple's dnsinfo.h -- is beyond this, and named in its PIN by
--- reading it.
local function test_every_license_a_vendored_file_is_tagged_with_is_named()
  local root = assert(Fs.absolute("."))
  for _, name in ipairs((assert(Fs.list(root .. "/vendor")))) do
    local directory = root .. "/vendor/" .. name
    local pin, _ = Fs.read(directory .. "/PIN")
    if pin ~= nil then
      local named = ids_of(assert(bom.parse(name, pin)).license)
      local files = assert(Fs.walk(directory))
      for _, file in ipairs(files) do
        if file ~= "PIN" then
          local data = assert(Fs.read(directory .. "/" .. file))
          for tag in data:gmatch("SPDX%-License%-Identifier:%s*([^\n*]+)") do
            for id in pairs(ids_of(tag)) do
              assert(named[id] == true, "vendor/" .. name .. "/" .. file .. " is under " .. id ..
                  ", which vendor/" .. name .. "/PIN's license does not name")
            end
          end
        end
      end
    end
  end
end
