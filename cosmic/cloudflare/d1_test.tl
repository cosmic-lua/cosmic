--- [`cosmic.cloudflare.d1`] and [`cosmic.cloudflare.kv`] against a stand-in for Cloudflare's API. core/wasm/worker_check.mjs runs
--- both in Cloudflare's own runtime.

local D1 = require("cosmic.cloudflare.d1")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Kv = require("cosmic.cloudflare.kv")
local Sqlite = require("cosmic.sqlite")

local API <const> = "https://api.cloudflare.com/client/v4/accounts/a/d1/database/b"

--- What was asked, and what answers each in turn.
local record Asked
  method: string
  url: string
  opts: Http.RequestOptions
end

--- A sender that gives `answers` in turn, and what it was asked.
local function sender(answers: {Http.Reply}): (D1.Options, mut {Asked})
  local asked: mut {Asked} = {}
  return { url = API, token = "t", request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    asked[#asked + 1] = { method = method, url = url, opts = opts }
    local answer = answers[#asked]
    if answer == nil then return nil, Failure.new("no answer") end
    return answer
  end }, asked
end

local function said(status: integer, body: string): Http.Reply
  return { status = status, headers = {}, body = body }
end

local function test_a_token_goes_to_its_own_host_alone()
  local env: {string:string} = { DB = API .. "/", BAD = "https://evil.example/d1", PLAIN = "http://api.cloudflare.com/x",
    AT = "https://t@api.cloudflare.com/x", PORT = "https://api.cloudflare.com:8443/x", IN = "https://stores.internal/d1/IN",
    CLOUDFLARE_API_TOKEN = "api", CLOUDFLARE_STORES_KEY = "key" }
  local db = assert(D1.named("DB", env))
  assert(db.at.token == "api" and db.at.url == API)
  assert(assert(D1.named("IN", env)).at.token == "key")
  for _, name in ipairs({ "BAD", "PLAIN", "AT", "PORT", "NONE" }) do
    local none, why = D1.named(name, env)
    assert(none == nil and tostring(why):find(name, 1, true) ~= nil, tostring(why))
  end
  local none, why = Kv.named("DB", { DB = API })
  assert(none == nil and tostring(why):find("CLOUDFLARE_API_TOKEN is not set", 1, true) ~= nil)
end

local function test_values_and_rows_keep_their_types()
  local at, asked = sender({ said(200, '{"result":[{"results":{"columns":["a"],"rows":[[1,1.5,"x",null,[0,255]],[2,2,"y",null,[]]]}}]}') })
  local rows = assert(D1.open(at):rows("SELECT ?1", { 1, true, Sqlite.NULL, Sqlite.blob("\0\xff"), "é" }))
  local body = asked[1]!.opts.body
  assert(type(body) == "string")
  local sent = assert(Json.decode_object(body, { null_value = Json.null }))
  assert(assert(Json.encode(sent["params"]!)) == '[1,1,null,[0,255],"é"]')
  assert(#rows == 2)
  local row = rows[1]!
  assert(row:count() == 5 and row:integer(1) == 1 and row:number(2) == 1.5 and row:text(3) == "x" and row:null(4) and row:blob(5) == "\0\xff")
  assert(rows[2]!:blob(5) == "")
end

local function test_what_cannot_go_is_refused_before_it_is_sent()
  local at, asked = sender({})
  local none, why = D1.open(at):rows("SELECT ?1", { 1 << 53 })
  assert(none == nil and tostring(why):find("2^53", 1, true) ~= nil)
  local ok, short = Kv.open(at):put("a", "b", { ttl_seconds = 5 })
  assert(ok == nil and tostring(short):find("60 or more", 1, true) ~= nil)
  for _, key in ipairs({ "", ".", "..", ("k"):rep(513) }) do
    assert(Kv.open(at):delete(key) == nil, key)
  end
  assert(#asked == 0)
end

local function test_a_refusal_gives_the_words_of_cloudflare()
  local db = D1.open((sender({ said(400, '{"success":false,"errors":[{"code":7500,"message":"no such table: x"}]}'), said(502, "<html>"), said(200, "{}") })))
  for _, want in ipairs({ "d1: no such table: x", "d1: a query: HTTP 502", "d1: the answer has no result" }) do
    local none, why = db:rows("SELECT * FROM x")
    assert(none == nil and tostring(why) == want, tostring(why))
  end
end

local function test_a_batch_says_what_each_statement_did()
  local at, asked = sender({ said(200, '{"result":[{"meta":{"changes":1,"last_row_id":4}},{"meta":{"changes":3}}]}'), said(200, '{"result":[]}') })
  local db = D1.open(at)
  local done = assert(db:batch({ { sql = "A", params = { 1 } }, { sql = "B" } }))
  assert(#done == 2 and done[1]!.last_insert_rowid == 4 and done[2]!.changes == 3)
  assert(asked[1]!.url == API .. "/raw" and asked[1]!.method == "POST")
  assert(db:run("C") == nil, "an answer for no statement")
  assert(#assert(db:batch({})) == 0 and #asked == 2)
end

local function test_keys_are_escaped_and_listed_over_pages()
  local at, asked = sender({ said(200, "v"), said(404, "{}"), said(200, '{"result":[{"name":"a"}],"result_info":{"cursor":"c&1"}}'),
    said(200, '{"result":[{"name":"b"}],"result_info":{"cursor":""}}') })
  local space = Kv.open(at)
  assert(space:get("a/b ?")! == "v")
  assert(space:get("none")! == false)
  assert(table.concat(assert(space:keys("p&")), " ") == "a b")
  assert(asked[1]!.url == API .. "/values/a%2Fb%20%3F", asked[1]!.url)
  assert(asked[4]!.url:find("prefix=p%%26&cursor=c%%261$") ~= nil, asked[4]!.url)
end
