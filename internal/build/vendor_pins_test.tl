--- The signatures the PINs of vendor/ name, and which words of `gpgv` count
--- for one ([`internal/build/vendor.tl`]).
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Vendor = require("internal.build.vendor")

Test.policy{ grants = { { path = "vendor/", letters = "r" } } }

local SIGNER <const> = "DA92900BF130796E77913794A48EED7281A6CF26"

--- What gpgv says of a key that was revoked, and of a signature past an
--- expiry of its own, is no good signature, whoever made it.
local function test_only_a_good_signature_by_the_signer_counts()
  local valid = "[GNUPG:] VALIDSIG " .. ("CD"):rep(20) .. " 2026-12-23 1798042897 0 4 0 22 10 00 " .. SIGNER .. "\n"
  local function says(first: string, signer: string): string
    return Vendor.signed_by("[GNUPG:] NEWSIG\n[GNUPG:] " .. first .. " A48EED7281A6CF26 Test\n" .. valid, signer)
  end
  assert(says("GOODSIG", SIGNER) == "")
  assert(says("EXPKEYSIG", SIGNER:lower()) == "")
  assert(says("REVKEYSIG", SIGNER) ~= "")
  assert(says("EXPSIG", SIGNER) ~= "")
  assert(says("GOODSIG", ("CD"):rep(20)) ~= "", "a subkey's fingerprint names no signer")
  assert(Vendor.signed_by("", SIGNER) ~= "")
  assert(Vendor.signed_by("[GNUPG:] GOODSIG A48EED7281A6CF26 Test\n", SIGNER) ~= "")
end

--- Each PIN that names a signature names a signer whose key is vendored,
--- and each key vendored is some PIN's.
local function test_each_signer_has_its_key()
  local wanted: mut {string:boolean} = {}
  local names = assert(Vendor.all_names("."))
  for _, name in ipairs(names) do
    local pin = Vendor.read_pin(assert(Fs.read("vendor/" .. name .. "/PIN")))
    assert((pin.signature == "") == (pin.signer == ""), name)
    if pin.signer ~= "" then
      wanted[pin.signer .. ".gpg"] = true
      assert(assert(Fs.status("vendor/keys/" .. pin.signer .. ".gpg")).exists, name)
    end
  end
  assert(wanted["3176EF7DB2367F1FCA4F306B1F9B0E909AF37285.gpg"] == true, "expat names its signer")
  local files = assert(Fs.list("vendor/keys"))
  for _, file in ipairs(files) do
    assert(wanted[file] == true, file .. " is no PIN's signer")
  end
end
