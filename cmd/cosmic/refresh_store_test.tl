--- `cosmic pack --refresh`: a program `cosmic build` wrote, refreshed from
--- files on disk -- the vendored bundle, a tzdata sdist made here from
--- the vendored zones -- and read back: its rows, the release its bill
--- of materials records, and that it still runs; and the docs that find
--- the verb. These need `store`: building that program copies every
--- `cosmic.*` module's rows from this program's own database
--- ([`embed.database`] reads [`Store.databases()`]), and `docs` searches
--- them. Refreshing this program itself is in cmd/cosmic/refresh_tool_test.tl,
--- and what needs neither in cmd/cosmic/refresh_test.tl.

local Child = require("cosmic.child")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Tar = require("cosmic.tar")
local Test = require("cosmic.test")
local artifact = require("internal.build.artifact")
local embed = require("internal.build.embed")
local invoke = require("cmd.cosmic.invoke")
local refresh = require("cmd.cosmic.refresh")
local Clock = require("cosmic.clock")
local support = require("internal.build.test_support_fixture")

--- The vendored bundle and zones a refresh replaces, and this program,
--- whose core a program it builds runs on.
--- `store`: [`embed.database`] reads every `cosmic.*` module's rows, and
--- `docs` searches them.

Test.policy{
  profiles = { "cosmic" },
  grants = {
    { path = "o/bin", letters = "rx" },
    { path = "vendor/cacert/", letters = "r" },
    { path = "vendor/tzdata/", letters = "r" },
    { path = "o/cosmic.db", letters = "r" },
  },
}

local bundle <const> = "vendor/cacert/certdata.txt"
local zones <const> = "vendor/tzdata/zoneinfo"

local datasets: mut {string:refresh.Dataset} = {}
for _, dataset in ipairs(refresh.datasets) do
  datasets[dataset.name] = dataset
end

--- A program `cosmic build` wrote under `tmp`, which prints "ok": one of this
--- host's alone (`cosmic build --host`), which a test runs with nothing of the
--- system's, or with `portable` a portable one, which only a tool of every
--- core writes ([`cmd.cosmic.embed_portable_tool_test`] refreshes one). A refresh
--- reads and writes either layout alike ([`artifact.split`]).
local function program(tmp: string, portable?: boolean): string
  local tree = tmp .. "/tree"
  assert(Fs.mkdirs(tree .. "/cmd/ok"))
  assert(Fs.write(tree .. "/cmd/ok/main.tl", 'return function(): integer print("ok") return 0 end\n'))
  assert(embed.tree(tree, portable ~= true))
  return support.build_dir(tree) .. "/bin/ok"
end

--- The database the artifact at `path` carries, opened from a copy.
local function carried(path: string): Sqlite.Handle
  local parts = assert(artifact.split((assert(Fs.read(path)))))
  assert(Fs.write(path .. ".db", parts.database))
  return (assert(Sqlite.open(path .. ".db")))
end

local function rows(db: Sqlite.Handle, sql: string): Sqlite.Rows
  return (assert(db:rows(sql)))
end

--- The first row `sql` selects from `db`, which the case knows is there.
local function first_row(db: Sqlite.Handle, sql: string): Sqlite.Row
  return support.nth(rows(db, sql), 1)
end

--- The roots the artifact at `path` carries, as a PEM bundle of their
--- labels and certificates, in its order.
local function carried_pem(path: string): string
  local db = carried(path)
  local found = assert(db:rows("SELECT label, der FROM ca_roots ORDER BY rowid"))
  assert(db:close())
  local parts: mut {string} = {}
  for _, row in ipairs(found) do
    local encoded = Codec.base64(row:blob(2))
    parts[#parts + 1] = row:text(1) .. "\n" .. ("="):rep(#row:text(1)) .. "\n-----BEGIN CERTIFICATE-----\n" ..
      encoded:gsub(("."):rep(64), "%0\n"):gsub("\n$", "") .. "\n-----END CERTIFICATE-----\n\n"
  end
  return table.concat(parts)
end

--- A tzdata sdist as PyPI publishes one, `version`'s, holding `files`
--- under its `src/tzdata/`, as a gzipped tar at `path`.
local function sdist(path: string, version: string, files: {string:string})
  local out = Stream.collect()
  local w = Tar.writer(out, { deterministic = true })
  local names: mut {string} = {}
  for name in pairs(files) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local data = assert(files[name], name .. " is a file of the archive")
    assert(w:add_file(("tzdata-%s/src/tzdata/%s"):format(version, name), data))
  end
  assert(w:close())
  assert(Fs.write(path, (assert(Compress.encode("gzip", out:result())))))
end

--- Every vendored zone, by its path under the sdist's `src/tzdata/`.
local function vendored_zones(): mut {string:string}
  local files: mut {string:string} = {}
  for _, name in ipairs((assert(Fs.walk(zones, { follow = true })))) do
    files["zoneinfo/" .. name] = assert(Fs.read(zones .. "/" .. name))
  end
  return files
end

--- The very bundle the binary was built from, refreshed in, makes the
--- binary it was: the same parse, the same rows in the same order,
--- the same release recorded, the same vacuumed bytes.
local function test_the_carried_bundle_makes_the_same_binary(tmp: string)
  local path = program(tmp)
  local out = tmp .. "/refreshed"
  local lines = assert(refresh.binary(path, out, { datasets.cacert }, { cacert = bundle })) -- checked: map_field
  assert(support.nth(lines, 1):find("(as it was)", 1, true), lines[1])
  assert(assert(Fs.read(out)) == assert(Fs.read(path)), "a refresh to the carried release changed the binary")
end

--- A different bundle replaces the roots, records the release it came
--- from, and leaves a program that still runs.
local function test_a_new_bundle_replaces_the_roots(tmp: string)
  local path = program(tmp)
  local text = assert(Fs.read(bundle))
  -- The root store less one root: its last server trust made one that
  -- only says to verify, as Mozilla's is for a root it no longer trusts.
  local trusted <const> = "\nCKA_TRUST_SERVER_AUTH CK_TRUST CKT_NSS_TRUSTED_DELEGATOR\n"
  local last = 0
  local from = 1
  while true do
    local at = text:find(trusted, from, true)
    if at == nil then break end
    last, from = at, at + 1
  end
  assert(last > 0, "the root store trusts a root")
  local smaller = text:sub(1, last - 1) .. "\nCKA_TRUST_SERVER_AUTH CK_TRUST CKT_NSS_MUST_VERIFY_TRUST\n" ..
    text:sub(last + #trusted)
  local file = tmp .. "/smaller.txt"
  assert(Fs.write(file, smaller))
  local before = carried(path)
  local count = assert(first_row(before, "SELECT count(*) FROM ca_roots"):integer(1),
    "the root count is an integer")
  assert(before:close())

  local out = tmp .. "/refreshed"
  assert(refresh.binary(path, out, { datasets.cacert }, { cacert = file })) -- checked: map_field
  local after = carried(out)
  assert(first_row(after, "SELECT count(*) FROM ca_roots"):integer(1) == count - 1)
  local component = first_row(after, "SELECT version, url, sha256 FROM components WHERE name = 'cacert'")
  -- certdata.txt names no version of its own: the binary's, the last one known, goes beside its digest.
  assert(component:text(1) == "sha256:" .. Hash.hex_sha256(smaller):sub(1, 12) .. "+" .. refresh.pinned_nss.version,
    component:text(1))
  assert(component:text(2) == "file:smaller.txt", component:text(2))
  assert(component:text(3) == Hash.hex_sha256(smaller), component:text(3))
  assert(after:close())

  local ran = assert(Child.run({ out }, { stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(ran.ok and ran.stdout == "ok\n", tostring(ran.stderr))
end

--- An sdist of the vendored zones makes the table a boot made of them,
--- row for row, and records the sdist's version; what the PIN drops
--- stays out.
local function test_a_tzdata_sdist_replaces_the_zones(tmp: string)
  local path = program(tmp)
  local files = vendored_zones()
  files["zoneinfo/__init__.py"] = ""
  files["zoneinfo/tzdata.zi"] = "# version 2099a\n"
  files["zoneinfo/zone1970.tab"] = "# tab\n"
  files["__init__.py"] = ""
  local archive = tmp .. "/tzdata-2099.1.tar.gz"
  sdist(archive, "2099.1", files)

  local out = tmp .. "/refreshed"
  local lines = assert(refresh.binary(path, out, { datasets.tzdata }, { tzdata = archive })) -- checked: map_field
  assert(support.nth(lines, 1):find("-> 2099.1", 1, true), lines[1])
  local before = carried(path)
  local after = carried(out)
  local query = "SELECT rowid, name, hex(sha256(data)) FROM zoneinfo ORDER BY rowid"
  local was, now = rows(before, query), rows(after, query)
  assert(#now == #was, tostring(#now) .. " zones, not " .. tostring(#was))
  for i, row in ipairs(was) do
    assert(support.nth(now, i):as_text(1) == row:as_text(1) and support.nth(now, i):as_text(2) == row:as_text(2) and support.nth(now, i):as_text(3) == row:as_text(3), row:as_text(2))
  end
  local component = first_row(after, "SELECT version, sha256 FROM components WHERE name = 'tzdata'")
  assert(component:text(1) == "2099.1", component:text(1))
  assert(component:text(2) == Hash.hex_sha256((assert(Fs.read(archive)))), component:text(2))
  assert(before:close())
  assert(after:close())
end

--- A zoneinfo directory as a system keeps one makes the zones the
--- vendored ones make: an alias held as a link is the zone it leads to,
--- a `posix -> .` loop, a `right` tree, `localtime`, `posixrules`, `.tab`
--- files and `tzdata.zi` are no zones, and its version is `tzdata.zi`'s.
--- A file that is no TZif one, a link out of the directory and a zone
--- the binary carried that the directory lacks are named, and the
--- release goes by the sha256 of its zones.
local function test_a_zoneinfo_directory_replaces_the_zones(tmp: string)
  local tzdata = assert(datasets["tzdata"])
  local path = program(tmp)
  local dir = tmp .. "/zoneinfo"
  assert(Fs.copy_tree(zones, dir))
  assert(Fs.remove(dir .. "/UTC"))
  assert(Fs.symlink("Etc/UTC", dir .. "/UTC"))
  assert(Fs.symlink(".", dir .. "/posix"))
  assert(Fs.symlink("/nowhere/localtime", dir .. "/localtime"))
  assert(Fs.write(dir .. "/tzdata.zi", "# version 2099b\n# dataform main\n"))
  assert(Fs.write(dir .. "/zone1970.tab", "# tab\n"))
  assert(Fs.write(dir .. "/README", "notes\n"))
  assert(Fs.mkdirs(dir .. "/right/Etc"))
  assert(Fs.write(dir .. "/right/Etc/UTC", "TZif not read"))
  assert(Fs.write(dir .. "/posixrules", "TZif not read"))
  assert(Fs.symlink("../outside", dir .. "/Outside"))
  assert(Fs.write(tmp .. "/outside", "TZif not read"))
  assert(Fs.remove(dir .. "/Factory"))

  local out = tmp .. "/refreshed"
  local lines = assert(refresh.binary(path, out, { tzdata }, { ["tzdata"] = dir }))
  assert(support.nth(lines, 1):find("-> 2099b", 1, true), lines[1])
  assert(support.nth(lines, 1):find("left out README: no TZif file", 1, true), lines[1])
  assert(support.nth(lines, 1):find("left out Outside: a link out of the directory", 1, true), lines[1])
  assert(support.nth(lines, 1):find("left out 1 zone the binary carried, which this release lacks: Factory", 1, true),
    lines[1])
  local before = carried(path)
  local after = carried(out)
  local query = "SELECT name, hex(sha256(data)) FROM zoneinfo WHERE name <> 'Factory' ORDER BY name"
  local was, now = rows(before, query), rows(after, query)
  assert(#now == #was, tostring(#now) .. " zones, not " .. tostring(#was))
  for i, row in ipairs(was) do
    assert(support.nth(now, i):as_text(1) == row:as_text(1) and support.nth(now, i):as_text(2) == row:as_text(2), row:as_text(1))
  end
  local vendored: mut {string:string} = {}
  for name, data in pairs(vendored_zones()) do
    vendored[(name:gsub("^zoneinfo/", ""))] = data
  end
  vendored["Factory"] = nil
  local component = first_row(after, "SELECT version, url, sha256 FROM components WHERE name = 'tzdata'")
  assert(component:text(1) == "2099b", component:text(1))
  assert(component:text(2) == "file:zoneinfo", component:text(2))
  assert(component:text(3) == refresh.zones_sha256(vendored), component:text(3))
  assert(before:close())
  assert(after:close())

  -- A directory with no zone is refused.
  local empty = tmp .. "/empty"
  assert(Fs.mkdirs(empty))
  local refused, trouble = refresh.binary(path, tmp .. "/none", { tzdata }, { ["tzdata"] = empty })
  assert(refused == nil and trouble:find("not a zoneinfo directory", 1, true) ~= nil, trouble)

  -- A TZif file cosmic.time cannot read refuses the release, as in an sdist.
  assert(Fs.write(empty .. "/Bad", "TZif not really"))
  refused, trouble = refresh.binary(path, tmp .. "/none", { tzdata }, { ["tzdata"] = empty })
  assert(refused == nil and trouble:find("zone Bad", 1, true) ~= nil, trouble)
end

--- A release with one row that does not check out writes nothing.
local function test_a_bad_release_writes_nothing(tmp: string)
  local path = program(tmp)
  local archive = tmp .. "/tzdata.tar.gz"
  sdist(archive, "2099.1", { ["zoneinfo/Bad/Zone"] = "TZif not really" })
  local out = tmp .. "/refreshed"
  local lines, trouble = refresh.binary(path, out, { datasets.tzdata }, { tzdata = archive }) -- checked: map_field
  assert(lines == nil and trouble:find("zone Bad/Zone", 1, true) ~= nil, trouble)

  -- A DER sequence, `30 03 'abc'`, that is no certificate: a binary
  -- carrying only it would trust nothing.
  local pem = tmp .. "/bad.pem"
  assert(Fs.write(pem, "Bad\n===\n-----BEGIN CERTIFICATE-----\nMANhYmM=\n-----END CERTIFICATE-----\n"))
  lines, trouble = refresh.binary(path, out, { datasets.cacert }, { cacert = pem }) -- checked: map_field
  assert(lines == nil and trouble:find("certificate 1 (Bad)", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(out)).exists)

  -- Among roots it can read, it is left out, as the binary would drop
  -- it, and named.
  local mixed = tmp .. "/mixed.pem"
  assert(Fs.write(mixed, (assert(Fs.read(pem))) .. carried_pem(path)))
  lines, trouble = refresh.binary(path, out, { datasets.cacert }, { cacert = mixed }) -- checked: map_field
  assert(lines ~= nil, trouble)
  assert(support.nth(lines, 1):find("left out certificate 1 (Bad)", 1, true), lines[1])
  local after = carried(out)
  local want = carried(path)
  local query = "SELECT hex(sha256), label FROM ca_roots ORDER BY rowid"
  local now, was = rows(after, query), rows(want, query)
  assert(#now == #was, tostring(#now) .. " roots, not " .. tostring(#was))
  assert(after:close())
  assert(want:close())
  assert(Fs.remove(out))
  assert(not assert(Fs.status(out)).exists)
end

--- A CA bundle older than the one the binary records is refused, and nothing is written, also where the record is an
--- NSS release and the bundle a dated one, and after a file that named no version was taken. The same bundle over an
--- older record is taken.
local function test_a_ca_bundle_older_than_the_binarys_is_refused(tmp: string)
  local path = program(tmp)
  local roots = assert(datasets["cacert"])
  local pem = carried_pem(path)
  local function dated(name: string, date: string): string
    local file = tmp .. "/" .. name
    assert(Fs.write(file, "##\n## Certificate data from Mozilla as of: " .. date .. " GMT\n##\n\n" .. pem))
    return file
  end
  local early = dated("early.pem", "Tue May  1 00:00:00 2012")
  local none, early_why = refresh.binary(path, tmp .. "/early", { roots }, { cacert = early })
  assert(none == nil and early_why:find("version 2012-05-01 is older than the binary's NSS_", 1, true) ~= nil, early_why)
  local bare = tmp .. "/bare.pem"
  assert(Fs.write(bare, pem .. "\n"))
  local unnamed = tmp .. "/unnamed"
  local taken, bare_why = refresh.binary(path, unnamed, { roots }, { cacert = bare })
  assert(taken ~= nil and support.nth(taken, 1):find("may be older than the binary's NSS_", 1, true) ~= nil, bare_why)
  none, early_why = refresh.binary(unnamed, tmp .. "/early", { roots }, { cacert = early })
  assert(none == nil and early_why:find("version 2012-05-01 is older than the binary's sha256:", 1, true) ~= nil, early_why)
  assert(not assert(Fs.status(tmp .. "/early")).exists, "a refused refresh wrote a binary")
  local held = tmp .. "/held"
  local lines, trouble = refresh.binary(path, held, { roots },
    { cacert = dated("new.pem", "Tue Sep  1 00:00:00 2099") })
  assert(lines ~= nil, trouble)
  assert(support.nth(lines, 1):find("may be older", 1, true) == nil, lines[1])
  local out = tmp .. "/out"
  local refused, why = refresh.binary(held, out, { roots },
    { cacert = dated("old.pem", "Mon Aug 31 00:00:00 2099") })
  assert(refused == nil and why:find("version 2099-08-31 is older than the binary's 2099-09-01", 1, true) ~= nil, why)
  assert(not assert(Fs.status(out)).exists, "a refused refresh wrote a binary")
  local newer, newer_why = refresh.binary(held, out, { roots },
    { cacert = dated("newer.pem", "Wed Sep  2 00:00:00 2099") })
  assert(newer ~= nil, newer_why)
  assert(support.nth(newer, 1):find("2099-09-01 -> 2099-09-02", 1, true) ~= nil, newer[1])
end

--- The command line: -o is required, and a dataset it does not know is
--- refused; -o naming the binary itself writes nothing.
local function test_the_command_line_is_refused_by_name(tmp: string)
  local path = program(tmp)
  local pem = assert(Fs.absolute(bundle))
  local cases: {{string}} = {
    { "pack", path, "--cacert", pem },
    { "pack", path, "-o", tmp .. "/out", "--refresh", "nosuch" },
  }
  for _, words in ipairs(cases) do
    local result = invoke.run(words, { cwd = tmp })
    assert(result.code == 2, table.concat(words, " ") .. ": exit " .. tostring(result.code))
  end
  -- Not a usage error, but never done: the binary it reads is not written.
  local itself = invoke.run({ "pack", path, "-o", path, "--cacert", pem }, { cwd = tmp })
  assert(itself.code == 1 and itself.stderr:find("never written", 1, true) ~= nil, itself.stderr)
  assert(not itself.stderr:find("\npack: ", 1, true), "a failure was summarized: " .. itself.stderr)
  local result = invoke.run({ "pack", path, "-o", tmp .. "/out", "--cacert", pem },
    { cwd = tmp })
  assert(result.code == 0, result.stderr)
  assert(assert(Fs.read(tmp .. "/out")) == assert(Fs.read(path)))
end

--- What someone whose data went stale would ask `cosmic docs` finds
--- the verb.
local function test_docs_finds_refresh_by_what_it_is_for(tmp: string)
  for _, words in ipairs({ "update certificates", "refresh revoked certificates", "time zone database out of date" }) do
    local result = invoke.run({ "docs", words }, { cwd = tmp })
    assert(result.stdout:find("cmd.cosmic.help.pack", 1, true), words .. ":\n" .. result.stdout)
  end
end

--- Let's Encrypt's intermediate R11, which ISRG Root X1 issued with a
--- notBefore of 2024-03-13 (https://letsencrypt.org/certs/2024/r11.der).
local R11 <const> = "30820506308202eea0030201020211008a7d3e13d62f30ef2386bd29076b34f8300d06092a864886f70d01010b0500304f31" ..
  "0b300906035504061302555331293027060355040a1320496e7465726e657420536563757269747920526573656172636820" ..
  "47726f7570311530130603550403130c4953524720526f6f74205831301e170d3234303331333030303030305a170d323730" ..
  "3331323233353935395a3033310b300906035504061302555331163014060355040a130d4c6574277320456e637279707431" ..
  "0c300a0603550403130352313130820122300d06092a864886f70d01010105000382010f003082010a0282010100ba87bc5c" ..
  "1b0039cbca0acdd46710f9013ca54ea561cb26ca52fb1501b7b928f5281eed27b324183967090c08ece03ab03b770ebdf3e5" ..
  "3954410c4eae41d69974de51dbef7bff58bda8b713f6de31d5f272c9726a0b8374959c4600641499f3b1d922d9cda892aa1c" ..
  "267a3ffeef58057b089581db710f8efbe33109bb09be504d5f8f91763d5a9d9e83f2e9c466b3e106664348188065a037189a" ..
  "9b843297b1b2bdc4f815009d2788fbe26317966c9b27674bc4db285e69c279f0495ce02450e1c4bca105ac7b406d00b4c241" ..
  "3fa758b82fc55c9ba5bb099ef1feebb08539fda80aef45c478eb652ac2cf5f3cdee35c4d1bf70b272baa0b4277534f796a1d" ..
  "87d90203010001a381f83081f5300e0603551d0f0101ff040403020186301d0603551d250416301406082b06010505070302" ..
  "06082b0601050507030130120603551d130101ff040830060101ff020100301d0603551d0e04160414c5cf46a4eaf4c3c07a" ..
  "6c95c42db05e922f26e3b9301f0603551d2304183016801479b459e67bb6e5e40173800888c81a58f6e99b6e303206082b06" ..
  "01050507010104263024302206082b060105050730028616687474703a2f2f78312e692e6c656e63722e6f72672f30130603" ..
  "551d20040c300a3008060667810c01020130270603551d1f0420301e301ca01aa0188616687474703a2f2f78312e632e6c65" ..
  "6e63722e6f72672f300d06092a864886f70d01010b050003820201004ee2895d0a031c9038d0f51ff9715cf8c38fb237887a" ..
  "6fb0251fedbeb7d886068ee90984cd72bf81f3fccacf5348edbdf66942d4a5113e35c813b2921d055fea2ed4d8f849c3adf5" ..
  "99969cef26d8e1b4240b48204dfcd354b4a9c621c8e1361bff77642917b9f04bef5deacd79d0bf90bfbe23b290da4aa94831" ..
  "74a9440be1e2f62d8371a4757bd294c10519461cb98ff3c47448252a0de5f5db43e2db939bb919b41f2fdf6a0e8f31d3630f" ..
  "bb29dcdd662c3fb01b6751f8413ce44db9acb8a49c6663f5ab85231dcc53b6ab71aedcc50171da36ee0a182a32fd09317c8f" ..
  "f673e79c9cb54a156a77825acfda8d45fe1f2a6405303e73c2c60cb9d63b634aab4603fe99c04640276063df503a0747d815" ..
  "4a9fea471f995a08620cb66c33084dd738ed482d2e0568ae805def4cdcd820415f68f1bb5acde30eb00c31879b43de4943e1" ..
  "c8043fd13c1b87453069a8a9720e79121c31d83e2357dda74fa0f01c81d1771f6fd6d2b9a8b3031681394b9f55aed26ae4b3" ..
  "bfeaa5d59f4ba3c9d63b72f34af654ab0cfc38f76080df6e35ca75a154e42fbc6e17c91aa537b5a29abaecf4c075464f77a8" ..
  "e8595691662d6ede2981d6a697055e6445be2cceea644244b0c34fadf0b4dc03ca999b098295820d638a66f91972f8d5b989" ..
  "10e289980935f9a21cbe92732374e99d1fd73b4a9a845810c2f3a7e235ec7e3b45ce3046526bc0c0"

--- A program, under `tmp`, that opens https once for each of `ders`, over
--- a script whose server presents that certificate as far as a canned
--- first flight takes a handshake, and prints why each open failed, a
--- line each: the chain trusted makes it a name that does not match,
--- refused something else.
local function presenter(tmp: string, ders: {string}): string
  local hexes: mut {string} = {}
  for i, der in ipairs(ders) do
    hexes[i] = '"' .. Codec.hex(der) .. '"'
  end
  local tree = tmp .. "/presenter"
  assert(Fs.mkdirs(tree .. "/cmd/present"))
  assert(Fs.write(tree .. "/cmd/present/main.tl", ([[
local Codec = require("cosmic.codec")
local Http = require("cosmic.http")

local function message(kind: integer, body: string): string
  return string.char(kind) .. string.pack(">I3", #body) .. body
end

return function(): integer
  for _, hex in ipairs({ %s }) do
    local der = (assert(Codec.unhex(hex)))
    local hello = message(2, "\3\3" .. string.rep("B", 32) .. "\0" .. "\192\48" .. "\0")
    local certificate = message(11, string.pack(">I3", #der + 3) .. string.pack(">I3", #der) .. der)
    local records = hello .. certificate
    local flight = "\22\3\3" .. string.pack(">I2", #records) .. records
    local _, why = Http.open("https://cosmic.test/", { timeout_ns = 60000000000, classical = true, script = { flight } })
    print((tostring(why):gsub("\n", " ")))
  end
  return 0
end
]]):format(table.concat(hexes, ", "))))
  assert(embed.tree(tree, true))
  return support.build_dir(tree) .. "/bin/present"
end

--- What the program at `path` printed, a line each.
local function presented(path: string): {string}
  local ran = assert(Child.run({ path }, { stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30) }))
  assert(ran.ok, tostring(ran.stderr))
  local lines: mut {string} = {}
  local stdout = assert(ran.stdout)
  for line in stdout:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  return lines
end

--- Whether `line`, what [`presenter`]'s program printed, says the chain
--- was trusted: refused only after that, as no server's certificate (a
--- root's key usage) or as one for another host. AWS-LC checks both
--- only of a chain that leads to a trusted root.
local function trusted(line: string): boolean
  for _, words in ipairs({ "unsupported certificate purpose", "extendedKeyUsage does not allow this use", "Hostname mismatch",
      "does not match the name asked for" }) do
    if line:find(words, 1, true) ~= nil then return true end
  end
  return false
end

--- `text`, NSS's certdata.txt, with ISRG Root X1 trusted for no server
--- certificate issued after `after`, a UTCTime as certdata.txt writes one
--- (`200101000000Z`: 2020-01-01).
local function isrg_dated(text: string, after: string): string
  local isrg = assert(text:find('\n# Certificate "ISRG Root X1"\n', 1, true))
  local undated <const> = "\nCKA_NSS_SERVER_DISTRUST_AFTER CK_BBOOL CK_FALSE\n"
  local at = assert(text:find(undated, isrg, true))
  local octal = after:gsub(".", function(c: string): string
    return string.format("\\%03o", string.byte(c)!)
  end)
  local dated = "\nCKA_NSS_SERVER_DISTRUST_AFTER MULTILINE_OCTAL\n" .. octal .. "\nEND\n"
  return text:sub(1, at - 1) .. dated .. text:sub(at + #undated)
end

--- What the program at `path`, refreshed into `tmp` with ISRG Root X1
--- dated `after`, says of the root and of R11, which it issued.
local function presented_under(tmp: string, path: string, after: string): (string, string)
  local file = tmp .. "/dated-" .. after .. ".txt"
  assert(Fs.write(file, isrg_dated((assert(Fs.read(bundle))), after)))
  local out = tmp .. "/refreshed-" .. after
  assert(refresh.binary(path, out, { assert(datasets["cacert"]) }, { cacert = file }))
  local said = presented(out)
  assert(#said == 2, table.concat(said, "\n"))
  return assert(said[1]), assert(said[2])
end

--- A root Mozilla trusts for no server certificate issued after a date
--- refuses one issued after it, as the binary verifies a chain
--- (core/trust.c's `cosmic_roots_distrust`), naming the root and the date,
--- and trusts one issued before it. ISRG Root X1 dated 2020: R11 (issued
--- 2024), which it issued, is refused; dated 2030, R11 is trusted, the
--- positive control that a check too strict would fail. The root itself,
--- presented as the server's certificate, is trusted under either date,
--- and refused only as no server's certificate (AWS-LC checks that before
--- any date). Undated, the program trusts both.
local function test_a_root_s_distrust_date_refuses_what_it_issued_after(tmp: string)
  local db = carried(program(tmp))
  local isrg = assert(assert(db:rows("SELECT der FROM ca_roots WHERE label = 'ISRG Root X1'"))[1]):blob(1)
  assert(db:close())
  local path = presenter(tmp, { isrg, (assert(Codec.unhex(R11))) })
  local before = presented(path)
  assert(#before == 2 and trusted(assert(before[1])) and trusted(assert(before[2])), table.concat(before, "\n"))

  local root, issued = presented_under(tmp, path, "200101000000Z")
  assert(trusted(root), root)
  assert(issued:find('the CA root "ISRG Root X1" is trusted for no server certificate issued after ' ..
      "20200101000000 UTC", 1, true) ~= nil, issued)
  local later_root, earlier = presented_under(tmp, path, "300101000000Z")
  assert(trusted(later_root), later_root)
  assert(trusted(earlier), earlier)
end

--- A binary built before `ca_roots` held distrust dates is refreshed
--- all the same: the column is added, and its rows hold the dates.
local function test_a_binary_from_before_distrust_dates_is_refreshed(tmp: string)
  local path = program(tmp)
  local parts = assert(artifact.split((assert(Fs.read(path)))))
  local copy = tmp .. "/old.db"
  assert(Fs.write(copy, parts.database))
  local db = assert(Sqlite.open(copy, { writable = true }))
  assert(db:exec("ALTER TABLE ca_roots DROP COLUMN distrust_after; VACUUM"))
  assert(db:close())
  local old = tmp .. "/old"
  assert(Fs.write(old, (assert(artifact.rejoin(parts, (assert(Fs.read(copy))))))))

  local file = tmp .. "/dated.txt"
  assert(Fs.write(file, isrg_dated((assert(Fs.read(bundle))), "200101000000Z")))
  local out = tmp .. "/refreshed"
  assert(refresh.binary(old, out, { assert(datasets["cacert"]) }, { cacert = file }))
  local after = carried(out)
  local dated = rows(after, "SELECT label FROM ca_roots WHERE distrust_after = '20200101000000'")
  assert(#dated == 1 and assert(dated[1]):text(1) == "ISRG Root X1")
  assert(after:close())
end

--- A OneCRL changeset revoking R11 by `change`, a JSON object's text.
local function revoking_at(change: string, timestamp: string): string
  return '{"metadata":{},"timestamp":' .. timestamp .. ',"changes":[' .. change .. ']}'
end

local function revoking(change: string): string
  return revoking_at(change, "1899999999999")
end

--- A certificate OneCRL revokes is refused wherever it sits in a chain,
--- by its issuer and serial number or by its subject and key, naming it,
--- while the chain's root alone is still trusted: here Let's Encrypt's
--- R11 under ISRG Root X1, which the unrefreshed program trusts.
local function test_a_certificate_onecrl_revokes_is_refused(tmp: string)
  local db = carried(program(tmp))
  local isrg = assert(assert(db:rows("SELECT der FROM ca_roots WHERE label = 'ISRG Root X1'"))[1]):blob(1)
  assert(db:close())
  local path = presenter(tmp, { isrg, (assert(Codec.unhex(R11))) })
  local before = presented(path)
  assert(#before == 2 and trusted(assert(before[1])) and trusted(assert(before[2])), table.concat(before, "\n"))
  local changes: {string} = {
    -- R11's issuer, ISRG Root X1's Name, and its serial number.
    '{"issuerName":"ME8xCzAJBgNVBAYTAlVTMSkwJwYDVQQKEyBJbnRlcm5ldCBTZWN1cml0eSBSZXNlYXJjaCBHcm91cDEV' ..
      'MBMGA1UEAxMMSVNSRyBSb290IFgx","serialNumber":"AIp9PhPWLzDvI4a9KQdrNPg="}',
    -- R11's subject and the SHA-256 of its key.
    '{"subject":"MDMxCzAJBgNVBAYTAlVTMRYwFAYDVQQKEw1MZXQncyBFbmNyeXB0MQwwCgYDVQQDEwNSMTE=",' ..
      '"pubKeyHash":"bdrBhpj38ffhxpubzkINl0rG+UyossdhcBYj+Zx2fcc="}',
  }
  for i, change in ipairs(changes) do
    local file = tmp .. "/onecrl-" .. tostring(i) .. ".json"
    assert(Fs.write(file, revoking(change)))
    local out = tmp .. "/revoked-" .. tostring(i)
    assert(refresh.binary(path, out, { assert(datasets["onecrl"]) }, { onecrl = file }))
    local after = presented(out)
    assert(#after == 2, table.concat(after, "\n"))
    local root, issued = assert(after[1]), assert(after[2])
    assert(trusted(root), root)
    assert(issued:find("CN=R11", 1, true) ~= nil and issued:find("is revoked by Mozilla's OneCRL", 1, true) ~= nil,
      issued)
  end
end

--- A OneCRL changeset older than the one the binary carries is refused,
--- naming both versions, and writes nothing: refresh replaces the table
--- whole, so a stale or replayed copy would drop newer revocations. The
--- same changeset again, or a newer one, is taken.
local function test_an_onecrl_changeset_older_than_the_binarys_is_refused(tmp: string)
  local path = program(tmp)
  local db = carried(path)
  local found = assert(db:rows("SELECT version FROM components WHERE name = 'onecrl'"))
  local carried_version = assert(found[1]):text(1)
  assert(db:close())
  local older = tostring(assert(math.tointeger(tonumber(carried_version))) - 1)
  local file = tmp .. "/older.json"
  assert(Fs.write(file, revoking_at("", older)))
  local out = tmp .. "/older"
  local refused, why = refresh.binary(path, out, { assert(datasets["onecrl"]) }, { onecrl = file })
  assert(refused == nil and why:find("version " .. older .. " is older than the binary's " .. carried_version, 1,
    true) ~= nil,
    tostring(why))
  assert(Fs.stat(out) == nil, "a refused refresh writes nothing")
  local unnumbered = tmp .. "/unnumbered.json"
  assert(Fs.write(unnumbered, revoking_at("", '"x"')))
  local _, unnumbered_why = refresh.binary(path, out, { assert(datasets["onecrl"]) }, { onecrl = unnumbered })
  assert(unnumbered_why:find("is no number", 1, true) ~= nil, unnumbered_why)
  local same = tmp .. "/same.json"
  assert(Fs.write(same, revoking_at("", carried_version)))
  assert(refresh.binary(path, tmp .. "/same", { assert(datasets["onecrl"]) }, { onecrl = same }))
  local newer = tmp .. "/newer.json"
  assert(Fs.write(newer, revoking_at("", "1899999999999")))
  assert(refresh.binary(path, out, { assert(datasets["onecrl"]) }, { onecrl = newer }))
end

--- A binary built before cosmic carried OneCRL records no onecrl
--- component, and its core reads none: refreshing every dataset passes it
--- over, saying so, and naming it refuses.
local function test_a_binary_without_onecrl_is_passed_over(tmp: string)
  local path = program(tmp)
  local parts = assert(artifact.split((assert(Fs.read(path)))))
  local copy = tmp .. "/old.db"
  assert(Fs.write(copy, parts.database))
  local db = assert(Sqlite.open(copy, { writable = true }))
  assert(db:exec("DELETE FROM components WHERE name = 'onecrl'; DROP TABLE ca_revoked; VACUUM"))
  assert(db:close())
  local old = tmp .. "/old"
  assert(Fs.write(old, (assert(artifact.rejoin(parts, (assert(Fs.read(copy))))))))
  local file = tmp .. "/onecrl.json"
  assert(Fs.write(file, '{"metadata":{},"timestamp":1,"changes":[]}'))

  local every = assert(refresh.binary(old, tmp .. "/every", { assert(datasets["cacert"]), assert(datasets["onecrl"]) },
    { cacert = bundle, onecrl = file }, true))
  local said = table.concat(every, "\n")
  assert(said:find("onecrl: none: the binary was built before cosmic carried one", 1, true) ~= nil, said)
  local named, why = refresh.binary(old, tmp .. "/named", { assert(datasets["onecrl"]) }, { onecrl = file })
  assert(named == nil and why:find("records no onecrl component", 1, true) ~= nil, tostring(why))
end
