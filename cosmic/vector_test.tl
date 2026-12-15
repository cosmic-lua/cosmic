--- Proves the in-memory corpus of [`cosmic.vector`]: packing, agreement
--- with the SQL vector functions on the same data, the order of ties,
--- the binary first pass finding the true neighbors of clustered data,
--- the `allow` filter, and the refusals.

local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Vector = require("cosmic.vector")
local VectorFixture = require("internal.build.vector_fixture")
local Test = require("cosmic.test")

local function close_to(a: number, b: number): boolean
  return math.abs(a - b) < 1e-4
end

local record Seed
  mut state: integer
end

-- A deterministic stream of numbers in [-1, 1), so a failure replays.
local function stream(seed: integer): function(): number
  local held: Seed = { state = seed }
  return function(): number
    held.state = (held.state * 6364136223846793005 + 1442695040888963407)
    return ((held.state >> 11) % 2000001) / 1000000 - 1
  end
end

local function test_pack_unpack_and_json_round_trip()
  local packed = Vector.pack({ 1, 2.5, -3 })
  assert(#packed == 12 and packed == string.pack("<fff", 1, 2.5, -3))
  local back = Vector.unpack(packed)
  assert(#back == 3 and back[1] == 1 and back[2] == 2.5 and back[3] == -3)
  local parsed, pwhy = Vector.from_json(" [1, 2.5, -3] ")
  assert(parsed == packed, tostring(pwhy))
  local none, why = Vector.from_json("[1, oops]")
  assert(none == nil and tostring(why):find("finite numbers", 1, true) ~= nil, tostring(why))
  local unit = Vector.unpack(Vector.normalize(Vector.pack({ 3, 4 })))
  assert(close_to(assert(unit[1]), 0.6) and close_to(assert(unit[2]), 0.8))
  assert(Vector.normalize(Vector.pack({ 0, 0 })) == Vector.pack({ 0, 0 }))
end

-- The seven nearest by the SQL function `order` and by the corpus agree in
-- id and, once `score` turns the SQL value into the corpus's, in score.
local function agree(db: Sqlite.Handle, corpus: Vector.Corpus, q: string, metric: Vector.Metric,
                     order: string, score: function(number): number)
  local param: Sqlite.Value = { blob = q }
  local expected = assert(db:map(
    "SELECT id, " .. order .. " FROM chunks ORDER BY 2, id LIMIT 7", { param },
    function(r: Sqlite.Row): {number}
      return { r:integer(1), r:number(2) }
    end))
  local hits = assert(corpus:search(q, 7, { metric = metric }))
  assert(#hits.ids == 7 and #hits.scores == 7)
  for i = 1, 7 do
    local want = assert(expected[i])
    assert(hits.ids[i] == want[1], metric .. " rank " .. tostring(i))
    assert(close_to(assert(hits.scores[i]), score(assert(want[2]))), metric .. " score " .. tostring(i))
  end
end

local function test_search_agrees_with_the_sql_functions()
  local dims = 37 -- crosses the kernels' eight lanes and leaves a tail
  local next_number = stream(7)
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE chunks (id INTEGER PRIMARY KEY, embedding BLOB)"))
  local corpus = Vector.corpus(dims)
  for id = 1, 300 do
    local v = Vector.pack(VectorFixture.random_vector(next_number, dims))
    corpus:add(id, v)
    assert(db:run("INSERT INTO chunks VALUES (?1, ?2)", { { integer = id }, { blob = v } }))
  end
  assert(corpus:count() == 300)
  local q = Vector.pack(VectorFixture.random_vector(next_number, dims))
  agree(db, corpus, q, "inner_product", "-inner_product(embedding, ?1)", function(x: number): number
    return -x
  end)
  agree(db, corpus, q, "cosine", "cosine_distance(embedding, ?1)", function(x: number): number
    return 1 - x
  end)
  agree(db, corpus, q, "l2", "l2_distance(embedding, ?1)", function(x: number): number
    return x
  end)
  assert(db:close())
end

local function test_load_reads_a_query()
  local db = assert(Sqlite.memory())
  assert(db:exec([[
    CREATE TABLE chunks (id INTEGER PRIMARY KEY, tenant TEXT, embedding BLOB);
    INSERT INTO chunks VALUES
      (10, 'a', l2_normalize('[1, 0]')), (20, 'b', l2_normalize('[0, 1]')),
      (30, 'a', l2_normalize('[1, 1]'));
  ]]))
  local corpus = assert(Vector.load(db, "SELECT id, embedding FROM chunks WHERE tenant = ?1",
    { { text = "a" } }))
  assert(corpus:count() == 2 and corpus.dims == 2)
  local hits = assert(corpus:search(Vector.pack({ 1, 0 }), 5))
  assert(#hits.ids == 2 and hits.ids[1] == 10 and hits.ids[2] == 30)
  local bad, why = Vector.load(db, "SELECT id, tenant FROM chunks")
  assert(bad == nil and tostring(why):find("vector blob", 1, true) ~= nil, tostring(why))
  local missing, trouble = Vector.load(db, "SELECT id, embedding FROM nowhere")
  assert(missing == nil and tostring(trouble):find("nowhere", 1, true) ~= nil, tostring(trouble))
  local ragged, rwhy = Vector.load(db,
    "SELECT id, embedding FROM chunks UNION ALL SELECT 99, x'00000000'")
  assert(ragged == nil and tostring(rwhy):find("row 99", 1, true) ~= nil, tostring(rwhy))
  assert(db:close())
end

local function test_ties_go_to_the_lower_id()
  local corpus = Vector.corpus(2)
  local same = Vector.pack({ 1, 0 })
  for _, id in ipairs({ 50, 7, 31, 12, 99 }) do
    corpus:add(id, same)
  end
  corpus:add(5, Vector.pack({ 0, 1 }))
  local hits = assert(corpus:search(same, 3))
  assert(#hits.ids == 3 and hits.ids[1] == 7 and hits.ids[2] == 12 and hits.ids[3] == 31)
  local all = assert(corpus:search(same, 100))
  assert(#all.ids == 6 and all.ids[6] == 5)
end

local function clustered(dims: integer, clusters: integer, per: integer): Vector.Corpus, {{number}}
  local next_number = stream(11)
  local corpus = Vector.corpus(dims)
  local centers: mut {{number}} = {}
  for _ = 1, clusters do
    local center: mut {number} = {}
    for _ = 1, dims do
      center[#center + 1] = if next_number() > 0 then 1.0 else -1.0 end
    end
    centers[#centers + 1] = center
  end
  local id = 0
  for _, center in ipairs(centers) do
    for _ = 1, per do
      local v: mut {number} = {}
      for d = 1, dims do
        v[#v + 1] = assert(center[d]) + 0.3 * next_number()
      end
      id = id + 1
      corpus:add(id, Vector.normalize(Vector.pack(v)))
    end
  end
  return corpus, centers
end

local function test_candidates_recall_the_exact_neighbors_of_clustered_data()
  local corpus, centers = clustered(64, 8, 50)
  for c = 1, 8 do
    local q = Vector.normalize(Vector.pack(assert(centers[c])))
    local exact = assert(corpus:search(q, 10))
    local fast = assert(corpus:search(q, 10, { candidates = 100 }))
    assert(#fast.ids == 10)
    for i = 1, 10 do
      assert(fast.ids[i] == exact.ids[i], "cluster " .. tostring(c) .. " rank " .. tostring(i))
    end
  end
end

local function test_allow_restricts_the_ids()
  local corpus = Vector.corpus(2)
  for id = 1, 20 do
    corpus:add(id, Vector.pack({ id, 1 }))
  end
  local q = Vector.pack({ 1, 0 })
  local hits = assert(corpus:search(q, 3, { allow = { 4, 8, 15, 99 } }))
  assert(#hits.ids == 3 and hits.ids[1] == 15 and hits.ids[2] == 8 and hits.ids[3] == 4)
  local few = assert(corpus:search(q, 3, { allow = { 2 } }))
  assert(#few.ids == 1 and few.ids[1] == 2)
  assert(#assert(corpus:search(q, 3, { allow = {} })).ids == 0)
end

-- Every sign bit of every row matches the query's, so the first pass
-- cannot tell the rows apart and keeps the earliest; the filter must
-- have removed the earliest rows (ids 1 to 9) before it chooses.
local function test_allow_applies_before_the_binary_first_pass()
  local corpus = Vector.corpus(2)
  for id = 1, 20 do
    corpus:add(id, Vector.pack({ id, 1 }))
  end
  local q = Vector.pack({ 1, 0 })
  local hits = assert(corpus:search(q, 2, { allow = { 10, 11, 12, 13, 14 }, candidates = 3 }))
  assert(#hits.ids == 2 and hits.ids[1] == 12 and hits.ids[2] == 11, table.concat(hits.ids, ","))
end

-- `dims` copies of `value`, but for the first and the last dimension
-- when `first` and `last` are given.
local function filled(dims: integer, value: number, first?: number, last?: number): mut {number}
  local out: mut {number} = {}
  for d = 1, dims do
    if d == 1 and first ~= nil then
      out[#out + 1] = first
    elseif d == dims and last ~= nil then
      out[#out + 1] = last
    else
      out[#out + 1] = value
    end
  end
  return out
end

local function test_candidates_can_miss_what_the_exact_search_finds()
  local dims = 16
  local corpus = Vector.corpus(dims)
  for id = 1, 30 do
    corpus:add(id, Vector.pack(filled(dims, 0.1)))
  end
  -- Fifteen of its sixteen signs oppose the query's, but its last
  -- dimension is so large that its inner product is the best.
  corpus:add(1000, Vector.pack(filled(dims, -0.01, nil, 100)))
  local q = Vector.pack(filled(dims, 1))
  assert(assert(corpus:search(q, 1)).ids[1] == 1000)
  local fast = assert(corpus:search(q, 5, { candidates = 5 }))
  assert(#fast.ids == 5)
  for _, id in ipairs(fast.ids) do
    assert(id ~= 1000, "the first pass kept a row 15 bits from the query")
  end
  -- Wide enough to keep every row, the pass is the exact search.
  for _, wide in ipairs({ 31, 100 }) do
    local all = assert(corpus:search(q, 5, { candidates = wide }))
    local exact = assert(corpus:search(q, 5))
    for i = 1, 5 do
      assert(all.ids[i] == exact.ids[i] and all.scores[i] == exact.scores[i])
    end
  end
end

local function test_candidates_see_rows_added_after_a_search()
  local dims = 8
  local corpus = Vector.corpus(dims)
  for id = 1, 40 do
    corpus:add(id, Vector.pack(filled(dims, -0.1)))
  end
  local q = Vector.pack(filled(dims, 1))
  local before = assert(corpus:search(q, 3, { candidates = 5 }))
  assert(#before.ids == 3)
  corpus:add(500, Vector.pack(filled(dims, 2)))
  local after = assert(corpus:search(q, 3, { candidates = 5 }))
  assert(after.ids[1] == 500, table.concat(after.ids, ","))
  -- And again after a second growth, past the buffers' first capacity.
  for id = 41, 200 do
    corpus:add(id, Vector.pack(filled(dims, -0.1)))
  end
  corpus:add(501, Vector.pack(filled(dims, 3)))
  assert(assert(corpus:search(q, 1, { candidates = 5 })).ids[1] == 501)
end

local function test_candidates_break_a_hamming_tie_by_row_order()
  local dims = 8
  local corpus = Vector.corpus(dims)
  -- Rows 1 to 5 match the query's signs; rows 6 to 55 differ in one
  -- dimension, and the later of them score higher.
  for id = 1, 55 do
    local first: number? = nil
    if id >= 6 then
      first = -0.01
    end
    corpus:add(id, Vector.pack(filled(dims, id / 10, first)))
  end
  local q = Vector.pack(filled(dims, 1))
  assert(assert(corpus:search(q, 1)).ids[1] == 55)
  local fast = assert(corpus:search(q, 10, { candidates = 10 }))
  assert(#fast.ids == 10)
  local seen: mut {integer: boolean} = {}
  for _, id in ipairs(fast.ids) do
    seen[id] = true
  end
  -- The five exact matches, then the earliest five of the 50 tied.
  for id = 1, 10 do
    assert(seen[id] == true, "row " .. tostring(id) .. " should be a candidate")
  end
end

local function test_cosine_ranks_a_zero_vector_last()
  local corpus = Vector.corpus(2)
  corpus:add(1, Vector.pack({ 0, 0 }))
  corpus:add(2, Vector.pack({ -1, 0.5 }))
  corpus:add(3, Vector.pack({ 1, 0 }))
  local hits = assert(corpus:search(Vector.pack({ 1, 0 }), 3, { metric = "cosine" }))
  assert(hits.ids[1] == 3 and hits.ids[2] == 2 and hits.ids[3] == 1, table.concat(hits.ids, ","))
  assert(hits.scores[3] == -math.huge)
  assert(#assert(corpus:search(Vector.pack({ 1, 0 }), 2, { metric = "cosine" })).ids == 2)
  local none = assert(corpus:search(Vector.pack({ 0, 0 }), 3, { metric = "cosine" }))
  assert(#none.ids == 3 and none.ids[1] == 1 and none.scores[1] == -math.huge)
end

local function test_scores_past_a_float_are_the_sql_functions_scores()
  local db = assert(Sqlite.memory())
  -- Sums that overflow a float (3e38 squared), cancel to infinity less
  -- infinity, or underflow it (1e-30 squared), as the SQL functions redo
  -- them in double. An int8 corpus is held to a reference by
  -- vector_fuzz_test.
  local rows: {{number}} = { { 3e38, 3e38 }, { 3e38, -3e38 }, { 1e-30, 1e-30 }, { 1, 1 } }
  local q = { 3e38, 1e-30 }
  local sql: {Vector.Metric: string} = { inner_product = "inner_product(?1, ?2)",
    cosine = "1 - cosine_distance(?1, ?2)", l2 = "l2_distance(?1, ?2)" }
  local metrics: {Vector.Metric} = { "inner_product", "cosine", "l2" }
  for _, metric in ipairs(metrics) do
    local corpus = Vector.corpus(2)
    for id, row in ipairs(rows) do
      corpus:add(id, Vector.pack(row))
    end
    local hits = assert(corpus:search(Vector.pack(q), #rows, { metric = metric }))
    assert(#hits.ids == #rows, metric .. " " .. table.concat(hits.ids, ","))
    for i, id in ipairs(hits.ids) do
      local score = assert(hits.scores[i])
      local want = assert(db:one("SELECT " .. assert(sql[metric]), { { blob = Vector.pack(assert(rows[id])) },
        { blob = Vector.pack(q) } })):number(1)
      assert(math.abs(score - want) <= 1e-6 * math.max(1, math.abs(want)),
        ("%s row %d: %.17g, not %.17g"):format(metric, id, score, want))
    end
  end
end

local function test_normalize_agrees_with_sql_l2_normalize()
  local db = assert(Sqlite.memory())
  for _, numbers in ipairs({ { 1e-30, 1e-30 }, { 3e30, 4e30 }, { 0.0, 0.0 } }) do
    local v = Vector.pack(numbers)
    local param: Sqlite.Value = { blob = v }
    local rows = assert(db:map("SELECT l2_normalize(?1)", { param },
      function(r: Sqlite.Row): string
        return r:blob(1)
      end))
    local want = Vector.unpack(assert(rows[1]))
    local got = Vector.unpack(Vector.normalize(v))
    for i = 1, 2 do
      assert(got[i] == want[i], tostring(numbers[1]) .. " dimension " .. tostring(i))
    end
  end
  assert(db:close())
end

local function test_shape_errors_raise()
  local corpus = Vector.corpus(3)
  corpus:add(1, Vector.pack({ 1, 2, 3 }))
  local short = Vector.pack({ 1, 2 })
  assert(Test.raises(function() corpus:add(2, short) end):find("dimensions", 1, true) ~= nil)
  assert(Test.raises(function() local _, _ = corpus:search(short, 1) end):find("dimensions", 1, true) ~= nil)
  local q = Vector.pack({ 1, 2, 3 })
  assert(Test.raises(function() local _, _ = corpus:search(q, 0) end):find("k is at least 1", 1, true) ~= nil)
  assert(Test.raises(function() local _, _ = corpus:search(q, 1, { candidates = 0 }) end):find("candidates", 1, true) ~= nil)
  assert(Test.raises(function() Vector.corpus(0) end):find("dimensions", 1, true) ~= nil)
  assert(Test.raises(function() Vector.pack({ 1 / 0 }) end):find("finite", 1, true) ~= nil)
  assert(Test.raises(function() Vector.pack({ 1e39 }) end):find("finite", 1, true) ~= nil)
  assert(Test.raises(function() Vector.pack({}) end):find("at least 1 dimension", 1, true) ~= nil)
  assert(Test.raises(function() Vector.unpack("abc") end):find("floats", 1, true) ~= nil)
  assert(corpus:count() == 1)
end

--- The collector sees a corpus's buffers: every byte of its vectors, ids
--- and bit vectors is Lua's, so a corpus of many vectors is not a
--- header's worth of memory to it, and dropping it gives the bytes back.
local function test_the_collector_counts_the_corpus_buffers()
  local dims, rows = 256, 2000
  local function fill(): number
    local corpus = Vector.corpus(dims)
    local next_number = stream(9)
    for i = 1, rows do
      corpus:add(i, Vector.pack(VectorFixture.random_vector(next_number, dims)))
    end
    assert(corpus:search(Vector.pack(VectorFixture.random_vector(next_number, dims)), 1, { candidates = 10 }))
    assert(corpus:count() == rows)
    collectgarbage("collect")
    return collectgarbage("count")
  end
  collectgarbage("collect")
  local before = collectgarbage("count")
  local held = fill() - before
  -- The vectors alone are rows * dims * 4 bytes.
  assert(held >= rows * dims * 4 / 1024, "the collector counted " .. tostring(held) .. " KB")
  collectgarbage("collect")
  assert(collectgarbage("count") - before < held / 2, "the buffers were not released")
end

--- A guard of cosmic.signal that has caught a signal ends a search or a
--- k-means with nil and a cancelled Failure, "interrupted", and neither changes the corpus nor
--- takes the signal: once it is taken, the same calls return as they did
--- before.
local function test_a_caught_signal_interrupts_long_calls_and_leaves_the_corpus()
  local next_number = stream(21)
  local corpus = Vector.corpus(8)
  for i = 1, 600 do
    corpus:add(i, Vector.normalize(Vector.pack(VectorFixture.random_vector(next_number, 8))))
  end
  local query = Vector.normalize(Vector.pack(VectorFixture.random_vector(next_number, 8)))
  local exact = assert(corpus:search(query, 5))
  local approximate = assert(corpus:search(query, 5, { candidates = 50 }))
  local centroids = assert(Vector.kmeans(corpus, 3, { seed = 4, iterations = 5 }))

  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local none, why = corpus:search(query, 5)
  assert(none == nil and tostring(why) == "interrupted", tostring(why))
  assert(why.kind == "cancelled", tostring(why))
  none, why = corpus:search(query, 5, { candidates = 50 })
  assert(none == nil and tostring(why) == "interrupted", tostring(why))
  local no_centroids: {string}?
  no_centroids, why = Vector.kmeans(corpus, 3, { seed = 4, iterations = 5 })
  assert(no_centroids == nil and tostring(why) == "interrupted", tostring(why))
  -- An add is short and not interruptible: it still lands.
  corpus:add(601, query)
  assert(corpus:count() == 601)
  assert(guard:take() == sys.SIGTERM)
  do
    local got, _ = guard:release()
    assert(got == sys.SIGTERM)
  end

  local again = assert(corpus:search(query, 5))
  assert(again.ids[1] == 601 and #again.ids == #exact.ids)
  local fast = assert(corpus:search(query, 5, { candidates = 50 }))
  assert(#fast.ids == #approximate.ids)
  local recentred = assert(Vector.kmeans(corpus, 3, { seed = 4, iterations = 5 }))
  assert(#recentred == #centroids)
end

local function test_from_json_reads_no_text_with_a_nul()
  local none, why = Vector.from_json("[1]\0junk")
  assert(none == nil and tostring(why):find("NUL", 1, true) ~= nil, tostring(why))
end

local function test_pack_takes_no_string_for_a_number()
  local chunk = assert(load("local Vector = ...; return pcall(Vector.pack, { '1', 2 })",
    "=string_entry", "t"))
  local ok, why = chunk(Vector)
  assert(ok == false and tostring(why):find("finite numbers", 1, true) ~= nil, tostring(why))
end
