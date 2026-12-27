--- A [`GithubApi.Client`] for tests, with no network: a function of the
--- test, or a table of bodies by path, gives each response, and every
--- request is kept to read back. Test support.
local GithubApi = require("internal.ci.github_api")
local Json = require("cosmic.json")

local record GithubApiFake
  record Fake
    client: GithubApi.Client
    --- Each request, in order, as its method and its path below `new`'s
    --- `under` (`GET repos/o/r/actions/runs` where that is nil).
    calls: {string}
    --- Each request's body, "" where it has none.
    bodies: {string}
  end
  --- The response to `method` of `path` with `body`; nil for a 404.
  type Answer = function(method: string, path: string, body: string): GithubApi.Reply?
end

--- The client's address of the API.
local origin <const> = "https://api.test"

--- A response of `status`, 200 where nil, that holds `body`.
function GithubApiFake.reply(body: string, status?: integer): GithubApi.Reply
  return { status = status or 200, headers = {}, body = body }
end

--- An uploaded asset `name`, as GitHub's reply to the upload gives it.
function GithubApiFake.asset(name: string): string
  return assert(Json.encode({ id = 1, name = name, url = origin .. "/assets/1", browser_download_url = "",
    size = 1, state = "uploaded", content_type = "" }))
end

--- A fake that takes its responses from `answer`. A path is given to it,
--- and kept, below `under`, "" where nil: with `repos/o/r` it starts with
--- "/", with `repos/o/r/` it does not. A request outside `under` is kept
--- whole, and raises.
function GithubApiFake.new(answer: GithubApiFake.Answer, under?: string): GithubApiFake.Fake
  local calls: mut {string} = {}
  local bodies: mut {string} = {}
  local root = origin .. "/" .. (under or "")
  return { calls = calls, bodies = bodies, client = {
    base = origin,
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local path, body = request.url:sub(#root + 1), request.body or ""
      local inside = request.url:sub(1, #root) == root and (root:sub(-1) == "/" or path:sub(1, 1) == "/")
      calls[#calls + 1] = request.method .. " " .. (if inside then path else request.url end)
      bodies[#bodies + 1] = body
      assert(inside, "a request outside " .. root .. ": " .. request.url)
      return answer(request.method, path, body) or GithubApiFake.reply('{"message":"Not Found"}', 404), ""
    end,
    token = "",
  } }
end

--- A fake that returns a GET of a path the body `answers` holds for it,
--- and a 404 for anything else under `under`.
function GithubApiFake.of(answers: {string:string}, under?: string): GithubApiFake.Fake
  return GithubApiFake.new(function(method: string, path: string): GithubApi.Reply?
    local body = answers[path]
    if method ~= "GET" or body == nil then return nil end
    return GithubApiFake.reply(body)
  end, under)
end

return GithubApiFake
