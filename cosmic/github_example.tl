--- Worked examples for [`cosmic.github`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other
--- test -- see doc/design.md's `examples` table. A test has no network, so
--- each request goes to a stand-in for GitHub, [`Github.Options.request`];
--- a real call leaves `request` out.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Http = require("cosmic.http")
local Json = require("cosmic.json")

local record Example
end

--- The options of a call that GitHub answers with `status` and `body`.
local function answering(status: integer, body: string): Github.Options
  return { timeout_ns = Clock.seconds(30),
    request = function(method: string, url: string, _how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      print(method, url)
      return { status = status, headers = {}, body = body }
    end }
end

--- The repository a remote names, over HTTPS or SSH. One on a GitHub
--- Enterprise host is read where the call names the host.
function Example.repository()
  local repo = assert(Github.repository("git@github.com:octo/tool.git"))
  print(repo.owner, repo.name, repo.url) -- octo  tool  https://github.com/octo/tool.git
  assert(repo.url == "https://github.com/octo/tool.git")
  local work = assert(Github.repository("https://git.example.com/octo/tool", { "git.example.com" }))
  print(work.api) -- https://git.example.com/api/v3
  assert(work.api == "https://git.example.com/api/v3")
  local other, why = Github.repository("https://gitlab.com/octo/tool")
  print(why)
  assert(other == nil)
end

--- A pull request opened as a draft, from a branch already pushed. `token`
--- is a fine-grained token, or an App's from [`Github.installation_token`]:
--- it comes from outside the program, here the environment, and is never
--- written in it.
function Example.create_pull()
  assert(Env.set("EXAMPLE_GITHUB_TOKEN", "the-token")) -- what starts the program does this
  local token = assert(Env.get("EXAMPLE_GITHUB_TOKEN"))
  local repo = assert(Github.repository("https://github.com/octo/tool"))
  local sent = ""
  local opts: Github.Options = { timeout_ns = Clock.seconds(30),
    request = function(_method: string, _url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      local body = how.body
      if body is string then sent = body end
      return { status = 201, headers = {}, body = '{"number":12,"html_url":"https://github.com/octo/tool/pull/12"}' }
    end }
  local pull = assert(Github.create_pull(token, repo, {
    title = "Add the feature", head = "feature", base = "main", body = "What it does.", draft = true,
  }, opts))
  print(pull.number, pull.url) -- 12  https://github.com/octo/tool/pull/12
  assert(pull.number == 12)
  local asked = Json.decode_object(sent)!
  assert(asked["draft"] == true and asked["head"] == "feature" and asked["base"] == "main")
end

--- The latest release of a public repository, read with no token, and the
--- asset of it a program wants. A repository with no release fails, its
--- `code` 404.
function Example.latest_release()
  local repo = assert(Github.repository("https://github.com/octo/tool"))
  local release = assert(Github.latest_release("", repo, answering(200, [[{
    "id": 5, "tag_name": "v1.2.0", "name": "1.2.0", "draft": false, "prerelease": false,
    "target_commitish": "main", "published_at": "2026-11-28T20:00:00Z",
    "html_url": "https://github.com/octo/tool/releases/tag/v1.2.0",
    "upload_url": "https://uploads.github.com/repos/octo/tool/releases/5/assets{?name,label}",
    "assets": [{ "id": 9, "name": "tool", "size": 1024, "state": "uploaded",
      "url": "https://api.github.com/repos/octo/tool/releases/assets/9",
      "browser_download_url": "https://github.com/octo/tool/releases/download/v1.2.0/tool",
      "content_type": "application/octet-stream" }]
  }]])))
  local size = 0
  for _, asset in ipairs(release.assets) do
    if asset.name == "tool" then size = asset.size end
  end
  print(release.tag, size) -- v1.2.0  1024
  assert(release.tag == "v1.2.0" and size == 1024)
  local none, why = Github.latest_release("", repo, answering(404, '{"message":"Not Found"}'))
  assert(none == nil)
  print(why.code, why) -- 404  github: octo/tool has no latest release
  assert(why.code == 404)
end

return Example
