--- The parts of `cosmic pack --refresh` that need no program to refresh: what it
--- refuses before reading one, and how it reads a bundle, a PIN and
--- PyPI's response. The refreshes of a program `cosmic build` wrote,
--- and the searches of this program's docs, are in
--- `refresh_tool_test.tl`.

local Verb = require("cmd.cosmic.help.pack")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Vendor = require("internal.build.vendor")
local refresh = require("cmd.cosmic.refresh")

--- The vendored bundle, and the tzdata PIN whose rules a refresh keeps.
Test.policy{
  grants = {
    { path = "vendor/cacert/", letters = "r" },
    { path = "vendor/tzdata/PIN", letters = "r" },
  },
}

local bundle <const> = "vendor/cacert/certdata.txt"

--- The version `vendor/<name>/PIN` names: what a binary built from the
--- tree records.
local function pinned(name: string): string
  local text = assert(Fs.read("vendor/" .. name .. "/PIN"))
  return (assert(("\n" .. text):match("\nversion (%S+)")))
end

local datasets: mut {string:refresh.Dataset} = {}
for _, dataset in ipairs(refresh.datasets) do
  datasets[dataset.name] = dataset
end

--- What is not an artifact is refused by name, before anything is read
--- into it.
local function test_a_file_that_is_no_artifact_is_refused(tmp: string)
  local path = tmp .. "/plain"
  assert(Fs.write(path, "#!/bin/sh\n" .. ("# a script, not an artifact\n"):rep(4), 0x1ed))
  local lines, trouble = refresh.binary(path, tmp .. "/out", { datasets.cacert }, { cacert = bundle }) -- checked: map_field
  assert(lines == nil and trouble:find("no artifact trailer", 1, true) ~= nil, trouble)
end

--- The rules a refresh keeps an sdist's files by are the PIN's own.
local function test_the_tzdata_rules_are_the_pins()
  local text = assert(Fs.read("vendor/tzdata/PIN"))
  local pin = Vendor.read_pin(text)
  local version = assert(("\n" .. text):match("\nversion (%S+)"))
  local rules = refresh.tzdata_rules
  assert(pin.strip == rules.strip:format(version), pin.strip)
  assert(table.concat(pin.keep, " ") == table.concat(rules.keep, " "))
  assert(table.concat(pin.drop, " ") == table.concat(rules.drop, " "))
end

--- Every dataset is an option naming a file to read it from.
local function test_every_dataset_is_an_option()
  for _, dataset in ipairs(refresh.datasets) do
    assert(assert(Verb.spec)["--" .. dataset.name] ~= nil, dataset.name)
  end
end

--- A PEM bundle `--cacert` names (curl's cacert.pem) is named by the
--- date of the Mozilla data it holds.
local function test_a_bundle_is_named_by_its_mozilla_date()
  assert(refresh.cacert_date("##\n## Certificate data from Mozilla as of: Tue Sep  1 00:00:00 2026 GMT\n") ==
      "2026-09-01")
  assert(refresh.cacert_date("no date here") == nil)
  -- A day no month has, or one too long for an integer, is no date.
  for _, day in ipairs({ "00", "32", "99999999999999999999" }) do
    assert(refresh.cacert_date("\n## Certificate data from Mozilla as of: Thu Aug " .. day ..
        " 03:12:01 2026 GMT\n") == nil, day)
  end
  assert(refresh.cacert_date("\n## Certificate data from Mozilla as of: Tue Foo  1 00:00:00 2026 GMT\n") == nil)
end

--- The newest NSS release is the greatest version among the tags,
--- compared by number, a patch release past its minor's; a tag that is
--- no release is none.
local function test_the_newest_nss_release_is_read_from_its_tags()
  local function refs(...: string): string
    local items: mut {string} = {}
    for i, tag in ipairs({ ... }) do
      items[i] = '{"ref": "refs/tags/' .. tag .. '", "object": {}}'
    end
    return "[" .. table.concat(items, ",") .. "]"
  end
  assert(refresh.newest_nss(refs("NSS_3_99_RTM", "NSS_3_131_RTM", "NSS_3_131_1_RTM", "NSS_3_132_BETA1")) ==
      "NSS_3_131_1_RTM")
  assert(refresh.newest_nss(refs("NSS_3_131_1_RTM", "NSS_3_132_RTM", "NSS_3_9_RTM")) == "NSS_3_132_RTM")
  assert(refresh.newest_nss(refs("NSS_4_1_RTM", "NSS_3_200_RTM")) == "NSS_4_1_RTM")
  assert(refresh.newest_nss(refs("NSS_3_132_BETA1", "nss-3.132")) == nil)
  assert(refresh.newest_nss("[]") == nil)
  -- The tree's own pin names one.
  assert(refresh.newest_nss(refs(pinned("cacert"))) == pinned("cacert"))
end

--- A CA bundle older than the one a binary holds is refused, by the numbers of NSS's releases or by the dates of
--- curl's bundles. Where the two versions have no order, a line says so.
local function test_an_older_ca_bundle_is_told_by_its_version()
  for _, case in ipairs({
      { now = "NSS_3_130_RTM", was = "NSS_3_131_RTM" },
      { now = "NSS_3_131_RTM", was = "NSS_3_131_1_RTM" },
      { now = "NSS_3_99_RTM", was = "NSS_3_131_RTM" },
      { now = "2026-08-31", was = "2026-09-01" },
      -- A release and a date, with the pinned release between them or at the release.
      { now = "2012-05-01", was = pinned("cacert") },
      { now = "2012-05-01", was = "NSS_9_1_RTM" },
      { now = pinned("cacert"), was = "2099-01-01" },
      { now = "NSS_3_99_RTM", was = "2099-01-01" },
  }) do
    local why, note = refresh.cacert_older(case.now, case.was)
    assert(why:find("version " .. case.now .. " is older than the binary's " .. case.was, 1, true) ~= nil, why)
    assert(note == "", note)
    local newer, newer_note = refresh.cacert_older(case.was, case.now)
    assert(newer == "" and newer_note == "", newer .. newer_note)
    local same, same_note = refresh.cacert_older(case.was, case.was)
    assert(same == "" and same_note == "", same .. same_note)
  end
  -- After a file that names no version, one older than the last version known is refused still.
  for _, case in ipairs({
      { now = "2012-05-01", was = "sha256:0123456789ab+" .. pinned("cacert") },
      { now = "NSS_3_130_RTM", was = "sha256:0123456789ab+NSS_3_131_RTM" },
  }) do
    local why, note = refresh.cacert_older(case.now, case.was)
    assert(why:find("version " .. case.now .. " is older than the binary's " .. case.was, 1, true) ~= nil, why)
    assert(note == "", note)
  end
  -- A release is newer than an old date only where it is no older than the pinned one, and the reverse.
  for _, case in ipairs({
      { now = "2012-05-01", was = "NSS_3_99_RTM" },
      { now = "NSS_3_99_RTM", was = "2012-05-01" },
      { now = "2099-01-01", was = "NSS_9_1_RTM" },
      -- Weeks after the pinned release, a dated bundle may hold it or the one before.
      { now = refresh.pinned_nss.released, was = pinned("cacert") },
      { now = pinned("cacert"), was = refresh.pinned_nss.released },
      { now = refresh.pinned_nss.shipped, was = "NSS_3_131_RTM" },
      { now = "sha256:0123456789ab", was = "NSS_3_131_RTM" },
      { now = "NSS_3_131_RTM", was = "sha256:0123456789ab" },
      -- No older than the last version known, but the file taken since may be newer than both.
      { now = "NSS_3_131_RTM", was = "sha256:0123456789ab+NSS_3_131_RTM" },
      { now = "2099-01-01", was = "sha256:0123456789ab+" .. pinned("cacert") },
  }) do
    local why, note = refresh.cacert_older(case.now, case.was)
    assert(why == "" and note:find("may be older than the binary's " .. case.was, 1, true) ~= nil, why .. note)
  end
end

--- The release that orders the two kinds of version is the tree's own.
local function test_the_nss_release_that_orders_dates_is_the_pinned_one()
  assert(refresh.pinned_nss.version == pinned("cacert"), "vendor/cacert/PIN names " .. pinned("cacert") ..
      ": set refresh.pinned_nss to it, to the day it was released, and to one three months later")
  local days: mut {integer} = {}
  for i, date in ipairs({ refresh.pinned_nss.released, refresh.pinned_nss.shipped }) do
    local year, month, day = date:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    days[i] = math.tointeger(tonumber(assert(year)))! * 372 + math.tointeger(tonumber(assert(month)))! * 31 +
      math.tointeger(tonumber(assert(day)))!
  end
  assert(days[2]! - days[1]! >= 93, "shipped is less than three months after released")
end

--- A file that names no version is recorded with the last version known beside its digest.
local function test_a_ca_file_that_names_no_version_keeps_the_last_order()
  local digest <const> = "sha256:0123456789ab"
  assert(refresh.cacert_unnamed(digest, "NSS_3_131_RTM") == digest .. "+NSS_3_131_RTM")
  assert(refresh.cacert_unnamed(digest, "sha256:ba9876543210+2026-09-01") == digest .. "+2026-09-01")
  assert(refresh.cacert_unnamed(digest, "sha256:ba9876543210") == digest)
end

--- The next page of a listing is the `Link` header's `rel="next"`, and
--- the last page has none.
local function test_the_next_page_is_read_from_the_link_header()
  local api = "https://api.github.com/repositories/1/git/matching-refs/tags/NSS_?per_page=100"
  assert(refresh.next_page('<' .. api .. '&page=2>; rel="next", <' .. api .. '&page=4>; rel="last"') ==
      api .. "&page=2")
  assert(refresh.next_page('<' .. api .. '&page=1>; rel="prev", <' .. api .. '&page=1>; rel="first"') == nil)
  assert(refresh.next_page(nil) == nil)
  assert(refresh.next_page("") == nil)
end

local function test_the_newest_sdist_is_read_from_pypi()
  local source = assert(refresh.tzdata_release([[{
    "info": {"version": "2099.1"},
    "urls": [
      {"packagetype": "bdist_wheel", "url": "https://example.com/w.whl",
       "digests": {"sha256": "]] .. ("a"):rep(64) .. [["}},
      {"packagetype": "sdist", "url": "https://example.com/tzdata-2099.1.tar.gz",
       "digests": {"sha256": "]] .. ("B"):rep(64) .. [["}}
    ]}]]))
  assert(source.version == "2099.1")
  assert(source.url == "https://example.com/tzdata-2099.1.tar.gz")
  assert(source.sha256 == ("b"):rep(64))
  local none, trouble = refresh.tzdata_release([[{"info": {"version": "1"}, "urls": []}]])
  assert(none == nil and trouble:find("names no sdist", 1, true) ~= nil, trouble)
  none, trouble = refresh.tzdata_release("[]")
  assert(none == nil, trouble)
end

--- A refresh fetches what a binary trusts next, checked by nothing but
--- the connection it came over, so it trusts the minimal roots, not
--- every root the running binary carries.
local function test_a_refresh_trusts_the_minimal_roots_alone()
  local roots = refresh.fetching().roots
  assert(roots == "minimal", tostring(roots))
end
