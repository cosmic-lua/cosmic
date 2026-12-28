--- A network-free [`GithubApi.Client`] for tests. Responses come from a test-supplied function or a table of bodies
--- keyed by path, and every request is recorded for inspection. Test support.
local GithubApi = require("internal.ci.github_api")
local Json = require("cosmic.json")

local record GithubApiFake
  record Fake
    client: GithubApi.Client
    --- Each request, in order, formatted as method and path under `new`'s `under` prefix (such as
    --- `GET repos/o/r/actions/runs` when `under` is nil).
    calls: {string}
    --- Each request's body, or "" if the request has no body.
    bodies: {string}
  end
  --- Returns the response for `method` on `path` with `body`, or nil to respond with 404.
  type Answer = function(method: string, path: string, body: string): GithubApi.Reply?
end

--- The client's address of the API.
local origin <const> = "https://api.test"

--- Returns a response with `body` and `status` (defaults to 200).
function GithubApiFake.reply(body: string, status?: integer): GithubApi.Reply
  return { status = status or 200, headers = {}, body = body }
end

--- Returns a JSON body representing an uploaded asset `name`, matching GitHub's upload response.
function GithubApiFake.asset(name: string): string
  return assert(Json.encode({ id = 1, name = name, url = origin .. "/assets/1", browser_download_url = "",
    size = 1, state = "uploaded", content_type = "" }))
end

--- Returns a fake client whose responses come from `answer`. Paths passed to `answer` and recorded in `calls` are
--- stripped of the `under` prefix (defaults to ""): with `repos/o/r` the path starts with "/", and with `repos/o/r/`
--- it does not. A request outside `under` is recorded with its full URL and raises an error.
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

--- Returns a fake client that responds to GET requests with the body in `answers` for that path, and responds with
--- 404 for any other request under `under`.
function GithubApiFake.of(answers: {string:string}, under?: string): GithubApiFake.Fake
  return GithubApiFake.new(function(method: string, path: string): GithubApi.Reply?
    local body = answers[path]
    if method ~= "GET" or body == nil then return nil end
    return GithubApiFake.reply(body)
  end, under)
end

return GithubApiFake
