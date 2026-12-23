--- A [`GithubApi.Client`] for tests, with no network: a function of the
--- test returns each response's body, and every request is kept to read
--- back.
--- Test support.
local GithubApi = require("ci.github_api")

local record GithubApiFake
  record Fake
    client: GithubApi.Client
    --- Each request, as its method and its path below the API's address
    --- (`GET repos/o/r/actions/runs`), in order.
    calls: {string}
  end
  --- The body of the response to `method` of `path`, a 200; nil for a 404.
  type Answer = function(method: string, path: string): string?
end

local origin <const> = "https://api.test"

local function reply(status: integer, body: string): GithubApi.Reply
  return { status = status, headers = {}, body = body }
end

--- A fake that takes its responses from `answer`.
function GithubApiFake.new(answer: GithubApiFake.Answer): GithubApiFake.Fake
  local calls: mut {string} = {}
  return { calls = calls, client = {
    base = origin,
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local path = request.url:sub(#origin + 2)
      calls[#calls + 1] = request.method .. " " .. path
      local body = answer(request.method, path)
      if body == nil then return reply(404, '{"message":"Not Found"}'), "" end
      return reply(200, body), ""
    end,
    fetch = function(_url: string, _path: string): boolean, string return false, "no download" end,
  } }
end

return GithubApiFake
