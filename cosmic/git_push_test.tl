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
local Test = require("cosmic.test")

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
  assert(pack:sub(-20) == Hash.digest("sha1", pack:sub(1, -21)), "pack checksum")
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
    for i, g in ipairs(groups) do head[#head + 1] = if i < #groups then g | 0x80 else g end end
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
  for oid in pairs(starts) do oids[#oids + 1] = oid end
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
  for _, n in ipairs(fanout) do parts[#parts + 1] = be32(n) end
  for _, oid in ipairs(oids) do parts[#parts + 1] = Codec.unhex(oid)! end
  for _ in ipairs(oids) do parts[#parts + 1] = be32(0) end
  for _, oid in ipairs(oids) do parts[#parts + 1] = be32(starts[oid]!) end
  parts[#parts + 1] = pack:sub(-20)
  local idx = table.concat(parts)
  idx = idx .. Hash.digest("sha1", idx)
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

--- A pack of every object a commit reaches, installed in an empty
--- repository, is read back whole by this module's reader.
local function test_pack_of_a_whole_history_reads_back(tmp: string)
  local repo = assert(Git.open(scratch(tmp)))
  local pack, count = repo:pack({ "main" }, {})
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
  for _, line in ipairs(lines) do out[#out + 1] = pkt(line .. "\n") end
  out[#out + 1] = "0000"
  return reply("200 OK", "application/x-git-receive-pack-result", table.concat(out))
end

local function push(tmp: string, updates: {Git.Update}, script: {string}): (true) | (nil, Failure)
  assert(Fs.mkdirs(tmp))
  local repo = assert(Git.open(scratch(tmp)))
  return repo:push(URL, updates, { timeout_ns = Clock.seconds(30), script = script,
    headers = { Authorization = "Basic eC1hY2Nlc3MtdG9rZW46dA==" } })
end

--- A push to an empty remote, and one that moves a ref, are done when
--- the remote reports each ref set.
local function test_push_sets_refs_the_remote_reports_set(tmp: string)
  local ok, why = push(tmp .. "/a", { { ref = "refs/heads/agent/x", new = "main" } }, {
    advertised({}), report({ "unpack ok", "ok refs/heads/agent/x" }),
  })
  assert(ok, tostring(why))
  ok, why = push(tmp .. "/b", { { ref = "refs/heads/main", new = "main", old = SECOND } }, {
    advertised({ { "refs/heads/main", SECOND } }), report({ "unpack ok", "ok refs/heads/main" }),
  })
  assert(ok, tostring(why))
  -- A ref the remote has at `new` already sends nothing: one reply only.
  ok, why = push(tmp .. "/c", { { ref = "refs/heads/main", new = THIRD, old = THIRD } }, {
    advertised({ { "refs/heads/main", THIRD } }),
  })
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
  refused(tmp .. "/b", { { ref = "refs/heads/main", new = "main" } },
    { advertised({ { "refs/heads/main", SECOND } }) }, "refs/heads/main is on " .. URL .. " already")
  refused(tmp .. "/c", { { ref = "refs/heads/main", new = "main", old = SECOND } },
    { advertised({}) }, "refs/heads/main is not on " .. URL)
  refused(tmp .. "/d", { { ref = "main", new = "main" } }, { advertised({}) }, "not a full ref name: main")
end

--- What the remote reports after the pack: a ref it refused, a pack it
--- could not unpack, a ref it did not name.
local function test_push_names_what_the_remote_refused(tmp: string)
  local one: {Git.Update} = { { ref = "refs/heads/agent/x", new = "main" } }
  refused(tmp .. "/a", one, { advertised({}), report({ "unpack ok", "ng refs/heads/agent/x protected branch" }) },
    "refused refs/heads/agent/x (protected branch)")
  refused(tmp .. "/b", one, { advertised({}), report({ "unpack index-pack failed" }) },
    "could not unpack the push: unpack index-pack failed")
  refused(tmp .. "/c", one, { advertised({}), report({ "unpack ok" }) }, "refs/heads/agent/x (no report)")
end

--- A server that is not git's smart HTTP, or that turns the
--- credentials away, is named as such.
local function test_push_names_a_server_it_cannot_push_to(tmp: string)
  local one: {Git.Update} = { { ref = "refs/heads/agent/x", new = "main" } }
  refused(tmp .. "/a", one, { reply("401 Unauthorized", "text/plain", "no") }, "refused the credentials")
  refused(tmp .. "/b", one, { reply("200 OK", "text/plain", "ref: refs/heads/main\n") },
    "is not a git smart-HTTP server")
  refused(tmp .. "/c", one, { reply("200 OK", "application/x-git-receive-pack-advertisement", "zzzz") },
    "is not pkt-lines at byte 1")
  refused(tmp .. "/d", one, {
    reply("200 OK", "application/x-git-receive-pack-advertisement",
      pkt("# service=git-receive-pack\n") .. "0000" .. pkt(ZERO .. " capabilities^{}\0atomic\n") .. "0000"),
  }, "does not offer report-status")
end
