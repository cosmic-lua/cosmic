--- Fake transport for GitHub's API shared by the tests of cosmic.github and cosmic.agent.github. Replies to each
--- request as GitHub does and records what was sent. No network. Test support.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Url = require("cosmic.url")

local record github_fixture
  --- A request sent to GitHub's API.
  record Sent
    --- Its method.
    method: string
    --- Its URL.
    url: string
    --- Its headers.
    headers: {string:string}
    --- The JSON object or the form that it sends, or `{}` if none.
    body: {string: Json.Value}
    --- The maximum number of bytes read from the reply.
    max_bytes?: integer
    --- Whether it takes a classical key exchange.
    classical?: boolean
  end

  --- A reply returned by the fake transport.
  record Reply
    --- Its status.
    status: integer
    --- Its JSON body.
    body: string
    --- Its headers, none if nil.
    headers?: {string: string}
  end
end

--- Returns options whose `request` replies to each request with the next entry in `replies` and appends the request
--- to `sent`.
function github_fixture.fake(replies: {github_fixture.Reply}, sent: mut {github_fixture.Sent}): Github.Options
  local function request(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local reply = replies[#sent + 1]
    local body: {string: Json.Value} = {}
    local given = how.body
    if given is string then
      if (how.headers or {})["Content-Type"] == "application/x-www-form-urlencoded" then
        local form: mut {string: Json.Value} = {}
        for _, pair in ipairs(assert(Url.decode_query(given)).pairs) do
          form[pair.name] = pair.value
        end
        body = form
      else
        body = assert(Json.decode_object(given))
      end
    end
    sent[#sent + 1] = { method = method, url = url, headers = how.headers or {}, body = body, max_bytes = how.max_bytes,
      classical = how.classical }
    if reply == nil then return nil, Failure.new("no reply for " .. url) end
    return { status = reply.status, body = reply.body, headers = reply.headers or {} }
  end
  return { timeout_ns = Clock.seconds(30), request = request }
end

return github_fixture
