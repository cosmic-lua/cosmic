-- A stand-in for GitHub for git.cjs: holds the repository at DIR as owner/repo, and answers at 127.0.0.1:8091 what
-- the test sends on, a request in the headers and the body of a POST.
local HttpServer = require("cosmic.http.server")
local Net = require("cosmic.net")
local Stream = require("cosmic.stream")
local GithubHostFixture = require("internal.build.github_host_fixture")

local host = GithubHostFixture.host((assert(arg[1], "github.tl DIR")), "owner/repo", "github_pat_0123456789abcdefghij", false)
assert(HttpServer.serve({
  listeners = { Net.tcp("127.0.0.1", 8091) },
  handle = function(req: HttpServer.Request): HttpServer.Reply
    local body = assert(Stream.read_all(req.body))
    local token = req.headers["x-token"]
    local got = host:answer(assert(req.headers["x-method"]), assert(req.headers["x-url"]), token, body)
    print(host.asked[#host.asked], got.status, token ~= nil)
    return { status = got.status, body = got.body }
  end,
}))
