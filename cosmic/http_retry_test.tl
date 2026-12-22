--- Coverage for [`Http.Options.retry`] without the network: each case
--- reads canned replies through the scripted transport, where each attempt
--- reads on from the entry after its predecessor's last connection, so the
--- reply that comes back says how many requests were sent (each carries
--- an `X-N` header of its own number).
--- A caught signal ending a retry's wait is cosmic/http_retry_tool_test.tl's.

local Clock = require("cosmic.clock")
local interrupt_fixture = require("internal.build.interrupt_fixture")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Both = require("internal.build.http_both_fixture")
local Test = require("cosmic.test")
local Testing = require("cosmic.clock.testing")
local sys = require("cosmic.sys")
local Time = require("cosmic.time")

Test.policy{ loopback = { "127.0.0.1" } }

local url = "http://cosmic.test/"

--- A whole reply numbered `n`: a status line, `head`'s header lines, and
--- `body`, closing the connection after it.
local function reply(n: integer, status: string, head: string, body?: string): string
  body = body or ""
  return "HTTP/1.1 " .. status .. "\r\nX-N: " .. tostring(n) .. "\r\n" .. head ..
    "Content-Length: " .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body
end

local function test_a_429_with_retry_after_zero_is_sent_again()
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60), retry = { attempts = 2 }, script = {
    reply(1, "429 Too Many Requests", "Retry-After: 0\r\n", "slow down"),
    reply(2, "200 OK", "", "fine"),
  } }))
  assert(got.status == 200, tostring(got.status))
  assert(got.body == "fine", got.body)
  assert(got.headers["x-n"] == "2", tostring(got.headers["x-n"]))
end

local function test_without_retry_a_429_is_returned()
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60), script = {
    reply(1, "429 Too Many Requests", "Retry-After: 0\r\n"), reply(2, "200 OK", ""),
  } }))
  assert(got.status == 429 and got.headers["x-n"] == "1", tostring(got.status))
end

local function test_a_503_every_time_returns_the_last_after_the_attempts()
  local script = {
    reply(1, "503 Service Unavailable", ""),
    reply(2, "503 Service Unavailable", ""),
    reply(3, "503 Service Unavailable", ""),
    reply(4, "200 OK", ""),
  }
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60), retry = { attempts = 3, backoff_ns = 0 }, script = script }))
  assert(got.status == 503, tostring(got.status))
  assert(got.headers["x-n"] == "3", "the request was sent " .. tostring(got.headers["x-n"]) .. " times")
end

local function test_a_500_is_retried_only_when_statuses_names_it()
  local script = { reply(1, "500 Internal Server Error", ""), reply(2, "200 OK", "") }
  local plain = assert(Both.get(url, { timeout_ns = Clock.seconds(60), retry = { attempts = 2, backoff_ns = 0 }, script = script }))
  assert(plain.status == 500 and plain.headers["x-n"] == "1", tostring(plain.status))
  local named = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
    retry = { attempts = 2, backoff_ns = 0, statuses = { 500 } }, script = script,
  }))
  assert(named.status == 200 and named.headers["x-n"] == "2", tostring(named.status))
end

local function test_a_post_body_is_sent_again()
  local response = assert(Both.open(url, { timeout_ns = Clock.seconds(60),
    method = "POST", body = "payload",
    retry = { attempts = 2, backoff_ns = 0 },
    script = { reply(1, "503 Service Unavailable", ""), reply(2, "200 OK", "") },
  }))
  assert(response.status == 200 and response.headers["x-n"] == "2", tostring(response.status))
  local sent = response:sent()
  local _, _ = response:close()
  assert(sent:find("POST / HTTP/1.1\r\n", 1, true) == 1, sent)
  assert(sent:find("payload", 1, true) ~= nil, "the retry sent no body: " .. sent)
end

local function test_a_retry_after_beyond_max_wait_returns_the_response_at_once()
  local began = Clock.monotonic_ns()
  -- The first 429 is within the limit and retried, the second beyond it
  -- and returned, so a request that never retries fails here too.
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
    retry = { attempts = 4, backoff_ns = 0, max_wait_ns = Clock.seconds(5) },
    script = {
      reply(1, "429 Too Many Requests", "Retry-After: 0\r\n"),
      reply(2, "429 Too Many Requests", "Retry-After: 3600\r\n"),
      reply(3, "200 OK", ""),
    },
  }))
  assert(Clock.monotonic_ns() - began < Clock.seconds(2), "the request waited")
  assert(got.status == 429 and got.headers["x-n"] == "2", tostring(got.headers["x-n"]))
end

local function test_one_attempt_sends_the_request_once()
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
    retry = { attempts = 1, backoff_ns = 0 },
    script = { reply(1, "503 Service Unavailable", ""), reply(2, "200 OK", "") },
  }))
  assert(got.status == 503 and got.headers["x-n"] == "1", tostring(got.status))
end

local function test_a_backoff_above_max_wait_is_capped()
  local time <close> = Testing.hold()
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
    retry = { attempts = 2, backoff_ns = Clock.seconds(30), max_wait_ns = Clock.seconds(20) },
    script = { reply(1, "503 Service Unavailable", ""), reply(2, "200 OK", "") },
  }))
  -- Each of the two clients waits it out.
  assert(time:passed() == Clock.seconds(2 * 20), tostring(time:passed()))
  assert(got.status == 200, tostring(got.status))
end

--- A `Retry-After` of many digits that are zeros is the small number it
--- spells, not a wait too long to be taken; so is one padded with the
--- whitespace HTTP allows.
local function test_a_retry_after_with_leading_zeros_or_padding_is_read()
  for _, value in ipairs({ "0000000000000", " \t0 \t", "000" }) do
    local began = Clock.monotonic_ns()
    local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
      retry = { attempts = 2, backoff_ns = 0, max_wait_ns = Clock.seconds(6) },
      script = {
        reply(1, "429 Too Many Requests", "Retry-After: " .. value .. "\r\n"),
        reply(2, "200 OK", ""),
      },
    }))
    assert(got.status == 200, "Retry-After " .. value .. " returned " .. tostring(got.status))
    assert(Clock.monotonic_ns() - began < Clock.seconds(2), "the request waited")
  end
end

local function test_a_retry_after_date_in_the_past_is_no_wait()
  local began = Clock.monotonic_ns()
  local past = Time.format_http(Clock.now_ns() - Clock.seconds(3600))
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
    -- A backoff that would show if the date were not read.
    retry = { attempts = 2, backoff_ns = Clock.seconds(30) },
    script = {
      reply(1, "429 Too Many Requests", "Retry-After: " .. past .. "\r\n"),
      reply(2, "200 OK", ""),
    },
  }))
  assert(Clock.monotonic_ns() - began < Clock.seconds(5), "the request waited")
  assert(got.status == 200, tostring(got.status))
end

local function test_a_retry_after_date_ahead_is_waited_out()
  local time <close> = Testing.hold({ wall_ns = Clock.seconds(1000000000) })
  local ahead = Time.format_http(Clock.now_ns() + Clock.seconds(90))
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
    retry = { attempts = 2, backoff_ns = 0, max_wait_ns = Clock.minutes(5) },
    script = {
      reply(1, "429 Too Many Requests", "Retry-After: " .. ahead .. "\r\n"),
      reply(2, "200 OK", ""),
    },
  }))
  -- The first client waits it out, and the second finds the date passed.
  assert(time:passed() == Clock.seconds(90), tostring(time:passed()))
  assert(got.status == 200, tostring(got.status))
end

local function test_without_retry_after_the_backoff_is_waited()
  local time <close> = Testing.hold()
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60),
    retry = { attempts = 2, backoff_ns = Clock.seconds(3) },
    script = { reply(1, "503 Service Unavailable", ""), reply(2, "200 OK", "") },
  }))
  -- Each of the two clients waits it out.
  assert(time:passed() == Clock.seconds(2 * 3), tostring(time:passed()))
  assert(got.status == 200, tostring(got.status))
end

local function test_a_download_retries_a_429_then_writes_the_body(tmp: string)
  local path = tmp .. "/got"
  local ok, why = Http.download(url, path, { timeout_ns = Clock.seconds(60), retry = { attempts = 2 }, script = {
    reply(1, "429 Too Many Requests", "Retry-After: 0\r\n", "no"),
    reply(2, "200 OK", "", "the file"),
  } })
  assert(ok, why)
  assert(assert(Fs.read(path)) == "the file")
  local again, again_why = Http.download(url, tmp .. "/again", { timeout_ns = Clock.seconds(60), retry = { attempts = 2 },
    script = {
      reply(1, "503 Service Unavailable", "Retry-After: 0\r\n", "no"),
      reply(2, "200 OK", "", "again"),
    } })
  assert(again, again_why)
  assert(assert(Fs.read(tmp .. "/again")) == "again")
end

local function test_a_request_retries_with_its_method()
  local got = assert(Both.request("PUT", url, { timeout_ns = Clock.seconds(60),
    body = "x", retry = { attempts = 2, backoff_ns = 0 },
    script = { reply(1, "503 Service Unavailable", ""), reply(2, "200 OK", "", "done") },
  }))
  assert(got.status == 200 and got.body == "done", tostring(got.status))
end

--- A download under a guard that has caught a signal is not parked by a
--- retry's wait: it fails "interrupted" before the wait, sending no
--- second request (the 200 would write a file).
local function test_an_interrupted_download_does_not_wait_or_retry(tmp: string)
  local began = Clock.monotonic_ns()
  local got = interrupt_fixture.before(function(): Failure?
    local _, failed = Http.download(url, tmp .. "/got", { timeout_ns = Clock.seconds(60),
      retry = { attempts = 2 },
      script = {
        reply(1, "429 Too Many Requests", "Retry-After: 30\r\n"),
        reply(2, "200 OK", "", "body"),
      },
    })
    return failed
  end)
  assert(Clock.monotonic_ns() - began < Clock.seconds(5), "the download waited")
  assert(got.why ~= nil and got.why!.kind == "cancelled" and got.why!.message == "interrupted", got.why)
  assert(got.caught == sys.SIGINT, tostring(got.caught))
  assert(not assert(Fs.status(tmp .. "/got")).exists, "the 200 was read")
end

--- A signal caught during the wait ends it between slices.
local function test_a_download_interrupted_during_the_wait_stops_waiting(tmp: string)
  local began = Clock.monotonic_ns()
  local got = interrupt_fixture.after(Clock.ms(300), function(): Failure?
    local _, failed = Http.download(url, tmp .. "/got", { timeout_ns = Clock.seconds(60),
      retry = { attempts = 2 },
      script = {
        reply(1, "429 Too Many Requests", "Retry-After: 30\r\n"),
        reply(2, "200 OK", "", "body"),
      },
    })
    return failed
  end)
  local took = Clock.monotonic_ns() - began
  assert(got.why ~= nil and tostring(got.why) == "interrupted", tostring(got.why))
  assert(got.caught == sys.SIGINT, tostring(got.caught))
  assert(took >= Clock.ms(300) and took < Clock.seconds(5), tostring(took))
  assert(not assert(Fs.status(tmp .. "/got")).exists, "the 200 was read")
end

local function test_an_attempt_that_followed_a_redirect_leaves_the_next_the_entries_after_it()
  -- The first attempt uses entries 1 and 2 (the redirect and the 429),
  -- so the second must read entry 3, not entry 2 again.
  local got = assert(Both.get(url, { timeout_ns = Clock.seconds(60), retry = { attempts = 2, backoff_ns = 0 }, script = {
    reply(1, "302 Found", "Location: http://cosmic.test/elsewhere\r\n"),
    reply(2, "429 Too Many Requests", "Retry-After: 0\r\n"),
    reply(3, "200 OK", "", "fine"),
    reply(4, "200 OK", "", "too far"),
  } }))
  assert(got.status == 200, tostring(got.status))
  assert(got.body == "fine", got.body)
  assert(got.headers["x-n"] == "3", tostring(got.headers["x-n"]))
end

local function test_a_failed_open_is_not_retried()
  local response, why = Both.open(url, { timeout_ns = Clock.seconds(60),
    retry = { attempts = 3, backoff_ns = 0 },
    script = {},
  })
  assert(response == nil and tostring(why) ~= "", tostring(why))
end

--- A policy of the wrong shape raises naming the option, with a first
--- reply of 200 that would never ask for a retry, from each entry point.
local function test_a_policy_of_the_wrong_shape_raises_naming_the_option(tmp: string)
  local record Case
    option: string
    policy: Http.Retry
  end
  local cases: {Case} = {
    { option = "attempts", policy = { attempts = 0 } },
    { option = "attempts", policy = { attempts = -3 } },
    { option = "statuses", policy = { attempts = 2, statuses = {} } },
    { option = "statuses", policy = { attempts = 2, statuses = { 99 } } },
    { option = "statuses", policy = { attempts = 2, statuses = { 600 } } },
    { option = "statuses", policy = { attempts = 2, statuses = { 429, 0 } } },
    { option = "backoff_ns", policy = { attempts = 2, backoff_ns = -1 } },
    { option = "max_wait_ns", policy = { attempts = 2, max_wait_ns = -1 } },
  }
  for _, case in ipairs(cases) do
    local option, policy = "opts.retry." .. case.option, case.policy
    local entries: {string:function()} = {
      open = function()
        local _, _ = Http.open(url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      get = function()
        local _, _ = Http.get(url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      request = function()
        local _, _ = Http.request("PUT", url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      download = function()
        local _, _ = Http.download(url, tmp .. "/never", { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
    }
    for name, entry in pairs(entries) do
      local err = Test.raises(entry)
      assert(err:find("http: " .. option .. " must be", 1, true) ~= nil, name .. ": " .. err)
      -- Blamed on this file, the caller, not on a line of cosmic.http.
      assert(err:find("http_retry_test:", 1, true) ~= nil, name .. ": " .. err)
    end
  end
  assert(not assert(Fs.status(tmp .. "/never")).exists)
end

--- The message of the raise that calling `entry` with `literal`, Lua source,
--- ends in. `load` reads the source as plain Lua, which the checker does not
--- type, so `entry` is handed a value of a Lua type its parameter does not
--- declare, with no cast. `entry` is a function of this file, so the raise
--- is blamed on it, the caller.
local function raised_with(literal: string, entry: any): string
  -- A checked run (`cosmic test --check-types`) checks a typed parameter on entry, so the
  -- mistyped value is refused there before the option's own check can see it.
  if Test.mode().types_checked then
    Test.skip("a checked run refuses the mistyped value at the typed parameter it is handed to, first")
  end
  local chunk = assert(load("local entry = ...\nlocal ok, err = pcall(entry, " .. literal ..
      ")\nif ok then return \"no raise\" end\nreturn tostring(err)", "=mistyped"))
  local said = chunk(entry)
  assert(said is string, "the chunk answered no string")
  return said
end

--- A policy of the wrong Lua type (attempts "3", a fractional span, statuses
--- 429) raises naming the option, from each entry point, with a first reply
--- of 200 that would never ask for a retry.
local function test_a_policy_of_the_wrong_lua_type_raises_naming_the_option(tmp: string)
  local record Case
    option: string
    literal: string
  end
  local cases: {Case} = {
    { option = "attempts", literal = '{ attempts = "3" }' },
    { option = "attempts", literal = "{ attempts = 2.5 }" },
    { option = "attempts", literal = "{}" },
    { option = "statuses", literal = "{ attempts = 2, statuses = 429 }" },
    { option = "statuses", literal = '{ attempts = 2, statuses = { "429" } }' },
    { option = "statuses", literal = "{ attempts = 2, statuses = { 429.5 } }" },
    { option = "backoff_ns", literal = "{ attempts = 2, backoff_ns = 1.5 }" },
    { option = "backoff_ns", literal = '{ attempts = 2, backoff_ns = "1" }' },
    { option = "max_wait_ns", literal = "{ attempts = 2, max_wait_ns = 1.5 }" },
    { option = "max_wait_ns", literal = '{ attempts = 2, max_wait_ns = "1" }' },
  }
  for _, case in ipairs(cases) do
    local option = "opts.retry." .. case.option
    local entries: {string:function(Http.Retry)} = {
      open = function(policy: Http.Retry)
        local _, _ = Http.open(url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      get = function(policy: Http.Retry)
        local _, _ = Http.get(url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      request = function(policy: Http.Retry)
        local _, _ = Http.request("PUT", url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      download = function(policy: Http.Retry)
        local _, _ = Http.download(url, tmp .. "/never", { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
    }
    for name, entry in pairs(entries) do
      local err = raised_with(case.literal, entry)
      assert(err:find("http: " .. option .. " must be", 1, true) ~= nil, name .. " " .. case.literal .. ": " .. err)
      assert(err:find("http_retry_test:", 1, true) ~= nil, name .. " " .. case.literal .. ": " .. err)
    end
  end
  assert(not assert(Fs.status(tmp .. "/never")).exists)
end

--- A `retry` that is no table (a string, a number) raises naming the option,
--- from each entry point.
local function test_a_retry_that_is_no_table_raises_naming_the_option(tmp: string)
  for _, literal in ipairs({ '"x"', "3", "true" }) do
    local entries: {string:function(Http.Retry)} = {
      open = function(policy: Http.Retry)
        local _, _ = Http.open(url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      get = function(policy: Http.Retry)
        local _, _ = Http.get(url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      request = function(policy: Http.Retry)
        local _, _ = Http.request("PUT", url, { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
      download = function(policy: Http.Retry)
        local _, _ = Http.download(url, tmp .. "/never", { timeout_ns = Clock.seconds(60), retry = policy, script = { reply(1, "200 OK", "") } })
      end,
    }
    for name, entry in pairs(entries) do
      local err = raised_with(literal, entry)
      assert(err:find("http: opts.retry must be a table", 1, true) ~= nil, name .. " " .. literal .. ": " .. err)
      assert(err:find("http_retry_test:", 1, true) ~= nil, name .. " " .. literal .. ": " .. err)
    end
  end
  assert(not assert(Fs.status(tmp .. "/never")).exists)
end
