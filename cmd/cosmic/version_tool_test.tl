--- The case of cmd/cosmic/version_test.tl that reads this program: `cosmic
--- --version` names the build by the digest its release records, the
--- SHA-256 of the file the binary runs from. It declares `tool` because
--- it reads this program's file. `cosmic help`'s description of it,
--- which reads the store, is in cmd/cosmic/version_store_test.tl.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local invoke = require("cmd.cosmic.invoke")

--- The tool itself, whose digest the version is.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- The digest a run printed, "" where it printed no version. What follows it is left out: a worker that sees the
--- checkout's `.git` (one with no sandbox) prints the checkout's commit there.
local function digest_of(result: invoke.Result): string
  return result.stdout:match("^cosmic (%x+)\n$") or result.stdout:match("^cosmic (%x+) %S+%+checkout\n$") or ""
end

local function test_version_is_the_digest_of_the_binarys_own_file(tmp: string)
  local path = assert(Proc.executable())
  local expected = Hash.hex_sha256((assert(Fs.read(path))))
  local result = invoke.run({ "--version" }, { cwd = tmp })
  assert(result.code == 0, result.stderr)
  assert(digest_of(result) == expected, result.stdout)
  assert(result.stderr == "", result.stderr)
end

--- The key `--version` keeps a digest under: the file's device, inode,
--- size, mtime and ctime, as cmd/cosmic/version.tl's `file_digest` writes it.
local function key_of(path: string): string
  local st = assert(Fs.stat(path))
  return ("%d %d %d %d.%09d %d.%09d"):format(st.dev, st.ino, st.size,
    st.mtime, st.mtime_ns, st.ctime, st.ctime_ns)
end

local function test_version_keeps_the_digest_and_reads_it_back(tmp: string)
  local path = assert(Proc.executable())
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  local real = Hash.hex_sha256((assert(Fs.read(path))))
  local first = invoke.run({ "--version" }, { cwd = tmp, env = env })
  assert(first.code == 0 and digest_of(first) == real, first.stderr)
  local entry = tmp .. "/cache/cosmic/version/digests"
  assert(Fs.read(entry)! == key_of(path) .. "\t" .. real .. "\n")
  -- A kept digest for this file's key is answered with no hashing: a
  -- planted one shows it is read.
  local planted = ("ab"):rep(32)
  assert(Fs.write(entry, key_of(path) .. "\t" .. planted .. "\n"))
  local second = invoke.run({ "--version" }, { cwd = tmp, env = env })
  assert(digest_of(second) == planted, second.stdout)
end

local function test_version_hashes_again_for_another_files_key(tmp: string)
  local path = assert(Proc.executable())
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  local real = Hash.hex_sha256((assert(Fs.read(path))))
  assert(Fs.mkdirs(tmp .. "/cache/cosmic/version", 0x1c0))
  local entry = tmp .. "/cache/cosmic/version/digests"
  assert(Fs.write(entry, "1 2 3 4.000000000 5.000000000\t" .. ("ab"):rep(32) .. "\n"))
  local result = invoke.run({ "--version" }, { cwd = tmp, env = env })
  assert(digest_of(result) == real, result.stdout)
  -- The other file's digest is kept behind this one's, so two tools asked in turn each read theirs back.
  assert(Fs.read(entry)! == key_of(path) .. "\t" .. real .. "\n" ..
      "1 2 3 4.000000000 5.000000000\t" .. ("ab"):rep(32) .. "\n", Fs.read(entry)!)
end

--- The cache keeps the digests of the last eight files asked for, the newest first: a ninth drops the oldest.
local function test_version_keeps_eight_files_digests(tmp: string)
  local path = assert(Proc.executable())
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  local real = Hash.hex_sha256((assert(Fs.read(path))))
  assert(Fs.mkdirs(tmp .. "/cache/cosmic/version", 0x1c0))
  local entry = tmp .. "/cache/cosmic/version/digests"
  local others: mut {string} = {}
  for i = 1, 8 do
    others[#others + 1] = ("%d 2 3 4.000000000 5.000000000\t%s\n"):format(i, ("%02x"):format(i):rep(32))
  end
  assert(Fs.write(entry, table.concat(others)))
  local result = invoke.run({ "--version" }, { cwd = tmp, env = env })
  assert(digest_of(result) == real, result.stdout)
  assert(Fs.read(entry)! == key_of(path) .. "\t" .. real .. "\n" .. table.concat(others, "", 1, 7), Fs.read(entry)!)
end

local function test_version_hashes_again_for_a_malformed_entry(tmp: string)
  local path = assert(Proc.executable())
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  local real = Hash.hex_sha256((assert(Fs.read(path))))
  assert(Fs.mkdirs(tmp .. "/cache/cosmic/version", 0x1c0))
  local entry = tmp .. "/cache/cosmic/version/digests"
  for _, kept in ipairs({
      key_of(path) .. "\t" .. ("a"):rep(63) .. "\n",
      key_of(path) .. " " .. ("ab"):rep(32) .. "\n",
      key_of(path) .. "\t" .. ("ab"):rep(32),
  }) do
    assert(Fs.write(entry, kept))
    local result = invoke.run({ "--version" }, { cwd = tmp, env = env })
    assert(digest_of(result) == real, result.stdout)
    assert(Fs.read(entry)! == key_of(path) .. "\t" .. real .. "\n")
  end
end

local function test_version_hashes_where_no_cache_can_be_made(tmp: string)
  local path = assert(Proc.executable())
  local real = Hash.hex_sha256((assert(Fs.read(path))))
  -- A relative XDG_CACHE_HOME and no HOME: no cache directory at all.
  local result = invoke.run({ "--version" }, { cwd = tmp, env = { XDG_CACHE_HOME = "rel" } })
  assert(result.code == 0 and result.stderr == "", result.stderr)
  assert(digest_of(result) == real, result.stdout)
end

--- A digest kept behind others is read where it stands, and a hit writes nothing; lines that are no key and digest
--- (short, upper case, cut short) are dropped when another file is hashed, and the good ones kept.
local function test_version_reads_a_digest_kept_behind_others_and_drops_bad_lines(tmp: string)
  local path = assert(Proc.executable())
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  assert(Fs.mkdirs(tmp .. "/cache/cosmic/version", 0x1c0))
  local entry = tmp .. "/cache/cosmic/version/digests"
  local planted = ("cd"):rep(32)
  local other = "1 2 3 4.000000000 5.000000000\t" .. ("ab"):rep(32) .. "\n"
  local kept = other .. key_of(path) .. "\t" .. planted .. "\n"
  assert(Fs.write(entry, kept))
  local hit = invoke.run({ "--version" }, { cwd = tmp, env = env })
  assert(digest_of(hit) == planted, hit.stdout)
  assert(Fs.read(entry)! == kept, "a hit wrote the cache")
  local real = Hash.hex_sha256((assert(Fs.read(path))))
  assert(Fs.write(entry, "9 9 9 9.000000000 9.000000000\t" .. ("AB"):rep(32) .. "\n" ..
      "8 8 8 8.000000000 8.000000000\t" .. ("ab"):rep(31) .. "\n" .. other .. other ..
      "7 7 7 7.000000000 7.000000000\t" .. ("ab"):rep(32)))
  local miss = invoke.run({ "--version" }, { cwd = tmp, env = env })
  assert(digest_of(miss) == real, miss.stdout)
  assert(Fs.read(entry)! == key_of(path) .. "\t" .. real .. "\n" .. other, Fs.read(entry)!)
end

--- A program of this tool's core and database, with the `meta` rows `rows` in place of the ones it has, written at `path`.
local function retold(tmp: string, path: string, rows: {string: string})
  local scratch = tmp .. "/retold.db"
  assert(Fs.write(scratch, assert(Store.own_database())))
  local db = assert(Sqlite.open(scratch, { writable = true }))
  assert(db:run("DELETE FROM meta WHERE key IN ('built_from', 'released_as')"))
  for key, value in pairs(rows) do
    assert(db:run("INSERT INTO meta (key, value) VALUES (?1, ?2)", { { text = key }, { text = value } }))
  end
  assert(db:close())
  assert(Fs.write(path, assert(Store.host_program(assert(Fs.read(scratch)))), 0x1ed))
end

--- A release names itself by the row internal/ci/prerelease.tl adds; a build that is no release and has no checkout has no name.
local function test_version_names_the_release(tmp: string)
  local name = "20261221-" .. ("0123456789"):rep(4)
  local function version(rows: {string: string}): string, string
    local path = tmp .. "/program"
    retold(tmp, path, rows)
    local result = assert(Child.run({ path, "--version" }, { cwd = tmp, stdout = "capture", stderr = "capture",
      env = Test.environment(), timeout_ns = Clock.seconds(60) }))
    assert(result.code == 0, tostring(result.stderr))
    return result.stdout or "", Hash.hex_sha256((assert(Fs.read(path))))
  end
  local said, digest = version({ released_as = name })
  assert(said == "cosmic " .. digest .. " " .. name .. "\n", said)
  said, digest = version({})
  assert(said == "cosmic " .. digest .. "\n", said)
end
