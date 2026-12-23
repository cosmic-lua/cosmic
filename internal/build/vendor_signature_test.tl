--- [`internal/build/vendor.tl`]'s check of a download's signature, with the
--- host's own `gpgv`: a file the signer signed, and those it did not.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Vendor = require("internal.build.vendor")

Test.policy{
  profiles = { "system" },
  env = { "PATH" },
  requires = { "program:gpgv" },
}

--- A key made for this test, which expired 20 seconds after it was made, and
--- its signature of `SIGNED`.
local SIGNER <const> = "DA92900BF130796E77913794A48EED7281A6CF26"
local SIGNED <const> = "signed bytes\n"
local KEY <const> = "mDMEayv1EBYJKwYBBAHaRw8BAQdAzRcZ1UluCB0C0vCEXGYPsDYEJrhm+o49SalwfXF/+di0GFRlc3QgPHRAZXhhbXBsZS5pbnZh" ..
  "bGlkPoiZBBMWCgBBFiEE2pKQC/EweW53kTeUpI7tcoGmzyYFAmsr9RACGwMFCQAAABQFCwkIBwICIgIGFQoJCAsCBBYCAwECHgcC" ..
  "F4AACgkQpI7tcoGmzyaXCwEA+F/VNN7iKd9ZYDaQs5wlMuTpcBhQ9zwcIIW33rBlTpwA/16KCbaCzq1vWHyJ2ifYIFl7vhLGxs6g" ..
  "S93ottmNWSoN"
local SIGNATURE <const> = "iHUEABYKAB0WIQTakpAL8TB5bneRN5Skju1ygabPJgUCayv1EQAKCRCkju1ygabPJuOcAP9D7ZzTWfnyqvqDDFC6k42ZceDvhNEW" ..
  "d3bSoj7g4LlaEAEAgRc+Q67mXGBF58t+iZW7YpGPQ4NJrecvKlFp/JuMQwQ="

--- The key as `keys/<name>.gpg` under `tmp`, the signature as `sig` and
--- `data` as `file`; what the check of them by `signer` says.
local function check(tmp: string, data: string, name: string, signer: string): string
  assert(Fs.mkdirs(tmp .. "/keys"))
  assert(Fs.write(tmp .. "/keys/" .. name .. ".gpg", assert(Codec.unbase64(KEY))))
  assert(Fs.write(tmp .. "/sig", assert(Codec.unbase64(SIGNATURE))))
  assert(Fs.write(tmp .. "/file", data))
  return Vendor.check_signature(tmp .. "/file", tmp .. "/sig", tmp .. "/keys", signer)
end

local function test_a_download_is_held_to_its_signature(tmp: string)
  local why = check(tmp, SIGNED, SIGNER, SIGNER)
  assert(why == "", why)
  why = check(tmp, SIGNED .. "more", SIGNER, SIGNER)
  assert(why:find("does not hold to its signature", 1, true) ~= nil, why)
  -- A keyring that holds another key than its name says.
  local other = ("AB"):rep(20)
  why = check(tmp, SIGNED, other, other)
  assert(why:find("is signed by " .. SIGNER .. ", not " .. other, 1, true) ~= nil, why)
end

local function test_a_signer_is_a_vendored_key(tmp: string)
  local why = check(tmp, SIGNED, SIGNER, ("0"):rep(40))
  assert(why:find("the signer's key is not vendored", 1, true) ~= nil, why)
  why = check(tmp, SIGNED, SIGNER, "../" .. SIGNER)
  assert(why:find("is not a fingerprint of 40 hex digits", 1, true) ~= nil, why)
end
