--- `cosmic release` in process, over [`cosmic.http`]'s scripted
--- transport ([`cmd.cosmic.release.Io.script`]: a canned reply per request, in
--- order, so no test reaches the network; [`cmd.cosmic.release.Io.api`] points
--- it at http, since a canned reply cannot speak TLS). A run asks the
--- API for the release tags (`YYYYMMDD-<commit>`), main's history and the release of each
--- tagged commit in it until enough are found -- or, for a `--commit`
--- prefix, the tags of the commits it starts and each one's release -- then SHA256SUMS,
--- source.json and, when it keeps or pins it, the binary.

local bare_fixture = require("internal.build.bare_fixture")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Shape = require("cosmic.shape")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local pinned_launcher = require("internal.build.pinned_launcher")
local release = require("cmd.cosmic.release")
local sys = require("cosmic.sys")

--- `store`: a root the binary carries is read through
--- [`Store.databases()`].
Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "o/cosmic.db", letters = "r" } } }

local record Ran
  code: integer
  out: string
  err: string
  --- Each API request's URL, in order.
  asked: {string}
end

--- What `--json` prints of one release.
local record Printed
  tag: string
  commit: string
  sha256: string?
end
local PRINTED <const>: Shape.Typed<Printed> = Shape.record_of("Printed")

local binary <const> = "the cosmic binary's bytes"
local digest <const> = Hash.hex_sha256(binary)
local newest <const> = string.rep("a", 40)
local older <const> = "ab" .. string.rep("c", 38)
local oldest <const> = "ab" .. string.rep("d", 38)
--- One asset as the API lists it with its release.
local function asset(id: integer, name: string): string
  return string.format('{"id":%d,"name":"%s","url":"https://api.github.com/repos/cosmic-lua/cosmic/releases/assets/%d",' ..
      '"browser_download_url":"https://github.com/cosmic-lua/cosmic/releases/download/x/%s","size":1,' ..
      '"state":"uploaded"}', id, name, id, name)
end
local all_assets <const> = "[" .. asset(1, "cosmic") .. "," .. asset(2, "SHA256SUMS") .. "," ..
  asset(3, "source.json") .. "]"

local function reply(status: string, body: string): string
  return "HTTP/1.1 " .. status .. "\r\nContent-Length: " .. tostring(#body) ..
    "\r\nConnection: close\r\n\r\n" .. body
end

local function ok(body: string): string return reply("200 OK", body) end

--- The tag of a release: `20261017-<commit>` for a commit, or what
--- has a `-` in it as it is.
local function tag_for(commit_or_tag: string): string
  if commit_or_tag:find("-", 1, true) ~= nil then return commit_or_tag end
  return "20261017-" .. commit_or_tag
end

--- The tag of `commit`'s release in the form since YYYYMMDD-<commit>.
local function dated(commit: string): string return "20261018-" .. commit end

--- One release as the API lists it, of a commit or of a tag.
local function entry(commit: string, published: string, draft?: boolean, assets?: string): string
  return string.format('{"id":1,"tag_name":"%s","draft":%s,"prerelease":true,"published_at":"%s",' ..
      '"html_url":"https://github.com/cosmic-lua/cosmic/releases/tag/x",' ..
      '"upload_url":"https://uploads.github.com/repos/cosmic-lua/cosmic/releases/1/assets{?name,label}",' ..
      '"assets":%s}', tag_for(commit), tostring(draft == true), published, assets or all_assets)
end

--- What this stand-in for git matching-refs returns for the tags of
--- these commits (or these tags, as [`tag_for`] takes them).
local function refs(...: string): string
  local items: mut {string} = {}
  for i, commit in ipairs({ ... }) do
    items[i] = '{"ref":"refs/tags/' .. tag_for(commit) .. '"}'
  end
  return ok("[" .. table.concat(items, ",") .. "]")
end

--- A page of main's history: these commits, newest first.
local function history(...: string): string
  local items: mut {string} = {}
  for i, commit in ipairs({ ... }) do
    items[i] = '{"sha":"' .. commit .. '"}'
  end
  return ok("[" .. table.concat(items, ",") .. "]")
end

--- The replies that find the newest of the three, then `rest`.
local function newest_then(...: string): {string}
  local script: mut {string} = {
    refs(newest, older, oldest),
    history(newest, older, oldest),
    ok(entry(newest, "2026-10-18T10:00:00Z")),
  }
  for _, one in ipairs({ ... }) do
    script[#script + 1] = one
  end
  return script
end

local function sums(): string return ok(digest .. "  cosmic\n") end

local function source(commit: string, d?: string): string
  return ok(string.format('{"commit":"%s","digest":"%s","run_url":"%s"}', commit, d or digest,
    "https://github.com/cosmic-lua/cosmic/actions/runs/1"))
end

local function run(words: {string}, script: {string}, env?: {string:string}, api?: string, classical?: boolean): Ran
  local scripts: mut {{string}} = {}
  for _, one in ipairs(script) do
    scripts[#scripts + 1] = { one }
  end
  local asked: mut {string} = {}
  local got = bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return release.run(bare_fixture.argv("release", words), {
      requested = function(url: string) asked[#asked + 1] = url end,
      script = scripts,
      classical = classical,
      api = api or "http://cosmic.test",
      downloads = "http://cosmic.test/download/",
      env = env or {},
      out = io.out,
      err = io.err,
    })
  end)
  return { code = got.code, out = got.out, err = got.err, asked = asked }
end

--- Whether `err` refuses a root presented as the server's certificate
--- only as no server's, which is asked of a trusted chain alone.
local function trusted(err: string): boolean
  return err:find("unsupported certificate purpose", 1, true) ~= nil or
    err:find("extendedKeyUsage does not allow this use", 1, true) ~= nil
end

--- Asserts `ran` exited with `code` saying `says`, and printed nothing.
local function ended(ran: Ran, code: integer, says: string)
  assert(ran.code == code, tostring(ran.code) .. " " .. ran.err)
  assert(ran.err:find(says, 1, true) ~= nil, ran.err)
  assert(ran.out == "", ran.out)
end

--- Asserts `ran` answered no: no release matched, or one failed verification.
local function failed(ran: Ran, says: string) ended(ran, 1, says) end

--- Asserts `ran` could not be done: a request failed, or its answer could not be read.
local function undone(ran: Ran, says: string) ended(ran, 5, says) end

local function test_the_newest_published_release_prints_as_a_pin()
  local ran = run({}, newest_then(sums(), source(newest)))
  assert(ran.code == 0, ran.err)
  assert(ran.out == newest .. "\nhttps://github.com/cosmic-lua/cosmic/releases/download/" ..
      tag_for(newest) .. "/cosmic\n" .. digest .. "\n", ran.out)
  assert(ran.out == release.pin_text(tag_for(newest), newest, digest), ran.out)
end

--- A release tagged YYYYMMDD-<commit> is the pin's, URL and all.
local function test_a_dated_release_prints_as_a_pin()
  local ran = run({}, {
    refs(dated(newest), older), history(newest, older),
    ok(entry(dated(newest), "2026-10-18T10:00:00Z")), sums(), source(newest) })
  assert(ran.code == 0, ran.err)
  assert(ran.out == newest .. "\nhttps://github.com/cosmic-lua/cosmic/releases/download/20261018-" ..
      newest .. "/cosmic\n" .. digest .. "\n", ran.out)
  assert(ran.out == release.pin_text(dated(newest), newest, digest), ran.out)
  assert(tostring(ran.asked[3]):find("/releases/tags/20261018-" .. newest, 1, true) ~= nil, tostring(ran.asked[3]))
end

--- A release promote.yml made the latest is no prerelease, and is found
--- as a prerelease is.
local function test_a_promoted_release_is_found()
  local ran = run({}, {
    refs(dated(newest), older), history(newest, older),
    ok((entry(dated(newest), "2026-10-18T10:00:00Z"):gsub('"prerelease":true', '"prerelease":false'))),
    sums(), source(newest) })
  assert(ran.code == 0, ran.err)
  assert(ran.out == release.pin_text(dated(newest), newest, digest), ran.out)
end

--- Dated tags are listed newest first. Tags of another form, the `next-<commit>` of the earliest releases among them,
--- are not releases.
local function test_dated_tags_are_found_and_other_tags_are_not()
  local ran = run({ "list" }, {
    refs(dated(newest), "latest-" .. newest, "v1.0", "2026101-" .. older, "20261018-" .. older:upper(),
      "next-" .. newest, older, oldest),
    history(newest, older, oldest),
    ok(entry(dated(newest), "2026-10-18T10:00:00Z")),
    ok(entry(older, "2026-10-17T10:00:00Z")),
    ok(entry(oldest, "2026-10-16T10:00:00Z")),
  })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "2026-10-18T10:00:00Z  " .. newest .. "\n" ..
      "2026-10-17T10:00:00Z  " .. older .. "\n" ..
      "2026-10-16T10:00:00Z  " .. oldest .. "\n", ran.out)
end

--- A prefix finds a dated tag though the date comes first.
local function test_a_commit_prefix_finds_a_dated_tag()
  local ran = run({ "--commit", "ABCCCCC" },
    { refs(dated(older), newest), ok(entry(dated(older), "2026-10-17T10:00:00Z")), sums(), source(older) })
  assert(ran.code == 0, ran.err)
  assert(ran.out:sub(1, 41) == older .. "\n", ran.out)
  assert(ran.out:find("/download/20261018-" .. older .. "/cosmic", 1, true) ~= nil, ran.out)
end

--- A prefix is looked up by its tags, not the pages: the script holds
--- no page, so reading one would fail the run.
local function test_a_commit_prefix_picks_its_release_by_its_tags()
  local ran = run({ "--commit", "ABCCCCC" },
    { refs(older), ok(entry(older, "2026-10-17T10:00:00Z")), sums(), source(older) })
  assert(ran.code == 0, ran.err)
  assert(ran.out:sub(1, 41) == older .. "\n", ran.out)
end

--- A tag with no release (404) or only a draft's is passed over, and
--- the rest are sorted newest first.
local function test_a_prefix_passes_over_tags_without_a_release()
  local bare_tag = "abcdef0" .. string.rep("1", 33)
  local draft = "abcdef0" .. string.rep("4", 33)
  local earlier = "abcdef0" .. string.rep("2", 33)
  local later = "abcdef0" .. string.rep("3", 33)
  local ran = run({ "list", "--commit", "abcdef0" }, {
    refs(bare_tag, draft, earlier, later),
    reply("404 Not Found", "{}"),
    ok(entry(draft, "2026-10-19T10:00:00Z", true)),
    ok(entry(earlier, "2026-10-17T10:00:00Z")),
    ok(entry(later, "2026-10-18T10:00:00Z")),
  })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "2026-10-18T10:00:00Z  " .. later .. "\n2026-10-17T10:00:00Z  " .. earlier .. "\n", ran.out)
  failed(run({ "--commit", "abcdef0" }, { refs() }), "no release matches, among the tags of commits starting with abcdef0")
  failed(run({ "--commit", "abcdef0", "--until", "2026-01-01" }, { refs(earlier), ok(entry(earlier, "2026-10-17T10:00:00Z")) }),
    "published by --until 2026-01-01")
  undone(run({ "--commit", "abcdef0" }, { reply("404 Not Found", "{}") }), "matching-refs/tags: status 404")
end

local function test_a_prefix_two_releases_share_is_refused_naming_both()
  local first = "1234567" .. string.rep("0", 33)
  local second = "1234567" .. string.rep("1", 33)
  local ran = run({ "--commit", "1234567" },
    { refs(first, second), ok(entry(first, "2026-10-18T10:00:00Z")), ok(entry(second, "2026-10-17T10:00:00Z")) })
  undone(ran, first)
  assert(ran.err:find(second, 1, true) ~= nil, ran.err)
end

local function test_a_prefix_naming_too_many_tags_is_refused()
  local many: mut {string} = {}
  for i = 1, 11 do
    many[i] = string.format("1234567%033x", i)
  end
  undone(run({ "--commit", "1234567" }, { refs(table.unpack(many)) }), "11 tags match commits starting with 1234567")
  -- Ten are each asked for, none with a release.
  local ten: mut {string} = { refs(table.unpack(many, 1, #many - 1)) }
  for _ = 2, 11 do
    ten[#ten + 1] = reply("404 Not Found", "{}")
  end
  failed(run({ "--commit", "1234567" }, ten), "no release matches, among the tags")
end

--- The history is main's, asked for cut at `--until`; a commit made by
--- then whose release was published after is passed over, a time
--- includes itself, and a date runs to the second before the next
--- midnight.
local function test_until_takes_the_latest_published_at_or_before()
  local late = "ab" .. string.rep("e", 38)
  local at = run({ "--until", "2026-10-17T10:00:00Z" }, {
    refs(late, older, oldest), history(late, older, oldest),
    ok(entry(late, "2026-10-17T10:30:00Z")), ok(entry(older, "2026-10-17T10:00:00Z")),
    sums(), source(older) })
  assert(at.code == 0, at.err)
  assert(at.out:sub(1, 41) == older .. "\n", "a time includes itself: " .. at.out)
  assert(at.asked[2] == "http://cosmic.test/repos/cosmic-lua/cosmic/commits?sha=main&per_page=100&until=2026-10-17T10:00:00Z&page=1",
    tostring(at.asked[2]))
  local day = run({ "--until", "2026-10-17" }, {
    refs(late, older), history(late, older),
    ok(entry(late, "2026-10-18T00:00:00Z")), ok(entry(older, "2026-10-17T23:59:59Z")),
    sums(), source(older) })
  assert(day.code == 0, day.err)
  assert(day.out:sub(1, 41) == older .. "\n", "a date ends before the next one's midnight: " .. day.out)
  assert(tostring(day.asked[2]):find("&until=2026-10-17T23:59:59Z&", 1, true) ~= nil, tostring(day.asked[2]))
  failed(run({ "--until", "2026-01-01" }, { refs(newest), history() }), "no release matches, published by --until")
end

--- An untagged commit is not asked for, and a tagged one whose release
--- is gone (404), a draft, or unlike a published release (a required
--- asset missing, or named twice) is passed over.
local function test_history_passes_over_commits_without_a_usable_release()
  local untagged = string.rep("9", 40)
  local gone = "ab" .. string.rep("e", 38)
  local draft = "ab" .. string.rep("f", 38)
  local ran = run({}, {
    refs(newest, gone, draft, oldest, older),
    history(untagged, newest, gone, draft, oldest, older),
    ok(entry(newest, "2026-10-18T10:00:00Z", false, '[' .. asset(1, "cosmic") .. "," .. asset(2, "SHA256SUMS") .. ']')),
    reply("404 Not Found", "{}"),
    ok(entry(draft, "2026-10-18T09:30:00Z", true)),
    ok(entry(oldest, "2026-10-18T09:00:00Z", false,
      all_assets:sub(1, -2) .. "," .. asset(4, "cosmic") .. "]")),
    ok(entry(older, "2026-10-17T10:00:00Z")),
    sums(), source(older),
  })
  assert(ran.code == 0, ran.err)
  assert(ran.out:sub(1, 41) == older .. "\n", ran.out)
end

--- A release that holds other assets too (the host programs, or one a later release adds) is one, and its SHA256SUMS
--- may name them after `cosmic`: a cosmic keeps finding the releases made after it. A required asset named twice is
--- no release.
local function test_a_release_with_other_assets_is_used()
  local hosts = all_assets:sub(1, -2) .. "," .. asset(4, "cosmic-linux-aarch64") .. "," ..
    asset(5, "cosmic-linux-x86_64") .. "," .. asset(6, "cosmic-macos-arm64") .. "," ..
    asset(7, "cosmic-plan9-mips") .. "]"
  local twice = all_assets:sub(1, -2) .. "," .. asset(4, "SHA256SUMS") .. "]"
  local other = string.rep("b", 64)
  local ran = run({}, {
    refs(newest, older), history(newest, older),
    ok(entry(newest, "2026-10-18T10:00:00Z", false, twice)),
    ok(entry(older, "2026-10-17T10:00:00Z", false, hosts)),
    ok(digest .. "  cosmic\n" .. other .. "  cosmic-linux-aarch64\n" .. other .. "  cosmic-linux-x86_64\n" ..
        other .. "  cosmic-macos-arm64\n"),
    source(older),
  })
  assert(ran.code == 0, ran.err)
  assert(ran.out == release.pin_text(tag_for(older), older, digest), ran.out)
end

--- A full page of history leads to the next, even one with no tagged
--- commit; a commit the next repeats (history that grew between the two
--- requests) is asked for once.
local function test_history_is_read_past_a_page_without_a_tag()
  local untagged: mut {string} = {}
  for i = 1, 99 do
    untagged[i] = string.format("%040x", i)
  end
  untagged[#untagged + 1] = older
  local blank: mut {string} = {}
  for i = 1, 100 do
    blank[i] = string.format("%040x", 1000 + i)
  end
  local ran = run({ "list" }, {
    refs(newest, older, oldest),
    history(table.unpack(blank)),
    history(table.unpack(untagged)),
    ok(entry(older, "2026-10-17T10:00:00Z")),
    history(older, oldest),
    ok(entry(oldest, "2026-10-16T10:00:00Z")),
  })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "2026-10-17T10:00:00Z  " .. older .. "\n2026-10-16T10:00:00Z  " .. oldest .. "\n", ran.out)
  assert(#ran.asked == 6, "older is asked for once: " .. table.concat(ran.asked, " "))
end

--- The read ends once every tagged commit has been passed, mid-page:
--- the script holds no next page. With no tags it reads no history.
local function test_history_ends_once_every_tag_is_passed()
  local page: mut {string} = { older }
  for i = 2, 100 do
    page[#page + 1] = string.format("%040x", i)
  end
  local ran = run({ "list" }, { refs(older), history(table.unpack(page)), ok(entry(older, "2026-10-17T10:00:00Z")) })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "2026-10-17T10:00:00Z  " .. older .. "\n", ran.out)
  local none = run({}, { refs() })
  failed(none, "no release matches")
  assert(#none.asked == 1, table.concat(none.asked, " "))
end

--- Past 100 full pages with a tag not yet passed, it fails rather than
--- give part of the history.
local function test_history_past_100_pages_fails()
  local blank: mut {string} = {}
  for i = 1, 100 do
    blank[i] = string.format("%040x", i)
  end
  local script: mut {string} = { refs(newest) }
  for _ = 2, 101 do
    local page = history(table.unpack(blank))
    script[#script + 1] = page
  end
  undone(run({}, script), "main's history runs past 100 pages")
end

local function test_a_full_commit_is_looked_up_by_its_tags()
  local ran = run({ "--commit", oldest }, { refs(oldest), ok(entry(oldest, "2026-10-16T10:00:00Z")), sums(), source(oldest) })
  assert(ran.code == 0, ran.err)
  assert(ran.out:sub(1, 41) == oldest .. "\n", ran.out)
  failed(run({ "--commit", oldest }, { refs(oldest), reply("404 Not Found", "{}") }),
    "no release matches, among the tags of commits starting with " .. oldest)
end

local function test_a_release_that_disagrees_with_itself_fails()
  failed(run({}, newest_then(sums(), source(older))), "source.json names commit " .. older)
  local other = string.rep("0", 64)
  failed(run({}, newest_then(sums(), source(newest, other))), "source.json names digest " .. other)
  failed(run({}, newest_then(ok(""))), "no digest for cosmic")
  undone(run({}, newest_then(ok(string.rep("x", 65537)))), "more than 65536 bytes")
end

local function test_o_writes_the_verified_binary_executable(tmp: string)
  local path = tmp .. "/cosmic"
  local ran = run({ "get", "-o", path }, newest_then(sums(), source(newest), ok(binary)))
  assert(ran.code == 0, ran.err)
  assert(ran.out == "", ran.out)
  assert(assert(Fs.read(path)) == binary)
  local st = assert(Fs.stat(path))
  assert((st.mode & 0x1ff) == 0x1ed, string.format("%o", st.mode))
end

--- `-o` a FIFO (or a device, `/dev/stdout`) takes the binary in place
--- once it is verified, never a rename that would replace the FIFO; a
--- binary that fails its digest never reaches it.
local function test_o_writes_a_fifo_in_place_once_verified(tmp: string)
  local pipe = tmp .. "/pipe"
  assert(sys.mkfifo(pipe))
  -- A reader that waits for no writer, so the verb's open does not wait.
  local reader = assert(sys.open(pipe, sys.O_RDONLY | sys.O_NONBLOCK))
  local ran = run({ "get", "-o", pipe }, newest_then(sums(), source(newest), ok(binary)))
  assert(ran.code == 0, ran.err)
  assert(assert(sys.read(reader, #binary + 1)) == binary)
  failed(run({ "get", "-o", pipe }, newest_then(sums(), source(newest), ok("other bytes"))), "sha256 mismatch")
  local after, _ = sys.read(reader, 64)
  assert(after == nil or after == "", "a binary that failed its digest reached the FIFO: " .. tostring(after))
  local missing = run({ "get", "-o", pipe }, newest_then(sums(), source(newest), reply("404 Not Found", "")))
  assert(missing.code == 5 and missing.err:find("HTTP 404", 1, true) ~= nil and missing.out == "",
    tostring(missing.code) .. " " .. missing.err)
  local pin = tmp .. "/pin.fifo"
  assert(sys.mkfifo(pin))
  local pin_reader = assert(sys.open(pin, sys.O_RDONLY | sys.O_NONBLOCK))
  local pinned = run({ "pin", pin }, newest_then(sums(), source(newest), ok(binary)))
  assert(pinned.code == 0, pinned.err)
  assert(assert(sys.read(pin_reader, 4096)):find(newest, 1, true) ~= nil, "the pin did not reach its FIFO")
  assert(sys.close(pin_reader))
  assert(sys.close(reader))
  assert(assert(sys.lstat(pipe)).kind == "fifo", "the FIFO was replaced")
  local ran_null = run({ "get", "-o", "/dev/null" }, newest_then(sums(), source(newest), ok(binary)))
  assert(ran_null.code == 0, ran_null.err)
  assert(assert(sys.lstat("/dev/null")).kind == "char")
  local launched = run({ "launcher", pipe }, {})
  assert(launched.code == 2 and launched.err:find("a launcher is a file", 1, true) ~= nil, launched.err)
end

local function test_a_binary_that_is_not_the_digest_leaves_nothing(tmp: string)
  local path = tmp .. "/cosmic"
  failed(run({ "get", "-o", path }, newest_then(sums(), source(newest), ok("other bytes"))), "sha256 mismatch")
  assert(not assert(Fs.status(path)).exists)
  assert(#assert(Fs.list(tmp)) == 0, "a temporary file was left")
  local pin = tmp .. "/pin"
  failed(run({ "pin", pin }, newest_then(sums(), source(newest), ok("other bytes"))), "sha256 mismatch")
  local missing = run({ "pin", pin }, newest_then(sums(), source(newest), reply("404 Not Found", "")))
  assert(missing.code == 5 and missing.err:find("HTTP 404", 1, true) ~= nil, tostring(missing.code) .. " " .. missing.err)
  assert(not assert(Fs.status(pin)).exists)
end

local function test_cache_fills_bootstraps_cache_once(tmp: string)
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  local want = tmp .. "/cache/cosmic/bootstrap/cosmic-" .. digest
  local ran = run({ "get", "--cache" }, newest_then(sums(), source(newest), ok(binary)), env)
  assert(ran.code == 0, ran.err)
  assert(ran.out == want .. "\n", ran.out)
  assert(assert(Fs.read(want)) == binary)
  -- No reply for the binary: a second download would fail the run. A
  -- run cut off before its chmod leaves the file unexecutable.
  assert(Fs.chmod(want, 0x1a4))
  local again = run({ "get", "--cache" }, newest_then(sums(), source(newest)), env)
  assert(again.code == 0, again.err)
  assert(again.out == want .. "\n", again.out)
  assert((assert(Fs.stat(want)).mode & 0x1ff) == 0x1ed, "a cached binary is made executable again")
end

local function test_pin_writes_the_pin_once_the_bytes_check(tmp: string)
  local pin = tmp .. "/cosmic-driver.pin"
  local ran = run({ "pin", pin }, newest_then(sums(), source(newest), ok(binary)))
  assert(ran.code == 0, ran.err)
  assert(ran.out == "", ran.out)
  assert(assert(Fs.read(pin)) == release.pin_text(tag_for(newest), newest, digest))
  assert(#assert(Fs.list(tmp)) == 1, "only the pin is kept")
  local path = tmp .. "/bin"
  local both = run({ "pin", "-o", path, pin }, newest_then(sums(), source(newest), ok(binary)))
  assert(both.code == 0, both.err)
  assert(assert(Fs.read(path)) == binary)
end

--- `pin -` prints the pin once the bytes check, writing no file.
local function test_pin_to_a_dash_prints_it(tmp: string)
  local ran = run({ "pin", "-" }, newest_then(sums(), source(newest), ok(binary)))
  assert(ran.code == 0, ran.err)
  assert(ran.out == release.pin_text(tag_for(newest), newest, digest), ran.out)
  assert(#assert(Fs.list(tmp)) == 0, "no file is written")
end

--- `launcher` sets a project up: the launcher [`internal.build.pinned_launcher`]
--- writes for the file's name, executable, and beside it the pin `pin`
--- writes, each only once the binary's bytes check.
local function test_launcher_writes_the_script_and_its_pin(tmp: string)
  local launcher = tmp .. "/bin/cosmic"
  assert(Fs.mkdirs(tmp .. "/bin"))
  local ran = run({ "launcher", launcher }, newest_then(sums(), source(newest), ok(binary)))
  assert(ran.code == 0, ran.err)
  assert(ran.out == "", ran.out)
  assert(assert(Fs.read(launcher)) == assert(pinned_launcher.script("cosmic")))
  assert((assert(Fs.stat(launcher)).mode & 0x1ff) == 0x1ed, "the launcher is not executable")
  assert(assert(Fs.read(launcher .. ".pin")) == release.pin_text(tag_for(newest), newest, digest))
  assert(#assert(Fs.list(tmp .. "/bin")) == 2, "only the launcher and its pin are kept")
  local other = tmp .. "/bin/next"
  failed(run({ "launcher", other }, newest_then(sums(), source(newest), ok("other bytes"))), "sha256 mismatch")
  assert(not assert(Fs.status(other)).exists and not assert(Fs.status(other .. ".pin")).exists)
end

--- A `launcher` file that could not be written whole is refused before any request, each for its own reason,
--- and leaves no pin behind.
local function test_a_launcher_it_cannot_write_is_refused(tmp: string)
  local cases: {{string}} = {
    { "takes one file, but was given 0 words", "launcher" },
    { "takes one file, but was given 2 words", "launcher", tmp .. "/a", tmp .. "/a.pin" },
    { "no such option: --pin", "launcher", "--pin", tmp .. "/a.pin", tmp .. "/a" },
    { "no such option: --json", "launcher", "--json", tmp .. "/a" },
    { "give -o or --cache, not both", "launcher", "-o", tmp .. "/b", "--cache", tmp .. "/a" },
    { "an empty file name", "launcher", "" },
    { "a launcher is named with", "launcher", tmp .. "/a b" },
    { "is a directory", "launcher", tmp .. "/.." },
    { "is a directory", "launcher", tmp },
    { "is a directory", "launcher", tmp .. "/a/" },
  }
  for _, case in ipairs(cases) do
    local words: mut {string} = {}
    for at = 2, #case do
      words[#words + 1] = assert(case[at])
    end
    local ran = run(words, {})
    assert(ran.code == 2, table.concat(words, " ") .. ": " .. tostring(ran.code) .. " " .. ran.err)
    assert(ran.err:find(assert(case[1]), 1, true) ~= nil, ran.err)
    assert(#ran.asked == 0, "a refused command line reached the network")
  end
  assert(#assert(Fs.list(tmp)) == 0, "a refused command line wrote a file")
end

local function test_list_prints_the_matches_newest_first()
  local ran = run({ "list" }, {
    refs(newest, older, oldest), history(newest, older, oldest),
    ok(entry(newest, "2026-10-18T10:00:00Z")), ok(entry(older, "2026-10-17T10:00:00Z")),
    ok(entry(oldest, "2026-10-16T10:00:00Z")),
  })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "2026-10-18T10:00:00Z  " .. newest .. "\n" ..
      "2026-10-17T10:00:00Z  " .. older .. "\n" ..
      "2026-10-16T10:00:00Z  " .. oldest .. "\n", ran.out)
  local none = run({ "list", "--commit", "abcdeff" }, { refs() })
  assert(none.code == 0, none.err)
  assert(none.out == "", none.out)
  local empty = run({ "list", "--json", "--commit", "abcdeff" }, { refs() })
  assert(empty.code == 0, empty.err)
  assert(empty.out == "", empty.out)
  local json = run({ "list", "--json", "-n", "1" }, newest_then())
  assert(json.code == 0, json.err)
  local first, why = PRINTED:decode_into(json.out)
  assert(first ~= nil and json.out:find("\n", 1, true) == #json.out, tostring(why))
  assert(first.commit == newest and first.tag == tag_for(newest), json.out)
end

local function test_json_prints_the_verified_release()
  local ran = run({ "--json" }, newest_then(sums(), source(newest)))
  assert(ran.code == 0, ran.err)
  local decoded, why = Shape.decode_into(ran.out, PRINTED.spec)
  assert(decoded ~= nil, why)
  assert(decoded.sha256 == digest and decoded.commit == newest, ran.out)
end

local function test_a_rate_limit_says_to_set_a_token()
  undone(run({}, { reply("403 Forbidden", "{}") }), "set GH_TOKEN")
  local held = run({}, { reply("403 Forbidden", "{}") }, { GH_TOKEN = "x" })
  undone(held, "rate limit")
  assert(held.err:find("GH_TOKEN", 1, true) == nil, held.err)
end

local function test_a_command_line_it_cannot_use_is_refused()
  for _, words in ipairs({
      { "--commit", "abc" },
      { "--commit", "xyzxyzx" },
      { "--until", "yesterday" },
      { "get", "-o", "a", "--cache" },
      { "get" },
      { "get", "--system", "", "-o", "a" },
      { "get", "--system", "../cosmic", "-o", "a" },
      { "get", "--system", "Linux", "-o", "a" },
      { "list", "--system", "linux-x86_64" },
      { "get", "--json" },
      { "list", "-o", "a" },
      { "list", "word" },
      { "-n", "3" },
      { "list", "-n", "0" },
      { "--cache" },
      { "get", "-o", "" },
      { "pin" },
      { "word" },
  }) do
    local ran = run(words, {})
    assert(ran.code == 2, table.concat(words, " ") .. ": " .. tostring(ran.code) .. " " .. ran.err)
    assert(ran.err:find("cosmic release", 1, true) ~= nil, ran.err)
  end
end

--- Each refusal names what was wrong and ends in the usage of the command the line named, or of
--- the verb when it named none.
local function test_a_refusal_ends_in_its_own_usage()
  for _, case in ipairs({
      { "no such command: lsit; did you mean list?; usage: cosmic release [list | get | pin | launcher] [options]",
          "lsit" },
      { "put the command first: cosmic release pin [options]; usage: cosmic release [list",
          "--commit", "abc1234", "pin", "f" },
      { "no such option: --pin; `cosmic release help show` lists the options; usage: cosmic release [list", "--pin", "f" },
      { "pin: an empty file name; usage: cosmic release pin [options] <file>|-", "pin", "" },
      { "-o takes a file the verified binary is written to, not -", "get", "-o", "-" },
      { "launcher writes its pin beside it, as <file>.pin, so it takes a file, not -", "launcher", "-" },
      { "get: give -o <file> or --cache", "get" },
      { "no such command: x; usage: cosmic release [list", "--json", "x" },
      { "no such command: show; usage: cosmic release [list", "show" },
      { "no such command: xyz; usage: cosmic release [list", "xyz" },
      { "no such command: an empty word names none; usage: cosmic release [list", "" },
  }) do
    local words: mut {string} = {}
    for at = 2, #case do
      words[#words + 1] = assert(case[at])
    end
    local ran = run(words, {})
    assert(ran.code == 2, table.concat(words, " ") .. ": " .. tostring(ran.code) .. " " .. ran.err)
    assert(ran.err:find(assert(case[1]), 1, true) ~= nil, ran.err)
  end
end

--- GitHub's own hosts take a classical key exchange too, as they offer
--- no hybrid ML-KEM one; a test's stand-ins do not, and `asked` wins.
local function test_githubs_hosts_take_a_classical_key_exchange()
  local stand_in = "https://127.0.0.1:1/repos/o/r"
  assert(release.classical_for() == true)
  assert(release.classical_for(stand_in) == false)
  assert(release.classical_for(nil, stand_in) == false)
  assert(release.classical_for(stand_in, nil, true) == true)
  assert(release.classical_for(nil, nil, false) == false)
end

local function test_sums_digest_reads_the_cosmic_line()
  assert(release.sums_digest(string.rep("A", 64) .. " *cosmic\n") == string.rep("a", 64))
  assert(release.sums_digest(string.rep("a", 64) .. "  other\n") == nil)
  assert(release.sums_digest(string.rep("a", 63) .. "  cosmic\n") == nil)
  local twice = string.rep("a", 64) .. "  cosmic\n"
  assert(release.sums_digest(twice .. twice) == nil)
end

--- `--system` takes a host program: the asset asked for, the digest it is
--- held to, the URL printed and pinned, and the cache's name are its own,
--- and source.json, which names the portable binary's digest, is held to
--- that one's line.
local function test_system_takes_a_host_program_by_its_own_digest(tmp: string)
  local host <const> = "a host program's bytes"
  local host_digest = Hash.hex_sha256(host)
  local both = ok(digest .. "  cosmic\n" .. string.rep("1", 64) .. "  cosmic-linux-aarch64\n" ..
      host_digest .. "  cosmic-linux-x86_64\n")
  local want = newest .. "\nhttps://github.com/cosmic-lua/cosmic/releases/download/" .. tag_for(newest) ..
    "/cosmic-linux-x86_64\n" .. host_digest .. "\n"
  local words: {string} = { "--system", "linux-x86_64" }
  local shown = run(words, newest_then(both, source(newest)))
  assert(shown.code == 0 and shown.out == want, shown.err .. shown.out)
  local json = run({ "--json", "--system", "linux-x86_64" }, newest_then(both, source(newest)))
  assert(json.code == 0 and json.out:find('/cosmic-linux-x86_64"', 1, true) ~= nil and
      json.out:find(host_digest, 1, true) ~= nil, json.err .. json.out)
  local path = tmp .. "/host"
  local got = run({ "get", "-o", path, "--system", "linux-x86_64" }, newest_then(both, source(newest), ok(host)))
  assert(got.code == 0, got.err)
  assert(assert(Fs.read(path)) == host)
  -- The portable binary served in its place is refused, and so is a
  -- URL other than the host program's: a miss names what was asked for.
  local swapped = run({ "get", "-o", tmp .. "/no", "--system", "linux-x86_64" },
    newest_then(both, source(newest), ok(binary)))
  failed(swapped, "sha256 mismatch")
  local missing = run({ "get", "-o", tmp .. "/no", "--system", "linux-x86_64" },
    newest_then(both, source(newest), reply("404 Not Found", "")))
  assert(missing.code == 5 and missing.err:find("/cosmic-linux-x86_64: HTTP 404", 1, true) ~= nil, missing.err)
  assert(not assert(Fs.status(tmp .. "/no")).exists)
  local cached = run({ "get", "--cache", "--system", "linux-x86_64" }, newest_then(both, source(newest), ok(host)),
    { XDG_CACHE_HOME = tmp .. "/cache" })
  assert(cached.code == 0 and cached.out == tmp .. "/cache/cosmic/bootstrap/cosmic-" .. host_digest .. "\n",
    cached.err .. cached.out)
  local launched = run({ "launcher", "--system", "linux-x86_64", tmp .. "/run" },
    newest_then(both, source(newest), ok(host)))
  assert(launched.code == 0, launched.err)
  assert(assert(Fs.read(tmp .. "/run.pin")) == want)
  -- source.json disagrees with the portable binary's line.
  failed(run(words, newest_then(both, source(newest, host_digest))), "source.json names digest " .. host_digest)
  -- A release with no such host program is refused, saying which it has.
  failed(run({ "--system", "linux-riscv64" }, newest_then(both, source(newest))),
    "no digest for cosmic-linux-riscv64: the release's host programs are for linux-aarch64, linux-x86_64")
  failed(run(words, newest_then(sums(), source(newest))),
    "no digest for cosmic-linux-x86_64: the release holds no host programs")
end

--- A TLS 1.2 server's first flight presenting the root the binary
--- carries under `label`: as far as a script can take a handshake, and
--- far enough to see the root trusted or not (cosmic/http_store_test.tl
--- has the same).
local function presenting(label: string): string
  local databases = Store.databases()
  local own = assert(databases[#databases])
  local rows = assert(own:rows(
    "SELECT hex(der) FROM ca_roots WHERE label = ?1", { { text = label } }))
  local der = assert(Codec.unhex(assert(rows[1]):text(1)))
  local function message(kind: integer, body: string): string
    return string.char(kind) .. string.pack(">I3", #body) .. body
  end
  local hello = message(2, "\3\3" .. string.rep("B", 32) .. "\0" .. "\192\48" .. "\0")
  local certificate = message(11, string.pack(">I3", #der + 3) .. string.pack(">I3", #der) .. der)
  local records = hello .. certificate
  return "\22\3\3" .. string.pack(">I2", #records) .. records
end

--- The API's response names the digests downloads are checked against, so
--- its server is trusted by the minimal roots, not every carried one: one presenting a
--- root outside them is refused for this request's choice of roots, and
--- one inside them only as no server's certificate (a root's key usage).
--- COSMIC_CA_ROOTS=mozilla makes every carried root the default, so the
--- refusal is the verb's own choice of roots, not the default's.
local function test_the_api_is_trusted_by_the_minimal_roots_alone()
  local api = "https://cosmic.test/repo"
  local outside: Ran? = nil
  assert(Env.with("COSMIC_CA_ROOTS", "mozilla", function()
    outside = run({}, { presenting("Telia RSA TLS Root CA v3") }, {}, api, true)
  end))
  undone(assert(outside), "opts.roots")
  local inside = run({}, { presenting("ISRG Root X1") }, {}, api, true)
  assert(inside.code == 5 and trusted(inside.err) and inside.out == "", inside.err)
end

--- A run against GitHub's own hosts hands each request the classical
--- choice: the scripted TLS 1.2 flight gets as far as the certificate.
local function test_a_run_against_github_takes_a_classical_key_exchange()
  local function against(classical?: boolean): string
    local ran = bare_fixture.capture(function(io: bare_fixture.Writers): integer
      return release.run({ "release" }, {
        script = { { presenting("ISRG Root X1") } }, classical = classical, env = {}, out = io.out, err = io.err,
      })
    end)
    assert(ran.code == 5, tostring(ran.code))
    return ran.err
  end
  local taken = against(nil)
  assert(trusted(taken), taken)
  local strict = against(false)
  assert(not trusted(strict), strict)
end
