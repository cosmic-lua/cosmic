local Compress = require("cosmic.compress")
local Hash = require("cosmic.hash")
local Fixture = require("internal.ci.fixture")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

-- The product (o/fixtures/product), each file of it the test reads,
-- so every byte it checks is in the verdict's key and no verdict stands
-- for a product it was not reached on (internal/ci/orchestration.tl's
-- `sandboxed_fixtures`); and the target's format decoder
-- (o/fixtures/format). A file of another target's is not there, and
-- is keyed as missing. `system`: the applications launch through /bin/sh,
-- and macOS's leg runs /usr/bin/codesign (COSMIC_FIXTURE_CODESIGN).
Test.policy{
  grants = {
    { path = "o/fixtures/product/cosmic", letters = "r" },
    { path = "o/fixtures/product/hashes.sha256", letters = "r" },
    { path = "o/fixtures/product/prefix", letters = "r" },
    { path = "o/fixtures/product/manifest", letters = "r" },
    { path = "o/fixtures/product/apps/hello", letters = "r" },
    { path = "o/fixtures/product/apps/second", letters = "r" },
    { path = "o/fixtures/product/cosmic.db", letters = "r" },
    { path = "o/fixtures/product/targets.tsv", letters = "r" },
    { path = "o/fixtures/product/cores/x86_64-linux-musl/cosmic-core", letters = "r" },
    { path = "o/fixtures/product/cores/aarch64-linux-musl/cosmic-core", letters = "r" },
    { path = "o/fixtures/product/cores/aarch64-macos/cosmic-core", letters = "r" },
    { path = "o/fixtures/product/cores/wasm32-wasi/cosmic-core", letters = "r" },
    { path = "o/fixtures/product/cores/x86_64-linux-musl/cosmic-unzstd", letters = "r" },
    { path = "o/fixtures/product/cores/aarch64-linux-musl/cosmic-unzstd", letters = "r" },
    { path = "o/fixtures/product/cores/aarch64-macos/cosmic-unzstd", letters = "r" },
    { path = "o/fixtures/format/format-test-x86_64-linux-musl", letters = "r" },
    { path = "o/fixtures/format/format-test-aarch64-linux-musl", letters = "r" },
    { path = "o/fixtures/format/format-test-aarch64-macos", letters = "r" },
  },
  env = { "COSMIC_FIXTURE_TARGET", "COSMIC_FIXTURE_CODESIGN" },
  profiles = { "system" },
  requires = {
    "env:COSMIC_FIXTURE_TARGET",
    "env:COSMIC_FIXTURE_CODESIGN",
  },
}

local function expected_hashes(product: string): {string:string}
  local hashes: mut {string:string} = {}
  for line in Fixture.read(product .. "/hashes.sha256"):gmatch("[^\n]+") do
    local digest, name = line:match("^([0-9a-f]+)  (.+)$")
    assert(digest ~= nil and #digest == 64 and name ~= nil and hashes[name] == nil,
      "invalid product hash record: " .. line)
    hashes[name] = digest
  end
  return hashes
end

local function check_hashes(product: string)
  local hashes = expected_hashes(product)
  local names = { "cosmic", "prefix", "manifest", "apps/hello",
    "apps/second", "cosmic.db", "targets.tsv" }
  for _, target in ipairs(Fixture.targets(product .. "/targets.tsv")) do
    assert(target.kind == "release", "product target is not release")
    names[#names + 1] = "cores/" .. target.name .. "/cosmic-core"
    if target.launched then names[#names + 1] = "cores/" .. target.name .. "/cosmic-unzstd" end
  end
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    assert(hashes[name] ~= nil and Fixture.hash(product .. "/" .. name) == hashes[name],
      "transported hash differs: " .. name)
    seen[name] = true
  end
  for name in pairs(hashes) do
    assert(seen[name] == true, "unexpected product hash record: " .. name)
  end
end

local function test_transported_product(tmp: string)
  local product = Fixture.placed("product")
  local target_name = Fixture.required("COSMIC_FIXTURE_TARGET")
  local decoder = Fixture.placed("format") .. "/format-test-" ..
    target_name
  local codesign = Fixture.required("COSMIC_FIXTURE_CODESIGN") == "true"
  for _, executable in ipairs({ product .. "/cosmic",
      product .. "/apps/hello", product .. "/apps/second", decoder }) do
    Fixture.assert_executable(executable)
  end
  check_hashes(product)
  local diagnostics = tmp .. "/logs"
  local inspection = Fixture.run("inspection", { decoder, "--inspect",
    product .. "/cosmic" }, tmp, diagnostics)
  local decoded = Fixture.inspection(inspection.out)
  local selected: Fixture.Target? = nil
  for _, target in ipairs(Fixture.targets(product .. "/targets.tsv")) do
    if target.name == target_name then
      assert(selected == nil, "duplicate selected product target")
      selected = target
    end
  end
  assert(selected, "selected product target is missing: " .. target_name)
  local entry = assert(Fixture.entry(decoded, selected.id,
    selected.configuration), "selected product entry is missing")
  local artifact = Fixture.read(product .. "/cosmic")
  local core = Fixture.read(product .. "/cores/" .. target_name ..
      "/cosmic-core")
  -- The artifact stores the core as the frame the stub decodes: the
  -- range hashes to the stored digest, and decodes to the build's raw core.
  local stored = artifact:sub(entry.offset + 1, entry.offset + entry.stored_length)
  assert(#stored == entry.stored_length and Hash.hex_sha256(stored) == entry.stored_digest,
    "selected core's stored range differs from its digest")
  assert(entry.codec == 1, "the release stores its core compressed")
  assert(assert(Stream.run(assert(Compress.decoder("zstd", { max_window = 1 << 23 })), stored, entry.length)) == core,
    "selected core's stored range decodes to something other than the build's core")
  -- The target's own stub decodes the stored range too, as the launcher
  -- runs it: on the artifact, at the range.
  -- A product carried between legs may lose its modes, so the stub runs
  -- from a copy of its bytes made executable here.
  local stub_path = tmp .. "/cosmic-unzstd"
  Fixture.write(stub_path, Fixture.read(product .. "/cores/" .. target_name .. "/cosmic-unzstd"), 493)
  local stub_run = Fixture.call_with_descriptors("decode-core", { stub_path, "3", tostring(entry.offset),
    tostring(entry.stored_length), tostring(entry.length) }, tmp, tmp .. "/logs", Fixture.environment(),
    { [3] = product .. "/cosmic" })
  Fixture.succeeded("decode-core", stub_run)
  local extracted = Fixture.read(stub_run.out)
  assert(#core == entry.length and #extracted == entry.length and extracted == core and
      Hash.hex_sha256(extracted) == entry.digest, "selected core range differs")
  local stub = assert(Fixture.entry(decoded, selected.id, selected.configuration, 2),
    "selected product entry has no decoder stub")
  local built_stub = Fixture.read(product .. "/cores/" .. target_name .. "/cosmic-unzstd")
  assert(stub.codec == 0 and stub.length == #built_stub and stub.stored_length == #built_stub and
      artifact:sub(stub.offset + 1, stub.offset + stub.stored_length) == built_stub and
      stub.stored_digest == Hash.hex_sha256(built_stub), "selected decoder stub range differs")

  assert(decoded.manifest_length == 4096 and
      decoded.manifest_offset % 16384 == 0, "product prefix record differs")
  local prefix = Fixture.read(product .. "/prefix")
  assert(#prefix == decoded.prefix_length and
      artifact:sub(1, decoded.prefix_length) == prefix,
    "product prefix differs")
  assert(artifact:sub(decoded.manifest_offset + 1,
    decoded.manifest_offset + decoded.manifest_length) ==
      Fixture.read(product .. "/manifest"),
    "product manifest differs")
  for _, application in ipairs({ "hello", "second" }) do
    assert(Fixture.read(product .. "/apps/" .. application):sub(
      1, decoded.prefix_length) == prefix, application .. " prefix differs")
  end
  if codesign then
    Fixture.run("codesign", { "/usr/bin/codesign", "--verify", "--strict",
      "--verbose=2", product .. "/cores/" .. target_name .. "/cosmic-core" },
      tmp, diagnostics)
    Fixture.run("codesign-stub", { "/usr/bin/codesign", "--verify", "--strict",
      "--verbose=2", product .. "/cores/" .. target_name .. "/cosmic-unzstd" },
      tmp, diagnostics)
  end
  Fixture.mkdir(tmp .. "/run")
  local hello = Fixture.run("hello", { product .. "/apps/hello" },
    tmp .. "/run", diagnostics, { COSMIC_PORTABLE_CACHE = tmp .. "/cache" })
  local second = Fixture.run("second", { product .. "/apps/second" },
    tmp .. "/run", diagnostics, { COSMIC_PORTABLE_CACHE = tmp .. "/cache" })
  Fixture.contains(hello.out, "hello from the portable fixture")
  Fixture.contains(second.out, "second portable application")
  check_hashes(product)
end

--- The product keeps a clean compile of a `-e` chunk, so a second run of it loads no checker; and the key is the
--- chunk's own: a file whose bytes are a chunk's key words ahead of the chunk is still refused as a file.
--- Whether a process that wrote its profile into `dir` (`COSMIC_PROFILE`) loaded `module` from the store: a span
--- `[require:<module>]` of its profile.
local function loaded(dir: string, module: string): boolean
  local names, _ = Fs.list(dir)
  for _, name in ipairs(names or {}) do
    local text, _ = Fs.read(dir .. "/" .. name)
    if text ~= nil and text:find("[require:" .. module .. "] ", 1, true) ~= nil then return true end
  end
  return false
end

local function test_the_product_keeps_a_chunks_compile_under_its_own_key(tmp: string)
  local product = Fixture.placed("product")
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(tmp .. "/run")
  local chunk = 'local exit_status = require("internal.build.exit_status") print("ran", exit_status.uncompiled) return 0'
  local env = { COSMIC_PORTABLE_CACHE = tmp .. "/cache", XDG_CACHE_HOME = tmp .. "/xdg" }
  for round = 1, 2 do
    local profile = tmp .. "/prof-" .. tostring(round)
    local ran = Fixture.run("chunk-" .. tostring(round), { product .. "/cosmic", "-e", chunk }, tmp .. "/run",
      diagnostics, { COSMIC_PORTABLE_CACHE = env.COSMIC_PORTABLE_CACHE, XDG_CACHE_HOME = env.XDG_CACHE_HOME,
        COSMIC_PROFILE = profile })
    Fixture.contains(ran.out, "ran\t4")
    local checked = loaded(profile, "internal.build.pipeline")
    assert(checked == (round == 1), ("run %d of the chunk loaded the checker: %s"):format(round, tostring(checked)))
  end
  Fixture.write(tmp .. "/run/spelled.tl", "own\0" .. chunk)
  local file = Fixture.call("spelled-file", { product .. "/cosmic", "--standalone", "spelled.tl" }, tmp .. "/run",
    diagnostics, env)
  assert(file.result.code == 4 and not Fixture.read(file.out):find("ran", 1, true),
    "a file spelled as a chunk's key ran: " .. tostring(file.result.code))
end

--- The product runs from outside the build directory of the checkout it
--- was built from. So in a project it is held to no tree, as a release is.
--- `help`'s index, and one verb's help, then start without internal.build.reboot
--- and the build modules it requires, and one verb's help loads no other
--- verb's module.
local function test_the_product_answers_help_without_the_reboot_guard(tmp: string)
  local product = Fixture.placed("product")
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(tmp .. "/run")
  local asks: {{string}} = { { "help" }, { "help", "json" }, { "json", "--help" } }
  for slot, words in ipairs(asks) do
    local argv: mut {string} = { product .. "/cosmic" }
    for _, word in ipairs(words) do
      argv[#argv + 1] = word
    end
    local profile = tmp .. "/prof-help-" .. tostring(slot)
    local helped = Fixture.run("help-profiled-" .. tostring(slot), argv,
      tmp .. "/run", diagnostics, { COSMIC_PORTABLE_CACHE = tmp .. "/cache", COSMIC_PROFILE = profile })
    local shown = table.concat(words, " ")
    Fixture.contains(helped.out, if #words == 1 then "cosmic help" else "cosmic json" end)
    assert(loaded(profile, "cmd.cosmic.dispatch"), shown .. "'s profile names no load of cmd.cosmic.dispatch")
    for _, name in ipairs({ "internal.build.reboot", "internal.build.writer", "internal.build.test", "internal.build.fix" }) do
      assert(not loaded(profile, name), "the product's " .. shown .. " loaded " .. name)
    end
  end
end
