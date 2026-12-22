local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Identity = require("ci.identity")
local Poll = require("cosmic.poll")

--- What a fake host saw, and what its calls return.
local record Seen
  gets: mut {string}
  started: mut {{string}}
  mut env: {string:string}
  mut closed: integer
  mut waited: integer
  said: mut {string}
  warned: mut {string}
  --- The tokens `get` returns, one a call, in turn; "" makes it refuse.
  tokens: mut {string}
  --- How many waits time out before the command exits, and how long each lasts.
  timeouts: integer
  slice: integer
  --- The wait after which a signal is caught, 0 for none.
  signal_after: integer
  mut clock: integer
  --- The token's file as each wait found it.
  held: mut {string}
end

local function seen_with(tokens: {string}, timeouts: integer, signal_after: integer): Seen
  return { gets = {}, started = {}, env = {}, closed = 0, waited = 0, said = {}, warned = {},
    tokens = { table.unpack(tokens) }, timeouts = timeouts, slice = 60 * 1000000000, signal_after = signal_after,
    clock = 0, held = {} }
end

local function fake(seen: Seen, temp: string): Identity.Host
  return {
    trade = function(env: {string:string}, jwt: string): string?, string
      assert(env["ANTHROPIC_FEDERATION_RULE_ID"] == "rule")
      return "for-" .. jwt, ""
    end,
    fresh = function(): string?, string
      assert(Fs.mkdirs(temp .. "/token"))
      return temp .. "/token", ""
    end,
    discard = function(dir: string) assert(Fs.remove_tree(dir)) end,
    get = function(url: string, headers: {string:string}): Http.Body?, string
      local got = url .. " " .. tostring(headers["Authorization"])
      seen.gets[#seen.gets + 1] = got
      local token = table.remove(seen.tokens, 1)
      if token == nil or token == "" then return nil, "refused" end
      return { status = 200, body = '{"value":"' .. token .. '"}', headers = {} }, ""
    end,
    start = function(argv: {string}, env: {string:string}): Identity.Started?, string
      seen.started[#seen.started + 1] = argv
      seen.env = env
      return {
        wait = function(_ns: integer): integer?, string
          seen.waited = seen.waited + 1
          seen.clock = seen.clock + seen.slice
          local token = Fs.read(env["ANTHROPIC_AUTH_TOKEN_FILE"] or "") or ""
          seen.held[#seen.held + 1] = token
          if seen.waited <= seen.timeouts then return nil, Poll.TIMEOUT end
          return 3, ""
        end,
        close = function() seen.closed = seen.closed + 1 end,
      }, ""
    end,
    now = function(): integer return seen.clock end,
    sleep = function(ns: integer) seen.clock = seen.clock + ns end,
    cancelled = function(): integer
      return if seen.signal_after > 0 and seen.waited >= seen.signal_after then 15 else 0 end
    end,
    say = function(line: string) seen.said[#seen.said + 1] = line end,
    warn = function(line: string) seen.warned[#seen.warned + 1] = line end,
  }
end

local ENV <const>: {string:string} = { ACTIONS_ID_TOKEN_REQUEST_URL = "https://mint/?v=1", ACTIONS_ID_TOKEN_REQUEST_TOKEN = "b",
  PATH = "/bin", ANTHROPIC_FEDERATION_RULE_ID = "rule" }

--- The command gets the token's file and the rest of the environment, less what mints tokens; its status is passed on,
--- each access token is of a GitHub token of its own, masked, in place before the last expires, and none is left.
local function test_a_command_runs_with_a_fresh_token(temp: string)
  local seen = seen_with({ "one", "two" }, 5, 0)
  assert(Identity.run({ "tool", "word" }, ENV, fake(seen, temp)) == 3)
  assert(table.concat(assert(seen.started[1]), " ") == "tool word" and seen.closed == 1)
  assert(seen.gets[1] == "https://mint/?v=1&audience=https://api.anthropic.com bearer b", seen.gets[1])
  assert(seen.env["ACTIONS_ID_TOKEN_REQUEST_URL"] == nil and seen.env["ACTIONS_ID_TOKEN_REQUEST_TOKEN"] == nil)
  assert(seen.env["ANTHROPIC_FEDERATION_RULE_ID"] == "rule" and seen.env["PATH"] == "/bin")
  assert(table.concat(seen.held, " ") == "for-one for-one for-one for-two for-two for-two", table.concat(seen.held, " "))
  assert(table.concat(seen.said, " ") == "\n::add-mask::for-one \n::add-mask::for-two")
  assert(Fs.stat(temp .. "/token") == nil, "the token is left")
end

--- A sign-in is tried 3 times; where all fail, nothing starts. A refresh that fails is told and made again.
local function test_a_sign_in_that_fails_is_tried_again(temp: string)
  local seen = seen_with({ "", "", "one" }, 0, 0)
  assert(Identity.run({ "tool" }, ENV, fake(seen, temp)) == 3 and #seen.gets == 3)
  local never = seen_with({}, 0, 0)
  assert(Identity.run({ "tool" }, ENV, fake(never, temp)) == 1)
  assert(#never.gets == 3 and #never.started == 0)
  assert(assert(never.warned[1]):find("could not sign in: refused", 1, true) ~= nil)
  local later = seen_with({ "one", "", "", "", "two" }, 5, 0)
  assert(Identity.run({ "tool" }, ENV, fake(later, temp)) == 3)
  assert(later.held[6] == "for-two" and #later.warned == 1, table.concat(later.held, " "))
end

--- A job with no `id-token: write` is told so, and a cancelled one ends its command.
local function test_what_ends_it(temp: string)
  local seen = seen_with({ "one" }, 0, 0)
  assert(Identity.run({ "tool" }, { PATH = "/bin" }, fake(seen, temp)) == 1)
  assert(assert(seen.warned[1]):find("id-token: write", 1, true) ~= nil and #seen.started == 0)
  local cancelled = seen_with({ "one" }, 9, 2)
  assert(Identity.run({ "tool" }, ENV, fake(cancelled, temp)) == 143)
  assert(cancelled.waited == 2 and cancelled.closed == 1)
end
