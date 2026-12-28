--- Gets the certificate for a [`cosmic.tailnet`] node's ts.net name, as tailscaled's `cert` does. It uses an ACME CA
--- (Let's Encrypt) with dns-01, and control publishes the TXT record for the node at `/machine/set-dns`
--- ([`cosmic.tailnet.control.Client.set_dns`]). [`cosmic.tailnet.Node.certs`] gives a certificate for a node that is
--- up. This module is the part that needs no node.
--- @public

local Acme = require("cosmic.acme")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")

--- How long an issue waits after control publishes a TXT record before asking the CA to check it. This matches
--- tailscaled's default (`TS_DEBUG_ACME_DNS_SETTLE`), because control responds once the record is set, not once every
--- server of the zone serves it.
local SETTLE_NS <const> = Clock.seconds(30)

local record Cert
  --- What [`Cert.auto`] takes.
  record AutoOptions
    --- The ts.net name the certificate is for, one of the map's
    --- `CertDomains`.
    domain: string
    --- Where the account key and the certificate are kept
    --- ([`Acme.AutoOptions.dir`]).
    dir: string
    --- Publishes the TXT record `name` with `value` through control. Returns true once control publishes it.
    set_dns: function(name: string, value: string): (true) | (nil, Failure)
    --- How long to wait after a record is published before the CA is
    --- asked to check it, in nanoseconds: 30 s where nil.
    settle_ns?: integer
    --- As [`Acme.AutoOptions.directory`]: Let's Encrypt where nil.
    directory?: string
    --- As [`Acme.AutoOptions.classical`]. Let's Encrypt offers no
    --- hybrid ML-KEM key exchange, so it needs this.
    classical?: boolean
    --- As [`Acme.AutoOptions.key`].
    key?: Key.Secret
    --- As [`Acme.AutoOptions.request`].
    request?: Acme.Request
    --- As [`Acme.AutoOptions.pause`]; the settle waits through it too.
    pause?: function(ns: integer): (true) | (nil, Failure)
  end
end

--- Returns whether `name` looks like a DNS name to certify, matching tailscaled's validLookingCertDomain. Allows
--- letters, digits, `-` and `.`, with a dot and no empty label, so `name` is also safe in a path.
function Cert.looks_valid(name: string): boolean
  return #name <= 253 and name:find("^[%w%-%.]+$") ~= nil and name:find(".", 1, true) ~= nil and
    name:find("..", 1, true) == nil and name:sub(1, 1) ~= "." and name:sub(-1) ~= "."
end

--- Returns the names control lets the node get certificates for from `dns` (the map's DNSConfig), or an empty list if
--- there are none. Only valid `CertDomains` are included, because a name with `..` or `/` would name a path outside
--- the state directory.
function Cert.domains(dns?: {string: Json.Value}): {string}
  local found: mut {string} = {}
  if dns == nil then return found end
  local list = Json.array_of(dns["CertDomains"])
  if list == nil then return found end
  for _, v in ipairs(list) do
    if v is string and Cert.looks_valid(v) then found[#found + 1] = v end
  end
  return found
end

--- Keeps the certificate for `opts.domain` current. Each load serves the certificate in `opts.dir` while it is valid,
--- and otherwise issues a new one by dns-01 through `opts.set_dns`.
function Cert.auto(opts: Cert.AutoOptions): Acme.Auto
  local settle = opts.settle_ns or SETTLE_NS
  Poll.checked_ns(settle, "tailnet", "settle_ns", 2)
  local pause = opts.pause or function(ns: integer): (true) | (nil, Failure)
    return Clock.sleep(ns)
  end
  return Acme.auto({
    names = { opts.domain }, dir = opts.dir, terms_agreed = true, directory = opts.directory,
    classical = opts.classical, key = opts.key, request = opts.request, pause = opts.pause,
    dns = {
      present = function(c: Acme.Challenge): (true) | (nil, Failure)
        local set, why = opts.set_dns(c.dns_name, c.dns_value)
        if set == nil then return nil, why end
        if settle > 0 then return pause(settle) end
        return true
      end,
    },
  })
end

return Cert
