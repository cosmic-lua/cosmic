--- What the tests of cosmic.github and cosmic.agent.github share: a fake transport for GitHub's API, which answers
--- each request as GitHub does and records what was sent. No network. Test support.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Http = require("cosmic.http")
local Json = require("cosmic.json")

local record github_fixture
  --- A request GitHub's API was sent.
  record Sent
    --- Its method.
    method: string
    --- Its URL.
    url: string
    --- Its headers.
    headers: {string:string}
    --- Its JSON body, `{}` for none.
    body: {string: Json.Value}
    --- The most bytes of the reply it reads.
    max_bytes?: integer
    --- Whether it takes a classical key exchange.
    classical?: boolean
  end

  --- What the fake answers a request with.
  record Reply
    --- Its status.
    status: integer
    --- Its JSON body.
    body: string
  end
end

--- Options whose `request` answers each request with the next of `replies` and appends what it was sent to `sent`.
function github_fixture.fake(replies: {github_fixture.Reply}, sent: mut {github_fixture.Sent}): Github.Options
  local function request(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local reply = replies[#sent + 1]
    local body: {string: Json.Value} = {}
    local given = how.body
    if given is string then body = assert(Json.decode_object(given)) end
    sent[#sent + 1] = { method = method, url = url, headers = how.headers or {}, body = body, max_bytes = how.max_bytes,
      classical = how.classical }
    if reply == nil then return nil, Failure.new("no reply for " .. url) end
    return { status = reply.status, body = reply.body, headers = {} }
  end
  return { timeout_ns = Clock.seconds(30), request = request }
end

return github_fixture
