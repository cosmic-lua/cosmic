--- cosmic.git's push side: the packs it writes, read back by this
--- module's own reader, and the smart-HTTP exchange against a remote
--- whose replies are canned (`script`). The tests run no git and reach
--- no network; what git said of the scratch repository is held here as
--- literals (`git rev-list --objects`).

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local GitFixture = require("internal.build.git_fixture")

Test.policy{ grants = { { path = "testdata/git", letters = "r" } }, loopback = { "127.0.0.1" } }

--- HEAD, HEAD~1 and HEAD~2 of testdata/git/scratch.
local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local SECOND <const> = "b3209d672ef8550a275cec65a026cb24b8df9ca0"
local FIRST <const> = "f0f5f8b007a63964697ba58b7f7b0119a6b800f6"
--- `git rev-list --objects THIRD`, sorted: the 14 objects THIRD reaches.
local ALL_OF_THIRD <const> = {
  "2312e0bf948d866704355f61476cf65182393556", "2bdf67abb163a4ffb2d7f3f0880c9fe5068ce782",
  "3ab7507e4992b4aa44687aecc2574bb09d6cf168", "3db3aa529af33f55f038ad50d70c686d6757af32",
  "5626abf0f72e58d7a153368ba57db4c673c0e171", "6346ef28699226ea7516eb9a260aa25d4e2cf231",
  "7f3a489f43a437c311fd98186567e31427ff31c8", "9040a8712461b9b4a947f59f7e8ddc46bfa2273e",
  "9a72323797a8566b1fecd860f0e802acafb36594", "af2ee9298b0ee3e4fcd2930a6d01b6928ce0533f",
  "b3209d672ef8550a275cec65a026cb24b8df9ca0", "b8723a2de1515adddab0206842c06130b069077d",
  "f0f5f8b007a63964697ba58b7f7b0119a6b800f6", "f719efd430d52bcfc8566a43b2eb655688d38871",
}
--- `git rev-list --objects THIRD ^SECOND`, sorted: THIRD, its tree, dir/
--- and dir/b.txt, the one file it changed.
local THIRD_ONLY <const> = {
  "2312e0bf948d866704355f61476cf65182393556", "3ab7507e4992b4aa44687aecc2574bb09d6cf168",
  "7f3a489f43a437c311fd98186567e31427ff31c8", "af2ee9298b0ee3e4fcd2930a6d01b6928ce0533f",
}
local CODES: {string:integer} = { commit = 1, tree = 2, blob = 3, tag = 4 }
local URL <const> = "http://cosmic.test/owner/repo.git"

--- A copy of the scratch repository at `tmp`/`name`.
local function scratch(tmp: string, name?: string): string
  local root = tmp .. "/" .. (name or "repo")
  assert(Fs.copy_tree("testdata/git/scratch", root))
  assert(Fs.rename(root .. "/dotgit", root .. "/.git"))
  return root
end

local function be32(n: integer): string
  return string.pack(">I4", n)
end

--- Where each of `oids` (objects of `repo`) starts in `pack`, found by
--- the bytes its entry must have; raises unless the entries are all the
--- pack holds between its header and its checksum, and the header and
--- checksum are right.
local function entries(repo: Git.Repo, pack: string, oids: {string}): {string:integer}
  assert(pack:sub(1, 12) == "PACK" .. be32(2) .. be32(#oids), "pack header: " .. Codec.hex(pack:sub(1, 12)))
  assert(pack:sub(-20) == Hash.digest("unsafe-sha1", pack:sub(1, -21)), "pack checksum")
  local starts: mut {string:integer} = {}
  local total = 0
  for _, oid in ipairs(oids) do
    local object = assert(repo:read(oid))
    -- The size's low 4 bits go with the kind, then 7 bits a byte; each
    -- byte but the last has its top bit set.
    local size = #object.data
    local groups: mut {integer} = { (CODES[object.kind]! << 4) | (size & 15) }
    size = size >> 4
    while size > 0 do
      groups[#groups + 1] = size & 0x7f
      size = size >> 7
    end
    local head: mut {integer} = {}
    for i, g in ipairs(groups) do
      head[#head + 1] = if i < #groups then g | 0x80 else g end
    end
    local entry = string.char(table.unpack(head)) .. assert(Compress.encode("zlib", object.data))
    local at = pack:find(entry, 13, true)
    assert(at ~= nil, oid .. " is not in the pack")
    starts[oid] = at - 1
    total = total + #entry
  end
  assert(total == #pack - 32, "the pack holds " .. tostring(#pack - 32 - total) .. " bytes more than " ..
      tostring(#oids) .. " objects")
  return starts
end

--- Installs `pack` in the repository at `root` with an index (version 2)
--- of `starts`, as `git index-pack` would.
local function install(root: string, pack: string, starts: {string:integer})
  local oids: mut {string} = {}
  for oid in pairs(starts) do
    oids[#oids + 1] = oid
  end
  table.sort(oids)
  local below: mut {integer:integer} = {}
  for _, oid in ipairs(oids) do
    local first = math.tointeger(tonumber(oid:sub(1, 2), 16))!
    below[first] = (below[first] or 0) + 1
  end
  local fanout: mut {integer} = {}
  local running = 0
  for i = 0, 255 do
    running = running + (below[i] or 0)
    fanout[#fanout + 1] = running
  end
  local parts: mut {string} = { "\255tOc", be32(2) }
  for _, n in ipairs(fanout) do
    parts[#parts + 1] = be32(n)
  end
  for _, oid in ipairs(oids) do
    parts[#parts + 1] = Codec.unhex(oid)!
  end
  for _ in ipairs(oids) do
    parts[#parts + 1] = be32(0)
  end
  for _, oid in ipairs(oids) do
    parts[#parts + 1] = be32(starts[oid]!)
  end
  parts[#parts + 1] = pack:sub(-20)
  local idx = table.concat(parts)
  idx = idx .. Hash.digest("unsafe-sha1", idx)
  local name = root .. "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20))
  assert(Fs.mkdirs(root .. "/.git/objects/pack"))
  assert(Fs.write(name .. ".pack", pack))
  assert(Fs.write(name .. ".idx", idx))
end

--- An empty repository at `root`, as `git init` makes one.
local function empty(root: string)
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
end

--- A pack of every object a commit reaches, each kept in a file of its
--- own, installed in an empty repository, is read back whole by this
--- module's reader.
local function test_pack_of_a_whole_history_reads_back(tmp: string)
  local repo = assert(Git.open(scratch(tmp)))
  -- Out of the scratch repository's own pack, whose entries go as they are.
  local unpacked = tmp .. "/loose"
  empty(unpacked)
  for _, oid in ipairs(ALL_OF_THIRD) do
    local object = assert(repo:read(oid))
    assert(GitFixture.loose(unpacked, object.kind, object.data) == oid)
  end
  local pack, count = assert(Git.open(unpacked)):pack({ THIRD }, {})
  assert(pack ~= nil, tostring(count))
  assert(count == #ALL_OF_THIRD, tostring(count))
  local starts = entries(repo, pack, ALL_OF_THIRD)
  local other = tmp .. "/other"
  empty(other)
  install(other, pack, starts)
  local copy = assert(Git.open(other))
  for _, oid in ipairs(ALL_OF_THIRD) do
    local want, got = assert(repo:read(oid)), assert(copy:read(oid))
    assert(got.kind == want.kind and got.data == want.data, oid)
  end
  local log = assert(copy:log({ from = THIRD }))
  assert(#log == 3 and log[3]!.oid == FIRST, tostring(#log))
end

--- Against a have, the pack holds what git's own walk names: the new
--- commit, the trees on the path to what it changed, and that file.
local function test_pack_leaves_out_what_a_have_holds(tmp: string)
  local repo = assert(Git.open(scratch(tmp)))
  local pack, count = repo:pack({ THIRD }, { SECOND })
  assert(pack ~= nil, tostring(count))
  assert(count == #THIRD_ONLY, tostring(count))
  entries(repo, pack, THIRD_ONLY)
  -- A have at the tip leaves nothing to send.
  local none, zero = repo:pack({ THIRD }, { THIRD })
  assert(none ~= nil and zero == 0, tostring(zero))
  entries(repo, none, {})
  -- A have the walk meets before the tip's own history ends.
  local both, n = repo:pack({ THIRD }, { FIRST, SECOND })
  assert(both ~= nil and n == #THIRD_ONLY, tostring(n))
end

--- The header of a pack's entry of kind `code` whose bytes, inflated, are `size` (under 2048).
local function entry_header(code: integer, size: integer): string
  assert(size < 2048)
  return if size < 16 then string.char(code << 4 | size) else string.char(0x80 | code << 4 | size & 15, size >> 4) end
end

--- A delta that copies the first `keep` bytes (under 128) of `base` (as short) and adds `more`.
local function delta(base: string, keep: integer, more: string): string
  assert(#base < 128 and keep + #more < 128)
  return string.char(#base, keep + #more, 0x90, keep, #more) .. more
end

--- Deflated otherwise than cosmic deflates: in one stored block, so that a stream kept as it was shows.
local function stored_stream(data: string): string
  local a, b = 1, 0
  for i = 1, #data do
    a = (a + data:byte(i)!) % 65521
    b = (b + a) % 65521
  end
  return "\x78\x01\x01" .. string.pack("<I2I2", #data, ~#data & 0xffff) .. data .. string.pack(">I4", b << 16 | a)
end

--- What a pack stores goes out as it is stored: a whole entry's stream, and a delta where its base goes too, naming the
--- base whether the pack names it or says how far back it is. A delta whose base the remote has already goes whole, as
--- does one whose bytes in the pack are damaged and which the store has elsewhere; with no other copy, the damage is
--- the failure.
local function test_pack_sends_what_a_pack_stores(tmp: string)
  local root = tmp .. "/repo"
  empty(root)
  local first, second, third = string.rep("a line\n", 12), string.rep("a line\n", 11) .. "two\n",
    string.rep("a line\n", 10) .. "three\n"
  local function oid_of(text: string): string
    return Codec.hex(Hash.digest("unsafe-sha1", "blob " .. tostring(#text) .. "\0" .. text))
  end
  local whole = entry_header(3, #first) .. stored_stream(first)
  local by_offset, by_name = delta(first, 77, "two\n"), delta(second, 70, "three\n")
  assert(#whole < 128)
  local at_three = 12 + #whole + #entry_header(6, #by_offset) + 1 + #stored_stream(by_offset)
  local body = "PACK" .. be32(2) .. be32(3) .. whole ..
    entry_header(6, #by_offset) .. string.char(#whole) .. stored_stream(by_offset) ..
    entry_header(7, #by_name) .. Codec.unhex(oid_of(second))! .. stored_stream(by_name)
  local pack = body .. Hash.digest("unsafe-sha1", body)
  local repo = assert(Git.open(root))
  local n, why = repo:index_pack(pack)
  assert(n == 3, tostring(why))
  local base = GitFixture.loose_commit(root, { { "100644", "a", oid_of(first) } })
  local tip = GitFixture.loose_commit(root, {
    { "100644", "a", oid_of(first) }, { "100644", "b", oid_of(second) }, { "100644", "c", oid_of(third) },
  }, base)

  --- `packed` holds `entry`, and reads back as the three files in a store of its own, which has `base` already.
  local function holds(name: string, packed: string, entry: string)
    assert(packed:find(entry, 13, true) ~= nil, name .. ": the entry is not in the pack")
    local other = tmp .. "/" .. name
    empty(other)
    local copy = assert(Git.open(other))
    GitFixture.loose(other, "blob", first)
    assert(GitFixture.loose_commit(other, { { "100644", "a", oid_of(first) } }) == base)
    assert(copy:index_pack(packed))
    for _, text in ipairs({ first, second, third }) do
      assert(assert(copy:read(oid_of(text))).data == text, name)
    end
  end
  local all, count = repo:pack({ tip }, {})
  assert(all ~= nil and count == 7, tostring(count))
  holds("whole", all, whole)
  holds("offset", all, entry_header(7, #by_offset) .. Codec.unhex(oid_of(first))! .. stored_stream(by_offset))
  local named = entry_header(7, #by_name) .. Codec.unhex(oid_of(second))! .. stored_stream(by_name)
  holds("name", all, named)
  local some, fewer = repo:pack({ tip }, { base })
  assert(some ~= nil and fewer == 4, tostring(fewer))
  holds("have", some, entry_header(3, #second) .. assert(Compress.encode("zlib", second)))
  holds("have-name", some, named)

  -- The last entry's last text byte is another's, and its checksum with it: it inflates, to another blob.
  local wrong = delta(second, 70, "thref\n")
  local file = root .. "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20)) .. ".pack"
  local head = at_three + #entry_header(7, #by_name) + 20
  assert(sys.chmod(file, 0x1a4))
  assert(Fs.write(file, pack:sub(1, head) .. stored_stream(wrong) .. pack:sub(-20)))
  local bad = assert(Git.open(root))
  local none, trouble = bad:pack({ tip }, {})
  assert(none == nil and tostring(trouble):find(oid_of(third), 1, true) ~= nil, tostring(trouble))
  GitFixture.loose(root, "blob", third)
  local healed, healed_why = assert(Git.open(root)):pack({ tip }, {})
  assert(healed ~= nil, tostring(healed_why))
  holds("healed", healed, entry_header(3, #third) .. assert(Compress.encode("zlib", third)))
end

--- Two deltas of a damaged pack that name each other, each also in a file of its own, are not both sent as deltas: the
--- pack made stands alone.
local function test_pack_sends_no_deltas_on_each_other(tmp: string)
  local root = tmp .. "/repo"
  empty(root)
  local one, two = string.rep("a line\n", 10) .. "one\n", string.rep("a line\n", 10) .. "two\n"
  local one_oid, two_oid = GitFixture.loose(root, "blob", one), GitFixture.loose(root, "blob", two)
  local on_two, on_one = delta(two, 70, "one\n"), delta(one, 70, "two\n")
  local first = entry_header(7, #on_two) .. Codec.unhex(two_oid)! .. stored_stream(on_two)
  local body = "PACK" .. be32(2) .. be32(2) .. first ..
    entry_header(7, #on_one) .. Codec.unhex(one_oid)! .. stored_stream(on_one)
  install(root, body .. Hash.digest("unsafe-sha1", body), { [one_oid] = 12, [two_oid] = 12 + #first })
  local tip = GitFixture.loose_commit(root, { { "100644", "one", one_oid }, { "100644", "two", two_oid } })
  local pack, count = assert(Git.open(root)):pack({ tip }, {})
  assert(pack ~= nil and count == 4, tostring(count))
  local other = tmp .. "/other"
  empty(other)
  local copy = assert(Git.open(other))
  local n, why = copy:index_pack(pack)
  assert(n == 4, tostring(why))
  assert(assert(copy:read(one_oid)).data == one and assert(copy:read(two_oid)).data == two)
end

--- Where a pack's index gives an entry another object's name, a delta on that entry is not sent as one on that object.
local function test_pack_sends_no_delta_on_a_misnamed_base(tmp: string)
  local root = tmp .. "/repo"
  empty(root)
  local under, other, top = string.rep("a line\n", 10), string.rep("b line\n", 10), string.rep("a line\n", 10) .. "x\n"
  local other_oid = GitFixture.loose(root, "blob", other)
  local top_oid = Codec.hex(Hash.digest("unsafe-sha1", "blob " .. tostring(#top) .. "\0" .. top))
  local first = entry_header(3, #under) .. stored_stream(under)
  local change = delta(under, 70, "x\n")
  local body = "PACK" .. be32(2) .. be32(2) .. first .. entry_header(6, #change) .. string.char(#first) ..
    stored_stream(change)
  install(root, body .. Hash.digest("unsafe-sha1", body), { [other_oid] = 12, [top_oid] = 12 + #first })
  local tip = GitFixture.loose_commit(root, { { "100644", "b", other_oid }, { "100644", "t", top_oid } })
  local pack, count = assert(Git.open(root)):pack({ tip }, {})
  assert(pack ~= nil and count == 4, tostring(count))
  empty(tmp .. "/other")
  local copy = assert(Git.open(tmp .. "/other"))
  local n, why = copy:index_pack(pack)
  assert(n == 4, tostring(why))
  assert(assert(copy:read(top_oid)).data == top and assert(copy:read(other_oid)).data == other)
end

local function reply(status: string, kind: string, body: string): string
  return "HTTP/1.1 " .. status .. "\r\nContent-Type: " .. kind .. "\r\nContent-Length: " ..
    tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body
end

local function pkt(line: string): string
  return ("%04x"):format(#line + 4) .. line
end

local ZERO <const> = string.rep("0", 40)
local CAPS <const> = "report-status atomic delete-refs ofs-delta agent=git/github-g0"

--- A receive-pack advertisement of `refs` (name, oid pairs), as GitHub
--- sends one; an empty repository's when there are none.
local function advertised(refs: {{string}}): string
  local lines: mut {string} = { pkt("# service=git-receive-pack\n"), "0000" }
  if #refs == 0 then
    lines[#lines + 1] = pkt(ZERO .. " capabilities^{}\0" .. CAPS .. "\n")
  end
  for i, r in ipairs(refs) do
    lines[#lines + 1] = pkt(r[2]! .. " " .. r[1]! .. (if i == 1 then "\0" .. CAPS else "" end) .. "\n")
  end
  lines[#lines + 1] = "0000"
  return reply("200 OK", "application/x-git-receive-pack-advertisement", table.concat(lines))
end

local function report(lines: {string}): string
  local out: mut {string} = {}
  for _, line in ipairs(lines) do
    out[#out + 1] = pkt(line .. "\n")
  end
  out[#out + 1] = "0000"
  return reply("200 OK", "application/x-git-receive-pack-result", table.concat(out))
end

--- Pushes `updates` from a copy of the scratch repository at `tmp`
--- against `script`; what each request wrote goes to `sent`.
local function push(tmp: string, updates: {Git.Update}, script: {string},
                    sent?: mut {string}): (true) | (nil, Failure)
  assert(Fs.mkdirs(tmp))
  local repo = assert(Git.open(scratch(tmp)))
  return repo:push(URL, updates, { timeout_ns = Clock.seconds(30), script = script, sent = sent,
    headers = { Authorization = "Basic eC1hY2Nlc3MtdG9rZW46dA==" } })
end

--- The commands a receive-pack request sends and how many objects its
--- pack holds.
local function request_of(sent: string): ({string}, integer)
  local body = sent:match("\r\n\r\n(.*)$")
  assert(body ~= nil, "no body in " .. sent:sub(1, 200))
  local commands: mut {string} = {}
  local at = 1
  while body:sub(at, at + 3) ~= "0000" do
    local n = math.tointeger(tonumber(body:sub(at, at + 3), 16))!
    commands[#commands + 1] = body:sub(at + 4, at + n - 1)
    at = at + n
  end
  local pack = body:sub(at + 4)
  assert(pack:sub(1, 4) == "PACK", "no pack after the commands")
  return commands, (string.unpack(">I4", pack, 9))
end

--- `classical` reaches Http: a TLS server that ends the connection at the
--- ClientHello (a script's empty reply over https) fails a strict push
--- with the opt-in named, and a classical one without it.
local function test_push_passes_classical_to_http(tmp: string)
  assert(Fs.mkdirs(tmp))
  local repo = assert(Git.open(scratch(tmp)))
  local target = "https://cosmic.test/owner/repo.git"
  local updates: {Git.Update} = { { ref = "refs/heads/agent/x", new = "main" } }
  local _, strict = repo:push(target, updates, { timeout_ns = Clock.seconds(30), script = { "" } })
  assert(tostring(strict):find("classical = true", 1, true) ~= nil, tostring(strict))
  local _, classical = repo:push(target, updates, { timeout_ns = Clock.seconds(30), script = { "" }, classical = true })
  local plain = tostring(classical)
  assert((plain:find("ended or reset the connection", 1, true) ~= nil or plain:find("left during the handshake", 1, true) ~= nil) and
      plain:find("classical", 1, true) == nil, plain)
end

--- A push to an empty remote, and one that moves a ref, are done when
--- the remote reports each ref set.
local function test_push_sets_refs_the_remote_reports_set(tmp: string)
  local sent: mut {string} = {}
  local ok, why = push(tmp .. "/a", { { ref = "refs/heads/agent/x", new = "main" } }, {
    advertised({}), report({ "unpack ok", "ok refs/heads/agent/x" }),
  }, sent)
  assert(ok, tostring(why))
  assert(sent[1]!:find("^GET /owner/repo.git/info/refs%?service=git%-receive%-pack ") ~= nil, sent[1]!)
  assert(sent[2]!:find("^POST /owner/repo.git/git%-receive%-pack ") ~= nil, sent[2]!)
  assert(sent[2]!:find("Authorization: Basic eC1hY2Nlc3MtdG9rZW46dA==\r\n", 1, true) ~= nil, sent[2]!)
  local commands, count = request_of(sent[2]!)
  assert(#commands == 1 and commands[1] == ZERO .. " " .. THIRD .. " refs/heads/agent/x\0report-status agent=git/cosmic",
    commands[1])
  assert(count == #ALL_OF_THIRD, tostring(count))
  -- Moving a ref sends what the remote's refs do not reach.
  sent = {}
  ok, why = push(tmp .. "/b", { { ref = "refs/heads/main", new = "main", old = SECOND } }, {
    advertised({ { "refs/heads/main", SECOND } }), report({ "unpack ok", "ok refs/heads/main" }),
  }, sent)
  assert(ok, tostring(why))
  commands, count = request_of(sent[2]!)
  assert(commands[1] == SECOND .. " " .. THIRD .. " refs/heads/main\0report-status agent=git/cosmic", commands[1])
  assert(count == #THIRD_ONLY, tostring(count))
  -- So does what the remote holds through its alternates, and several
  -- refs go together.
  sent = {}
  ok, why = push(tmp .. "/c", { { ref = "refs/heads/a", new = "main" }, { ref = "refs/heads/b", new = "main~1" } }, {
    advertised({ { ".have", SECOND } }), report({ "unpack ok", "ok refs/heads/a", "ok refs/heads/b" }),
  }, sent)
  assert(ok, tostring(why))
  commands, count = request_of(sent[2]!)
  assert(#commands == 2 and commands[1] == ZERO .. " " .. THIRD .. " refs/heads/a\0report-status atomic agent=git/cosmic" and
      commands[2] == ZERO .. " " .. SECOND .. " refs/heads/b", table.concat(commands, " | "))
  assert(count == #THIRD_ONLY, tostring(count))
  -- A ref the remote has at `new` already sends nothing: one reply only,
  -- whatever `old` said, so a push tried again is done.
  for i, old in ipairs({ THIRD, SECOND }) do
    ok, why = push(tmp .. "/d" .. tostring(i), { { ref = "refs/heads/main", new = THIRD, old = old } }, {
      advertised({ { "refs/heads/main", THIRD } }),
    })
    assert(ok, tostring(why))
  end
  ok, why = push(tmp .. "/e", { { ref = "refs/heads/main", new = THIRD } }, { advertised({ { "refs/heads/main", THIRD } }) })
  assert(ok, tostring(why))
end

local function refused(tmp: string, updates: {Git.Update}, script: {string}, want: string)
  local ok, why = push(tmp, updates, script)
  assert(ok == nil, "the push was not refused; want " .. want)
  assert(tostring(why):find(want, 1, true) ~= nil, tostring(why))
end

--- What the remote has decides: a ref that moved, or that exists when
--- the update expects none, is refused before anything is sent.
local function test_push_refuses_a_ref_the_remote_moved(tmp: string)
  refused(tmp .. "/a", { { ref = "refs/heads/main", new = "main", old = FIRST } },
    { advertised({ { "refs/heads/main", SECOND } }) },
    "refs/heads/main is at " .. SECOND .. " on " .. URL .. ", not " .. FIRST)
  refused(tmp .. "/b", { { ref = "refs/heads/main", new = "main~2" } },
    { advertised({ { "refs/heads/main", SECOND } }) }, "refs/heads/main is on " .. URL .. " already")
  refused(tmp .. "/c", { { ref = "refs/heads/main", new = "main", old = SECOND } },
    { advertised({}) }, "refs/heads/main is not on " .. URL)
  refused(tmp .. "/d", { { ref = "main", new = "main" } }, { advertised({}) }, "not a full ref name: main")
  refused(tmp .. "/e", { { ref = "refs/heads/a", new = "main" }, { ref = "refs/heads/a", new = "main~1" } },
    { advertised({}) }, "refs/heads/a is in the updates twice")
end

--- Several updates go only to a remote that sets them all or none.
local function test_push_refuses_several_updates_without_atomic(tmp: string)
  refused(tmp, { { ref = "refs/heads/a", new = "main" }, { ref = "refs/heads/b", new = "main~1" } }, {
    reply("200 OK", "application/x-git-receive-pack-advertisement",
      pkt("# service=git-receive-pack\n") .. "0000" .. pkt(ZERO .. " capabilities^{}\0report-status\n") .. "0000"),
  }, "does not offer atomic")
end

--- Credentials in the URL would reach every error that names it.
local function test_push_refuses_credentials_in_the_url(tmp: string)
  assert(Fs.mkdirs(tmp))
  local repo = assert(Git.open(scratch(tmp)))
  local ok, why = repo:push("https://x-access-token:SECRET@cosmic.test/o/r.git",
    { { ref = "refs/heads/a", new = "main" } }, { timeout_ns = Clock.seconds(30), script = {} })
  assert(ok == nil and tostring(why):find("https://cosmic.test/o/r.git has credentials in its URL", 1, true) ~= nil,
    tostring(why))
  assert(tostring(why):find("SECRET", 1, true) == nil, tostring(why))
end

--- What the remote reports after the pack: a ref it refused, a pack it
--- could not unpack, a ref it did not name.
local function test_push_names_what_the_remote_refused(tmp: string)
  local one: {Git.Update} = { { ref = "refs/heads/agent/x", new = "main" } }
  refused(tmp .. "/a", one, { advertised({}), report({ "unpack ok", "ng refs/heads/agent/x protected branch" }) },
    "refused refs/heads/agent/x (protected branch)")
  refused(tmp .. "/d", one, { advertised({}), report({ "unpack ok", "ng refs/heads/agent/x" }) },
    "refused refs/heads/agent/x (no reason given)")
  refused(tmp .. "/b", one, { advertised({}), report({ "unpack index-pack failed" }) },
    "could not unpack the push: unpack index-pack failed")
  refused(tmp .. "/c", one, { advertised({}), report({ "unpack ok" }) }, "refs/heads/agent/x (no report)")
  refused(tmp .. "/e", one, { advertised({}), reply("500 Internal Server Error", "application/x-git-receive-pack-result",
    "0000") }, URL .. " answered the push with status 500")
end

--- A server that is not git's smart HTTP, or that turns the
--- credentials away, is named as such.
local function test_push_names_a_server_it_cannot_push_to(tmp: string)
  local one: {Git.Update} = { { ref = "refs/heads/agent/x", new = "main" } }
  refused(tmp .. "/a", one, { reply("401 Unauthorized", "text/plain", "no") }, "refused the credentials")
  refused(tmp .. "/h", one, { reply("500 Internal Server Error", "text/plain", "no") }, "answered status 500")
  refused(tmp .. "/b", one, { reply("200 OK", "text/plain", "ref: refs/heads/main\n") },
    "is not a git smart-HTTP server")
  refused(tmp .. "/c", one, { reply("200 OK", "application/x-git-receive-pack-advertisement", "zzzz") },
    "is not pkt-lines at byte 1")
  refused(tmp .. "/e", one, { reply("200 OK", "application/x-git-receive-pack-advertisement", "0003") },
    "is not pkt-lines at byte 1")
  refused(tmp .. "/f", one, { reply("200 OK", "application/x-git-receive-pack-advertisement",
    pkt("# service=git-receive-pack\n") .. "0000" .. pkt(SECOND .. " refs/heads/main\0" .. CAPS .. "\n") ..
      pkt("shallow " .. FIRST .. "\n") .. "0000") }, "is a shallow repository")
  refused(tmp .. "/g", one, { "HTTP/1.1 301 Moved\r\nLocation: https://elsewhere.test/r.git/info/refs\r\n" ..
      "Content-Length: 0\r\nConnection: close\r\n\r\n" }, "redirects to https://elsewhere.test/r.git/info/refs")
  refused(tmp .. "/d", one, {
    reply("200 OK", "application/x-git-receive-pack-advertisement",
      pkt("# service=git-receive-pack\n") .. "0000" .. pkt(ZERO .. " capabilities^{}\0atomic\n") .. "0000"),
  }, "does not offer report-status")
end

--- A remote's URL is its pushurl, else its url.
local function test_remote_url_prefers_pushurl(tmp: string)
  local root = scratch(tmp)
  local config = assert(Fs.read(root .. "/.git/config"))
  assert(Fs.write(root .. "/.git/config", config .. "[remote \"origin\"]\n\turl = https://a.test/r.git\n" ..
      "[remote \"Up\"]\n\turl = https://b.test/r.git\n\tpushurl = https://c.test/r.git\n"))
  local repo = assert(Git.open(root))
  assert(repo:remote_url("origin") == "https://a.test/r.git", tostring(repo:remote_url("origin")))
  assert(repo:remote_url("Up") == "https://c.test/r.git", tostring(repo:remote_url("Up")))
  assert(repo:remote_url("up") == nil and repo:remote_url("none") == nil)
end

--- `insteadOf` rewrites a remote's URL by the longest prefix that starts
--- it, for fetch and push; `pushInsteadOf` rewrites the url for a push
--- alone, and not an explicit pushurl, as git does.
local function test_remote_urls_follow_instead_of(tmp: string)
  local root = scratch(tmp)
  local config = assert(Fs.read(root .. "/.git/config"))
  assert(Fs.write(root .. "/.git/config", config ..
      "[url \"https://github.com/\"]\n\tinsteadOf = gh:\n\tinsteadOf = git@github.com:\n" ..
      "[url \"https://mirror.test/whilp/\"]\n\tinsteadOf = gh:whilp/\n" ..
      "[url \"https://push.test/\"]\n\tpushInsteadOf = https://mirror.test/\n" ..
      "[remote \"origin\"]\n\turl = git@github.com:owner/r.git\n" ..
      "[remote \"mine\"]\n\turl = gh:whilp/r.git\n" ..
      "[remote \"other\"]\n\turl = gh:whilp/r.git\n\tpushurl = gh:a/r.git\n" ..
      "[remote \"plain\"]\n\turl = https://plain.test/r.git\n" ..
      "[remote \"mirrored\"]\n\turl = https://mirror.test/x.git\n" ..
      "[remote \"two\"]\n\turl = https://first.test/r.git\n\turl = https://second.test/r.git\n"))
  local repo = assert(Git.open(root))
  local function both(name: string, fetch: string, pushes: string)
    assert(repo:fetch_url(name) == fetch, name .. " fetches from " .. tostring(repo:fetch_url(name)))
    assert(repo:remote_url(name) == pushes, name .. " pushes to " .. tostring(repo:remote_url(name)))
  end
  both("origin", "https://github.com/owner/r.git", "https://github.com/owner/r.git")
  -- The longer prefix wins; pushInsteadOf matches the url as written.
  both("mine", "https://mirror.test/whilp/r.git", "https://mirror.test/whilp/r.git")
  both("other", "https://mirror.test/whilp/r.git", "https://github.com/a/r.git")
  both("plain", "https://plain.test/r.git", "https://plain.test/r.git")
  both("mirrored", "https://mirror.test/x.git", "https://push.test/x.git")
  -- The first url is the one fetched from and pushed to.
  both("two", "https://first.test/r.git", "https://first.test/r.git")
  assert(repo:fetch_url("none") == nil)
end

--- The remote's refs come from the first request alone, and the refusals are push's own.
local function test_remote_refs_reads_the_advertisement(tmp: string)
  assert(Fs.mkdirs(tmp))
  local repo = assert(Git.open(scratch(tmp)))
  local sent: mut {string} = {}
  local function opts(script: {string}): Git.PushOptions
    return { timeout_ns = Clock.seconds(30), script = script, sent = sent }
  end
  local refs = assert(repo:remote_refs(URL, opts({ advertised({ { "refs/heads/a", SECOND }, { "refs/heads/b", THIRD } }) })))
  assert(refs["refs/heads/a"] == SECOND and refs["refs/heads/b"] == THIRD and refs["refs/heads/c"] == nil)
  assert(#sent == 1 and sent[1]!:find("^GET /owner/repo.git/info/refs%?service=git%-receive%-pack ") ~= nil, sent[1]!)
  local none = assert(repo:remote_refs(URL, opts({ advertised({}) })))
  assert(next(none) == nil)
  local ok, why = repo:remote_refs(URL, opts({ reply("404 Not Found", "text/plain", "no") }))
  assert(ok == nil and tostring(why):find("refused the credentials, or there is no such repository (status 404)", 1, true) ~= nil,
    tostring(why))
  ok, why = repo:remote_refs("https://x:SECRET@cosmic.test/o/r.git", opts({}))
  assert(ok == nil and tostring(why):find("has credentials in its URL", 1, true) ~= nil and tostring(why):find("SECRET", 1, true) == nil,
    tostring(why))
end
