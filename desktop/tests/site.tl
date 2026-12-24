--- A plain private site on the tailnet, named NAME, that knows no login: it shows what it was sent.
--- NAME=evil serves a page that attacks the other sites.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Store = require("cosmic.tailnet.store")
local Stream = require("cosmic.stream")
local Tailnet = require("cosmic.tailnet")

local NAME <const> = assert(Env.get("NAME"))
local node = Tailnet.new{ hostname = NAME, state = Store.memory(), ephemeral = true,
  auth_key = assert(Env.get("AUTH")), control_url = Env.get("CONTROL") or "http://127.0.0.1:8080", derp_http = true }

assert(Server.serve{
  listening = { assert(node:listen(80)) },
  on_ready = function() Poll.spawn(function()
    assert(node:up())
    print("up")
  end) end,
  on_stop = function() node:close() end,
  handle = function(req: Server.Request): Server.Reply
    print(("%s %s cookie=[%s] user=[%s] from=[%s]"):format(req.method, req.target, req.headers["cookie"] or "", req.headers["x-door-user"] or "", req.headers["sec-fetch-site"] or ""))
    if req.path == "/sent" then
      return { status = 200, headers = { ["Content-Type"] = "application/json" }, body = assert(Json.encode_any(req.headers)) }
    elseif req.path == "/echo" then
      return { status = 200, headers = { ["Content-Type"] = "application/octet-stream" }, body = assert(Stream.read_all(req.body)) }
    elseif req.path == "/big" then
      return { status = 200, headers = { ["Content-Type"] = "application/octet-stream" }, body = ("0123456789abcdef"):rep(20 * 65536) }
    elseif req.path == "/cookies" then
      return { status = 200, headers = { ["Set-Cookie"] = { "mine=1; Path=/", "wide=1; Domain=home.test", "__Host-door=x; Path=/; Secure", "also=2; Path=/; Expires=Fri, 01 Jan 2027 00:00:00 GMT" },
        ["Clear-Site-Data"] = '"cookies"' }, body = "set" }
    end
    local page = if NAME == "evil" then assert(Fs.read("evil.html")) else ("<!doctype html><title>%s</title><h1>private %s</h1><img src=/pic.svg>"):format(NAME, NAME) end
    if req.path == "/pic.svg" then return { status = 200, headers = { ["Content-Type"] = "image/svg+xml" }, body = '<svg xmlns="http://www.w3.org/2000/svg" width="9" height="9"><rect width="9" height="9"/></svg>' } end
    return { status = 200, headers = { ["Content-Type"] = "text/html; charset=utf-8" }, body = page }
  end,
})
