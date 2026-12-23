--- [`internal/build/zig_fetch.tl`]'s parts: the sources a download tries, the
--- rounds over them held to their limits, a failed install's cleanup and
--- the sweep of a dead install's scratch directory. No test reaches the
--- network: every download is a stand-in or comes from a scripted
--- server.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Test = require("cosmic.test")
local ZigFetch = require("internal.build.zig_fetch")
local support = require("internal.build.test_support_fixture")

Test.policy{ profiles = { "cosmic" } }

local function test_a_failed_install_leaves_no_scratch_directory(tmp: string)
  local cache = tmp .. "/cache"
  local zig, trouble = ZigFetch.install(cache, cache .. "/0.16.0-x86_64-linux", "0.16.0",
    "x86_64-linux", nil)
  assert(zig == nil and trouble:find("sha256", 1, true) ~= nil)
  assert(table.concat(assert(Fs.list(cache)), " ") == ".scratch-gate", "a scratch wrapper was left behind")
end

--- An install another cosmic cache holds is copied, with no download, less the patched libraries beside it. A
--- download would find no network here, and fail.
local function test_an_install_a_seed_holds_is_copied(tmp: string)
  local cache, name = tmp .. "/cache", "0.1.0-x86_64-linux-abc"
  local from = tmp .. "/seed/zig/" .. name
  assert(Fs.mkdirs(from .. "/lib/std"))
  assert(Fs.mkdirs(from .. "/lib-12ab"))
  assert(Fs.mkdirs(from .. "/.scratch-1"))
  assert(Fs.write(from .. "/zig", "zig", 0x1ed))
  assert(Fs.write(from .. "/lib/std/std.zig", "std"))
  local zig, trouble = ZigFetch.install(cache, cache .. "/" .. name, "0.1.0", "x86_64-linux", "abc", tmp .. "/seed")
  assert(zig == cache .. "/" .. name .. "/zig", trouble)
  assert((Fs.stat(cache .. "/" .. name .. "/zig")!.mode & 0x49) == 0x49, "the copy runs")
  assert(table.concat(assert(Fs.list(cache .. "/" .. name)), " ") == "lib zig")
  assert(Fs.read(cache .. "/" .. name .. "/lib/std/std.zig") == "std")
end

--- A raise during the download must leave no scratch directory and no descriptor: the scratch is held open while
--- the install runs.
local function test_a_raise_during_install_leaves_no_scratch_directory(tmp: string)
  local cache = tmp .. "/cache"
  assert(Fs.mkdirs(cache))
  local _, _ = ZigFetch.install(cache, cache .. "/warm", "0.1.0", "x86_64-linux", nil)
  local before = support.descriptors()
  local real = Http.download
  Http.download = function(_url: string, _path: string, _options: Http.DownloadOptions): (true) | (nil, Failure) -- checked: field_fixed
    error("the download raised")
  end
  local ok, trouble = pcall(ZigFetch.install, cache, cache .. "/0.1.0-x86_64-linux", "0.1.0", "x86_64-linux", "abc")
  Http.download = real -- checked: field_fixed
  assert(not ok and tostring(trouble):find("the download raised", 1, true) ~= nil, tostring(trouble))
  assert(table.concat(assert(Fs.list(cache)), " ") == ".scratch-gate", "a scratch wrapper was left behind")
  assert(support.descriptors() == before, "a descriptor of the scratch stayed open")
end

local function test_sources_try_the_copy_then_a_few_shuffled_mirrors_then_ziglang_org()
  local mirrors = { "https://a", "https://b", "https://c", "https://d", "https://e", "https://f" }
  -- Swapping each place from the last down with the first rotates the
  -- list left by one: b c d e f a.
  local urls = ZigFetch.sources("0.16.0", "zig.tar.xz", mirrors, function(_: integer): integer
    return 1
  end)
  local copy = "https://github.com/cosmic-lua/cosmic/releases/download/zig-0.16.0/zig.tar.xz"
  local want = {
    copy,
    "https://b/zig.tar.xz?source=cosmic",
    "https://c/zig.tar.xz?source=cosmic",
    "https://d/zig.tar.xz?source=cosmic",
    "https://e/zig.tar.xz?source=cosmic",
    "https://ziglang.org/download/0.16.0/zig.tar.xz",
  }
  assert(table.concat(urls, " ") == table.concat(want, " "), table.concat(urls, " "))
  -- Picking each place itself leaves the list as it was.
  local kept = ZigFetch.sources("0.16.0", "zig.tar.xz", mirrors, function(n: integer): integer
    return n
  end)
  assert(kept[2] == "https://a/zig.tar.xz?source=cosmic", kept[2])
  local few = ZigFetch.sources("0.16.0", "zig.tar.xz", { "https://m" })
  assert(#few == 3 and few[1] == copy and few[2] == "https://m/zig.tar.xz?source=cosmic")
end

--- What one scripted download returns: why it failed, nothing once it
--- downloaded.
local record Reply
  why?: Failure
end

local function failed(reason: string): Reply
  return { why = Failure.new(reason) }
end

local function mismatch(reason: string): Reply
  return { why = Failure.mismatch(reason) }
end

local downloaded: Reply = {}

--- A fetcher whose `download` returns each explicit outcome in turn,
--- writing the successful file, and which records calls, options and
--- pauses. Only pauses and `per_call_ns`
--- advance the clock.
local function scripted(replies: {string:{Reply}}, calls: mut {string},
                        sleeps: mut {integer}, per_call_ns?: integer, seen?: mut {Http.DownloadOptions},
                        said?: mut {string}): ZigFetch.Fetcher
  local served: mut {string:integer} = {}
  local clock = { value = 0 }
  return {
    download = function(url: string, path: string, opts: Http.DownloadOptions): Failure?
      local digests = assert(opts.digests, "an attempt has no digest")
      assert(digests["sha256"] == "abc")
      assert((opts.connect_timeout_ns or 0) > 0 and (opts.low_speed_bytes or 0) >= 1024 and (opts.low_speed_ns or 0) > 0,
        "an attempt has no stall guard")
      assert(not assert(Fs.status(path)).exists, "an attempt started over an earlier file")
      calls[#calls + 1] = url
      if seen ~= nil then
        seen[#seen + 1] = opts
      end
      clock.value = clock.value + (per_call_ns or 0)
      served[url] = (served[url] or 0) + 1
      local script = assert(replies[url], "no replies are scripted for " .. url)
      local attempt = assert(served[url], "the attempt was counted")
      local reply = script[attempt] or support.nth(script, #script)
      local why = reply.why
      if why ~= nil then return why end
      assert(Fs.write(path, "tarball"))
      return nil
    end,
    sleep = function(ns: integer)
      sleeps[#sleeps + 1] = ns
      clock.value = clock.value + ns
    end,
    now = function(): integer
      return clock.value
    end,
    say = function(line: string)
      if said ~= nil then said[#said + 1] = line end
    end,
  }
end

local function test_fetch_falls_through_a_failing_source_to_the_next(tmp: string)
  local calls: mut {string} = {}
  local sleeps: mut {integer} = {}
  local path = tmp .. "/zig.tar.xz"
  assert(Fs.write(path, "left over"))
  local ok, trouble = ZigFetch.fetch({ "http://one", "http://two" }, path, "abc", scripted({
    ["http://one"] = { failed("couldn't connect") },
    ["http://two"] = { downloaded },
  }, calls, sleeps))
  assert(ok, trouble)
  assert(#calls == 2 and calls[1] == "http://one" and calls[2] == "http://two")
  assert(#sleeps == 0)
  assert(assert(Fs.read(path)) == "tarball")
end

--- Each download is told as it starts, before the minutes a slow one takes, and again as it ends.
local function test_fetch_tells_of_each_download_as_it_starts_and_ends(tmp: string)
  local calls, said: mut {string}, mut {string} = {}, {}
  local ok, trouble = ZigFetch.fetch({ "http://one", "http://two" }, tmp .. "/z", "abc", scripted({
    ["http://one"] = { failed("couldn't connect") },
    ["http://two"] = { downloaded },
  }, calls, {}, Clock.seconds(3), nil, said))
  assert(ok, trouble)
  assert(table.concat(said, "\n") == table.concat({
    "downloading http://one",
    "that failed: couldn't connect (after 3 s)",
    "downloading http://two",
    "downloaded in 3 s",
  }, "\n"), table.concat(said, "\n"))
end

--- Those lines go to stderr: stdout is what internal/build/zig.tl takes for the trouble.
local function test_fetch_tells_of_a_download_on_stderr_alone(tmp: string)
  local started = Test.cosmic({ "-e", string.format([[
local Fs = require("cosmic.fs")
local ZigFetch = require("internal.build.zig_fetch")
assert(ZigFetch.fetch({ "http://one" }, %q, "abc", {
  download = function(_url, path, _opts) assert(Fs.write(path, "tarball")) return nil end,
  sleep = function(_ns) end,
  now = function() return 0 end,
}))
]], tmp .. "/z") }, { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, result.stderr)
  assert(result.stderr == "bin/zig: downloading http://one\nbin/zig: downloaded in 0 s\n", result.stderr)
  assert(result.stdout == "", result.stdout)
end

local function test_fetch_moves_past_a_sha_mismatch_and_never_asks_that_source_again(tmp: string)
  local calls: mut {string} = {}
  local sleeps: mut {integer} = {}
  local ok, trouble = ZigFetch.fetch({ "http://bad", "http://slow" }, tmp .. "/z", "abc", scripted({
    ["http://bad"] = { mismatch("z: sha256 mismatch: want abc, got def") },
    ["http://slow"] = { failed("timed out"), downloaded },
  }, calls, sleeps))
  assert(ok, trouble)
  assert(table.concat(calls, " ") == "http://bad http://slow http://slow", table.concat(calls, " "))
  assert(#sleeps == 1 and sleeps[1] > 0, "no pause before the second round")
end

local function test_fetch_names_every_source_when_all_fail(tmp: string)
  local calls: mut {string} = {}
  local sleeps: mut {integer} = {}
  local ok, trouble = ZigFetch.fetch({ "http://one", "http://two", "http://three" }, tmp .. "/z", "abc",
    scripted({
      ["http://one"] = { failed("couldn't connect") },
      ["http://two"] = { mismatch("z: sha256 mismatch: want abc, got def") },
      ["http://three"] = { { why = Failure.coded("HTTP 404", 404) } },
    }, calls, sleeps))
  assert(not ok)
  assert(trouble:find("http://one: couldn't connect", 1, true) ~= nil, trouble)
  assert(trouble:find("http://two: z: sha256 mismatch", 1, true) ~= nil, trouble)
  assert(trouble:find("http://three: HTTP 404", 1, true) ~= nil, trouble)
  assert(trouble:find("http://three: http://three", 1, true) == nil, trouble)
  -- Bounded: two sources a round for three rounds, and the bad one once.
  assert(#calls == 7, tostring(#calls))
  assert(#sleeps == 2 and sleeps[2] > sleeps[1], "the pause does not grow")
  assert(not assert(Fs.status(tmp .. "/z")).exists)
end

local function test_fetch_asks_the_fallback_again_after_a_mismatch(tmp: string)
  local calls: mut {string} = {}
  local sleeps: mut {integer} = {}
  local ok, trouble = ZigFetch.fetch({ "http://mirror", "http://fallback" }, tmp .. "/z", "abc",
    scripted({
      ["http://mirror"] = { mismatch("z: sha256 mismatch: want abc, got def") },
      ["http://fallback"] = { mismatch("z: sha256 mismatch: want abc, got 123"), downloaded },
    }, calls, sleeps))
  assert(ok, trouble)
  assert(table.concat(calls, " ") == "http://mirror http://fallback http://fallback",
    table.concat(calls, " "))
end

--- Mirrors are held to a ceiling cut to what is left of the budget;
--- the fallback has no ceiling, and once the budget is spent it is
--- tried one last time on its own.
local function test_fetch_bounds_mirrors_by_the_budget_and_the_fallback_by_its_own(tmp: string)
  local calls: mut {string} = {}
  local sleeps: mut {integer} = {}
  local seen: mut {Http.DownloadOptions} = {}
  -- Each attempt takes five minutes, and the budget is twelve.
  local ok, trouble = ZigFetch.fetch({ "http://mirror", "http://fallback" }, tmp .. "/z", "abc",
    scripted({
      ["http://mirror"] = { failed("timed out") },
      ["http://fallback"] = { failed("stalled") },
    }, calls, sleeps, Clock.minutes(5), seen))
  assert(not ok)
  assert(table.concat(calls, " ") ==
      "http://mirror http://fallback http://mirror http://fallback http://fallback",
    table.concat(calls, " "))
  -- The first mirror attempt gets the whole 3 minutes; the second, 10
  -- minutes and a 2 s pause in, the 118 s left.
  assert(support.nth(seen, 1).timeout_ns == Clock.minutes(3), tostring(support.nth(seen, 1).timeout_ns))
  assert(support.nth(seen, 3).timeout_ns == Clock.seconds(118), tostring(support.nth(seen, 3).timeout_ns))
  assert(support.nth(seen, 1).low_speed_bytes == 64 * 1024)
  for _, i in ipairs({ 2, 4, 5 }) do
    assert(support.nth(seen, i).timeout_ns == Http.FOREVER, "a slow link still installs: the fallback has no ceiling")
    assert(support.nth(seen, i).low_speed_bytes == 1024 and support.nth(seen, i).low_speed_ns == Clock.seconds(60))
  end
  assert(trouble:find("mirrors out of time; every source failed (attempts: 5)", 1, true) ~= nil,
    trouble)
  assert(trouble:find("http://mirror: timed out (after 300 s)", 1, true) ~= nil, trouble)
end

--- A real structured download classifies a scripted wrong body as a
--- mismatch, so the mirror is barred and the fallback remains retryable.
local function test_fetch_sees_a_real_mismatch(tmp: string)
  local calls: mut {string} = {}
  local fetcher: ZigFetch.Fetcher = {
    download = function(url: string, path: string, opts: Http.DownloadOptions): Failure?
      calls[#calls + 1] = url
      local done, why = Http.download(url, path, { timeout_ns = opts.timeout_ns, digests = opts.digests,
        script = { "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nwrong" } })
      if done == true then return nil end
      return why
    end,
    sleep = function(_: integer) end,
    now = function(): integer return 0 end,
    say = function(_: string) end,
  }
  local ok, trouble = ZigFetch.fetch({ "http://127.0.0.1/a", "http://127.0.0.1/b" }, tmp .. "/z",
    string.rep("0", 64), fetcher)
  assert(not ok)
  assert(trouble:find("sha256 mismatch", 1, true) ~= nil, trouble)
  -- The mirror once; the fallback, never barred, each round.
  assert(table.concat(calls, " ") ==
      "http://127.0.0.1/a http://127.0.0.1/b http://127.0.0.1/b http://127.0.0.1/b",
    table.concat(calls, " "))
  assert(not assert(Fs.status(tmp .. "/z")).exists)
end

local function test_sweep_removes_only_a_provably_dead_owner(tmp: string)
  local cache = tmp .. "/cache"
  local dead = cache .. "/.scratch.dead"
  assert(Fs.mkdirs(dead))
  assert(Fs.write(dead .. "/owner", ""))
  local missing = cache .. "/.scratch.missing"
  assert(Fs.mkdirs(missing))
  local legacy = cache .. "/.work.2147483646"
  assert(Fs.mkdirs(legacy))
  local _, _ = ZigFetch.install(cache, cache .. "/install", "0.16.0", "x86_64-linux", nil)
  assert(not assert(Fs.status(dead)).exists)
  assert(assert(Fs.status(missing)).exists)
  assert(assert(Fs.status(legacy)).exists)
end

local function test_limits_preserve_native_nanoseconds()
  local options = ZigFetch.limits(Clock.ms(1500) + 1, 1024, Clock.ms(1500), Clock.ms(7) + 1)
  assert(options.connect_timeout_ns == Clock.ms(1500) + 1 and options.low_speed_ns == Clock.ms(1500))
  assert(options.timeout_ns == Clock.ms(7) + 1)
  assert(options.low_speed_bytes == 1024)
  assert(options.roots == "mozilla", "a mirror's certificate may come from any CA Mozilla trusts")
  local brief = ZigFetch.limits(1, 1024, 1, 2)
  assert(brief.connect_timeout_ns == 1 and brief.low_speed_ns == 1 and brief.timeout_ns == 2)
end

local function test_fetch_classifies_mismatches_independently_of_reason_text(tmp: string)
  local calls: mut {string} = {}
  local sleeps: mut {integer} = {}
  local ok, why = ZigFetch.fetch({ "wrong", "transport", "status", "fallback" }, tmp .. "/z", "abc", scripted({
    wrong = { mismatch("unexpected bytes") },
    transport = { failed("sha256 mismatch in transport's own diagnostic") },
    status = { { why = Failure.coded("sha256 mismatch", 503) } },
    fallback = { failed("retry"), downloaded },
  }, calls, sleeps))
  assert(ok, why)
  assert(table.concat(calls, " ") == "wrong transport status fallback transport status fallback")
end
