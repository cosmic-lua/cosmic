local BuildPaths = require("internal.ci.build_paths")
local Clock = require("cosmic.clock")
local Fixture = require("internal.ci.fixture")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local Test = require("cosmic.test")

--- Run unsandboxed and sharing nothing (internal/ci/orchestration.tl's
--- `fixture`), its worker is given the variables it names: what the
--- driver says where the candidate and its products are
--- (COSMIC_FIXTURE_*) and what the children it starts read
--- ([`Fixture.inherited`], which each of them hands on and no more, and
--- which internal/ci/orchestration_test.tl holds this list to). It
--- declares `tool`, as [`BuildPaths.directory`] starts the running
--- program on the candidate's internal/build/paths.tl, whose modules a worker run
--- on its closure alone would lack.
Test.policy{
  profiles = { "cosmic" },
  -- The zig a boot runs, and zig's caches, stay the host's: an unsandboxed worker that declares no host cache gets a
  -- HOME of its own, where the boot would install zig again. [`test_the_product_installs_zig`] names an empty
  -- cache.
  grants = { { path = "o/bin", letters = "rx" }, { path = "/cache/zig", letters = "rwxc" } },
  env = {
    "COSMIC_FIXTURE_PRODUCT",
    "COSMIC_FIXTURE_SOURCE",
    "COSMIC_FIXTURE_SELF_BOOT",
    "PATH",
    "HOME",
    "XDG_CACHE_HOME",
    "TMPDIR",
    "COSMIC_PORTABLE_CACHE",
    "COSMIC_VERDICT_CACHE",
    "COSMIC_AUTO_BOOT",
    "COSMIC_TEST_SANDBOX",
    "COSMIC_TEST_HELD",
    "COSMIC_BOOTSTRAP", "COSMIC_BUILD_HOME",
    "COSMIC_ZIG",
    "COSMIC_ZIG_CACHE",
    "COSMIC_ZIG_GLOBAL_CACHE",
    "ZIG_LIB_DIR",
    "ZIG_GLOBAL_CACHE_DIR",
    "ZIG_LOCAL_CACHE_DIR",
    "SDKROOT",
    "DEVELOPER_DIR",
    "COSMIC_TEST_TIMEOUT",
    "FUZZ_ITERS",
    "MACOSX_DEPLOYMENT_TARGET",
    "TOOLCHAINS",
    "COSMIC_BOOTSTRAP_ATTEMPTS",
    "COSMIC_BOOTSTRAP_VERIFY",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "CURL_CA_BUNDLE",
    "ALL_PROXY",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "NO_PROXY",
    "all_proxy",
    "https_proxy",
    "http_proxy",
    "no_proxy",
  },
  requires = {
    "env:COSMIC_FIXTURE_PRODUCT",
    "env:COSMIC_FIXTURE_SOURCE",
    "env:COSMIC_FIXTURE_SELF_BOOT",
  },
}

-- The tree boots with any cosmic as its bootstrap: bin/zig runs
-- internal/build/zig.tl on the release internal/ci/cosmic-driver.pin names, or on
-- `COSMIC_BOOTSTRAP`. The product is itself such a cosmic, so it can
-- drive the boot of the tree it was booted from -- the next pin, proved
-- before it is one -- and a boot it drives, from another path, must write
-- the product again, byte for byte, but for the one row that names the path
-- it was built from ([`built_from`]), which is that path. The zig caches are the candidate's,
-- and every C file compiles from a copy there, the same from every path
-- (build.zig's `Own`), so none of it compiles again: only the tree does.
-- The boot took up to about 250 s on CI's legs (internal/ci/orchestration.tl's
-- self-driven bounds say the runs), so its bound is 360 s.
local boot_timeout_ns <const> = Clock.seconds(360)

-- An install is one download of about 55 MB, from this project's copy, then ziglang.org. The bound
-- leaves ziglang.org 240 s after a copy that trickles to its own limit of 180 s (internal/build/zig_fetch.tl).
local install_timeout_ns <const> = Clock.seconds(420)

--- `product` as a tool built from the tree at `tree`, which it runs a file of: the product is built from the checkout
--- CI booted it in, and a file of a copy of that tree at another path is run by a tool built from that copy or it
--- reads the tree as a project. Written under `tmp`; returns its path.
local function built_from(product: string, tree: string, tmp: string): string
  local path = tmp .. "/cosmic"
  Fixture.retargeted(product, path, assert(sys.realpath(tree)), 0x1ed)
  return path
end

--- Not on a pull request or a train (COSMIC_FIXTURE_SELF_BOOT=skip, from ci.yml's COSMIC_CI_SELF_BOOT): it proves the product
--- can be the next pin, which only a prerelease moves, so the daily run and a manual run, which run it, meet a break
--- in time, and the job is some 2 min shorter there.
local function test_the_product_boots_its_own_tree_to_itself(tmp: string)
  if Fixture.required("COSMIC_FIXTURE_SELF_BOOT") == "skip" then
    Test.skip("a pull request and a train leave the product's boot of its own tree to the daily run (COSMIC_FIXTURE_SELF_BOOT=skip)")
  end
  local product = Fixture.required("COSMIC_FIXTURE_PRODUCT") .. "/cosmic"
  local tree = tmp .. "/tree"
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(diagnostics)
  -- The tree the product was booted from (COSMIC_FIXTURE_SOURCE).
  Fixture.source_tree(tree)
  -- Without its tests: the tool the boot writes carries none.
  Fixture.leave_out_tests(tree)

  Fixture.succeeded("self-driven-boot", Fixture.call_with_environment(
    "self-driven-boot", { tree .. "/bin/zig", "build", "boot", "-Dboot-cores=all" }, tree,
    diagnostics, Fixture.environment({
      COSMIC_BOOTSTRAP = product,
      COSMIC_PORTABLE_CACHE = tmp .. "/portable-cache",
    }), boot_timeout_ns))
  local written = BuildPaths.directory(tree) .. "/bin/cosmic"
  local made = Fixture.meta(written, tmp .. "/written.db")
  assert(made["built_from"] == assert(sys.realpath(tree)), "the tool a boot wrote is built from another path")
  -- The same tool but for the path it was built from: the prefix, the modules, their bytecode and every other row.
  assert(Fixture.stripped(written, tmp .. "/stripped.db") == Fixture.stripped(product, tmp .. "/stripped.db"),
    "the tool a boot the product drove wrote is not the product but for the path it was built from")

  -- CI's boot of a tree with a refused file, a test alone, writes no tool and exits 4 (internal/ci/orchestration.tl's
  -- `TREE_REFUSED`); a boot of one's own writes it.
  Fixture.write(tree .. "/internal/build/zz_refused_test.tl",
    "local function test_refused()\n  local x: integer = \"no\"\n  assert(x)\nend\n")
  local refused = Fixture.call_with_environment("self-driven-refused",
    { tree .. "/bin/zig", "build", "boot", "-Dboot-cores=all" }, tree, diagnostics, Fixture.environment({
      COSMIC_BOOTSTRAP = product,
      COSMIC_PORTABLE_CACHE = tmp .. "/portable-cache",
      COSMIC_BOOT_WHOLE = "1",
    }), Clock.seconds(120))
  assert(refused.result.code == 4, "a tree with a refused test: exit status was " .. tostring(refused.result.code) ..
      ", want 4: " .. Fixture.read(refused.err))
end

--- The product, as the next pin, fetches and unpacks the zig bin/zig.pin names on a host that has none: `bin/zig
--- version` on an empty cache, which installs the release first (internal/build/zig_fetch.tl) and prints what it is. That
--- a release of another sha256 is refused is internal/build/zig_fetch_test.tl's to hold. It needs the network, so it runs
--- where the product's boot does and nowhere else.
local function test_the_product_installs_zig(tmp: string)
  if Fixture.required("COSMIC_FIXTURE_SELF_BOOT") == "skip" then
    Test.skip("a pull request and a train leave the product's install of zig to the daily run (COSMIC_FIXTURE_SELF_BOOT=skip)")
  end
  local source = Fixture.required("COSMIC_FIXTURE_SOURCE")
  local cache = tmp .. "/cache"
  assert(sys.mkdir(cache, 0x1c0))
  local outcome = Fixture.call_with_environment(
    "zig-install", { source .. "/bin/zig", "version" }, source, tmp .. "/logs", Fixture.environment({
      COSMIC_BOOTSTRAP = Fixture.required("COSMIC_FIXTURE_PRODUCT") .. "/cosmic",
      COSMIC_PORTABLE_CACHE = tmp .. "/portable-cache",
      COSMIC_ZIG = "",
      XDG_CACHE_HOME = cache,
    }), install_timeout_ns)
  local pinned = assert(Fixture.read(source .. "/bin/zig.pin"):match("^version (%S+)\n"), "bin/zig.pin names no version")
  local installed = 0
  local installs = cache .. "/cosmic/zig"
  if assert(Fs.status(installs)).exists then
    for _, name in ipairs((assert(Fs.list(installs)))) do
      local path = installs .. "/" .. name
      if name:sub(1, #pinned + 1) == pinned .. "-" and assert(Fs.stat(path)).kind == "dir" and
          assert(Fs.status(path .. "/zig")).exists then
        installed = installed + 1
      end
    end
  end
  -- Before anything can fail: a failed test's directory is uploaded, and an install is over 600 MB.
  assert(Fs.remove_tree(cache))
  local captured = Fixture.succeeded("zig-install", outcome)
  assert(Fixture.read(captured.out) == pinned .. "\n", "the zig the product installed says it is " ..
      Fixture.read(captured.out) .. ", want " .. pinned)
  assert(installed == 1, "the product installed " .. tostring(installed) .. " zigs into an empty cache, want 1")
end

--- The caller prepares terminals before confinement; no policy grants
--- device ioctls to workers for this fixture's convenience. Exercise the
--- real candidate core from this unsandboxed driver fixture instead.
local function test_the_product_prepares_and_restores_terminals(tmp: string)
  local product = Fixture.required("COSMIC_FIXTURE_PRODUCT") .. "/cosmic"
  local source = Fixture.required("COSMIC_FIXTURE_SOURCE")
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(diagnostics)
  local outcome = Fixture.call_with_environment("pty-bindings",
    { built_from(product, source, tmp), source .. "/test/terminal/pty.tl", "bindings" }, tmp, diagnostics,
    Fixture.environment(), Clock.seconds(30))
  local captured = Fixture.succeeded("pty-bindings", outcome)
  local out = Fixture.read(captured.out)
  assert(out:find("pty: PASS", 1, true), out)
end

--- `cosmic sandbox` on a terminal runs its program through the pty relay
--- (cosmic/sandbox/term_relay.tl): the real candidate core, driven from this
--- unsandboxed fixture as a user's terminal would, since no worker holds a
--- pty and the sandbox's own start. test/terminal/relay.tl checks that an
--- allowed sequence passes, OSC 52 does not, the window size and the keys
--- reach the program, its status is the verb's, and the caller's termios
--- is restored; and, for a policy with `connect` on a terminal, that the
--- relay's decision line reaches it as a line of its own (CR LF, the relay
--- not holding the terminal), which is skipped, with a line saying so,
--- where the host gives the program no network of its own.
local function test_the_product_relays_a_sandboxed_terminal(tmp: string)
  local product = Fixture.required("COSMIC_FIXTURE_PRODUCT") .. "/cosmic"
  local source = Fixture.required("COSMIC_FIXTURE_SOURCE")
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(diagnostics)
  local outcome = Fixture.call_with_environment("pty-relay",
    { built_from(product, source, tmp), source .. "/test/terminal/relay.tl" }, tmp, diagnostics,
    Fixture.environment(), Clock.seconds(120))
  local captured = Fixture.succeeded("pty-relay", outcome)
  local out = Fixture.read(captured.out)
  assert(out:find("relay: PASS", 1, true), out)
end
