--- Runs a command with a Claude API of its own on the loopback, which signs each request in with the access token of
--- that moment and sends it on.
---
---     ANTHROPIC_AUTH_TOKEN_FILE=FILE bin/cosmic eval/signer.tl -- COMMAND [ARG...]
---
--- `cosmic-ci identity-run` (internal/ci/identity.tl) keeps a token in FILE that lives about 10 minutes, and an agent that solves
--- a task takes longer: it would hold the token it started with, and be refused halfway. The command gets
--- ANTHROPIC_BASE_URL, this server's address, and ANTHROPIC_API_KEY, a word made for this run that opens this server
--- alone. So neither an agent nor what it runs ever holds the real token.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Credential = require("eval.credential")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Proc = require("cosmic.proc")
local Server = require("cosmic.http.server")

local record Signer
  --- Answers one request as the API at `base` does: one that carries `word` as its x-api-key is sent on, signed with what
  --- `env` holds now ([`Credential.signed`]).
  handle: function(request: Server.Request, base: string, word: string, env: {string: string}): Server.Reply
  --- Runs `argv` with the server's address and word in place of `env`'s credentials: its exit status, as a shell says it.
  run: function(argv: {string}, env: {string: string}, base: string): (integer) | (nil, Failure)
  main: function(argv: {string}): integer
end

local API <const> = "https://api.anthropic.com"

--- The longest request: a conversation of a million tokens is about 4 MB.
local BODY_BYTES <const> = 32 * 1024 * 1024

--- The longest one reply may take.
local REPLY_NS <const> = Clock.minutes(20)

--- The headers of one connection, and those the server or the client writes itself.
local OWN <const>: {string: boolean} = { host = true, connection = true, ["content-length"] = true,
  ["transfer-encoding"] = true, ["keep-alive"] = true, ["x-api-key"] = true, authorization = true, expect = true, date = true }

--- The API's own shape of an error, which an agent shows.
local function refused(status: integer, message: string): Server.Reply
  return { status = status, headers = { ["Content-Type"] = "application/json" },
    body = '{"type":"error","error":{"type":"api_error","message":"eval/signer: ' .. message .. '"}}' }
end

local function passed_on(headers: {string: string}): mut {string: string}
  local out: mut {string: string} = {}
  for name, value in pairs(headers) do
    if OWN[name] ~= true then out[name] = value end
  end
  return out
end

function Signer.handle(request: Server.Request, base: string, word: string, env: {string: string}): Server.Reply
  if not Hash.equal(request.headers["x-api-key"] or "", word) then
    return refused(401, "not this run's key")
  end
  if request.path:match("^/v1/") == nil then return refused(404, "no such path") end
  local signs, unsigned = Credential.signed(env, env["ANTHROPIC_API_KEY"] or "")
  if signs == nil then
    local _, _ = Fs.stderr:write("eval/signer: " .. unsigned .. "\n")
    return refused(500, "no credential")
  end
  local headers = passed_on(request.headers)
  local token, key = signs["ANTHROPIC_AUTH_TOKEN"], signs["ANTHROPIC_API_KEY"]
  if token ~= nil then
    headers["authorization"] = "Bearer " .. token
    local beta = headers["anthropic-beta"]
    headers["anthropic-beta"] = (if beta ~= nil then beta .. "," else "" end) .. "oauth-2025-04-20"
  elseif key ~= nil then
    headers["x-api-key"] = key
  end
  local has_body = request.length == nil or request.length ~= 0
  -- A model may think for minutes and send nothing.
  local answer, why = Http.open(base .. request.target, { method = request.method, headers = headers, follow = false,
    body = if has_body then request.body else nil end, body_length = if has_body then request.length else nil end,
    timeout_ns = REPLY_NS, low_speed_bytes = 0 })
  if answer == nil then
    local _, _ = Fs.stderr:write("eval/signer: " .. tostring(why) .. "\n")
    return refused(502, "the API could not be reached")
  end
  return { status = answer.status, headers = passed_on(answer.headers), body = answer }
end

function Signer.run(argv: {string}, env: {string: string}, base: string): (integer) | (nil, Failure)
  local program, missing = Proc.find(argv[1] or "")
  if program == nil then return nil, missing end
  local word, no_word = Oauth.random(32)
  if word == nil then return nil, no_word end
  local given: mut {string: string} = {}
  for name, value in pairs(env) do
    if name:match("^ANTHROPIC_") == nil then given[name] = value end
  end
  given["ANTHROPIC_API_KEY"] = word
  local status: integer? = nil
  local trouble: Failure? = nil
  local served, unserved = Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    limits = { body_bytes = BODY_BYTES },
    timeout_ns = REPLY_NS,
    handle = function(request: Server.Request): Server.Reply
      return Signer.handle(request, base, word, env)
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      given["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:" .. tostring(assert(assert(addresses[1]).port))
      local ran, why = Child.run({ program, table.unpack(argv, 2) }, { env = given, timeout_ns = Child.FOREVER })
      if ran == nil then trouble = why else status = Child.shell_status(ran) end
      server:stop()
    end,
  }
  local ended = status
  if ended ~= nil then return ended end
  return nil, trouble or unserved or Failure.new("the server ended before the command, served " .. tostring(served))
end

function Signer.main(argv: {string}): integer
  local command = if argv[1] == "--" then { table.unpack(argv, 2) } else argv end
  if #command == 0 then
    local _, _ = Fs.stderr:write("usage: bin/cosmic eval/signer.tl -- COMMAND [ARG...]\n")
    return 2
  end
  local status, why = Signer.run(command, Env.all(), API)
  if status == nil then
    local _, _ = Fs.stderr:write("eval/signer: " .. tostring(why) .. "\n")
    return 1
  end
  return status
end

return Signer
