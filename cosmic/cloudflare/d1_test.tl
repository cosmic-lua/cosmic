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

--- The text and the parameters that go for `sql` with `params`.
local function gone(sql: string, params?: {Sqlite.Param}): (string, string)
  local at, asked = sender({ said(200, '{"result":[{"results":{"rows":[]}}]}') })
  assert(D1.open(at):rows(sql, params))
  local body = asked[1]!.opts.body
  assert(type(body) == "string")
  local sent = assert(Json.decode_object(body))
  return assert(Json.string_of(sent["sql"])), assert(Json.encode(sent["params"]!))
end

local function test_a_parameter_goes_as_text_and_is_made_its_type()
  local sql, params = gone("SELECT ?1, ?, ?3, ?, ?05, ?6, ?7", { math.mininteger, 0.1, true, Sqlite.NULL, Sqlite.blob("\0\xff"), "é", math.huge })
  assert(sql == "SELECT (+CAST(?1 AS INTEGER)), (+CAST(? AS REAL)), (+CAST(?3 AS INTEGER)), nullif(?, ''), unhex(?05), ?6, (+CAST(?7 AS REAL))", sql)
  assert(params == '["-9223372036854775808","0.10000000000000001","1","","00ff","é","9e999"]', params)
end

local function test_only_the_code_of_a_statement_is_changed()
  for _, kept in ipairs({ "SELECT '?1 '' ?1', \"?1\", `?1`, [?1] -- ?1", "SELECT 1 /* ?1 ; */ - 2 / 3; -- done; ?1\n ;", "SELECT 'open ?1",
      "CREATE TRIGGER a AFTER INSERT ON b BEGIN DELETE FROM c; DELETE FROM d; END;",
      "/* a */ create temp trigger a AFTER INSERT ON b BEGIN SELECT CASE 1 WHEN 1 THEN 2 END; END -- b\n;", "SELECT a$b, ':a @a $a'" }) do
    local sql = gone(kept, { 7 })
    assert(sql == kept, sql)
  end
  assert((gone("SELECT '--', ?1, ?2", { 7 })) == "SELECT '--', (+CAST(?1 AS INTEGER)), ?2")
end

local function test_rows_keep_their_types()
  local at = sender({ said(200, '{"result":[{"results":{"columns":["a"],"rows":[[1,1.5,"x",null,[0,255]],[2,2,"y",null,[]]]}}]}') })
  local rows = assert(D1.open(at):rows("SELECT * FROM t"))
  assert(#rows == 2)
  local row = rows[1]!
  assert(row:count() == 5 and row:integer(1) == 1 and row:number(2) == 1.5 and row:text(3) == "x" and row:null(4) and row:blob(5) == "\0\xff")
  assert(rows[2]!:blob(5) == "")
end

local function test_what_cannot_go_is_refused_before_it_is_sent()
  local at, asked = sender({})
  for _, two in ipairs({ "SELECT 1; SELECT 2", "SELECT 1; 'a'", "SELECT 1; /* a */ x", "SELECT 1; ?",
      "DROP TRIGGER a; DELETE FROM b", "SELECT 1 AS trigger; SELECT 2", "CREATE TRIGGER a AFTER INSERT ON b BEGIN DELETE FROM c; END; SELECT 1" }) do
    local none, why = D1.open(at):rows(two)
    assert(none == nil and tostring(why):find("more than one statement", 1, true) ~= nil, two)
  end
  for _, named in ipairs({ ":a", "$a", "1+@a" }) do
    local none, why = D1.open(at):rows("SELECT " .. named, { 1 })
    assert(none == nil and tostring(why):find("a parameter with a name", 1, true) ~= nil, named)
  end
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
  local at, asked = sender({ said(200, "v"), said(404, '{"errors":[{"message":"get: \'key not found\'"}]}'), said(200, '{"result":[{"name":"a"}],"result_info":{"cursor":"c&1"}}'),
    said(200, '{"result":[{"name":"b"}],"result_info":{"cursor":""}}') })
  local space = Kv.open(at)
  assert(space:get("a/b ?")! == "v")
  assert(space:get("none")! == false)
  assert(table.concat(assert(space:keys("p&")), " ") == "a b")
  assert(asked[1]!.url == API .. "/values/a%2Fb%20%3F", asked[1]!.url)
  assert(assert(asked[1]!.opts.max_bytes) > (25 << 20))
  assert(asked[4]!.url:find("prefix=p%%26&cursor=c%%261$") ~= nil, asked[4]!.url)
end

local function test_a_namespace_that_is_not_there_is_no_missing_key()
  local none, why = Kv.open((sender({ said(404, '{"errors":[{"message":"namespace not found"}]}') }))):get("a")
  assert(none == nil and tostring(why):find("namespace not found", 1, true) ~= nil)
end
