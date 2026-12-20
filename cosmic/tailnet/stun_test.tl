--- [`cosmic.tailnet.stun`] against Tailscale's Go stun package
--- (net/stun/stun.go): its request and responses at a fixed transaction
--- id, which a Go program outside the tree wrote.

local Codec = require("cosmic.codec")
local Stun = require("cosmic.tailnet.stun")
local Test = require("cosmic.test")

local function unhex(hex: string): string
  return (assert(Codec.unhex(hex)))
end

local TX <const> = "0123456789:;"

local GO_STUN_REQUEST <const> = unhex("000100142112a442303132333435363738393a3b802200087461696c6e6f646580280004e13efd83")
local GO_STUN_RESPONSE4 <const> = unhex("0101000c2112a442303132333435363738393a3b00200008000183bbe112a645")
local GO_STUN_RESPONSE6 <const> = unhex("010100182112a442303132333435363738393a3b00200014000220a90113a9fa303132333435363738393a3a")

local function test_request_and_response_are_gos()
  assert(Stun.request(TX) == GO_STUN_REQUEST)
  assert(Stun.response(TX, "192.0.2.7", 41641) == GO_STUN_RESPONSE4)
  assert(Stun.response(TX, "2001:db8::1", 443) == GO_STUN_RESPONSE6)
  assert(Stun.parse_request(GO_STUN_REQUEST) == TX)
  Test.raises(function() local _ = Stun.request("short") end, "12 bytes")
end

local function test_parse_response_reads_gos()
  local r = assert(Stun.parse_response(GO_STUN_RESPONSE4))
  assert(r.tx_id == TX and r.host == "192.0.2.7" and r.port == 41641)
  r = assert(Stun.parse_response(GO_STUN_RESPONSE6))
  assert(r.host == "2001:db8::1" and r.port == 443)
  assert(Stun.is_binding(GO_STUN_RESPONSE4) and Stun.is_binding(GO_STUN_REQUEST))
end

--- A MAPPED-ADDRESS serves where no XOR-MAPPED-ADDRESS is; a request, a
--- packet that is no STUN, and attributes that run past the end fail.
local function test_parse_response_falls_back_and_refuses()
  local mapped = "\0\1\0\8\0\1\0\80\10\0\0\1"
  local only = "\1\1" .. string.pack(">I2", #mapped) .. "\x21\x12\xa4\x42" .. TX .. mapped
  local r = assert(Stun.parse_response(only))
  assert(r.host == "10.0.0.1" and r.port == 80)
  assert(Stun.parse_response(GO_STUN_REQUEST) == nil)
  assert(Stun.parse_response("\1\1hello") == nil)
  assert(not Stun.is("\x40" .. GO_STUN_RESPONSE4:sub(2)))
  local cut = "\1\1\0\12\x21\x12\xa4\x42" .. TX .. "\0\x20\0\20\0\1"
  assert(Stun.parse_response(cut) == nil)
  local bad_fp = GO_STUN_REQUEST:sub(1, -2) .. "\0"
  assert(Stun.parse_request(bad_fp) == nil)
end
