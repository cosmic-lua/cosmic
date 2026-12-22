--- The live host of ci/github.tl: what it asks of the API, over
--- [`cosmic.http`]'s `script` (no network is reached), and of `git`, as a
--- recording of git's output.
local Github = require("ci.github")
local GithubApi = require("ci.github_api")
local GithubFake = require("ci.github_fake")
local Shape = require("cosmic.shape")
local TestSupport = require("ci.test_support")

local record Commit
  sha: string
end
local record Compare
  merge_base_commit: Commit
end
local COMPARE <const> = Shape.record_of("Compare")

local record Cache
  id: integer
end
local record Caches
  actions_caches: {Cache}
end
local CACHES <const> = Shape.record_of("Caches")

--- A whole reply: a status line, `head`'s header lines, and `body`.
local reply <const> = TestSupport.reply

--- The live host over a plain-HTTP API whose calls `script` replies to in
--- order, and what each request wrote.
local function host_with(script: {{string}}): Github.Host, {string}
  local sent: mut {string} = {}
  local host = Github.live({ GH_TOKEN = "secret", GITHUB_API_URL = "http://api.test" },
    { script = script, sent = function(text: string) sent[#sent + 1] = text end })
  return host, sent
end

local function has(text: string, needle: string)
  assert(text:find(needle, 1, true), "lacks " .. needle .. ":\n" .. text)
end

--- A lookup GETs the path with the token the environment holds and
--- returns the object it got.
local function test_a_lookup_gets_the_path_and_decodes_its_answer()
  local host, sent = host_with({ { reply("200 OK", "", '{"merge_base_commit":{"sha":"abc"}}') } })
  local pages, why = host.fetch("repos/o/r/compare/main...x", false, 30)
  assert(pages ~= nil, why)
  assert(#pages == 1)
  local page = assert(COMPARE:decode_into(assert(pages[1])))
  assert(page.merge_base_commit.sha == "abc")
  assert(#sent == 1)
  has(assert(sent[1]), "GET /repos/o/r/compare/main...x HTTP/1.1\r\n")
  has(assert(sent[1]), "\r\nAuthorization: Bearer secret\r\n")
end

--- A listing returns every page, each fetched where the `Link` header of
--- the one before names it, however the header is written.
local function test_a_listing_follows_the_link_header_to_every_page()
  local host, sent = host_with({
    { reply("200 OK", 'Link: <http://api.test/repos/o/r/actions/caches?page=2>; rel="next", ' ..
        '<http://api.test/repos/o/r/actions/caches?page=3>; rel="last"\r\n', '{"actions_caches":[{"id":1}]}') },
    { reply("200 OK", 'link: <http://api.test/repos/o/r/actions/caches?page=3>; rel="prev"; x="y", ' ..
        '<http://api.test/repos/o/r/actions/caches?page=3>;rel=next\r\n', '{"actions_caches":[{"id":2}]}') },
    { reply("200 OK", 'Link: <http://api.test/repos/o/r/actions/caches?page=1>; rel="first"\r\n',
      '{"actions_caches":[{"id":3}]}') },
  })
  local pages, why = host.fetch("repos/o/r/actions/caches?per_page=1", true, 30)
  assert(pages ~= nil and #pages == 3, why)
  for i, text in ipairs(pages) do
    local caches = assert(CACHES:decode_into(text)).actions_caches
    assert(assert(caches[1]).id == i)
  end
  assert(#sent == 3)
  has(assert(sent[1]), "GET /repos/o/r/actions/caches?per_page=1 HTTP/1.1\r\n")
  has(assert(sent[2]), "GET /repos/o/r/actions/caches?page=2 HTTP/1.1\r\n")
  has(assert(sent[3]), "GET /repos/o/r/actions/caches?page=3 HTTP/1.1\r\n")
end

--- A listing whose next page is on another origin fails, and the token
--- goes nowhere but the API.
local function test_a_next_link_to_another_origin_fails_the_listing()
  local host, sent = host_with({
    { reply("200 OK", 'Link: <http://evil.test/steal>; rel="next"\r\n', "{}") },
    { reply("200 OK", "", "{}") },
  })
  local pages, why = host.fetch("repos/o/r/actions/caches", true, 30)
  assert(pages == nil and why:find("refusing to send the token to", 1, true) ~= nil and
      why:find("page 2", 1, true) ~= nil, tostring(why))
  assert(#sent == 1, "the token was sent on")
end

--- A next link that names a page already fetched fails the listing at once.
local function test_a_next_link_that_repeats_a_page_fails_the_listing()
  local loop = 'Link: <http://api.test/repos/o/r/actions/caches?page=2>; rel="next"\r\n'
  local host, sent = host_with({ { reply("200 OK", loop, "{}") }, { reply("200 OK", loop, "{}") },
    { reply("200 OK", loop, "{}") } })
  local pages, why = host.fetch("repos/o/r/actions/caches", true, 30)
  assert(pages == nil and why:find("repeats", 1, true) ~= nil, tostring(why))
  assert(#sent == 2, "the loop was followed")
end

--- A lookup fails, naming the status, the request and why, where the API
--- refuses it, sends no JSON or never responds.
local function test_a_lookup_that_fails_answers_nil()
  local host = host_with({
    { reply("404 Not Found", "", '{"message":"Not Found"}') },
    { reply("200 OK", "", "not json") },
    { reply("500 Internal Server Error", "", "") },
    { reply("200 OK", "", "not json") },
  })
  local pages, why = host.fetch("x/missing", false, 30)
  assert(pages == nil and why == "GET x/missing: HTTP 404: Not Found", why)
  pages, why = host.fetch("x/junk", false, 30)
  assert(pages == nil and why:find("GET x/junk: ", 1, true) == 1, tostring(why))
  pages, why = host.fetch("x/broken", true, 30)
  assert(pages == nil and why == "GET x/broken: HTTP 500", tostring(why))
  pages, why = host.fetch("x/junk", true, 30)
  assert(pages == nil and why:find("GET x/junk: ", 1, true) == 1, tostring(why))
  local none, trouble = host_with({}).fetch("x/unanswered", false, 1)
  assert(none == nil and trouble:find("GET x/unanswered: ", 1, true) == 1, tostring(trouble))
end

--- Without a token no lookup is made, and each fails saying so.
local function test_a_host_with_no_token_fails_every_lookup()
  local bare = Github.live({})
  local pages, why = bare.fetch("repos/o/r", false, 1)
  assert(pages == nil and why:find("GH_TOKEN or GITHUB_TOKEN", 1, true) ~= nil, tostring(why))
  pages, why = bare.fetch("repos/o/r", true, 1)
  assert(pages == nil and why:find("GH_TOKEN or GITHUB_TOKEN", 1, true) ~= nil, tostring(why))
  local deleted: boolean
  deleted, why = bare.delete("repos/o/r/actions/caches/1", 1)
  assert(deleted == false and why:find("GH_TOKEN or GITHUB_TOKEN", 1, true) ~= nil, tostring(why))
end

--- A request is cut off after the seconds the lookup gives.
local function test_a_lookup_carries_its_time_limit()
  local limits: mut {integer} = {}
  local over = Github.over({ base = "http://api.test",
    now_ns = function(): integer return 0 end,
    fetch = function(_a: string, _b: string): boolean, string return false, "" end,
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      limits[#limits + 1] = request.timeout_ns or -1
      return { status = 200, headers = {}, body = "{}" }, ""
    end })
  assert(over.fetch("a", false, 7))
  assert(over.fetch("b", true, 8))
  assert(over.delete("c", 9))
  assert(limits[1] == 7000000000 and limits[2] == 8000000000 and limits[3] == 9000000000,
    tostring(limits[1]) .. " " .. tostring(limits[2]) .. " " .. tostring(limits[3]))
end

--- A delete is a DELETE of the path, and fails where the API refuses it.
local function test_a_delete_sends_delete()
  local host, sent = host_with({ { reply("204 No Content", "") },
    { reply("403 Forbidden", "", '{"message":"Must have admin rights"}') } })
  assert(host.delete("repos/o/r/actions/caches/7", 30))
  has(assert(sent[1]), "DELETE /repos/o/r/actions/caches/7 HTTP/1.1\r\n")
  has(assert(sent[1]), "\r\nAuthorization: Bearer secret\r\n")
  local deleted, why = host.delete("repos/o/r/actions/caches/8", 30)
  assert(deleted == false and why == "DELETE repos/o/r/actions/caches/8: HTTP 403: Must have admin rights", why)
end

--- `github-reach` passes at the first answer, and fails where three
--- requests get none.
local function test_reach_fails_where_github_never_answers()
  local late = GithubFake.new(function(_path: string, nth: integer): string?
    return if nth >= 2 then '{"resources":{}}' else nil end
  end)
  assert(Github.reach(late.host) == 0 and #late.sleeps == 1, GithubFake.text(late.printed))
  local never = GithubFake.new(function(_path: string, _nth: integer): string? return nil end)
  assert(Github.reach(never.host) == 1 and #never.sleeps == 2, GithubFake.text(never.printed))
end
