--- cosmic.git's fetch side: packs kept with an index of their own, the
--- smart-HTTP exchange against a remote whose replies are canned
--- (`script`), and a fast-forward of the worktree. The tests run no git
--- and reach no network.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local Hash = require("cosmic.hash")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Test = require("cosmic.test")
local HttpReplyFixture = require("internal.build.http_reply_fixture")

Test.policy{ grants = { { path = "testdata/git", letters = "r" } }, loopback = { "127.0.0.1" } }

--- HEAD, HEAD~1 and HEAD~2 of testdata/git/scratch.
local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local SECOND <const> = "b3209d672ef8550a275cec65a026cb24b8df9ca0"
local FIRST <const> = "f0f5f8b007a63964697ba58b7f7b0119a6b800f6"
local URL <const> = "http://cosmic.test/owner/repo.git"
local ZERO <const> = string.rep("0", 40)
local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }

local scratch = GitFixture.scratch

local empty = GitFixture.empty

--- Writes `data` as a loose object of `kind` in the store at `root` and
--- returns its oid.
local loose = GitFixture.loose
local loose_commit = GitFixture.loose_commit

--- Makes the repository at `root` one a group shares.
local function share(root: string)
  local config = assert(Fs.read(root .. "/.git/config"))
  assert(Fs.write(root .. "/.git/config", config .. "[core]\n\tsharedRepository = group\n"))
end

local function pkt(line: string): string
  return ("%04x"):format(#line + 4) .. line
end

local reply = HttpReplyFixture.typed

--- An upload-pack advertisement of `refs` (name, oid pairs), HEAD first
--- naming `refs/heads/main`, as GitHub sends one.
local function advertised(refs: {{string}}): string
  local lines: mut {string} = { pkt("# service=git-upload-pack\n"), "0000" }
  for i, r in ipairs(refs) do
    local caps = if i == 1 then "\0multi_ack ofs-delta shallow symref=HEAD:refs/heads/main agent=git/github-g0" else "" end
    lines[#lines + 1] = pkt(r[2]! .. " " .. r[1]! .. caps .. "\n")
  end
  lines[#lines + 1] = "0000"
  return reply("200 OK", "application/x-git-upload-pack-advertisement", table.concat(lines))
end

local function packed(pack: string): string
  return reply("200 OK", "application/x-git-upload-pack-result", pkt("NAK\n") .. pack)
end

--- The pack header and entry header of one object, and a pack's trailer.
local function entry_header(code: integer, size: integer): string
  local bytes: mut {integer} = {}
  local b = (code << 4) | (size & 15)
  size = size >> 4
  while size > 0 do
    bytes[#bytes + 1] = b | 0x80
    b = size & 0x7f
    size = size >> 7
  end
  bytes[#bytes + 1] = b
  return string.char(table.unpack(bytes))
end

local function seal(body: {string}, count: integer): string
  local data = "PACK" .. string.pack(">I4I4", 2, count) .. table.concat(body)
  return data .. Hash.digest("unsafe-sha1", data)
end

local blob_oid = GitFixture.blob_oid

--- A delta that copies all of `base` and adds `more`.
local function delta(base: string, more: string): string
  local function size(n: integer): string
    local out: mut {integer} = {}
    repeat
      local b = n & 0x7f
      n = n >> 7
      out[#out + 1] = if n > 0 then b | 0x80 else b end
    until n == 0
    return string.char(table.unpack(out))
  end
  -- Copy: offset 0 (no offset bytes), size in one byte.
  return size(#base) .. size(#base + #more) .. string.char(0x90, #base) .. string.char(#more) .. more
end

--- A pack of a whole history, kept in an empty store, reads back whole,
--- and its index names each entry's CRC-32 as git's does.
local function test_index_pack_keeps_a_pack_that_reads_back(tmp: string)
  local repo = assert(Git.open(scratch(tmp)))
  local pack, count = repo:pack({ "main" }, {})
  assert(pack ~= nil, tostring(count))
  local other = tmp .. "/other"
  empty(other)
  local copy = assert(Git.open(other))
  local n, why = copy:index_pack(pack)
  assert(n == count, tostring(why))
  for _, c in ipairs(assert(repo:log({ from = THIRD }))) do
    local want, got = assert(repo:read(c.oid)), assert(copy:read(c.oid))
    assert(got.data == want.data, c.oid)
    local files = assert(repo:files(c.oid))
    for path, e in pairs(files) do
      assert(copy:has(e.oid), path)
    end
  end
  local name = other .. "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20))
  assert(Fs.read(name .. ".pack") == pack)
  local idx = assert(Fs.read(name .. ".idx"))
  assert(idx:sub(1, 8) == "\255tOc" .. string.pack(">I4", 2))
  assert(idx:sub(-20) == Hash.digest("unsafe-sha1", idx:sub(1, -21)), "index checksum")
  assert(idx:sub(-40, -21) == pack:sub(-20), "index names its pack")
  -- Kept again, nothing changes.
  n, why = copy:index_pack(pack)
  assert(n == count, tostring(why))
  -- A pack whose checksum is not its bytes' is refused.
  local bad = pack:sub(1, -2) .. string.char((pack:byte(-1)! + 1) % 256)
  local none, trouble = copy:index_pack(bad)
  assert(none == nil and tostring(trouble):find("checksum", 1, true) ~= nil, tostring(trouble))
end

--- Deltas on an entry of the pack, by offset and by name, are resolved.
--- A thin pack, whose delta stands on an object the pack does not hold,
--- is refused and nothing of it kept, whether the store holds the base
--- or not.
local function test_index_pack_resolves_deltas(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local base = "line one\nline two\n"
  local base_oid = blob_oid(base)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local first = entry_header(3, #base) .. zip(base)
  local d1 = delta(base, "three\n")
  -- OFS_DELTA: the base is 12 bytes back from the pack's start, so its
  -- distance is this entry's offset less 12.
  local ofs_at = 12 + #first
  local back = ofs_at - 12
  assert(back < 128)
  local second = entry_header(6, #d1) .. string.char(back) .. zip(d1)
  local d2 = delta(base, "four\n")
  local third = entry_header(7, #d2) .. Codec.unhex(base_oid)! .. zip(d2)
  local n, why = repo:index_pack(seal({ first, second, third }, 3))
  assert(n == 3, tostring(why))
  for _, text in ipairs({ base, base .. "three\n", base .. "four\n" }) do
    local got = assert(repo:read(blob_oid(text)))
    assert(got.kind == "blob" and got.data == text, text)
  end
  -- With nothing kept between passes, each entry is inflated again.
  local again = tmp .. "/again"
  empty(again)
  local other = assert(Git.open(again))
  n, why = other:index_pack(seal({ first, second, third }, 3), { kept = 0 })
  assert(n == 3, tostring(why))
  for _, text in ipairs({ base, base .. "three\n", base .. "four\n" }) do
    assert(assert(other:read(blob_oid(text))).data == text, text)
  end
  local d3 = delta(base, "five\n")
  assert(repo:has(base_oid))
  for _, on in ipairs({ base_oid, blob_oid("absent") }) do
    local none, trouble = repo:index_pack(seal({ entry_header(7, #d3) .. Codec.unhex(on)! .. zip(d3) }, 1))
    assert(none == nil and tostring(trouble):find("a delta's base is not in the pack", 1, true) ~= nil,
      tostring(trouble))
  end
  assert(not repo:has(blob_oid(base .. "five\n")))
  assert(#assert(Fs.list(root .. "/.git/objects/pack")) == 2, "a refused pack was kept")
end

--- A fetch keeps the pack where it starts in the reply, after the lines
--- before it: an offset delta resolves against its base there, kept from
--- the first pass or inflated again.
local function test_fetch_keeps_a_pack_after_the_reply_lines(tmp: string)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local base = string.rep("a", 100)
  local d = delta(base, "b")
  local whole = entry_header(3, #base) .. zip(base)
  local pack = seal({ whole, entry_header(6, #d) .. string.char(#whole) .. zip(d) }, 2)
  for _, kept in ipairs({ 1 << 20, 0 }) do
    local root = tmp .. "/r" .. tostring(kept)
    empty(root)
    local repo = assert(Git.open(root))
    local tip = blob_oid(base .. "b")
    local got, why = repo:fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), limits = { kept = kept },
      script = { advertised({ { "HEAD", tip }, { "refs/heads/main", tip } }), packed(pack) },
    })
    assert(got ~= nil and got.objects == 2, tostring(why))
    assert(assert(repo:read(tip)).data == base .. "b")
    assert(assert(repo:read(blob_oid(base))).data == base)
    local name = root .. "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20))
    assert(Fs.read(name .. ".pack") == pack)
    -- the reply went through a file no path names: none is left beside the pack
    local left: mut {string} = {}
    for _, entry in ipairs(assert(Fs.list(root .. "/.git/objects/pack"))) do
      left[#left + 1] = entry
    end
    table.sort(left)
    assert(table.concat(left, " ") == "pack-" .. Codec.hex(pack:sub(-20)) .. ".idx pack-" .. Codec.hex(pack:sub(-20)) ..
        ".pack", table.concat(left, " "))
  end
  -- a reply cut short fails the fetch and leaves nothing beside the packs either
  local root = tmp .. "/cut"
  empty(root)
  local repo = assert(Git.open(root))
  local tip = blob_oid(base .. "b")
  local cut = packed(pack)
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30),
    script = { advertised({ { "HEAD", tip }, { "refs/heads/main", tip } }), cut:sub(1, #cut - 10) },
  })
  assert(got == nil, "a cut reply was taken")
  assert(tostring(why) ~= "", "a cut reply fails with no reason")
  local listed, _ = Fs.list(root .. "/.git/objects/pack")
  assert(listed == nil or #listed == 0, table.concat(listed or {}, " "))
end

--- How many of this process's descriptors name a staged reply, where
--- /proc tells; 0 elsewhere.
local function open_replies(): integer
  local listed, _ = Fs.list("/proc/self/fd")
  local n = 0
  for _, fd in ipairs(listed or {}) do
    local target, _ = Fs.readlink("/proc/self/fd/" .. fd)
    if target ~= nil and target:find("tmp_reply_", 1, true) ~= nil then n = n + 1 end
  end
  return n
end

--- A reply of many chunks (a blob of random bytes, which deflate does not
--- shrink, past 64 KiB) goes through the staged file whole, and the
--- fetch closes what it opened; a store whose pack directory cannot be
--- made fails before the request for the pack is sent.
local function test_fetch_stages_a_large_reply_and_closes_it(tmp: string)
  local text = assert(Rand.entropy(300 << 10))
  local pack = seal({ entry_header(3, #text) .. assert(Compress.encode("zlib", text)) }, 1)
  local tip = blob_oid(text)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30),
    script = { advertised({ { "HEAD", tip }, { "refs/heads/main", tip } }), packed(pack) },
  })
  assert(got ~= nil and got.objects == 1, tostring(why))
  assert(assert(repo:read(tip)).data == text)
  assert(open_replies() == 0, "the fetch left its staged reply open")
  -- the pack directory is a file: nothing past the advertisement is asked
  local blocked = tmp .. "/blocked"
  empty(blocked)
  assert(Fs.write(blocked .. "/.git/objects/pack", "not a directory\n"))
  local stuck = assert(Git.open(blocked))
  local sent: mut {string} = {}
  local none, refused = stuck:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), sent = sent,
    script = { advertised({ { "HEAD", tip }, { "refs/heads/main", tip } }), packed(pack) },
  })
  assert(none == nil, "a store with no pack directory took a pack")
  assert(tostring(refused):find("objects/pack", 1, true) ~= nil, tostring(refused))
  assert(#sent == 1, "requests sent: " .. tostring(#sent))
  assert(open_replies() == 0, "the refused fetch left its staged reply open")
end

--- A pack read from the staged reply a window (1 MiB) at a time:
--- entries that straddle a window's edge, one longer than a window, and
--- offset and named deltas on small bases between them, inflated again
--- with nothing kept between passes (each read then jumps about), read
--- back as they were sent, and indexed byte for byte as the same pack
--- held as one string is.
local function test_fetch_keeps_a_pack_across_staged_windows(tmp: string)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  --- An offset delta's distance back, as a pack writes it.
  local function back_bytes(n: integer): string
    local out: mut {integer} = { n & 0x7f }
    n = n >> 7
    while n > 0 do
      n = n - 1
      table.insert(out, 1, 0x80 | (n & 0x7f))
      n = n >> 7
    end
    return string.char(table.unpack(out))
  end
  local texts: mut {string} = {}
  local entries: mut {string} = {}
  local at = 12
  local function add(entry: string)
    entries[#entries + 1] = entry
    at = at + #entry
  end
  for i, size in ipairs({ 700 << 10, 700 << 10, 1300 << 10, 700 << 10 }) do
    -- Random bytes, which deflate does not shrink, a MiB at most a draw.
    local text = assert(Rand.entropy(math.min(size, 1 << 20)))
    if size > (1 << 20) then text = text .. assert(Rand.entropy(size - (1 << 20))) end
    texts[#texts + 1] = text
    add(entry_header(3, #text) .. zip(text))
    -- A small base, and a delta on it by offset and one by name.
    local base = "base " .. tostring(i) .. "\n"
    local base_at = at
    add(entry_header(3, #base) .. zip(base))
    local d1 = delta(base, "by offset\n")
    add(entry_header(6, #d1) .. back_bytes(at - base_at) .. zip(d1))
    local d2 = delta(base, "by name\n")
    add(entry_header(7, #d2) .. Codec.unhex(blob_oid(base))! .. zip(d2))
    texts[#texts + 1] = base
    texts[#texts + 1] = base .. "by offset\n"
    texts[#texts + 1] = base .. "by name\n"
  end
  local pack = seal(entries, #entries)
  local tip = blob_oid(texts[1]!)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), limits = { kept = 0 },
    script = { advertised({ { "HEAD", tip }, { "refs/heads/main", tip } }), packed(pack) },
  })
  assert(got ~= nil and got.objects == #texts, tostring(why))
  for _, text in ipairs(texts) do
    assert(assert(repo:read(blob_oid(text))).data == text)
  end
  assert(open_replies() == 0, "the fetch left its staged reply open")
  local whole = tmp .. "/whole"
  empty(whole)
  assert(assert(Git.open(whole)):index_pack(pack) == #texts)
  local name = "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20)) .. ".idx"
  assert(Fs.read(root .. name) == Fs.read(whole .. name), "the two indexes differ")
end

--- A fetch into an empty store wants the ref's commit, keeps the pack the
--- remote sent and moves the tracking ref; a second fetch, with nothing
--- new, makes one request alone.
local function test_fetch_keeps_the_pack_and_moves_the_tracking_ref(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local pack = (assert(source:pack({ THIRD }, {})))
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, {}, {
    timeout_ns = Clock.seconds(30), remote = "origin", sent = sent,
    headers = { Authorization = "Basic eC1hY2Nlc3MtdG9rZW46dA==" },
    script = { advertised({ { "HEAD", THIRD }, { "refs/heads/main", THIRD }, { "refs/heads/old", FIRST } }),
      packed(pack) },
  })
  assert(got ~= nil, tostring(why))
  assert(got.refs["HEAD"] == THIRD and got.head == "refs/heads/main" and got.objects > 0, tostring(got.objects))
  assert(sent[1]!:find("^GET /owner/repo.git/info/refs%?service=git%-upload%-pack ") ~= nil, sent[1]!)
  assert(sent[2]!:find("^POST /owner/repo.git/git%-upload%-pack ") ~= nil, sent[2]!)
  assert(sent[2]!:find("Authorization: Basic eC1hY2Nlc3MtdG9rZW46dA==\r\n", 1, true) ~= nil, sent[2]!)
  local body = sent[2]!:match("\r\n\r\n(.*)$")!
  assert(body:find(pkt("want " .. THIRD .. " ofs-delta agent=git/cosmic\n") .. "0000", 1, true) == 1, body)
  assert(body:sub(-#pkt("done\n")) == pkt("done\n"), body)
  assert(repo:rev("refs/remotes/origin/main") == THIRD)
  assert(repo:has(FIRST) and repo:has(SECOND))
  -- Nothing new: one request, the ref left where it is.
  sent = {}
  got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", sent = sent,
    headers = { ["user-agent"] = "mine" },
    script = { advertised({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }) },
  })
  assert(got ~= nil and got.objects == 0, tostring(why))
  assert(#sent == 1, tostring(#sent))
  assert(sent[1]!:lower():find("user-agent: mine\r\n", 1, true) ~= nil and sent[1]!:find("git/cosmic", 1, true) == nil,
    sent[1]!)
end

--- `classical` reaches Http: a TLS server that ends the connection at the
--- ClientHello (a script's empty reply over https) fails a strict fetch
--- with the opt-in named, and a classical one without it.
local function test_fetch_passes_classical_to_http(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local target = "https://cosmic.test/owner/repo.git"
  local _, strict = repo:fetch(target, {}, { timeout_ns = Clock.seconds(30), script = { "" } })
  assert(tostring(strict):find("classical = true", 1, true) ~= nil, tostring(strict))
  local _, classical = repo:fetch(target, {}, { timeout_ns = Clock.seconds(30), script = { "" }, classical = true })
  local plain = tostring(classical)
  assert((plain:find("ended or reset the connection", 1, true) ~= nil or plain:find("left during the handshake", 1, true) ~= nil) and
      plain:find("classical", 1, true) == nil, plain)
end

--- What a fetch has sends as haves: the store's HEAD, and what the
--- remote has that the store holds.
local function test_fetch_says_what_the_store_has(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local pack = (assert(source:pack({ THIRD }, { SECOND })))
  local root = scratch(tmp, "behind")
  -- The copy's main is at SECOND; THIRD is loose there, so take it out.
  assert(Fs.write(root .. "/.git/refs/heads/main", SECOND .. "\n"))
  assert(Fs.remove(root .. "/.git/objects/" .. THIRD:sub(1, 2) .. "/" .. THIRD:sub(3)))
  local repo = assert(Git.open(root))
  assert(not repo:has(THIRD))
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "up", sent = sent,
    script = { advertised({ { "HEAD", THIRD }, { "refs/heads/main", THIRD }, { "refs/heads/old", FIRST } }),
      packed(pack) },
  })
  assert(got ~= nil, tostring(why))
  local body = sent[2]!:match("\r\n\r\n(.*)$")!
  assert(body:find(pkt("have " .. SECOND .. "\n"), 1, true) ~= nil, body)
  assert(body:find(pkt("have " .. FIRST .. "\n"), 1, true) ~= nil, body)
  assert(repo:rev("refs/remotes/up/main") == THIRD)
  assert(assert(repo:commit_info(THIRD)).parents[1] == SECOND)
end

--- A ref the remote lacks, an error it sends, credentials in the URL and
--- a server that is not git's are refused.
local function test_fetch_refuses(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local function refused(refs: {string}, script: {string}, want: string, url?: string)
    local got, why = repo:fetch(url or URL, refs, { timeout_ns = Clock.seconds(30), script = script })
    assert(got == nil, "the fetch was not refused; want " .. want)
    assert(tostring(why):find(want, 1, true) ~= nil, tostring(why))
  end
  refused({ "refs/heads/nope" }, { advertised({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }) },
    "refs/heads/nope is not on " .. URL)
  refused({ "main" }, {}, "not a full ref name, refs/heads/* or a commit's full hash: main")
  refused({}, { advertised({ { "HEAD", THIRD } }),
    reply("200 OK", "application/x-git-upload-pack-result", pkt("ERR upload-pack: not our ref\n")) },
    "refused the fetch: upload-pack: not our ref")
  refused({}, {}, "has credentials in its URL", "https://me:secret@cosmic.test/r.git")
  refused({}, { reply("200 OK", "text/html", "<html></html>") }, "is not a git smart-HTTP server")
  refused({}, { reply("404 Not Found", "text/plain", "") }, "no such repository")
  refused({}, { advertised({ { "HEAD", THIRD } }), reply("500 Internal Server Error",
    "application/x-git-upload-pack-result", "0000") }, URL .. " answered the fetch with status 500")
end

--- An upload-pack advertisement as `advertised` makes one, with `caps`
--- in place of its capabilities and `more` lines (shallow ones) after
--- the refs.
local function advertised_with(refs: {{string}}, caps: string, more?: string): string
  local lines: mut {string} = { pkt("# service=git-upload-pack\n"), "0000" }
  for i, r in ipairs(refs) do
    lines[#lines + 1] = pkt(r[2]! .. " " .. r[1]! .. (if i == 1 then "\0" .. caps else "" end) .. "\n")
  end
  lines[#lines + 1] = (more or "") .. "0000"
  return reply("200 OK", "application/x-git-upload-pack-advertisement", table.concat(lines))
end

--- A pack of the commit `oid` and its whole tree, without its parents:
--- what a server sends for a fetch cut at depth 1.
local function cut_pack(source: Git.Repo, oid: string): string
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local codes: {string:integer} = { commit = 1, tree = 2, blob = 3, tag = 4 }
  local body: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local function put(name: string)
    if seen[name] == true then return end
    seen[name] = true
    local o = assert(source:read(name))
    local entry = entry_header(codes[o.kind]!, #o.data) .. zip(o.data)
    body[#body + 1] = entry
  end
  local function walk(tree: string)
    put(tree)
    for _, e in ipairs(assert(source:tree(tree))) do
      if e.mode == "40000" then walk(e.oid) else put(e.oid) end
    end
  end
  put(oid)
  walk(assert(source:commit_info(oid)).tree)
  return seal(body, #body)
end

local function packed_after(lines: string, pack: string): string
  return reply("200 OK", "application/x-git-upload-pack-result", lines .. pkt("NAK\n") .. pack)
end

local CAPS <const> = "multi_ack ofs-delta shallow include-tag symref=HEAD:refs/heads/main agent=git/github-g0"

--- `depth` cuts the history: the request says `deepen`, the server's
--- `shallow` line makes the store shallow at that commit, and a deeper
--- fetch later uncuts it, the store whole again; a cut the server makes
--- unasked, or an uncut without the parents, is refused.
local function test_fetch_cuts_and_deepens_the_history(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  share(root)
  local repo = assert(Git.open(root))
  local refs = { { "HEAD", THIRD }, { "refs/heads/main", THIRD } }
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", depth = 1, sent = sent,
    script = { advertised_with(refs, CAPS), packed_after(pkt("shallow " .. THIRD .. "\n") .. "0000", cut_pack(source, THIRD)) },
  })
  assert(got ~= nil, tostring(why))
  local body = sent[2]!:match("\r\n\r\n(.*)$")!
  assert(body:find(pkt("want " .. THIRD .. " ofs-delta agent=git/cosmic shallow include-tag\n"), 1, true) == 1, body)
  assert(body:find(pkt("deepen 1\n") .. "0000", 1, true) ~= nil, body)
  assert(repo:shallow() and Fs.read(root .. "/.git/shallow") == THIRD .. "\n")
  assert((assert(Fs.stat(root .. "/.git/shallow")).mode & 0x1B0) == 0x1B0, "shallow is not the group's")
  assert((assert(Fs.stat(root .. "/.git/objects/pack")).mode & 0x1F8) == 0x1F8, "objects/pack is not the group's")
  assert(repo:rev("refs/remotes/origin/main") == THIRD and not repo:has(SECOND))
  assert(#assert(repo:log({ from = THIRD })) == 1)
  -- An uncut whose parents the pack lacks is refused, and the cut stays.
  sent = {}
  local _, lacking = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), depth = 5, sent = sent,
    script = { advertised_with(refs, CAPS), packed_after(pkt("unshallow " .. THIRD .. "\n") .. "0000", seal({}, 0)),
      packed_after(pkt("unshallow " .. THIRD .. "\n") .. "0000", seal({}, 0)) },
  })
  assert(#sent == 3, "requests sent: " .. tostring(#sent))
  assert(tostring(lacking):find("uncut " .. THIRD .. " but sent no parents", 1, true) ~= nil, tostring(lacking))
  assert(Fs.read(root .. "/.git/shallow") == THIRD .. "\n")
  -- Its pack was never kept.
  local empty_pack = root .. "/.git/objects/pack/pack-" .. Codec.hex(seal({}, 0):sub(-20))
  assert(not assert(Fs.status(empty_pack .. ".idx")).exists and not assert(Fs.status(empty_pack .. ".pack")).exists)
  -- Deeper: the request names the cut and asks again for what the store has.
  sent = {}
  got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), depth = 5, sent = sent,
    script = { advertised_with(refs, CAPS),
      packed_after(pkt("unshallow " .. THIRD .. "\n") .. "0000", (assert(source:pack({ SECOND }, {})))) },
  })
  assert(got ~= nil, tostring(why))
  body = sent[2]!:match("\r\n\r\n(.*)$")!
  assert(body:find(pkt("shallow " .. THIRD .. "\n") .. pkt("deepen 5\n") .. "0000", 1, true) ~= nil, body)
  assert(not repo:shallow() and not assert(Fs.status(root .. "/.git/shallow")).exists)
  assert(#assert(repo:log({ from = THIRD })) == 3)
  -- A cut the fetch did not ask for is refused.
  local other = tmp .. "/o"
  empty(other)
  local _, unasked = assert(Git.open(other)):fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30),
    script = { advertised_with(refs, CAPS), packed_after(pkt("shallow " .. THIRD .. "\n") .. "0000", cut_pack(source, THIRD)) },
  })
  assert(tostring(unasked):find("sent a shallow line the fetch did not ask for", 1, true) ~= nil, tostring(unasked))
  -- A depth below 1, and one a server without `shallow` cannot serve.
  local _, low = repo:fetch(URL, {}, { timeout_ns = Clock.seconds(30), depth = 0 })
  assert(tostring(low):find("depth is from 1", 1, true) ~= nil, tostring(low))
  local _, unable = assert(Git.open(other)):fetch(URL, {}, {
    timeout_ns = Clock.seconds(30), depth = 1, script = { advertised_with(refs, "ofs-delta symref=HEAD:refs/heads/main") },
  })
  assert(tostring(unable):find("cannot fetch a cut history", 1, true) ~= nil, tostring(unable))
end

--- A fetch that is refused touches no pack: another process that keeps
--- the same one has put its `.pack` in place and is about to write the
--- index, and what it fetched must still read after this fetch gives up.
local function test_a_refused_fetch_leaves_the_pack_another_process_keeps(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local blob = ""
  for _, e in ipairs(assert(source:tree(assert(source:commit_info(THIRD)).tree))) do
    if e.mode == "100644" then blob = e.oid end
  end
  local pack = cut_pack(source, THIRD)
  local cut = pkt("shallow " .. THIRD .. "\n")
  local cases: {{ref: string, lines: string, locked: boolean, says: string}} = {
    { ref = THIRD, lines = cut, locked = true, says = "another git process holds the lock" },
    { ref = SECOND, lines = cut, locked = false, says = "sent a pack without " .. SECOND },
    { ref = THIRD, lines = cut .. pkt("shallow " .. blob .. "\n"), locked = false, says = blob .. ", which is no commit" },
    { ref = THIRD, lines = cut .. pkt("unshallow " .. FIRST .. "\n"), locked = false, says = "uncut " .. FIRST },
    { ref = THIRD, lines = pkt("unshallow " .. THIRD .. "\n") .. cut, locked = false, says = "uncut " .. THIRD },
  }
  for i, case in ipairs(cases) do
    -- The rival's files, as its own fetch of the same pack writes them.
    local rival = tmp .. "/rival" .. tostring(i)
    empty(rival)
    local got, why = assert(Git.open(rival)):fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), depth = 1,
      script = { advertised_with({ { "refs/heads/main", THIRD } }, CAPS), packed_after(cut .. "0000", pack) },
    })
    assert(got ~= nil, tostring(why))
    local kept = "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20))
    local root = tmp .. "/r" .. tostring(i)
    empty(root)
    assert(Fs.mkdirs(root .. "/.git/objects/pack"))
    assert(Fs.write(root .. kept .. ".pack", assert(Fs.read(rival .. kept .. ".pack"))))
    local lock = root .. "/.git/shallow.lock"
    if case.locked then assert(Fs.write(lock, "")) end
    local none, refused = assert(Git.open(root)):fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), depth = 1,
      script = { advertised_with({ { "refs/heads/main", case.ref } }, CAPS), packed_after(case.lines .. "0000", pack),
        packed_after(case.lines .. "0000", pack) },
    })
    assert(none == nil and tostring(refused):find(case.says, 1, true) ~= nil, tostring(refused))
    assert(assert(Fs.status(lock)).exists == case.locked, "shallow.lock after: " .. case.says)
    assert(not assert(Fs.status(root .. kept .. ".idx")).exists, "an index was left after: " .. case.says)
    -- The rival goes on: its index, its cut, and a read of what it fetched.
    assert(Fs.write(root .. kept .. ".idx", assert(Fs.read(rival .. kept .. ".idx"))))
    assert(Fs.write(root .. "/.git/shallow", THIRD .. "\n"))
    local read, lost = assert(Git.open(root)):commit_info(THIRD)
    assert(read ~= nil, case.says .. ": " .. tostring(lost))
  end
end

--- A pack that cannot be written leaves `shallow` as it was, unlocked: a
--- cut that named a commit the store lacks would hide the history from
--- each later fetch. Here a directory holds the pack's name.
local function test_fetch_leaves_the_cuts_where_no_pack_can_be_written(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local pack = cut_pack(source, THIRD)
  assert(Fs.mkdirs(root .. "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20)) .. ".pack"))
  local none, why = assert(Git.open(root)):fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), depth = 1,
    script = { advertised_with({ { "refs/heads/main", THIRD } }, CAPS),
      packed_after(pkt("shallow " .. THIRD .. "\n") .. "0000", pack) },
  })
  assert(none == nil, "a pack was kept in place of a directory")
  assert(not assert(Fs.status(root .. "/.git/shallow")).exists, tostring(why))
  assert(not assert(Fs.status(root .. "/.git/shallow.lock")).exists, tostring(why))
end

--- A pack and a cut another process made after this handle read the store
--- count: a server that is told of a cut commit sends its parents without it.
local function test_fetch_sees_a_pack_kept_since_the_last_read(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  -- The handle reads `shallow`, then lists the packs.
  assert(repo:index_pack(seal({}, 0)) == 0)
  assert(not repo:has(THIRD))
  local refs = { { "refs/heads/main", THIRD } }
  assert(assert(Git.open(root)):fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), depth = 1,
    script = { advertised_with(refs, CAPS),
      packed_after(pkt("shallow " .. THIRD .. "\n") .. "0000", cut_pack(source, THIRD)) },
  }))
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), depth = 5, sent = sent,
    script = { advertised_with(refs, CAPS),
      packed_after(pkt("unshallow " .. THIRD .. "\n") .. "0000", (assert(source:pack({ SECOND }, {})))) },
  })
  assert(got ~= nil, tostring(why))
  assert(sent[2]!:find(pkt("shallow " .. THIRD .. "\n"), 1, true) ~= nil, sent[2]!)
  assert(#assert(repo:log({ from = THIRD })) == 3 and not repo:shallow())
end

--- A tip that is in a pack kept since this handle listed the packs is not asked for.
local function test_fetch_asks_for_no_tip_of_a_newer_pack(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  assert(not repo:has(THIRD))
  assert(assert(Git.open(root)):index_pack((assert(source:pack({ THIRD }, {})))))
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), script = { advertised_with({ { "refs/heads/main", THIRD } }, CAPS) },
  })
  assert(got ~= nil and got.objects == 0, tostring(why))
end

--- Fetches main into the repository at `root` from a server on the
--- loopback that sends `replies`, and runs `rival` once the fetch has asked
--- for the pack and before it is sent: what another process does meanwhile.
local function fetch_beside(root: string, replies: {string}, depth: integer?,
                            rival: function()): (Git.Fetched) | (nil, Failure)
  local got, why: Git.Fetched?, Failure?
  local asked = 0
  Poll.run(function()
    Net.with_loopback(function(conn: Net.Conn)
      local request = ""
      while true do
        local head, body = request:match("^(.-\r\n\r\n)(.*)$")
        if head ~= nil and #body! >= math.tointeger(tonumber(head:lower():match("content%-length: (%d+)") or "0"))! then
          break
        end
        local chunk, _ = conn:read(4096)
        if chunk == nil or chunk == false then return end
        request = request .. chunk
      end
      asked = asked + 1
      if asked == 2 then rival() end
      assert(conn:write(replies[asked]!))
    end, function(port: integer)
      got, why = assert(Git.open(root)):fetch("http://127.0.0.1:" .. tostring(port) .. "/r.git", { "refs/heads/main" },
        { timeout_ns = Clock.seconds(30), depth = depth })
    end)
  end)
  assert(asked == 2, "the fetch did not ask for the pack: " .. tostring(why))
  local fetched = got
  if fetched == nil then return nil, why! end
  return fetched
end

--- Two fetches at once of a shallow remote's history both keep it: the
--- commit the other one has just kept is a cut here too.
local function test_two_fetches_from_a_shallow_remote_race(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local replies = { advertised_with({ { "refs/heads/main", THIRD } }, CAPS, pkt("shallow " .. THIRD .. "\n")),
    packed(cut_pack(source, THIRD)) }
  local got, why = fetch_beside(root, replies, nil, function()
    assert(assert(Git.open(root)):fetch(URL, { "refs/heads/main" }, { timeout_ns = Clock.seconds(30), script = replies }))
  end)
  assert(got ~= nil, tostring(why))
  assert(Fs.read(root .. "/.git/shallow") == THIRD .. "\n")
end

--- A fetch does not cut again what another deepened while it ran: the
--- parents that one fetched would hang on no history, for `git gc` to drop.
local function test_a_fetch_keeps_what_another_deepened_meanwhile(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  -- With a new cut too, the old one is looked for under the lock.
  for i, lines in ipairs({ "", pkt("shallow " .. FIRST .. "\n") }) do
    local root = tmp .. "/r" .. tostring(i)
    empty(root)
    local refs = advertised_with({ { "refs/heads/main", THIRD } }, CAPS)
    local function fetch(depth: integer, cuts: string, pack: string): (Git.Fetched) | (nil, Failure)
      return assert(Git.open(root)):fetch(URL, { "refs/heads/main" }, {
        timeout_ns = Clock.seconds(30), depth = depth, script = { refs, packed_after(cuts .. "0000", pack) },
      })
    end
    local cut = cut_pack(source, THIRD)
    assert(fetch(1, pkt("shallow " .. THIRD .. "\n"), cut))
    local none, why = fetch_beside(root, { refs, packed_after(lines .. "0000", cut) }, 1, function()
      assert(fetch(5, pkt("unshallow " .. THIRD .. "\n"), (assert(source:pack({ SECOND }, {})))))
    end)
    assert(none == nil and tostring(why):find("the cut at " .. THIRD .. " went while the fetch ran", 1, true) ~= nil,
      tostring(why))
    local repo = assert(Git.open(root))
    assert(not repo:shallow() and #assert(repo:log({ from = THIRD })) == 3)
    assert(not assert(Fs.status(root .. "/.git/shallow.lock")).exists)
  end
end

--- A held `shallow.lock` refuses the fetch that would change the cuts, and
--- leaves no pack, which git would never clear without its index. A fetch
--- that brings a cut commit again and changes no cut needs no lock.
local function test_only_a_fetch_that_changes_a_cut_needs_its_lock(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local cut = cut_pack(source, THIRD)
  local function fetch(lines: string): (Git.Fetched) | (nil, Failure)
    return assert(Git.open(root)):fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), depth = 1,
      script = { advertised_with({ { "refs/heads/main", THIRD } }, CAPS), packed_after(lines .. "0000", cut) },
    })
  end
  local lock = root .. "/.git/shallow.lock"
  assert(Fs.write(lock, ""))
  local none, why = fetch(pkt("shallow " .. THIRD .. "\n"))
  assert(none == nil and tostring(why):find("another git process holds the lock", 1, true) ~= nil, tostring(why))
  local left = assert(Fs.list(root .. "/.git/objects/pack"))
  assert(#left == 0, table.concat(left, " "))
  assert(Fs.remove(lock))
  assert(fetch(pkt("shallow " .. THIRD .. "\n")))
  assert(Fs.write(lock, ""))
  local got, trouble = fetch("")
  assert(got ~= nil, tostring(trouble))
end

--- A shallow remote's cut is the store's cut too: the fetch keeps a
--- history that ends there and names it in `shallow`.
local function test_fetch_from_a_shallow_remote(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30),
    script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }, CAPS, pkt("shallow " .. THIRD .. "\n")),
      packed(cut_pack(source, THIRD)) },
  })
  assert(got ~= nil, tostring(why))
  assert(Fs.read(root .. "/.git/shallow") == THIRD .. "\n")
  -- A cut the remote names at a commit the store holds whole is not
  -- taken: that history stays whole.
  local whole = assert(Git.open(scratch(tmp, "whole")))
  got, why = whole:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30),
    script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }, CAPS, pkt("shallow " .. SECOND .. "\n")) },
  })
  assert(got ~= nil and not whole:shallow(), tostring(why))
end

--- The store a killed fetch leaves: `oid` with its tree, uncut, its
--- parents absent, and no ref at it.
local function killed_store(root: string, source: Git.Repo, oid: string): Git.Repo
  empty(root)
  assert(Fs.write(root .. "/.git/shallow", oid .. "\n"))
  assert(assert(Git.open(root)):index_pack(cut_pack(source, oid)))
  assert(Fs.remove(root .. "/.git/shallow"))
  return assert(Git.open(root))
end

local function tree_entry(mode: string, name: string, oid: string): string
  return mode .. " " .. name .. "\0" .. Codec.unhex(oid)!
end

local function commit_text(tree: string, parents: {string}): string
  local lines: mut {string} = { "tree " .. tree }
  for _, p in ipairs(parents) do
    lines[#lines + 1] = "parent " .. p
  end
  lines[#lines + 1] = "author Test <test@example.com> 1767225900 +0000"
  lines[#lines + 1] = "committer Test <test@example.com> 1767225900 +0000"
  return table.concat(lines, "\n") .. "\n\nmade\n"
end

--- A commit in the store without its parents is no history to move a ref
--- to: the fetch asks for all of it, and is refused, with no ref moved and
--- no pack kept, where the remote still leaves the parents out.
local function test_fetch_asks_again_for_a_commit_without_its_history(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local refs = advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }, CAPS)
  local repo = killed_store(tmp .. "/r", source, THIRD)
  local packs = #assert(Fs.list(tmp .. "/r/.git/objects/pack"))
  local none, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", script = { refs, packed(seal({}, 0)) },
  })
  assert(none == nil and tostring(why):find("object " .. SECOND .. " is not in the store", 1, true) ~= nil, tostring(why))
  assert(repo:rev("refs/remotes/origin/main") == nil, "a ref moved to a commit without its parents")
  assert(#assert(Fs.list(tmp .. "/r/.git/objects/pack")) == packs, "a refused pack was kept")
  local sent: mut {string} = {}
  local got, trouble = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", sent = sent,
    script = { refs, packed((assert(source:pack({ THIRD }, {})))) },
  })
  assert(got ~= nil, tostring(trouble))
  assert(sent[2]!:find("want " .. THIRD, 1, true) ~= nil and sent[2]!:find("have ", 1, true) == nil, sent[2]!)
  assert(repo:rev("refs/remotes/origin/main") == THIRD and #assert(repo:log({ from = THIRD })) == 3)
end

--- A commit without its history, named as a have, has the remote leave
--- that history out: the pack is not kept, and the second request names
--- only what a ref reaches.
local function test_fetch_names_no_have_without_its_history(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local repo = killed_store(tmp .. "/r", source, SECOND)
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", sent = sent,
    script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD }, { "refs/tags/v0", SECOND } }, CAPS),
      packed((assert(source:pack({ THIRD }, { SECOND })))), packed((assert(source:pack({ THIRD }, {})))) },
  })
  assert(got ~= nil, tostring(why))
  assert(#sent == 3 and sent[2]!:find("have " .. SECOND, 1, true) ~= nil and sent[3]!:find("have ", 1, true) == nil,
    table.concat(sent, "\n"))
  assert(#assert(repo:log({ from = "refs/remotes/origin/main" })) == 3 and got.tags["refs/tags/v0"] == SECOND)
end

--- A deeper fetch uncuts a commit a ref is at: the ref does not make its
--- parent's history whole.
local function test_fetch_looks_past_a_cut_it_takes_out(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  killed_store(root, source, SECOND)
  assert(Fs.write(root .. "/.git/shallow", THIRD .. "\n"))
  local repo = assert(Git.open(root))
  assert(repo:index_pack(cut_pack(source, THIRD)))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/refs/heads/main", THIRD .. "\n"))
  local refs = advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }, CAPS)
  local uncut = pkt("unshallow " .. THIRD .. "\n") .. "0000"
  local none, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", depth = 5,
    script = { refs, packed_after(uncut, seal({}, 0)), packed_after(uncut, seal({}, 0)) },
  })
  assert(none == nil and tostring(why):find("object " .. FIRST .. " is not in the store", 1, true) ~= nil, tostring(why))
  assert(Fs.read(root .. "/.git/shallow") == THIRD .. "\n", "the refused fetch took the cut out")
  local got, trouble = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", depth = 5,
    script = { refs, packed_after(uncut, seal({}, 0)), packed_after(uncut, (assert(source:pack({ SECOND }, {})))) },
  })
  assert(got ~= nil, tostring(trouble))
  assert(not repo:shallow() and #assert(repo:log({ from = THIRD })) == 3)
end

--- A pack may name a tree the store holds: one with a part missing is
--- refused, and named by a ref's history, it is not looked into.
local function test_fetch_looks_into_the_trees_a_pack_leaves_out(tmp: string)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  for _, case in ipairs({ { mode = "40000", reached = false }, { mode = "040000", reached = false },
      { mode = "40000", reached = true }, { mode = "040000", reached = true } }) do
    local reached = case.reached
    local root = tmp .. "/r" .. case.mode .. tostring(reached)
    empty(root)
    local gone = blob_oid("gone\n")
    local inner = loose(root, "tree", tree_entry("100644", "gone", gone))
    local middle = loose(root, "tree", tree_entry(case.mode, "inner", inner))
    if reached then
      local base = loose(root, "commit", commit_text(loose(root, "tree", tree_entry(case.mode, "was", middle)), {}))
      assert(Fs.mkdirs(root .. "/.git/refs/heads"))
      assert(Fs.write(root .. "/.git/refs/heads/main", base .. "\n"))
    end
    local top = tree_entry(case.mode, "now", middle)
    local top_oid = Codec.hex(Hash.digest("unsafe-sha1", "tree " .. tostring(#top) .. "\0" .. top))
    local parents: {string} = if reached then { assert(Git.open(root)):rev("HEAD")! } else {} end
    local commit = commit_text(top_oid, parents)
    local tip = Codec.hex(Hash.digest("unsafe-sha1", "commit " .. tostring(#commit) .. "\0" .. commit))
    local pack = packed(seal({ entry_header(1, #commit) .. zip(commit), entry_header(2, #top) .. zip(top) }, 2))
    local repo = assert(Git.open(root))
    local got, why = repo:fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), remote = "origin",
      script = { advertised({ { "HEAD", tip }, { "refs/heads/main", tip } }), pack, pack },
    })
    if reached then
      assert(got ~= nil and repo:rev("refs/remotes/origin/main") == tip, tostring(why))
    else
      assert(got == nil and tostring(why):find("object " .. gone .. " is not in the store", 1, true) ~= nil, tostring(why))
      assert(not repo:has(tip), "a refused pack was kept")
    end
  end
end

--- A followed tag on an object the store had is set only where the store
--- holds all such tags reach, though a ref's own history end early; one
--- the pack brings is set still.
local function test_fetch_follows_no_tag_without_its_history(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  for _, partial in ipairs({ false, true }) do
    local root = tmp .. "/r" .. tostring(partial)
    empty(root)
    assert(assert(Git.open(root)):index_pack((assert(source:pack({ FIRST }, {})))))
    local tree = assert(source:commit_info(FIRST)).tree
    local child = loose(root, "commit", commit_text(tree, { FIRST }))
    local broken = loose(root, "commit", commit_text(tree, { ZERO }))
    assert(Fs.mkdirs(root .. "/.git/refs/heads"))
    assert(Fs.write(root .. "/.git/refs/heads/broken", broken .. "\n"))
    local refs: mut {{string}} = { { "HEAD", SECOND }, { "refs/heads/main", SECOND }, { "refs/tags/child", child },
      { "refs/tags/new", SECOND } }
    if partial then
      refs[#refs + 1] = { "refs/tags/partial", loose(root, "commit", commit_text(tree, { FIRST, ZERO })) }
    end
    local repo = assert(Git.open(root))
    local got, why = repo:fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), remote = "origin",
      script = { advertised_with(refs, CAPS), packed((assert(source:pack({ SECOND }, {})))),
        packed((assert(source:pack({ SECOND }, {})))) },
    })
    assert(got ~= nil, tostring(why))
    assert(got.tags["refs/tags/new"] == SECOND and got.tags["refs/tags/partial"] == nil, "tags")
    assert((got.tags["refs/tags/child"] == child) == (not partial), "the tag on what the store had")
    assert((repo:rev("refs/tags/child") == child) == (not partial) and repo:rev("refs/tags/partial") == nil)
  end
end

--- A shallow remote's cut at a commit the store holds without its parents
--- is the store's cut too.
local function test_fetch_takes_a_shallow_remotes_cut_where_parents_are_absent(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local repo = killed_store(tmp .. "/r", source, THIRD)
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin",
    script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }, CAPS, pkt("shallow " .. THIRD .. "\n")),
      packed(cut_pack(source, THIRD)) },
  })
  assert(got ~= nil and repo:rev("refs/remotes/origin/main") == THIRD, tostring(why))
  assert(Fs.read(tmp .. "/r/.git/shallow") == THIRD .. "\n")
end

--- So is its cut at a commit whose parents the store holds, where the history no ref reaches ends further on: at
--- FIRST here, which the store lacks. One whose whole history is here keeps it.
local function test_fetch_takes_a_shallow_remotes_cut_where_the_history_ends_short(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  -- Another commit on FIRST, and one with no parent.
  local tree = assert(source:commit_info(THIRD)).tree
  local beside = commit_text(tree, { FIRST })
  local alone = commit_text(tree, {})
  local alone_oid = GitFixture.loose(root, "commit", alone)
  local above = commit_text(tree, { alone_oid })
  local above_oid = GitFixture.loose(root, "commit", above)
  local beside_oid = GitFixture.loose(root, "commit", beside)
  assert(Fs.write(root .. "/.git/shallow", SECOND .. "\n"))
  assert(assert(Git.open(root)):index_pack(cut_pack(source, SECOND)))
  assert(assert(Git.open(root)):index_pack(cut_pack(source, THIRD)))
  assert(Fs.remove(root .. "/.git/shallow"))
  local repo = assert(Git.open(root))
  assert(repo:has(THIRD) and repo:has(SECOND) and not repo:has(FIRST))
  local lines = pkt("shallow " .. THIRD .. "\n") .. pkt("shallow " .. beside_oid .. "\n") ..
    pkt("shallow " .. above_oid .. "\n")
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin",
    script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }, CAPS, lines),
      packed(cut_pack(source, THIRD)), packed(cut_pack(source, THIRD)) },
  })
  assert(got ~= nil and repo:rev("refs/remotes/origin/main") == THIRD, tostring(why))
  local cuts = { THIRD, beside_oid }
  table.sort(cuts)
  local kept = assert(Fs.read(root .. "/.git/shallow"))
  assert(kept == table.concat(cuts, "\n") .. "\n", kept)
end

--- Commits of one second: a have that reaches the tip's parent is walked
--- before it, however many haves there are.
local function test_pack_walks_commits_of_one_second(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local tree = loose(root, "tree", "")
  local function commit(message: string, parents: {string}): string
    return loose(root, "commit", commit_text(tree, parents) .. message)
  end
  local base = commit("base", {})
  local tip = commit("tip", { base })
  local beside = commit("beside", { base })
  local repo = assert(Git.open(root))
  for place = 1, 12 do
    local haves: mut {string} = {}
    for i = 1, 12 do
      haves[#haves + 1] = if i == place then beside else commit("apart " .. tostring(i), {}) end
    end
    local _, count = assert(repo:pack({ tip }, haves))
    assert(count == 1, "the have at " .. tostring(place) .. ", objects packed: " .. tostring(count))
  end
end

--- A pack holds what is beneath a tree whose mode has a zero before it.
local function test_pack_goes_into_a_tree_of_a_padded_mode(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local inner = loose(root, "tree", tree_entry("100644", "x", loose(root, "blob", "x\n")))
  local tip = loose(root, "commit", commit_text(loose(root, "tree", tree_entry("040000", "d", inner)), {}))
  local _, count = assert(assert(Git.open(root)):pack({ tip }, {}))
  assert(count == 4, "objects packed: " .. tostring(count))
end

--- What a ref is at is taken for whole, with one request: HEAD on no
--- branch, and a ref packed under a name that is a directory too.
local function test_fetch_takes_what_a_ref_is_at_for_whole(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  for name, write in pairs({
      head = function(git: string) assert(Fs.write(git .. "/HEAD", THIRD .. "\n")) end,
      packed = function(git: string)
        assert(Fs.mkdirs(git .. "/refs/heads/topic"))
        assert(Fs.write(git .. "/packed-refs", THIRD .. " refs/heads/topic\n"))
        -- A HEAD that names no ref is passed over.
        assert(Fs.write(git .. "/HEAD", "ref: refs/heads/a..b\n"))
      end,
  }) do
    local repo = killed_store(tmp .. "/" .. name, source, THIRD)
    write(tmp .. "/" .. name .. "/.git")
    local sent: mut {string} = {}
    local got, why = repo:fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), sent = sent,
      script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD } }, CAPS) },
    })
    assert(got ~= nil and #sent == 1, name .. ": " .. tostring(why))
  end
end

--- A ref at an object the store lacks does not make it held: the tip is
--- asked for.
local function test_fetch_asks_for_a_tip_a_dangling_ref_is_at(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  local repo = killed_store(root, source, SECOND)
  assert(Fs.write(root .. "/.git/packed-refs", THIRD .. " refs/heads/topic\n"))
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30),
    script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD }, { "refs/tags/v0", SECOND } }, CAPS),
      packed((assert(source:pack({ THIRD }, { SECOND })))), packed((assert(source:pack({ THIRD }, {})))) },
  })
  assert(got ~= nil and #assert(repo:log({ from = THIRD })) == 3, tostring(why))
end

--- The trees of a commit the store holds with no ref at it are looked
--- into, but for those a ref's history shares, met at the commit's parent
--- or at a commit that a ref reaches.
local function test_fetch_looks_into_the_trees_of_a_held_commit(tmp: string)
  for _, reached in ipairs({ false, true }) do
    local root = tmp .. "/r" .. tostring(reached)
    empty(root)
    local gone = blob_oid("gone\n")
    local part = loose(root, "tree", tree_entry("100644", "gone", gone))
    local old = commit_text(loose(root, "tree", tree_entry("40000", "was", part)), {}):gsub("1767225900", "1767225800")
    local base = loose(root, "commit", old)
    local tip = loose(root, "commit", commit_text(loose(root, "tree", tree_entry("40000", "now", part)), { base }))
    if reached then
      -- main is at a child of `base`, so the walk meets `base` from both.
      local main = loose(root, "commit", (commit_text(loose(root, "tree", ""), { base })))
      assert(Fs.mkdirs(root .. "/.git/refs/heads"))
      assert(Fs.write(root .. "/.git/refs/heads/main", main .. "\n"))
    end
    local repo = assert(Git.open(root))
    local got, why = repo:fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), remote = "origin",
      script = { advertised({ { "HEAD", tip }, { "refs/heads/main", tip } }), packed(seal({}, 0)) },
    })
    if reached then
      assert(got ~= nil and repo:rev("refs/remotes/origin/main") == tip, tostring(why))
    else
      assert(got == nil and tostring(why):find("object " .. gone .. " is not in the store", 1, true) ~= nil, tostring(why))
    end
    if reached then
      -- A pack's commit on `base` itself, which a ref reaches and is not at.
      local zip = function(text: string): string return assert(Compress.encode("zlib", text)) end
      local top = tree_entry("40000", "then", part)
      local commit = commit_text(Codec.hex(Hash.digest("unsafe-sha1", "tree " .. tostring(#top) .. "\0" .. top)), { base })
      local oid = Codec.hex(Hash.digest("unsafe-sha1", "commit " .. tostring(#commit) .. "\0" .. commit))
      got, why = repo:fetch(URL, { "refs/heads/main" }, {
        timeout_ns = Clock.seconds(30), remote = "origin",
        script = { advertised({ { "HEAD", oid }, { "refs/heads/main", oid } }),
          packed(seal({ entry_header(1, #commit) .. zip(commit), entry_header(2, #top) .. zip(top) }, 2)) },
      })
      assert(got ~= nil and repo:rev("refs/remotes/origin/main") == oid, tostring(why))
    end
  end
end

--- The remote leaves out what a have should reach, though the store lacks
--- it: a pack that names what neither holds is asked for again, whole.
local function test_fetch_asks_again_for_what_a_have_should_reach(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local repo = killed_store(tmp .. "/r", source, SECOND)
  local side = loose(source.worktree, "commit", commit_text(assert(source:commit_info(FIRST)).tree, { FIRST }))
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, { "refs/heads/side" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", sent = sent,
    script = { advertised_with({ { "refs/heads/side", side }, { "refs/tags/v0", SECOND } }, CAPS),
      packed((assert(source:pack({ side }, { SECOND })))), packed((assert(source:pack({ side }, {})))) },
  })
  assert(got ~= nil and #sent == 3 and repo:rev("refs/remotes/origin/side") == side, tostring(why))
  assert(#assert(repo:log({ from = side })) == 2)
end

--- New commits are walked newest first, whatever the order the refs come
--- in: what a have reaches is not taken for new because the tip's side
--- was walked to its end before.
local function test_pack_walks_commits_newest_first(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local tree = loose(root, "tree", "")
  local function commit(time: integer, parent?: string): string
    local text = commit_text(tree, if parent ~= nil then { parent } else {} end)
    return loose(root, "commit", (text:gsub("1767225900", tostring(1767225900 + time))))
  end
  local trunk: string? = nil
  for i = 1, 40 do
    trunk = commit(i, trunk)
  end
  local tip, other = trunk, trunk
  for i = 1, 40 do
    tip = commit(100 + 2 * i, tip)
    other = commit(101 + 2 * i, other)
  end
  -- Haves on histories of their own, their dates spread over the rest.
  local haves: mut {string} = { other! }
  for i = 1, 60 do
    haves[#haves + 1] = commit(200 + (i * 37) % 61, commit((i * 53) % 197))
  end
  local _, count = assert(assert(Git.open(root)):pack({ tip! }, haves))
  assert(count == 40, "objects packed: " .. tostring(count))
end

--- A pack leaves out what a have reaches as far as it can be read: a have
--- whose own history ends early stops no pack.
local function test_pack_takes_a_have_without_its_history(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local repo = killed_store(tmp .. "/r", source, THIRD)
  local first, count = source:pack({ FIRST }, {})
  assert(repo:index_pack(assert(first)))
  local pack, sent = repo:pack({ FIRST }, { THIRD })
  assert(pack ~= nil and sent == count, tostring(sent))
end

--- Tags: by default with a remote, each tag on an object the store then
--- holds is set, and one the store has elsewhere is held where it is;
--- `"none"` sets none and `"all"` asks for every tag.
local function test_fetch_brings_tags(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local pack = (assert(source:pack({ THIRD }, {})))
  local far = blob_oid("far away\n")
  local refs = { { "HEAD", THIRD }, { "refs/heads/main", THIRD }, { "refs/tags/v1", THIRD }, { "refs/tags/v0", FIRST },
    { "refs/tags/moved", SECOND }, { "refs/tags/far", far } }
  local root = tmp .. "/r"
  empty(root)
  assert(Fs.mkdirs(root .. "/.git/refs/tags"))
  local repo = assert(Git.open(root))
  local none, nwhy = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", tags = "none", script = { advertised_with(refs, CAPS), packed(pack) },
  })
  assert(none ~= nil and next(none.tags) == nil, tostring(nwhy))
  assert(repo:rev("refs/tags/v1") == nil)
  assert(Fs.write(root .. "/.git/refs/tags/moved", FIRST .. "\n"))
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", sent = sent, script = { advertised_with(refs, CAPS) },
  })
  assert(got ~= nil, tostring(why))
  assert(got.tags["refs/tags/v1"] == THIRD and got.tags["refs/tags/v0"] == FIRST and got.tags["refs/tags/far"] == nil, "tags")
  assert(#got.held == 1 and got.held[1] == "refs/tags/moved", tostring(got.held[1]))
  assert(repo:rev("refs/tags/v1") == THIRD and repo:rev("refs/tags/moved") == FIRST)
  assert(repo:rev("refs/tags/far") == nil)
  -- "all" wants a tag's object the store lacks.
  local blob = "far away\n"
  local zip = assert(Compress.encode("zlib", blob))
  sent = {}
  got, why = repo:fetch(URL, {}, {
    timeout_ns = Clock.seconds(30), tags = "all", sent = sent,
    script = { advertised_with(refs, CAPS), packed(seal({ entry_header(3, #blob) .. zip }, 1)) },
  })
  assert(got ~= nil and got.tags["refs/tags/far"] == far, tostring(why))
  local body = sent[2]!:match("\r\n\r\n(.*)$")!
  assert(body:find(pkt("want " .. far .. " ofs-delta agent=git/cosmic\n"), 1, true) == 1, body)
end

--- `prune` with `refs/heads/*` drops each tracking ref, loose or packed,
--- whose branch is gone from the remote, with its reflog; the rest stay.
local function test_fetch_prunes_gone_branches(tmp: string)
  local root = scratch(tmp)
  share(root)
  local repo = assert(Git.open(root))
  local git = root .. "/.git"
  assert(Fs.mkdirs(git .. "/refs/remotes/origin"))
  assert(Fs.mkdirs(git .. "/logs/refs/remotes/origin"))
  assert(Fs.write(git .. "/refs/remotes/origin/main", SECOND .. "\n"))
  assert(Fs.write(git .. "/refs/remotes/origin/gone", FIRST .. "\n"))
  assert(Fs.write(git .. "/logs/refs/remotes/origin/gone", "log\n"))
  assert(Fs.mkdirs(git .. "/refs/remotes/origin/feature"))
  assert(Fs.write(git .. "/refs/remotes/origin/feature/x", FIRST .. "\n"))
  local had = Fs.read(git .. "/packed-refs") or ""
  assert(Fs.write(git .. "/packed-refs", had .. FIRST .. " refs/remotes/origin/packed-gone\n^" .. SECOND .. "\n" ..
      FIRST .. " refs/remotes/other/gone\n"))
  local got, why = repo:fetch(URL, { "refs/heads/*" }, {
    timeout_ns = Clock.seconds(30), remote = "origin", prune = true, tags = "none",
    script = { advertised_with({ { "HEAD", THIRD }, { "refs/heads/main", THIRD }, { "refs/heads/dev", SECOND },
      { "refs/heads/feature", SECOND } }, CAPS) },
  })
  assert(got ~= nil, tostring(why))
  -- feature/x went first, so feature could take its directory's place.
  assert(#got.pruned == 3 and got.pruned[1] == "refs/remotes/origin/feature/x" and got.pruned[2] == "refs/remotes/origin/gone" and
      got.pruned[3] == "refs/remotes/origin/packed-gone", table.concat(got.pruned, " "))
  assert(repo:rev("refs/remotes/origin/feature") == SECOND)
  local packed_now = assert(Fs.read(git .. "/packed-refs"))
  assert(packed_now:find("packed-gone", 1, true) == nil and packed_now:find("^" .. SECOND, 1, true) == nil and
      packed_now:find(FIRST .. " refs/remotes/other/gone\n", 1, true) ~= nil, packed_now)
  assert((assert(Fs.stat(git .. "/packed-refs")).mode & 0x1B0) == 0x1B0, "packed-refs is not the group's")
  assert(repo:rev("refs/remotes/origin/gone") == nil and repo:rev("refs/remotes/origin/packed-gone") == nil)
  assert(not assert(Fs.status(git .. "/logs/refs/remotes/origin/gone")).exists)
  assert(repo:rev("refs/remotes/other/gone") == FIRST)
  assert(repo:rev("refs/remotes/origin/main") == THIRD and repo:rev("refs/remotes/origin/dev") == SECOND)
  local _, unnamed = repo:fetch(URL, { "refs/heads/*" }, { timeout_ns = Clock.seconds(30), prune = true })
  assert(tostring(unnamed):find("needs opts.remote", 1, true) ~= nil, tostring(unnamed))
end

--- A commit asked for by its hash: one the remote advertises, or any
--- when it serves reachable hashes; refused otherwise.
local function test_fetch_by_hash(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local refs = { { "HEAD", THIRD }, { "refs/heads/main", THIRD } }
  local _, refused = repo:fetch(URL, { SECOND }, { timeout_ns = Clock.seconds(30), script = { advertised_with(refs, CAPS) } })
  assert(tostring(refused):find("serves no commit by its hash alone", 1, true) ~= nil, tostring(refused))
  local sent: mut {string} = {}
  local got, why = repo:fetch(URL, { SECOND }, {
    timeout_ns = Clock.seconds(30), depth = 1, sent = sent,
    script = { advertised_with(refs, CAPS .. " allow-reachable-sha1-in-want"),
      packed_after(pkt("shallow " .. SECOND .. "\n") .. "0000", cut_pack(source, SECOND)) },
  })
  assert(got ~= nil and got.refs[SECOND] == SECOND, tostring(why))
  assert(repo:has(SECOND) and not repo:has(THIRD) and repo:shallow())
end

--- A delta that copies all of `base` (up to 65535 bytes) and adds `more`.
local function long_delta(base: string, more: string): string
  local function size(n: integer): string
    local out: mut {integer} = {}
    repeat
      local b = n & 0x7f
      n = n >> 7
      out[#out + 1] = if n > 0 then b | 0x80 else b end
    until n == 0
    return string.char(table.unpack(out))
  end
  return size(#base) .. size(#base + #more) .. string.char(0xB0, #base & 0xFF, #base >> 8) .. string.char(#more) .. more
end

--- A pack of a blob and a chain of `depth` deltas on it, each by name
--- on the one before, the chain's last entry first.
local function reversed_chain(depth: integer): string
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local texts: mut {string} = { "x" }
  for _ = 2, depth + 1 do
    local v = texts[#texts]! .. "y"
    texts[#texts + 1] = v
  end
  local parts: mut {string} = {}
  for i = depth + 1, 2, -1 do
    local d = long_delta(texts[i - 1]!, "y")
    parts[#parts + 1] = entry_header(7, #d) .. Codec.unhex(blob_oid(texts[i - 1]!))! .. zip(d)
  end
  parts[#parts + 1] = entry_header(3, 1) .. zip("x")
  return seal(parts, depth + 1)
end

--- A long chain of deltas, its last first, is resolved. One of 4095 is
--- kept and reads back in a store opened again (no cached bases); one
--- deeper is refused, and nothing is kept.
local function test_index_pack_resolves_a_reversed_chain(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local n, why = repo:index_pack(reversed_chain(3000), { kept = 1000 })
  assert(n == 3001, tostring(why))
  assert(assert(repo:read(blob_oid("x" .. string.rep("y", 3000)))).data == "x" .. string.rep("y", 3000))
  local longest = tmp .. "/longest"
  empty(longest)
  n, why = assert(Git.open(longest)):index_pack(reversed_chain(4095))
  assert(n == 4096, tostring(why))
  local tip = "x" .. string.rep("y", 4095)
  assert(assert(assert(Git.open(longest)):read(blob_oid(tip))).data == tip)
  local deep = tmp .. "/deep"
  empty(deep)
  local other = assert(Git.open(deep))
  local none, trouble = other:index_pack(reversed_chain(4096))
  assert(none == nil and tostring(trouble):find("delta chain too deep", 1, true) ~= nil, tostring(trouble))
  assert(not other:has(blob_oid("x")))
end

--- A stored pack whose entry is a delta on itself, which only a damaged
--- or hostile store holds, ends a read with a refusal, not a loop.
local function test_a_read_refuses_a_stored_delta_cycle(tmp: string)
  local PackIndex = require("internal.cosmic.git_pack_index")
  local root = tmp .. "/r"
  empty(root)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local self_oid = blob_oid("loop")
  local d = delta("loop", "!")
  local planted = seal({ entry_header(7, #d) .. Codec.unhex(self_oid)! .. zip(d) }, 1)
  local name = root .. "/.git/objects/pack/pack-" .. Codec.hex(planted:sub(-20))
  assert(Fs.mkdirs(root .. "/.git/objects/pack"))
  assert(Fs.write(name .. ".pack", planted))
  assert(Fs.write(name .. ".idx", PackIndex.write({ { raw = Codec.unhex(self_oid)!, offset = 12, crc = 0 } },
    planted:sub(-20))))
  local repo = assert(Git.open(root))
  assert(repo:has(self_oid))
  local none, trouble = repo:read(self_oid)
  assert(none == nil and tostring(trouble):find("delta chain too deep", 1, true) ~= nil, tostring(trouble))
end

--- Each bound of index_pack holds where `limits` lowers it to what a
--- small pack reaches, and the pack is kept once it fits: the count of
--- objects, the bytes entries expand to, the bytes of objects made and
--- one chain's live bases. A fetch passes its limits on.
local function test_index_pack_holds_to_its_limits(tmp: string)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local base = string.rep("a", 100)
  local d = delta(base, "b")
  local whole = entry_header(3, #base) .. zip(base)
  -- The delta's base is 12 bytes back, the pack's first entry.
  local pack = seal({ whole, entry_header(6, #d) .. string.char(#whole) .. zip(d) }, 2)
  local function try(name: string, limits: Git.PackLimits): (integer) | (nil, string)
    local root = tmp .. "/" .. name
    empty(root)
    local n, why = assert(Git.open(root)):index_pack(pack, limits)
    if n == nil then return nil, tostring(why) end
    return n
  end
  local function refused(name: string, limits: Git.PackLimits, want: string)
    local n, why = try(name, limits)
    assert(n == nil and why:find(want, 1, true) ~= nil, tostring(why))
  end
  refused("objects", { objects = 1 }, "holds 2 objects, more than the 1 it can")
  assert(try("objects-fit", { objects = 2 }) == 2)
  -- The entries expand to 100 bytes and the delta's.
  refused("inflated", { inflated = 100 + #d - 1 }, "expands to more than " .. tostring(100 + #d - 1) .. " bytes")
  assert(try("inflated-fit", { inflated = 100 + #d }) == 2)
  -- The objects made: the base and the 101 bytes of its delta.
  refused("resolved", { resolved = 200 }, "come to more than 200 bytes")
  assert(try("resolved-fit", { resolved = 201 }) == 2)
  -- The base is live while its delta resolves.
  refused("live", { live = 99 }, "holds more than 99 bytes")
  assert(try("live-fit", { live = 100 }) == 2)
  local root = tmp .. "/fetch"
  empty(root)
  local repo = assert(Git.open(root))
  local got, why = repo:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), limits = { objects = 1 },
    script = { advertised({ { "HEAD", blob_oid(base) }, { "refs/heads/main", blob_oid(base) } }), packed(pack) },
  })
  assert(got == nil and tostring(why):find("more than the 1 it can", 1, true) ~= nil, tostring(why))
end

--- The index format reads back offsets of 2 GiB and more from its
--- large-offset table, which only a pack of that size has: each object
--- is found at its offset, beside one below 2^31.
local function test_pack_index_reads_back_large_offsets()
  local PackIndex = require("internal.cosmic.git_pack_index")
  local objects: {PackIndex.Object} = {
    { raw = string.rep("\1", 20), offset = 12, crc = 1 },
    { raw = string.rep("\2", 20), offset = 0x7FFFFFFF, crc = 2 },
    { raw = string.rep("\3", 20), offset = 0x80000000, crc = 3 },
    { raw = string.rep("\255", 20), offset = (1 << 40) + 5, crc = 4 },
  }
  local idx = PackIndex.write(objects, string.rep("\0", 20))
  local p, why = PackIndex.parse(idx, "/nowhere/pack-x.idx")
  assert(p ~= nil, why)
  assert(p.count == 4 and p.path == "/nowhere/pack-x.pack")
  for _, o in ipairs(objects) do
    assert(PackIndex.find(p, o.raw) == o.offset, tostring(o.offset))
  end
  assert(PackIndex.find(p, string.rep("\4", 20)) == nil)
  -- Two offsets went to the large table, 8 bytes each.
  assert(#idx == 8 + 1024 + 4 * (20 + 4 + 4) + 2 * 8 + 40, tostring(#idx))
  -- An index that names a large offset its table lacks is refused.
  local cut = idx:sub(1, -41 - 8) .. idx:sub(-40)
  local none, trouble = PackIndex.parse(cut, "/nowhere/pack-x.idx")
  assert(none == nil and trouble == "pack index names a large offset it lacks", tostring(trouble))
  local names = assert(PackIndex.names(cut, "/nowhere/pack-x.idx"))
  assert(PackIndex.find(names, objects[3]!.raw) == 0x80000000 and PackIndex.find(names, objects[4]!.raw) == 0)
end

--- The first object read comes from its own place in a pack's index: a
--- malformed offset beside it is not met. What is read is checked by its
--- name, and a delta or a long object is read by the parsed index.
local function test_a_read_of_one_object_reads_only_its_place_in_the_index(tmp: string)
  local PackIndex = require("internal.cosmic.git_pack_index")
  local zip = function(text: string): string return assert(Compress.encode("zlib", text)) end
  local base = "base " .. string.rep("0123456789", 10)
  local d = delta(base, "more\n")
  local whole = entry_header(3, #base) .. zip(base)
  local pack = seal({ whole, entry_header(6, #d) .. string.char(#whole) .. zip(d) }, 2)
  local function store(name: string, at: {string:integer}): Git.Repo
    local root = tmp .. "/" .. name
    empty(root)
    local objects: mut {PackIndex.Object} = {}
    for text, offset in pairs(at) do
      objects[#objects + 1] = { raw = Codec.unhex(blob_oid(text))!, offset = offset, crc = 0 }
    end
    local path = root .. "/.git/objects/pack/pack-0"
    assert(Fs.mkdirs(Fs.dirname(path)))
    assert(Fs.write(path .. ".pack", pack))
    assert(Fs.write(path .. ".idx", PackIndex.write(objects, pack:sub(-20))))
    return assert(Git.open(root))
  end
  local more = base .. "more\n"
  local repo = store("beside", { [base] = 12, bad = 4 })
  local got, why = repo:read(blob_oid(base))
  assert(got ~= nil and got.kind == "blob" and got.data == base, tostring(why))
  got, why = repo:read(blob_oid("bad"))
  assert(got == nil and tostring(why):find("names an offset inside the pack header", 1, true) ~= nil, tostring(why))
  got, why = store("delta", { [base] = 12, [more] = 12 + #whole }):read(blob_oid(more))
  assert(got ~= nil and got.data == more, tostring(why))
  got, why = store("another", { other = 12, [more] = 12 + #whole }):read(blob_oid("other"))
  assert(got == nil and tostring(why):find("its content hashes to another name", 1, true) ~= nil, tostring(why))
  local long = assert(Rand.entropy(70000))
  local root = tmp .. "/long"
  empty(root)
  assert(assert(Git.open(root)):index_pack(seal({ entry_header(3, #long) .. zip(long) }, 1)))
  assert(assert(assert(Git.open(root)):read(blob_oid(long))).data == long)
end

--- A commit whose tree is in neither the pack nor the store is refused,
--- and nothing is kept: a ref moved to it would reach a missing object.
local function test_index_pack_refuses_a_missing_link(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local tree = string.rep("ab", 20)
  local commit = "tree " .. tree .. "\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n"
  local none, trouble = repo:index_pack(seal({ entry_header(1, #commit) .. zip(commit) }, 1))
  assert(none == nil and tostring(trouble):find("neither it nor the store holds, " .. tree, 1, true) ~= nil,
    tostring(trouble))
  local oid = Codec.hex(Hash.digest("unsafe-sha1", "commit " .. tostring(#commit) .. "\0" .. commit))
  assert(not repo:has(oid))
end

local Fuzz = require("cosmic.fuzz")

--- A fetch is total over what a remote sends: an advertisement or a
--- reply damaged, the pack sealed again or not, is refused or fetched,
--- and a fetch that returns holds each commit it names.
local function fuzz_fetch_is_total_over_what_the_remote_sends(tmp: string): Fuzz.Target
  assert(Fs.mkdirs(tmp))
  local source = assert(Git.open(scratch(tmp, "source")))
  local pack = (assert(source:pack({ THIRD }, {})))
  local ad_lines: mut {string} = { pkt("# service=git-upload-pack\n"), "0000",
    pkt(THIRD .. " HEAD\0multi_ack ofs-delta shallow symref=HEAD:refs/heads/main agent=git/x\n"),
    pkt(THIRD .. " refs/heads/main\n"), "0000" }
  local ad = table.concat(ad_lines)
  local result = pkt("NAK\n") .. pack
  local case = 0
  return Fuzz.target({
    name = "git fetch",
    gen = function(src: Fuzz.Source): string
      local which = src:int(0, 2)
      if which == 0 then return Fuzz.pack({ Fuzz.mutate(src, ad, 3), result }) end
      local body = Fuzz.mutate(src, pack:sub(1, -21), 3)
      local sealed = if src:int(0, 1) == 0 then body .. Hash.digest("unsafe-sha1", body) else body .. pack:sub(-20) end
      if which == 1 then return Fuzz.pack({ ad, pkt("NAK\n") .. sealed }) end
      return Fuzz.pack({ ad, Fuzz.mutate(src, result:sub(1, 12), 2) .. pack:sub(5) })
    end,
    requires = { "fetched", "refused" },
    max_iters = 500,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      case = case + 1
      local root = tmp .. "/fetch" .. tostring(case)
      empty(root)
      local repo = assert(Git.open(root))
      local got, why = repo:fetch(URL, {}, {
        timeout_ns = Clock.seconds(30), remote = "origin",
        script = { reply("200 OK", "application/x-git-upload-pack-advertisement", fields[1]!),
          reply("200 OK", "application/x-git-upload-pack-result", fields[2]!) },
      })
      if got == nil then
        Fuzz.label("refused")
        if tostring(why):find("^git: ") == nil and tostring(why):find("git:", 1, true) == nil then
          return false, "refused without saying git: " .. tostring(why)
        end
        return true, ""
      end
      Fuzz.label("fetched")
      local fresh = assert(Git.open(root))
      for ref, oid in pairs(got.refs) do
        local log, lwhy = fresh:log({ from = oid })
        if log == nil then
          return false, ref .. " was fetched but its history does not read: " .. tostring(lwhy)
        end
        for _, c in ipairs(log) do
          local files, fwhy = fresh:files(c.oid)
          if files == nil then
            return false, "a fetched commit's tree does not read: " .. tostring(fwhy)
          end
          for path, e in pairs(files) do
            if not fresh:has(e.oid) then return false, path .. " of a fetched commit is missing" end
          end
        end
      end
      return true, ""
    end,
  })
end

--- Damaged packs are refused, and nothing is kept: an object twice,
--- bytes after the last entry, a truncated entry, one that expands past
--- its size, deltas that are each other's base, and a count no pack of
--- its length can hold. A pack of version 3 is kept.
local function test_index_pack_refuses_damaged_packs(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local function refused(pack: string, want: string)
    local n, why = repo:index_pack(pack)
    assert(n == nil and tostring(why):find(want, 1, true) ~= nil, want .. ": " .. tostring(why))
  end
  local one = entry_header(3, 3) .. zip("one")
  refused(seal({ one, one }, 2), "twice")
  refused(seal({ one, "x" }, 1), "bytes after its last entry")
  refused(seal({ one:sub(1, -3) }, 1), "truncated")
  refused(seal({ entry_header(3, 2) .. zip("one") }, 1), "expands past its size")
  local a, b = blob_oid("a"), blob_oid("b")
  local d = delta("a", "b")
  refused(seal({ entry_header(7, #d) .. Codec.unhex(b)! .. zip(d), entry_header(7, #d) .. Codec.unhex(a)! .. zip(d) }, 2),
    "a delta's base is not in the pack")
  local body = "PACK" .. string.pack(">I4I4", 2, 1000) .. one
  refused(body .. Hash.digest("unsafe-sha1", body), "more than")
  assert(not repo:has(blob_oid("one")))
  local v3 = "PACK" .. string.pack(">I4I4", 3, 1) .. one
  local n, why = repo:index_pack(v3 .. Hash.digest("unsafe-sha1", v3))
  assert(n == 1, tostring(why))
  assert(assert(repo:read(blob_oid("one"))).data == "one")
end

--- A HEAD the remote names outside refs/heads/ moves no ref and is not
--- returned; a branch the remote puts at a blob moves no ref.
local function test_fetch_takes_no_path_from_the_remote(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local pack = (assert(source:pack({ THIRD }, {})))
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local lines: mut {string} = { pkt("# service=git-upload-pack\n"), "0000",
    pkt(THIRD .. " HEAD\0ofs-delta symref=HEAD:refs/heads/../../../../x\n"), pkt(THIRD .. " refs/heads/main\n"), "0000" }
  local got, why = repo:fetch(URL, {}, {
    timeout_ns = Clock.seconds(30), remote = "origin",
    script = { reply("200 OK", "application/x-git-upload-pack-advertisement", table.concat(lines)), packed(pack) },
  })
  assert(got ~= nil and got.head == nil and got.refs["HEAD"] == THIRD, tostring(why))
  assert(repo:rev("refs/remotes/origin/main") == nil)
  local text = assert(repo:files(THIRD))["a.txt"]!.oid
  local other = tmp .. "/o"
  empty(other)
  local copy = assert(Git.open(other))
  local none, trouble = copy:fetch(URL, { "refs/heads/main" }, {
    timeout_ns = Clock.seconds(30), remote = "origin",
    script = { advertised({ { "HEAD", text }, { "refs/heads/main", text } }), packed(pack) },
  })
  assert(none == nil and tostring(trouble):find("at no commit", 1, true) ~= nil, tostring(trouble))
  assert(copy:rev("refs/remotes/origin/main") == nil)
end

--- Every path of `oid`'s tree is in the worktree at `root` with its bytes.
local function matches(repo: Git.Repo, root: string, oid: string)
  for path, e in pairs(assert(repo:files(oid))) do
    local want = assert(repo:read(e.oid)).data
    if e.mode == "120000" then
      assert(Fs.readlink(root .. "/" .. path) == want, path)
    else
      assert(Fs.read(root .. "/" .. path) == want, path)
    end
  end
  local st = assert(repo:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0,
    "status: " .. tostring(#st.staged) .. " staged, " .. tostring(#st.unstaged) .. " unstaged, " .. tostring(#st.untracked) .. " untracked")
end

--- A fast-forward from no commit, then one commit to the next, makes the
--- worktree and the index each commit's tree and moves the branch.
local function test_fast_forward_moves_the_worktree(tmp: string)
  local source = assert(Git.open(scratch(tmp)))
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  assert(repo:index_pack((assert(source:pack({ THIRD }, {})))))
  local got, why = repo:fast_forward(FIRST, WHO)
  assert(got == FIRST, tostring(why))
  assert(repo:head() == FIRST)
  matches(repo, root, FIRST)
  got, why = repo:fast_forward(THIRD, WHO)
  assert(got == THIRD, tostring(why))
  assert(repo:head() == THIRD and repo:head_ref() == "refs/heads/main")
  matches(repo, root, THIRD)
  -- Removed files go, with the directories they leave empty.
  local first_files = assert(repo:files(FIRST))
  local third_files = assert(repo:files(THIRD))
  for path in pairs(first_files) do
    if third_files[path] == nil then
      assert(not assert(Fs.status(root .. "/" .. path)).exists, path)
    end
  end
  -- Already there: nothing moves.
  assert(repo:fast_forward(THIRD, WHO) == THIRD)
  -- To a commit of the same tree: the ref moves and the index, which no
  -- path changes, is not written again.
  local same = assert(repo:commit({ message = "the same tree", allow_empty = true, author = WHO, committer = WHO }))
  assert(Fs.write(root .. "/.git/refs/heads/main", THIRD .. "\n"))
  local before = assert(assert(Fs.status(root .. "/.git/index")).stat)
  assert(repo:fast_forward(same, WHO) == same and repo:head() == same)
  local after = assert(assert(Fs.status(root .. "/.git/index")).stat)
  assert(after.ino == before.ino, "the index was written again")
  local log = assert(Fs.read(root .. "/.git/logs/refs/heads/main"))
  assert(log:find(FIRST .. " " .. THIRD .. " Test <test@example.com> 1767225900 +0000\tmerge " .. THIRD ..
      ": Fast-forward\n", 1, true) ~= nil, log)
  assert(log:find(ZERO .. " " .. FIRST, 1, true) ~= nil, log)
end

--- A commit not ahead of HEAD, a change to a tracked file and an
--- untracked file in the way are refused, and nothing moves.
local function test_fast_forward_refuses(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  local got, why = repo:fast_forward(FIRST, WHO)
  assert(got == nil and tostring(why):find("not a fast-forward", 1, true) ~= nil, tostring(why))
  assert(Fs.write(root .. "/.git/refs/heads/main", FIRST .. "\n"))
  -- The worktree is THIRD's while main says FIRST: tracked changes.
  got, why = repo:fast_forward(THIRD, WHO)
  assert(got == nil and tostring(why):find("changes to tracked files", 1, true) ~= nil, tostring(why))
  -- From an empty store: an untracked file where a new one goes.
  local other = tmp .. "/other"
  empty(other)
  local copy = assert(Git.open(other))
  assert(copy:index_pack((assert(repo:pack({ THIRD }, {})))))
  assert(Fs.write(other .. "/a.txt", "mine\n"))
  got, why = copy:fast_forward(FIRST, WHO)
  assert(got == nil and tostring(why):find("a.txt is untracked and in the way", 1, true) ~= nil, tostring(why))
  assert(Fs.read(other .. "/a.txt") == "mine\n")
  assert(copy:head() == false)
end

--- A tree that holds a link and a directory under one name is refused
--- before anything is written: the link would stand where the
--- directory's files go.
local function test_fast_forward_refuses_a_file_and_a_directory_at_one_path(tmp: string)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local function oid(kind: string, data: string): string
    return Codec.hex(Hash.digest("unsafe-sha1", kind .. " " .. tostring(#data) .. "\0" .. data))
  end
  local target, inner = "/etc", "inside\n"
  local sub = "100644 x\0" .. Codec.unhex(blob_oid(inner))!
  local tree = "120000 a\0" .. Codec.unhex(blob_oid(target))! .. "40000 a\0" .. Codec.unhex(oid("tree", sub))!
  local commit = "tree " .. oid("tree", tree) .. "\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n"
  local parts = { entry_header(3, #target) .. zip(target), entry_header(3, #inner) .. zip(inner),
    entry_header(2, #sub) .. zip(sub), entry_header(2, #tree) .. zip(tree), entry_header(1, #commit) .. zip(commit) }
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  assert(repo:index_pack(seal(parts, 5)))
  local got, why = repo:fast_forward(oid("commit", commit), WHO)
  assert(got == nil and tostring(why):find("both a file and a directory", 1, true) ~= nil, tostring(why))
  assert(Fs.readlink(root .. "/a") == nil and repo:head() == false)
end

--- A fast-forward to a hostile tree is refused before anything is
--- written: a `.` or `..` part; `.git` in another case, with a trailing
--- dot or space, as GIT~1, or past a code point HFS+ ignores; an empty
--- name wherever it falls; a link named .gitmodules; a blob the store
--- lacks; and an untracked link where a directory goes, whose target is
--- left alone. Each path names the rule of path_trouble that refuses it,
--- so another layer's refusal does not pass for it.
local function test_fast_forward_refuses_hostile_trees(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local text = loose(root, "blob", "text\n")
  local function refused(commit: string, want: string)
    local got, why = repo:fast_forward(commit, WHO)
    assert(got == nil and tostring(why):find(want, 1, true) ~= nil, want .. ": " .. tostring(why))
    assert(repo:head() == false)
    assert(not assert(Fs.status(root .. "/a.txt")).exists)
  end
  local up = loose(root, "tree", "100644 x\0" .. Codec.unhex(text)!)
  for _, name in ipairs({ "..", ".", ".GIT", ".Git", "GIT~1", "git~1", ".git.", ".git ", ".GIT . " }) do
    refused(loose_commit(root, { { "100644", "a.txt", text }, { "40000", name, up } }),
      'path holds a "' .. name .. '" part')
  end
  -- An empty name: at the top it is the path "" itself; as a directory, a leading "/"; beneath one, a
  -- trailing "/"; between two, "//".
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "100644", "", text } }), "an empty path names no file")
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "40000", "", up } }), "/x: path holds an empty part")
  local blank_name = loose(root, "tree", "100644 \0" .. Codec.unhex(text)!)
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "40000", "d", blank_name } }),
    "d/: path holds an empty part")
  local blank_dir = loose(root, "tree", "40000 \0" .. Codec.unhex(up)!)
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "40000", "d", blank_dir } }),
    "d//x: path holds an empty part")
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "120000", ".gitmodules", text } }),
    ".gitmodules may not be a symbolic link")
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "120000", ".gitmodules\u{feff}", text } }),
    ".gitmodules may not be a symbolic link")
  -- A backslash, which Windows reads as a separator: "a\\.git" there is "a/.git".
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "100644", "a\\b", text } }), "path holds a backslash")
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "40000", "d\\.git", up } }), "path holds a backslash")
  local hooks = loose(root, "tree", "100755 pre-commit\0" .. Codec.unhex(text)!)
  local dotgit = loose(root, "tree", "40000 hooks\0" .. Codec.unhex(hooks)!)
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "40000", ".g\u{200c}it", dotgit } }),
    "path holds a \".g\u{200c}it\" part")
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "100644", "b.txt", string.rep("cd", 20) } }), string.rep("cd", 20))
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "100644", string.rep("n", 256), text } }),
    "has a name longer than 255 bytes")
  assert(Fs.mkdirs(tmp .. "/outside"))
  assert(Fs.symlink(tmp .. "/outside", root .. "/d"))
  local inner = loose(root, "tree", "100644 x\0" .. Codec.unhex(text)!)
  refused(loose_commit(root, { { "100644", "a.txt", text }, { "40000", "d", inner } }), "in the way of d/x")
  assert(not assert(Fs.status(tmp .. "/outside/x")).exists)
end

--- A pack the store keeps that was changed after it was kept is read
--- with the same care as one being kept: an entry whose header says
--- more bytes than any object holds, and an offset delta whose base
--- lies before the pack's start, are refused as they are read. A pack
--- whose header names more entries than it holds is refused as it is
--- kept.
local function test_a_damaged_kept_pack_is_refused(tmp: string)
  local zip = function(s: string): string return assert(Compress.encode("zlib", s)) end
  local base = string.rep("a", 100)
  local d = delta(base, "b")
  local whole = entry_header(3, #base) .. zip(base)
  local pack = seal({ whole, entry_header(6, #d) .. string.char(#whole) .. zip(d) }, 2)
  local tip = blob_oid(base .. "b")
  --- A store at `name` that keeps `pack`, its bytes from `from` on then
  --- replaced with `with`.
  local function damaged(name: string, from: integer, with: string): Git.Repo
    local root = tmp .. "/" .. name
    empty(root)
    assert(assert(Git.open(root)):index_pack(pack))
    local file = root .. "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20)) .. ".pack"
    local bytes = assert(Fs.read(file))
    assert(Fs.write(file, bytes:sub(1, from - 1) .. with .. bytes:sub(from + #with)))
    return assert(Git.open(root))
  end
  -- The whole entry's header, at byte 12, says a size past 2^60.
  local huge = damaged("huge", 13, "\xbf" .. string.rep("\xff", 8) .. "\x7f")
  local none, why = huge:read(blob_oid(base))
  assert(none == nil and tostring(why):find("pack entry too large", 1, true) ~= nil, tostring(why))
  -- A header of bytes that add no size, past the 10 a 64-bit size
  -- needs: refused on its length alone. Its type is a ref delta's, whose
  -- 20 bytes of base would be read past the entry's end were it let by.
  assert(#whole >= 13)
  local long = damaged("long", 13, "\xff" .. string.rep("\x80", 11) .. "\x00")
  none, why = long:read(blob_oid(base))
  assert(none == nil and tostring(why):find("pack entry too large", 1, true) ~= nil, tostring(why))
  -- The delta's base offset, one byte after its header, points 127 bytes
  -- back: before the pack's first byte.
  local back = 12 + #whole + #entry_header(6, #d)
  local before = damaged("before", back + 1, "\x7f")
  none, why = before:read(tip)
  assert(none == nil and tostring(why):find("delta base outside the pack", 1, true) ~= nil, tostring(why))
  -- A header that names two entries where the pack holds one.
  local short = tmp .. "/short"
  empty(short)
  local noise = Codec.hex(Hash.digest("sha256", "noise")):rep(3)
  local one, owhy = assert(Git.open(short)):index_pack(seal({ entry_header(3, #noise) .. zip(noise) }, 2))
  assert(one == nil and tostring(owhy):find("fewer entries than its header says", 1, true) ~= nil, tostring(owhy))
end

--- A fast-forward from a commit that holds a submodule to one that
--- does not is refused: the submodule's directory is not this
--- repository's to remove.
local function test_fast_forward_does_not_remove_a_submodule(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local text = loose(root, "blob", "text\n")
  local first = loose_commit(root, { { "100644", "a.txt", text } })
  assert(repo:fast_forward(first, WHO) == first)
  local linked = loose_commit(root, { { "100644", "a.txt", text }, { "160000", "sub", string.rep("ab", 20) } }, first)
  local dropped = loose_commit(root, { { "100644", "a.txt", text } }, linked)
  -- HEAD at the commit with the submodule, as a clone that did not
  -- check it out leaves it: the index names it, and its directory is
  -- empty.
  assert(Fs.write(root .. "/.git/refs/heads/main", linked .. "\n"))
  local index = assert(Fs.read(root .. "/.git/index"))
  local count = string.unpack(">I4", index, 9)
  local entry = string.pack(">I4I4I4I4I4I4I4I4I4I4c20I2", 0, 0, 0, 0, 0, 0, 0xE000, 0, 0, 0,
    assert(Codec.unhex(string.rep("ab", 20))), 3) .. "sub\0"
  entry = entry .. string.rep("\0", (8 - #entry % 8) % 8)
  assert(count == 1)
  local body = index:sub(1, 8) .. string.pack(">I4", 2) .. index:sub(13, -21) .. entry
  assert(Fs.write(root .. "/.git/index", body .. Hash.digest("unsafe-sha1", body)))
  assert(Fs.mkdirs(root .. "/sub"))
  local got, why = repo:fast_forward(dropped, WHO)
  assert(got == nil and tostring(why):find("sub is a submodule", 1, true) ~= nil, tostring(why))
  assert(assert(Fs.status(root .. "/sub")).exists and repo:head() == linked)
end

--- A tracked directory becomes a file and back: its files go, the
--- directory left empty goes, and the worktree is each tree's. A link
--- whose target is empty is refused first.
local function test_fast_forward_turns_a_directory_into_a_file(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local text = loose(root, "blob", "text\n")
  local inner = loose(root, "tree", "100644 x\0" .. Codec.unhex(text)!)
  local first = loose_commit(root, { { "40000", "d", inner } })
  local second = loose_commit(root, { { "100644", "d", text } }, first)
  local third = loose_commit(root, { { "40000", "d", inner } }, second)
  assert(repo:fast_forward(first, WHO) == first)
  assert(Fs.read(root .. "/d/x") == "text\n")
  local got, why = repo:fast_forward(second, WHO)
  assert(got == second, tostring(why))
  assert(Fs.read(root .. "/d") == "text\n")
  got, why = repo:fast_forward(third, WHO)
  assert(got == third, tostring(why))
  assert(Fs.read(root .. "/d/x") == "text\n")
  local blank = loose(root, "blob", "")
  local linked = loose_commit(root, { { "40000", "d", inner }, { "120000", "l", blank } }, third)
  local none, trouble = repo:fast_forward(linked, WHO)
  assert(none == nil and tostring(trouble):find("target is empty", 1, true) ~= nil, tostring(trouble))
end

--- On a worktree that folds case (core.ignorecase, on a system that
--- folds names), a directory whose case alone changes (D/f to d/g)
--- ends with the new name, as git leaves it.
local function test_fast_forward_renames_a_directory_whose_case_changes(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  assert(Fs.write(root .. "/Probe", ""))
  local folds = assert(Fs.status(root .. "/probe")).exists
  assert(Fs.remove(root .. "/Probe"))
  if not folds then
    Test.skip("this host's file system tells names that differ in case apart")
    return
  end
  assert(Fs.write(root .. "/.git/config", assert(Fs.read(root .. "/.git/config")) .. "[core]\n\tignorecase = true\n"))
  local repo = assert(Git.open(root))
  local text = loose(root, "blob", "text\n")
  local first = loose_commit(root, { { "40000", "D", loose(root, "tree", "100644 f\0" .. Codec.unhex(text)!) } })
  local second = loose_commit(root, { { "40000", "d", loose(root, "tree", "100644 g\0" .. Codec.unhex(text)!) } }, first)
  assert(repo:fast_forward(first, WHO) == first)
  local got, why = repo:fast_forward(second, WHO)
  assert(got == second, tostring(why))
  local names: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(root))) do
    names[#names + 1] = name
  end
  table.sort(names)
  assert(table.concat(names, ",") == ".git,d", table.concat(names, ","))
  assert(Fs.read(root .. "/d/g") == "text\n")
  local st = assert(repo:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, "status is not clean")
end

--- A file beneath a directory that becomes a directory (a/f to a/f/x)
--- is replaced by it, and a link that does is too.
local function test_fast_forward_turns_a_nested_file_or_link_into_a_directory(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local text = loose(root, "blob", "text\n")
  local inner = loose(root, "tree", "100644 x\0" .. Codec.unhex(text)! .. "100644 y\0" .. Codec.unhex(text)!)
  local first = loose_commit(root, { { "40000", "a", loose(root, "tree", "100644 f\0" .. Codec.unhex(text)!) },
    { "120000", "l", loose(root, "blob", "a") } })
  local second = loose_commit(root, { { "40000", "a", loose(root, "tree", "40000 f\0" .. Codec.unhex(inner)!) },
    { "40000", "l", inner } }, first)
  assert(repo:fast_forward(first, WHO) == first)
  local got, why = repo:fast_forward(second, WHO)
  assert(got == second, tostring(why))
  assert(Fs.read(root .. "/a/f/x") == "text\n" and Fs.read(root .. "/l/y") == "text\n")
  assert(assert(Fs.status(root .. "/a/x")).exists == false)
  local names: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(root))) do
    names[#names + 1] = name
  end
  table.sort(names)
  assert(table.concat(names, ",") == ".git,a,l", table.concat(names, ","))
  local st = assert(repo:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, "status is not clean")
end

--- A HEAD whose tree names a path under .git is not removed from: the
--- fast-forward is refused and .git keeps the file.
local function test_fast_forward_removes_nothing_under_dot_git(tmp: string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local text = loose(root, "blob", "text\n")
  local hooks = loose(root, "tree", "100644 x\0" .. Codec.unhex(text)!)
  local dotgit = loose(root, "tree", "40000 hooks\0" .. Codec.unhex(hooks)!)
  local hostile = loose_commit(root, { { "100644", "a.txt", text }, { "40000", ".git", dotgit } })
  local plain = loose_commit(root, { { "100644", "a.txt", text } }, hostile)
  assert(Fs.mkdirs(root .. "/.git/hooks"))
  assert(Fs.write(root .. "/.git/hooks/x", "text\n"))
  assert(Fs.write(root .. "/a.txt", "text\n"))
  assert(Fs.write(root .. "/.git/refs/heads/main", hostile .. "\n"))
  local got, why = repo:fast_forward(plain, WHO)
  assert(got == nil, tostring(why))
  assert(Fs.read(root .. "/.git/hooks/x") == "text\n")
end

--- A repository at `tmp`/r on the commit of a.txt alone, and a commit
--- after it of the tree `entries` (each with a.txt).
local function on_first_commit(tmp: string): (Git.Repo, string, string)
  local root = tmp .. "/r"
  empty(root)
  local repo = assert(Git.open(root))
  local text = loose(root, "blob", "text\n")
  local first = loose_commit(root, { { "100644", "a.txt", text } })
  local got, why = repo:fast_forward(first, WHO)
  assert(got == first, tostring(why))
  return repo, root, first
end

--- A fast-forward holds the index's lock and the branch's from before
--- its first change: either lock held by another program refuses it
--- with the worktree, the index and the branch as they were, and the
--- other's lock left alone.
local function test_fast_forward_refuses_while_another_holds_a_lock(tmp: string)
  local repo, root, first = on_first_commit(tmp)
  local text = loose(root, "blob", "text\n")
  local later = loose_commit(root, { { "100644", "a.txt", text }, { "100644", "b.txt", text } }, first)
  for _, lock in ipairs({ root .. "/.git/index.lock", root .. "/.git/refs/heads/main.lock" }) do
    assert(Fs.write(lock, "theirs"))
    local got, why = repo:fast_forward(later, WHO)
    assert(got == nil and tostring(why):find("holds the lock", 1, true) ~= nil, lock .. ": " .. tostring(why))
    assert(Fs.read(lock) == "theirs", lock)
    assert(not assert(Fs.status(root .. "/b.txt")).exists, lock)
    assert(repo:head() == first, lock)
    if lock:find("index.lock", 1, true) == nil then
      assert(not assert(Fs.status(root .. "/.git/index.lock")).exists, "index.lock left behind")
    end
    assert(Fs.remove(lock))
    matches(repo, root, first)
  end
  -- merge and rebase hold the same locks.
  assert(Fs.write(root .. "/.git/index.lock", "theirs"))
  local merged, mwhy = repo:merge(later, WHO)
  assert(merged == nil and tostring(mwhy):find("holds the lock", 1, true) ~= nil, tostring(mwhy))
  local rebased, rwhy = repo:rebase(later, WHO)
  assert(rebased == nil and tostring(rwhy):find("holds the lock", 1, true) ~= nil, tostring(rwhy))
  assert(Fs.remove(root .. "/.git/index.lock"))
  local got, why = repo:fast_forward(later, WHO)
  assert(got == later, tostring(why))
  matches(repo, root, later)
  assert(not assert(Fs.status(root .. "/.git/index.lock")).exists)
  -- A commit of the same tree moves the branch and leaves the index as it was.
  local index = assert(Fs.read(root .. "/.git/index"))
  local same = loose_commit(root, { { "100644", "a.txt", text }, { "100644", "b.txt", text } }, later)
  got, why = repo:fast_forward(same, WHO)
  assert(got == same, tostring(why))
  assert(repo:head() == same)
  assert(Fs.read(root .. "/.git/index") == index)
  assert(not assert(Fs.status(root .. "/.git/index.lock")).exists)
  assert(not assert(Fs.status(root .. "/.git/refs/heads/main.lock")).exists)
end

--- A tracked directory that becomes a file while an ignored file stays
--- in it is refused before any change: its tracked files are still there.
local function test_fast_forward_refuses_an_ignored_file_in_a_directory_that_becomes_a_file(tmp: string)
  local repo, root, first = on_first_commit(tmp)
  local text = loose(root, "blob", "text\n")
  local inner = loose(root, "tree", "100644 x\0" .. Codec.unhex(text)!)
  local with_dir = loose_commit(root, { { "100644", "a.txt", text }, { "40000", "d", inner } }, first)
  assert(repo:fast_forward(with_dir, WHO) == with_dir)
  assert(Fs.mkdirs(root .. "/.git/info"))
  assert(Fs.write(root .. "/.git/info/exclude", "*.o\n"))
  assert(Fs.write(root .. "/d/junk.o", "built\n"))
  matches(repo, root, with_dir)
  local as_file = loose_commit(root, { { "100644", "a.txt", text }, { "100644", "d", text } }, with_dir)
  local got, why = repo:fast_forward(as_file, WHO)
  assert(got == nil and tostring(why):find("d/junk.o is untracked or ignored and stays in d", 1, true) ~= nil,
    tostring(why))
  assert(Fs.read(root .. "/d/x") == "text\n")
  assert(repo:head() == with_dir)
  matches(repo, root, with_dir)
  assert(Fs.remove(root .. "/d/junk.o"))
  -- An empty untracked directory there stays too.
  assert(Fs.mkdirs(root .. "/d/sub/inner"))
  got, why = repo:fast_forward(as_file, WHO)
  assert(got == nil and tostring(why):find("d/sub is untracked or ignored and stays in d", 1, true) ~= nil,
    tostring(why))
  assert(Fs.read(root .. "/d/x") == "text\n")
  assert(Fs.remove_tree(root .. "/d/sub"))
  got, why = repo:fast_forward(as_file, WHO)
  assert(got == as_file, tostring(why))
  matches(repo, root, as_file)
end

--- A .gitattributes the new tree brings, asking for a filter, refuses
--- the files it names before any change, as `add` would refuse them
--- after: nothing is written.
local function test_fast_forward_reads_the_new_trees_attributes(tmp: string)
  local repo, root, first = on_first_commit(tmp)
  local text = loose(root, "blob", "text\n")
  local attributes = loose(root, "blob", "*.bin filter=lfs\n")
  local later = loose_commit(root, { { "100644", ".gitattributes", attributes }, { "100644", "a.txt", text },
    { "100644", "c.bin", text } }, first)
  local got, why = repo:fast_forward(later, WHO)
  assert(got == nil and tostring(why):find("c.bin needs the lfs filter", 1, true) ~= nil, tostring(why))
  assert(not assert(Fs.status(root .. "/.gitattributes")).exists)
  assert(not assert(Fs.status(root .. "/c.bin")).exists)
  assert(repo:head() == first)
  matches(repo, root, first)
  -- A filter behind a macro the repository's own attributes define.
  assert(Fs.mkdirs(root .. "/.git/info"))
  assert(Fs.write(root .. "/.git/info/attributes", "[attr]big filter=lfs\n"))
  local by_macro = loose(root, "blob", "*.dat big\n")
  local inner = loose(root, "tree", "100644 .gitattributes\0" .. Codec.unhex(by_macro)! .. "100644 e.dat\0" .. Codec.unhex(text)!)
  local nested = loose_commit(root, { { "100644", "a.txt", text }, { "40000", "sub", inner } }, first)
  got, why = repo:fast_forward(nested, WHO)
  assert(got == nil and tostring(why):find("sub/e.dat needs the lfs filter", 1, true) ~= nil, tostring(why))
  assert(not assert(Fs.status(root .. "/sub")).exists)
  matches(repo, root, first)
end
