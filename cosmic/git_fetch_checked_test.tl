--- cosmic.git's fetch against reads that fail, as the checked core's
--- fault point fails a `pread` of the staged reply as a failing disk
--- would. Another core has no fault points, so this module requires
--- `checked`.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local Rand = require("cosmic.rand")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" }, loopback = { "127.0.0.1" } }

local URL <const> = "http://cosmic.test/owner/repo.git"

local function pkt(line: string): string
  return ("%04x"):format(#line + 4) .. line
end

local function reply(kind: string, body: string): string
  return "HTTP/1.1 200 OK\r\nContent-Type: " .. kind .. "\r\nContent-Length: " ..
    tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body
end

local function blob_oid(text: string): string
  return Codec.hex(Hash.digest("unsafe-sha1", "blob " .. tostring(#text) .. "\0" .. text))
end

--- The names in the store's pack directory that a kept pack leaves.
local function kept_packs(root: string): integer
  local listed, _ = Fs.list(root .. "/.git/objects/pack")
  local n = 0
  for _, name in ipairs(listed or {}) do
    if name:find("^pack%-") ~= nil then n = n + 1 end
  end
  return n
end

--- A read of the staged reply that fails, at any point of the fetch,
--- fails it with the read's own failure and keeps no pack: no pack is
--- written with a window missing.
local function test_a_failed_read_of_the_staged_reply_keeps_no_pack(tmp: string)
  local texts: mut {string} = {}
  local entries: mut {string} = {}
  for _, size in ipairs({ 700 << 10, 700 << 10 }) do
    local text = assert(Rand.entropy(size))
    texts[#texts + 1] = text
    local header: mut {integer} = {}
    local n = #text
    local b = (3 << 4) | (n & 15)
    n = n >> 4
    while n > 0 do
      header[#header + 1] = b | 0x80
      b = n & 0x7f
      n = n >> 7
    end
    header[#header + 1] = b
    entries[#entries + 1] = string.char(table.unpack(header)) .. assert(Compress.encode("zlib", text))
  end
  local data = "PACK" .. string.pack(">I4I4", 2, #entries) .. table.concat(entries)
  local pack = data .. Hash.digest("unsafe-sha1", data)
  local tip = blob_oid(texts[1]!)
  local advertisement = reply("application/x-git-upload-pack-advertisement", pkt("# service=git-upload-pack\n") ..
      "0000" .. pkt(tip .. " HEAD\0ofs-delta shallow symref=HEAD:refs/heads/main\n") ..
      pkt(tip .. " refs/heads/main\n") .. "0000")
  local result = reply("application/x-git-upload-pack-result", pkt("NAK\n") .. pack)
  local failed = 0
  for skip = 0, 200 do
    local root = tmp .. "/r" .. tostring(skip)
    assert(Fs.mkdirs(root .. "/.git/objects"))
    assert(Fs.mkdirs(root .. "/.git/refs/heads"))
    assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
    assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
    local repo = assert(Git.open(root))
    testing.fail_at("pread", skip)
    local got, why = repo:fetch(URL, { "refs/heads/main" }, {
      timeout_ns = Clock.seconds(30), script = { advertisement, result },
    })
    if testing.fail_at() then
      -- The fault was never reached: every read is past.
      assert(got ~= nil and got.objects == #texts, tostring(why))
      assert(skip > 0 and failed > 0, "no read of the staged reply failed")
      return
    end
    if got == nil then
      failed = failed + 1
      assert(kept_packs(root) == 0, "a pack was kept after a failed read at " .. tostring(skip) .. ": " .. tostring(why))
    end
  end
  error("the fetch reads more than 200 times")
end
