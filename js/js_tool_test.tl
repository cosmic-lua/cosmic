--- Holds what [`js.types`], [`js.glue`] and [`js.page`] make of the library of this tree. It starts this program to check the glue, as [`js/generate.tl`] does to
--- build it; [`js/check.mjs`] holds the modules themselves to what Node says.

local Fs = require("cosmic.fs")
local Glue = require("js.glue")
local Page = require("js.page")
local Test = require("cosmic.test")
local files_fixture = require("internal.build.files_fixture")
local Types = require("js.types")
local tool_fixture = require("internal.build.tool_fixture")

Test.policy{ profiles = { "cosmic" }, timeout = 110, grants = {
  { path = "o/bin", letters = "rx" }, { path = "cosmic", letters = "r" }, { path = "internal/cosmic", letters = "r" }, { path = "js", letters = "r" },
} }

--- Fails unless `text` holds `part`.
local function holds(text: string, part: string)
  assert(text:find(part, 1, true) ~= nil, part .. " is not in:\n" .. text)
end

local function test_bytes_and_text_are_told_apart_and_a_type_is_found_through_other_modules()
  local pages = Page.write(Types.read({ "cosmic.codec", "cosmic.hash", "cosmic.key", "cosmic.cipher", "cosmic.jose", "cosmic.json" }))
  local hash, key, cipher, jose = pages["hash"], pages["key"], pages["cipher"], pages["jose"]
  assert(hash ~= nil and key ~= nil and cipher ~= nil and jose ~= nil)
  holds(hash.types, "sha256(data: Data): Uint8Array;")
  holds(hash.types, "hex_sha256(data: Data): string;")
  holds(hash.js, "digest(algorithm, data) { return call(")
  holds(key.types, "encapsulate(): [Uint8Array, Uint8Array];")
  holds(cipher.types, "import type {Key} from './key.js';")
  holds(cipher.types, "box_key(secret: Key.Secret, peer: Key.Public): Uint8Array;")
  holds(cipher.js, "from './key.js';")
  holds(jose.types, "sign(key: Key.Secret, payload: {[key: string]: JsonValue}, header?: {[key: string]: JsonValue}): string;")
end

local function test_bytes_stay_bytes_in_lists_and_unions_whatever_is_read_first()
  for _, paths in ipairs({ { "cosmic.cbor", "cosmic.protobuf", "cosmic.webauthn", "cosmic.srp" }, { "cosmic.srp", "cosmic.webauthn", "cosmic.protobuf", "cosmic.cbor" } }) do
    local pages = Page.write(Types.read(paths))
    local protobuf, webauthn = pages["protobuf"], pages["webauthn"]
    assert(protobuf ~= nil and webauthn ~= nil)
    holds(protobuf.types, "    value: number | Uint8Array;")
    holds(webauthn.types, "    attestation_anchors?: Uint8Array[];")
  end
end

local function test_a_moment_is_a_bigint_and_a_zone_stays_in_cosmic()
  local time = Page.write(Types.read({ "cosmic.time" }))["time"]
  assert(time ~= nil)
  holds(time.types, "parse_rfc3339(text: Data): bigint;")
  holds(time.types, "civil(ns: number | bigint, zone?: Time.Zone): Time.Civil;")
  holds(time.js, "static is = [\"Time.Zone\"];\n  get name()")
end

local function test_only_an_end_that_gives_nothing_closes_and_a_type_that_nothing_gives_is_left_out()
  local pages = Page.write(Types.read({ "cosmic.protobuf", "cosmic.sqlite", "cosmic.json" }))
  local protobuf, sqlite, json = pages["protobuf"], pages["sqlite"], pages["json"]
  assert(protobuf ~= nil and sqlite ~= nil and json ~= nil)
  holds(sqlite.js, "static ends = \"close\";")
  holds(protobuf.js, "  close() {")
  assert(protobuf.js:find("static ends", 1, true) == nil)
  assert(json.types:find("LineReader", 1, true) == nil)
end

local function test_functions_iterators_and_any_number_of_values_cross()
  local pages = Page.write(Types.read({ "cosmic.regex", "cosmic.svg", "cosmic.time", "cosmic.sqlite" }))
  local regex, svg, time, sqlite = pages["regex"], pages["svg"], pages["time"], pages["sqlite"]
  assert(regex ~= nil and svg ~= nil and time ~= nil and sqlite ~= nil)
  holds(regex.types, "find_all(text: Data, init?: number | bigint): IterableIterator<Regex.Match>;")
  holds(regex.types, "=> Data, limit?: number | bigint): [string, number];")
  local rand = Page.write(Types.read({ "cosmic.rand" }))["rand"]
  assert(rand ~= nil)
  holds(rand.types, "uuid_maker(entropy?: (count: number) => Data, now_ns?: () => number | bigint): (version?: number | bigint) => string;")
  holds(svg.types, "f(pattern: Data, ...more: Svg.Value[]): string;")
  holds(svg.js, "f(pattern, ...more) {")
  holds(time.types, "from_civil(c: Time.CivilFields, ")
  assert(sqlite.types:find(" each(", 1, true) == nil)
end

local function test_an_object_is_also_its_interfaces_and_the_same_name_in_two_modules_is_two()
  local pages = Page.write(Types.read({ "cosmic.stream", "cosmic.zip", "cosmic.hash" }))
  local stream, zip = pages["stream"], pages["zip"]
  assert(stream ~= nil and zip ~= nil)
  holds(stream.types, "interface Collector extends Stream.Writer {")
  holds(stream.types, "read(max_bytes?: number | bigint): Uint8Array | null;")
  holds(stream.js, "static is = [\"Stream.Collector\", \"Stream.Writer\"];")
  holds(stream.js, "static ends = \"abort\";")
  holds(zip.js, "class Zip_Reader extends Held {")
  holds(zip.js, "$Stream_Reader")
  local compress = Page.write(Types.read({ "cosmic.compress", "cosmic.stream", "cosmic.hash" }))["compress"]
  assert(compress ~= nil)
  local _, times = compress.js:gsub("\n  finish%(", "")
  assert(times == 1)
end

local function test_a_module_that_waits_gives_promises_and_takes_functions_that_do()
  local pages = Page.write(Types.read({ "cosmic.http", "cosmic.net", "cosmic.stream", "cosmic.tailnet" }, Types.TYPES))
  local http, stream, tailnet = pages["http"], pages["stream"], pages["tailnet"]
  assert(http ~= nil and stream ~= nil and tailnet ~= nil)
  holds(http.types, "fetch(url: Data, opts?: Http.FetchOptions): Promise<Http.Reply>;")
  holds(http.types, "dial?: (host: string, port: number) => Net.Conn | Promise<Net.Conn>;")
  -- It is a reader to cosmic, but its `read` is no reader's to TypeScript.
  holds(http.types, "interface Response extends AsyncDisposable {")
  holds(http.js, "static is = [\"Http.Response\", \"Stream.Reader\"];")
  holds(tailnet.types, "\"new\"(opts: Tailnet.Options): Promise<Tailnet.Node>;")
  holds(tailnet.types, "dial(host: Data, port: number | bigint, opts?: Netstack.DialOptions): Promise<Net.Conn>;")
  holds(tailnet.js, "class Tailnet_Node extends Waiting {")
  holds(stream.types, "read(max_bytes?: number | bigint): Uint8Array | null;")
end

local function test_a_field_that_may_change_is_set_and_records_are_told_apart_by_their_kind()
  local agent = Page.write(Types.read(Types.MODULES, Types.TYPES))["agent"]
  assert(agent ~= nil)
  holds(agent.types, "get model(): string;")
  holds(agent.types, "set model(value: Data);")
  holds(agent.types, "set on(value: ((event: Agent.Event) => void | Promise<void>) | null);")
  holds(agent.types, "provider?: Provider.Provider;")
  -- Its methods are fields too, and stay.
  assert(agent.types:find("set prompt(", 1, true) == nil)
end

local function test_what_a_doc_calls_internal_does_not_cross()
  local library = Types.read({ "cosmic.key" })
  local names: mut {string} = {}
  for _, t in ipairs(library.types) do
    if t.teal == "Key.Secret" and t.kind == "held" then
      for _, method in ipairs(t.methods or {}) do
        names[#names + 1] = method.name
      end
    end
  end
  assert(table.concat(names, " ") == "alg public sign decapsulate sign_pss agree pem", table.concat(names, " "))
end

local function test_what_cannot_cross_is_left_out_with_a_reason()
  local why: mut {string: string} = {}
  for _, one in ipairs(Types.read({ "cosmic.array", "cosmic.regex", "cosmic.svg", "cosmic.json" }).left) do
    why[one.name] = one.why
  end
  assert(why["Array.at"] == "it is generic")
  assert(why["Svg.map"] == "it is generic")
  assert(why["Json.encode_any"] == "the type `any`")
end

local function test_the_glue_of_every_module_passes_the_checker(tmp: string)
  local library = Types.read(Types.MODULES, Types.TYPES)
  assert(#library.modules == #Types.MODULES + #Types.TYPES)
  local files: mut {string: string} = {}
  for _, path in ipairs(Glue.TAKES) do
    files[path] = assert(Fs.read(path))
  end
  for path, text in pairs(Glue.files(library)) do
    files[path] = text
  end
  files_fixture.write(tmp, files)
  -- The checker reads 17,000 lines of glue: 6 s on the release core and 19 s on the checked one, on an idle machine.
  local ran = tool_fixture.cosmic(tmp, { "build", "--host", "cmd/js" }, nil, 100)
  assert(ran.code == 0, ran.err)
end
