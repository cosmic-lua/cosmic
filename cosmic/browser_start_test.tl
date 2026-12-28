local Browser = require("cosmic.browser")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{
  grants = { { path = "/bin/sh", letters = "r" } },
}

local function test_a_program_that_is_no_browser_says_so()
  local message = ""
  Poll.run(function()
    local browser, why = Browser.start({ program = "/bin/sh" })
    assert(browser == nil)
    message = why.message
  end)
  assert(message:find("browser: Chromium ended", 1, true) ~= nil, message)
  assert(message:find("remote-debugging-pipe", 1, true) ~= nil or message:find("option", 1, true) ~= nil, message)
end

local function test_no_browser_on_the_path_is_enoent()
  local errno = 0
  Poll.run(function()
    local browser, why = Browser.start({ program = "no-such-browser" })
    assert(browser == nil)
    errno = why.errno
  end)
  assert(errno == sys.ENOENT)
end
