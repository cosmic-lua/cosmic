--- [`internal/build/vendor.tl`] over archives built here -- tar and zip -- and
--- over a plain file for the single-file PIN: what the tree holds
--- afterward, and what it refuses.
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Stream = require("cosmic.stream")
local Tar = require("cosmic.tar")
local Zip = require("cosmic.zip")
local sys = require("cosmic.sys")
local Vendor = require("internal.build.vendor")

local function write_all(root: string, files: {string:string})
  assert(Fs.mkdirs(root))
  for path, data in pairs(files) do
    local dir = path:match("^(.*)/[^/]+$")
    if dir ~= nil then
      assert(Fs.mkdirs(root .. "/" .. dir))
    end
    assert(Fs.write(root .. "/" .. path, data))
  end
end

--- A tar archive at `path` holding `files`, each with `modes[path]` or
--- the default mode.
local function write_tar(path: string, files: {string:string}, modes?: {string:integer})
  local w = assert(Stream.create(path))
  local tw = Tar.writer(w)
  for entry_path, data in pairs(files) do
    local mode = if modes ~= nil then modes[entry_path] else nil end
    assert(tw:add_file(entry_path, data, { mode = mode }))
  end
  assert(tw:close())
end

--- A zip archive at `path` holding `files`.
local function write_zip(path: string, files: {string:string})
  local w = assert(Stream.create(path))
  local zw = Zip.writer(w)
  for entry_path, data in pairs(files) do
    assert(zw:add_file(entry_path, data, { method = "store" }))
  end
  assert(zw:close())
end

--- A tree holding PIN and a stale file, and a tar archive holding
--- `files`; returns what `vendor.tl` exited with.
local function run(dir: string, pin: string, files: {string:string},
                   modes?: {string:integer}): integer
  write_all(dir .. "/tree", { ["PIN"] = pin, ["old/gone.c"] = "stale" })
  local archive = dir .. "/archive.tar"
  write_tar(archive, files, modes)
  return Vendor.run({ dir .. "/tree", archive }, "internal/build/vendor.tl")
end

--- Nothing but the tree itself is left beside it: no scratch directory.
local function only_the_tree(dir: string)
  local names = assert(Fs.list(dir))
  for _, name in ipairs(names) do
    assert(name:find("vendor", 1, true) == nil, "a scratch directory was left: " .. name)
  end
end

local function test_a_tree_keeps_what_the_pin_names(dir: string)
  local status = run(dir,
    "version 1\nstrip pkg-1/\nkeep src/*.c\nkeep include/**\ndrop src/main.c\n", {
      ["pkg-1/src/one.c"] = "one",
      ["pkg-1/src/main.c"] = "a program's own main",
      ["pkg-1/src/deep/two.c"] = "not one segment down",
      ["pkg-1/include/a/b.h"] = "header",
      ["pkg-1/doc/manual.html"] = "prose",
      ["other/src/three.c"] = "outside the prefix",
    })
  assert(status == 0)
  local tree = dir .. "/tree"
  assert(assert(Fs.read(tree .. "/src/one.c")) == "one")
  assert(assert(Fs.read(tree .. "/include/a/b.h")) == "header")
  assert(not assert(Fs.status(tree .. "/src/main.c")).exists)
  assert(not assert(Fs.status(tree .. "/src/deep")).exists)
  assert(not assert(Fs.status(tree .. "/doc")).exists)
  assert(not assert(Fs.status(tree .. "/old")).exists, "the stale tree was not pruned")
  assert(assert(Fs.status(tree .. "/PIN")).exists)
  only_the_tree(dir)
end

local function test_a_link_to_a_directory_is_removed_not_followed(dir: string)
  write_all(dir .. "/outside", { ["kept.c"] = "not the tree's" })
  write_all(dir .. "/tree", { ["PIN"] = "strip pkg/\nkeep src/*.c\n" })
  assert(Fs.symlink("../outside", dir .. "/tree/linked"))
  write_tar(dir .. "/archive.tar", { ["pkg/src/one.c"] = "one" })
  assert(Vendor.run({ dir .. "/tree", dir .. "/archive.tar" }, "internal/build/vendor.tl") == 0)
  local link, _ = Fs.readlink(dir .. "/tree/linked")
  assert(link == nil, "the link was left")
  assert(assert(Fs.read(dir .. "/outside/kept.c")) == "not the tree's", "the link was followed")
end

local function test_a_leading_dot_slash_is_not_part_of_a_path(dir: string)
  assert(run(dir, "strip pkg/\nkeep src/*.c\n", {
    ["./pkg/src/one.c"] = "one",
  }) == 0)
  assert(assert(Fs.read(dir .. "/tree/src/one.c")) == "one")
end

local function test_permission_bits_survive(dir: string)
  assert(run(dir, "strip pkg/\nkeep bin/*\n", {
    ["pkg/bin/tool"] = "#!/bin/sh\n",
  }, { ["pkg/bin/tool"] = 0x1ed }) == 0)
  local st = assert(sys.stat(dir .. "/tree/bin/tool"))
  assert(st.mode & 0x1ff == 0x1ed, "the executable bit was dropped")
end

local function test_an_escaping_entry_refuses_the_whole_archive(dir: string)
  assert(run(dir, "keep *.c\n", {
    ["a.c"] = "a",
    ["../escaped.c"] = "out",
  }) == 1)
  assert(not assert(Fs.status(dir .. "/escaped.c")).exists)
  assert(assert(Fs.read(dir .. "/tree/old/gone.c")) == "stale", "the tree changed")
  only_the_tree(dir)
end

local function test_a_keep_that_matches_nothing_changes_nothing(dir: string)
  assert(run(dir, "keep missing.c\n", { ["a.c"] = "a" }) == 1)
  assert(assert(Fs.read(dir .. "/tree/old/gone.c")) == "stale")
  assert(not assert(Fs.status(dir .. "/tree/a.c")).exists)
end

local function test_a_pin_with_no_keep_at_all_is_refused(dir: string)
  assert(run(dir, "version 1\n", { ["a.c"] = "a" }) == 1)
  assert(assert(Fs.read(dir .. "/tree/old/gone.c")) == "stale")
end

local function test_keeps_from_a_zip_archive_too(dir: string)
  write_all(dir .. "/tree", { ["PIN"] = "strip pkg/\nkeep src/*.c\n" })
  local archive = dir .. "/archive.zip"
  write_zip(archive, {
    ["pkg/src/one.c"] = "one",
    ["pkg/doc/readme.txt"] = "prose",
  })
  assert(Vendor.run({ dir .. "/tree", archive }, "internal/build/vendor.tl") == 0)
  assert(assert(Fs.read(dir .. "/tree/src/one.c")) == "one")
  assert(not assert(Fs.status(dir .. "/tree/doc")).exists)
end

local function test_a_single_file_pin_vendors_the_download_as_its_file(dir: string)
  write_all(dir .. "/tree", {
    ["PIN"] = "url https://example.com/certs/upstream-name.pem\nfile cacert.pem\nkeep cacert.pem\n",
    ["old/gone.c"] = "stale",
  })
  local download = dir .. "/upstream-name.pem"
  assert(Fs.write(download, "cert bytes"))
  assert(Vendor.run({ dir .. "/tree", download }, "internal/build/vendor.tl") == 0)
  assert(assert(Fs.read(dir .. "/tree/cacert.pem")) == "cert bytes")
  assert(not assert(Fs.status(dir .. "/tree/old")).exists, "the stale tree was not pruned")
end

local function test_a_single_file_pin_whose_keep_misses_its_file_is_refused(dir: string)
  write_all(dir .. "/tree", { ["PIN"] = "file cacert.pem\nkeep other.pem\n" })
  local download = dir .. "/cacert.pem"
  assert(Fs.write(download, "cert bytes"))
  assert(Vendor.run({ dir .. "/tree", download }, "internal/build/vendor.tl") == 1)
  assert(not assert(Fs.status(dir .. "/tree/cacert.pem")).exists)
end

--- An archive [`cosmic.archive`] cannot read, under a PIN that names no
--- `file`, is an error: vendoring it as one blob would ignore every keep
--- and exit 0.
local function test_an_unreadable_archive_without_a_file_line_is_an_error(dir: string)
  write_all(dir .. "/tree", {
    ["PIN"] = "url https://example.com/pkg.tar.gz\nkeep src/*.c\n",
    ["src/kept.c"] = "the tree as it was",
  })
  local download = dir .. "/pkg.tar.gz"
  assert(Fs.write(download, "not an archive at all"))
  assert(Vendor.run({ dir .. "/tree", download }, "internal/build/vendor.tl") == 1)
  assert(assert(Fs.read(dir .. "/tree/src/kept.c")) == "the tree as it was")
  assert(not assert(Fs.status(dir .. "/tree/pkg.tar.gz")).exists)
end

local function test_read_pin_takes_the_first_word_and_the_first_line()
  local pin = (Vendor.read_pin(
    "url https://example.com/a.tar  \r\nsha256 abc123\r\nsha256 def456\n" ..
      "keep a/*.c \r\nkeep b.h\n"))
  assert(pin.url == "https://example.com/a.tar")
  assert(pin.sha256 == "abc123")
  assert(pin.sha3_256 == "")
  assert(#pin.keep == 2 and pin.keep[1] == "a/*.c" and pin.keep[2] == "b.h")
end

local function test_is_direct_rewrite_needs_a_slash_in_the_first_argument()
  assert(Vendor.is_direct_rewrite({ "vendor/curl", "/tmp/curl.tar.gz" }))
  assert(not Vendor.is_direct_rewrite({ "curl" }))
  assert(not Vendor.is_direct_rewrite({ "curl", "cares" }))
  assert(not Vendor.is_direct_rewrite({}))
end

local function test_all_names_lists_every_tree_with_a_pin(dir: string)
  assert(Fs.mkdirs(dir .. "/vendor/alpha"))
  assert(Fs.write(dir .. "/vendor/alpha/PIN", "url https://example.com/a\n"))
  assert(Fs.mkdirs(dir .. "/vendor/beta"))
  assert(Fs.write(dir .. "/vendor/beta/PIN", "url https://example.com/b\n"))
  assert(Fs.mkdirs(dir .. "/vendor/not-vendored")) -- no PIN file
  local names = assert(Vendor.all_names(dir))
  assert(#names == 2)
  assert(names[1] == "alpha" and names[2] == "beta")
end

local function test_repo_root_from_the_scripts_own_path(dir: string)
  assert(Fs.mkdirs(dir .. "/repo/internal/build"))
  assert(Fs.write(dir .. "/repo/internal/build/vendor.tl", "-- stand-in"))
  local root = assert(Vendor.repo_root(dir .. "/repo/internal/build/vendor.tl"))
  assert(root == assert(Fs.absolute(dir .. "/repo")))
end

local function test_matches_compares_sha256_case_insensitively(dir: string)
  local path = dir .. "/data"
  assert(Fs.write(path, "hello"))
  local digest = Hash.hex_sha256("hello")
  assert(Vendor.matches(path, { { algorithm = "sha256", hex = digest } }))
  assert(Vendor.matches(path, { { algorithm = "sha256", hex = digest:upper() } }))
  assert(not Vendor.matches(path, { { algorithm = "sha256", hex = (digest:gsub("^.", "0")) } }))
  assert(not Vendor.matches(dir .. "/nothing-here", { { algorithm = "sha256", hex = digest } }))
end

--- sqlite.org publishes SHA3-256 alone, so a PIN may name it in
--- sha256's place, or beside it, and every digest named must hold.
local function test_a_pin_may_name_sha3_256_and_every_digest_must_match(dir: string)
  local pin = Vendor.read_pin("url https://example.com/a.zip\nsha3-256 ABC\n")
  assert(pin.sha3_256 == "ABC" and pin.sha256 == "", pin.sha3_256)
  local digests = Vendor.digests(pin)
  assert(#digests == 1 and digests[1].algorithm == "sha3-256", tostring(digests[1]))
  local path = dir .. "/data"
  assert(Fs.write(path, "hello"))
  local sha256 = Hash.hex_sha256("hello")
  local sha3 = Codec.hex(Hash.digest("sha3-256", "hello"))
  assert(Vendor.matches(path, { { algorithm = "sha3-256", hex = sha3:upper() } }))
  assert(Vendor.matches(path, { { algorithm = "sha256", hex = sha256 }, { algorithm = "sha3-256", hex = sha3 } }))
  assert(not Vendor.matches(path, { { algorithm = "sha256", hex = sha256 }, { algorithm = "sha3-256", hex = (sha3:gsub("^.", "0")) } }),
    "a right sha256 does not excuse a wrong sha3-256")
  assert(not Vendor.matches(path, {}), "no digest matches nothing")
  local fetched, trouble = Vendor.fetch("https://example.invalid/a.zip", path, {})
  assert(fetched == nil and trouble:find("no digest", 1, true) ~= nil, trouble)
  assert(assert(Fs.read(path)) == "hello", "a refused fetch leaves the cache alone")
end

--- A verified cached download is reused: the url is one no fetch
--- could reach, so success proves the network was never touched.
local function test_the_fetch_step_is_a_cache_hit_when_already_verified(dir: string)
  local archive = dir .. "/upstream.tar"
  write_tar(archive, {
    ["thing-1/src/one.c"] = "one",
    ["thing-1/doc/readme"] = "prose",
  })
  local data = assert(Fs.read(archive))
  local digest = Hash.hex_sha256(data)
  local cached = dir .. "/cache/thing-1.tar"
  assert(Fs.mkdirs(dir .. "/cache"))
  assert(Fs.write(cached, data))
  local fetched = assert(Vendor.fetch("https://example.invalid/thing-1.tar", cached,
    { { algorithm = "sha256", hex = digest } }))
  assert(fetched == cached)

  local tree = dir .. "/vendor/thing"
  assert(Fs.mkdirs(tree))
  assert(Fs.write(tree .. "/PIN", "strip thing-1/\nkeep src/*.c\n"))
  assert(Vendor.run({ tree, fetched }, "internal/build/vendor.tl") == 0)
  assert(assert(Fs.read(tree .. "/src/one.c")) == "one")
  assert(not assert(Fs.status(tree .. "/doc")).exists)
end

local function test_a_word_like_an_option_is_refused_not_read_as_a_name(dir: string)
  -- A script path under a repository, so the run gets as far as the
  -- names: without the refusal it looks for vendor/--dry-run/PIN there
  -- and fails with 1.
  assert(Fs.mkdirs(dir .. "/repo/internal/build"))
  assert(Fs.write(dir .. "/repo/internal/build/vendor.tl", ""))
  assert(Vendor.run({ "--dry-run" }, dir .. "/repo/internal/build/vendor.tl") == 2)
end

local function test_help_is_answered_before_anything_is_fetched()
  -- No script path: without help first, this is exit 2 for a
  -- repository it cannot find.
  assert(Vendor.run({ "--help" }, "internal/build/vendor.tl") == 0)
  assert(Vendor.run({ "curl", "-h" }, "internal/build/vendor.tl") == 0)
end

--- A feed state's signer chain is the x5u its signature names, under
--- the PIN's chains prefix and holding no `..` or odd character; a state
--- naming none, or one elsewhere, names no chain.
local function test_a_feed_chain_url_is_its_x5u_under_the_chains_prefix()
  local chains = "https://content-signature-2.cdn.mozilla.net/"
  local function state(x5u: string): string
    return '{"timestamp":1,"metadata":{"signature":{"x5u":"' .. x5u .. '"}},"changes":[]}'
  end
  local good = chains .. "g/chains/202402/onecrl.content-signature.mozilla.org-2026-12-15-22-12-40.chain"
  assert(Vendor.feed_chain_url(state(good), chains) == good)
  for _, x5u in ipairs({ "https://example.com/g/x.chain", chains, chains .. "g/../x.chain", chains .. "g/./x.chain",
      chains .. "g//x.chain", chains .. "g/x?y",
      "http://content-signature-2.cdn.mozilla.net/g/x.chain" }) do
    local url, why = Vendor.feed_chain_url(state(x5u), chains)
    assert(url == nil and why:find("not under", 1, true) ~= nil, x5u .. ": " .. why)
  end
  local none, why = Vendor.feed_chain_url('{"timestamp":1,"metadata":{},"changes":[]}', chains)
  assert(none == nil and why == "names no metadata.signature.x5u", why)
  local _, plain = Vendor.feed_chain_url(state(good), "http://content-signature-2.cdn.mozilla.net/")
  assert(plain == "names no https chains prefix ending in /", plain)
end

--- A feed PIN says what its chain's sha256 is and when it was fetched,
--- each on one line however often it is rewritten.
local function test_a_fetched_pin_names_one_chain_digest_and_fetch_time()
  local a_sha = "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb"
  local b_sha = "3e23e8160039594a33894f6564e1b1348bbd7a0088d42c4acb73eeaed59c009d"
  local once = Vendor.fetched_pin("version 1\nchain c\n", "a", 10)
  assert(once == "version 1\nchain c\nchain-sha256 " .. a_sha .. "\nfetched 10\n", once)
  local twice = Vendor.fetched_pin(once, "b", 20)
  assert(twice == "version 1\nchain c\nchain-sha256 " .. b_sha .. "\nfetched 20\n", twice)
  assert(Vendor.read_pin(twice).chain_sha256 == b_sha)
end

--- A feed state's timestamp is its top-level member wherever the
--- object puts it: Mozilla's OneCRL changeset moved it from after
--- `metadata` to the front.
local function test_a_feed_timestamp_is_read_from_any_member_order()
  assert(Vendor.feed_timestamp('{"metadata":{"timestamp":1},"timestamp":1792622041776,"changes":[]}') ==
      "1792622041776")
  assert(Vendor.feed_timestamp('{"timestamp":1794348206673,"metadata":{},"changes":[{"timestamp":2}]}') ==
      "1794348206673")
  local none, why = Vendor.feed_timestamp('{"metadata":{"timestamp":1},"changes":[]}')
  assert(none == nil and why == "names no timestamp for its state", why)
  local text, refused = Vendor.feed_timestamp('{"timestamp":"7"}')
  assert(text == nil and refused == "names no timestamp for its state", refused)
  local broken, broken_why = Vendor.feed_timestamp("[1]")
  assert(broken == nil and broken_why:match("^is no JSON object") ~= nil, broken_why)
end

--- A feed's PIN is rewritten to name the snapshot: its version the
--- state's timestamp, its url the feed's asking for that timestamp, its
--- sha256 the body's; every other line stays as it was.
local function test_a_feed_pin_names_its_newest_snapshot()
  local text = "version 1\nurl https://feed.test/changeset?_expected=1\n" ..
    "feed https://feed.test/changeset?_expected=0\nsha256 aa\nfile f.json\nkeep f.json\nkind data\n"
  local rewritten = Vendor.feed_pin(text, "1792622041776", "body").text
  assert(rewritten == "version 1792622041776\nurl https://feed.test/changeset?_expected=1792622041776\n" ..
      "feed https://feed.test/changeset?_expected=0\nsha256 " .. Hash.hex_sha256("body") ..
      "\nfile f.json\nkeep f.json\nkind data\n", rewritten)
  local bare = Vendor.feed_pin("version 1\nurl x\nfeed https://feed.test/all\nsha256 aa\n", "7", "b").text
  assert(bare:find("\nurl https://feed.test/all?_expected=7\n", 1, true) ~= nil, bare)
  local none = Vendor.feed_pin("version 1\nurl x\nsha256 aa\n", "7", "b")
  assert(none.text == "" and none.why == "names no feed", none.why)
  local short = Vendor.feed_pin("feed https://feed.test/all\nsha256 aa\n", "7", "b")
  assert(short.text == "" and short.why == "names no version", short.why)
end

--- Unnamed, a feed's tree is kept while its file matches its PIN, and
--- refused when it does not: its url cannot be fetched again to the
--- same bytes.
local function test_an_unnamed_feed_tree_is_kept_or_refused(dir: string)
  local root = dir .. "/root"
  assert(Fs.mkdirs(root .. "/vendor/feedy"))
  assert(Fs.write(root .. "/vendor/feedy/f.json", "snapshot"))
  assert(Fs.write(root .. "/vendor/feedy/PIN", "version 1\nurl https://feed.test/c?_expected=1\n" ..
      "feed https://feed.test/c?_expected=0\nsha256 " .. Hash.hex_sha256("snapshot") .. "\nfile f.json\nkeep f.json\n"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  local script = root .. "/internal/build/vendor.tl"
  assert(Fs.write(script, ""))
  assert(Vendor.run({}, script) == 0)
  assert(assert(Fs.read(root .. "/vendor/feedy/f.json")) == "snapshot")
  assert(Fs.write(root .. "/vendor/feedy/f.json", "changed by hand"))
  assert(Vendor.run({}, script) == 1)
end

--- Unnamed, a feed's tree with a chain is kept while the chain has the
--- PIN's chain-sha256, and refused when it differs or the PIN names
--- none: a chain swapped for another the same root vouches for is caught.
local function test_an_unnamed_feed_tree_holds_its_chain_to_the_pin(dir: string)
  local root = dir .. "/root"
  assert(Fs.mkdirs(root .. "/vendor/feedy"))
  assert(Fs.write(root .. "/vendor/feedy/f.json", "snapshot"))
  assert(Fs.write(root .. "/vendor/feedy/c.pem", "chain"))
  local pin = "version 1\nurl https://feed.test/c?_expected=1\nfeed https://feed.test/c?_expected=0\nsha256 " ..
    Hash.hex_sha256("snapshot") .. "\nfile f.json\nkeep f.json\nchain c.pem\nchains https://feed.test/chains/\n"
  assert(Fs.mkdirs(root .. "/internal/build"))
  local script = root .. "/internal/build/vendor.tl"
  assert(Fs.write(script, ""))
  assert(Fs.write(root .. "/vendor/feedy/PIN", pin))
  assert(Vendor.run({}, script) == 1, "a chain with no chain-sha256 is kept")
  local pinned = Vendor.fetched_pin(pin, "chain", 1)
  assert(Fs.write(root .. "/vendor/feedy/PIN", (pinned:gsub("chain%-sha256 (%x+)", function(hex: string): string
    return "chain-sha256 " .. hex:upper()
  end))))
  assert(Vendor.run({}, script) == 0, "an upper-case chain-sha256 is refused")
  assert(Fs.write(root .. "/vendor/feedy/PIN", (pinned:gsub("chain%-sha256 ", "chain-sha256 " ..
      Hash.hex_sha256("another chain") .. "\nchain-sha256 "))))
  assert(Vendor.run({}, script) == 1, "a second chain-sha256 line overrides the first")
  assert(Fs.write(root .. "/vendor/feedy/PIN", pinned))
  assert(Vendor.run({}, script) == 0)
  assert(Fs.write(root .. "/vendor/feedy/c.pem", "another chain"))
  assert(Vendor.run({}, script) == 1, "a swapped chain is kept")
end

--- The download is held to every digest the PIN gives, whoever serves it, and trusts every root: a fetch without
--- them would take a vendored archive from a host on its word.
local record Seen
  mut options?: Http.DownloadOptions
end

local function test_fetch_holds_the_download_to_every_digest_the_pin_gives(dir: string)
  local seen: Seen = {}
  local real = Http.download
  Http.download = function(_url: string, _path: string, options?: Http.DownloadOptions): (true) | (nil, Failure) -- checked: field_fixed
    seen.options = options
    return nil, Failure.new("stop here")
  end
  local fetched, trouble = Vendor.fetch("https://example.invalid/a.tar", dir .. "/a.tar",
    { { algorithm = "sha256", hex = "aa" }, { algorithm = "sha3-256", hex = "bb" } })
  Http.download = real -- checked: field_fixed
  assert(fetched == nil and trouble == "stop here", tostring(trouble))
  local options = assert(seen.options)
  assert(assert(options.digests)["sha256"] == "aa", "the download is not held to the sha256")
  assert(assert(options.digests)["sha3-256"] == "bb", "the download is not held to the sha3-256")
  assert(options.roots == "mozilla")
end

--- A GitHub archive URL names its repository and a tag or a commit,
--- which git fetches where the archive URL is refused; any other URL, or
--- one whose names could leave the repository or read as an option,
--- names none.
local function test_a_github_archive_url_names_its_repository_and_ref()
  local tagged = assert(Vendor.github_archive("https://github.com/aws/aws-lc/archive/refs/tags/v5.16.0.tar.gz"))
  assert(tagged.remote == "https://github.com/aws/aws-lc" and tagged.ref == "refs/tags/v5.16.0", tagged.ref)
  local sha = "a06f1adbe5522f3c939cd6a3f13d5ec7f4c1a988"
  local commit = assert(Vendor.github_archive("https://github.com/cr-marcstevens/sha1collisiondetection/archive/" ..
      sha .. ".tar.gz"))
  assert(commit.remote == "https://github.com/cr-marcstevens/sha1collisiondetection" and commit.ref == sha)
  for _, url in ipairs({
      "https://github.com/richgel999/miniz/releases/download/3.1.2/miniz-3.1.2.zip",
      "https://raw.githubusercontent.com/simdutf/simdutf/v9.5.0/LICENSE-MIT",
      "https://github.com/aws/aws-lc/archive/refs/tags/v5.16.0.zip",
      "https://github.com/aws/aws-lc/archive/refs/heads/main.tar.gz",
      "https://github.com/aws/aws-lc/archive/refs/tags/../x.tar.gz",
      "https://github.com/aws/aws-lc/archive/refs/tags/-upload-pack=x.tar.gz",
      "https://github.com/aws/aws-lc/archive/refs/tags/-x.tar.gz",
      "https://github.com/aws/aws-lc/archive/refs/tags/.x.tar.gz",
      "https://github.com/aws/aws-lc/archive/refs/tags/a..b.tar.gz",
      "https://github.com/../aws-lc/archive/refs/tags/v1.tar.gz",
      "https://github.com/aws/aws-lc/archive/a06f1ad.tar.gz",
      "http://github.com/aws/aws-lc/archive/refs/tags/v5.16.0.tar.gz",
      "https://github.com.example/aws/aws-lc/archive/refs/tags/v5.16.0.tar.gz",
  }) do
    assert(Vendor.github_archive(url) == nil, url)
  end
end

--- The command lines make both forms GitHub serves an archive in, from
--- the one ref fetched, under the PIN's strip: git's own gzip, and git's
--- tar through `gzip -n`. (They check the command lines, not GitHub's
--- bytes: the PIN's digests check those at each fetch.)
local function test_a_github_archive_is_made_in_both_of_githubs_forms()
  local source = assert(Vendor.github_archive("https://github.com/o/r/archive/refs/tags/v1.tar.gz"))
  local commands = Vendor.git_archive_commands("git", "gzip", source, "r-1/", "/c/s")
  local lines: mut {string} = {}
  for i, argv in ipairs(commands) do
    lines[i] = table.concat(argv, " ")
  end
  assert(table.concat(lines, "\n") == table.concat({
    "git init -q /c/s",
    "git -C /c/s fetch -q --depth 1 --no-tags https://github.com/o/r refs/tags/v1",
    "git -C /c/s -c tar.umask=0002 archive --format=tar.gz --prefix=r-1/ -o /c/s.git.tar.gz FETCH_HEAD",
    "git -C /c/s -c tar.umask=0002 archive --format=tar --prefix=r-1/ -o /c/s.tar FETCH_HEAD",
    "gzip -n -f /c/s.tar",
  }, "\n"), table.concat(lines, "\n"))
end
