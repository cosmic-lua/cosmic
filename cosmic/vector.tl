--- Vectors in memory: packing them for the SQL functions of
--- [`cosmic.sqlite`], and a corpus searched for the nearest of many.
---
--- A vector is a string of little-endian 32-bit floats, which is what the
--- SQL vector functions store and read. A [`Vector.Corpus`] holds many in
--- one buffer, each with an integer id (a rowid), and returns the k
--- nearest to a query without a SQLite row in the way.
---
---     local corpus = Vector.corpus(3)
---     corpus:add(1, Vector.pack({ 1, 0, 0 }))
---     corpus:add(2, Vector.pack({ 0, 1, 0 }))
---     local hits = corpus:search(Vector.pack({ 0.9, 0.1, 0 }), 1)
---     -- hits.ids[1] == 1
---
--- A corpus lives in the Lua heap: the collector counts every byte of its
--- vectors, ids and bit vectors, so a large one makes it collect as any
--- large value does, and a corpus nothing refers to gives them all back.
---
--- Storage: a corpus keeps its vectors as 32-bit floats (`"f32"`, the
--- default), as 16-bit floats (`"f16"`, half the memory) or as 8-bit
--- integers with one scale per vector (`"int8"`, a quarter), as
--- [`Vector.corpus`] is told. `corpus:add` converts the f32
--- vector it is given; a query stays f32, and every search option
--- behaves the same for each storage. A smaller storage scans faster,
--- since a scan is bound by memory, and ranks the vectors as stored, so
--- its scores differ from f32's by the rounding and its ranking can swap
--- close neighbors.
---
--- - `"f16"` rounds each number to the nearest half (11 significant
---   bits, ties to even). It refuses in `add` a number of 65520 or more
---   in magnitude, which a half cannot hold, rather than store infinity
---   (pgvector's `halfvec` refuses it too). A number under 2.9e-8 in
---   magnitude becomes zero. A score is the sum over the stored halves
---   against the f32 query.
--- - `"int8"` stores `round(x / scale)` for `scale = max|x| / 127`
---   (ties to even), so each number of a vector is within half a scale
---   of its stored value. A query is quantized the same way once per
---   search. A row's score is the exact integer dot product of the two
---   code vectors times both scales. `cosine` divides by the lengths of
---   the two dequantized vectors, and `l2` is the distance between them.
---   A vector, or a query, whose largest number is under 1.4e-36 has no
---   direction and is held as zeros.
---
--- The f32 vector given to `add` is not kept. The binary first pass of
--- `candidates` reads one bit per dimension (its sign) of each vector,
--- so an `"f16"` or `"int8"` corpus makes them in `add` from the f32
--- vector, `dims / 8` bytes a row, where an `"f32"` corpus makes them on
--- the first search that asks.
---
--- Out of memory: a call that cannot get the memory it needs raises
--- "not enough memory", as any Lua allocation does, and leaves the corpus
--- as it was (an `add` that raised added nothing; a later call works
--- once memory is back). Growing a corpus allocates buffers twice the
--- size of the old ones, which are freed only when collected, so it can
--- need up to three times what it holds.
---
--- Interruption: inside a [`Signal.guard`] of [`cosmic.signal`], a pending
--- SIGHUP, SIGINT or SIGTERM ends [`Vector.Corpus.search`] and [`Vector.kmeans`]
--- with `nil` and a [`Failure`] of kind "cancelled" and message
--- "interrupted", within a few hundred rows of work
--- (milliseconds at thousands of dimensions; one centroid pass while
--- k-means seeds), without taking the signal (the guard's holder still
--- sees it) and without changing the corpus. That is the shape every
--- interrupted operation in the tree returns, as [`cosmic.http`] and
--- [`cosmic.net`] do; they have no partial result to give instead.
--- Out of memory and a wrong argument still raise. Without a guard open
--- nothing interrupts them.

local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")

-- The raw module behind every function here lives under the reserved
-- `internal.cosmic.` namespace -- see cosmic/store.tl for why it is off
-- the public surface.
local type raw_vector = require("internal.cosmic.vector")

local raw = require("internal.cosmic.vector")

local record Vector
  --- The k nearest, best first: ids and scores side by side. A score is
  --- the inner product or cosine similarity (higher is nearer) or, for
  --- `l2`, the distance (lower is nearer). It is summed in float, and a
  --- sum that overflows or underflows a float is redone in double, as the
  --- SQL functions do; a cosine of a vector without a direction is
  --- `-math.huge`.
  record Hits
    --- The ids of the rows, best first.
    ids: {integer}
    --- The score of each id, in the same order.
    scores: {number}
  end

  --- How a row is scored against the query.
  enum Metric
    "inner_product"
    "cosine"
    "l2"
  end

  record SearchOptions
    --- The score to rank by; `inner_product` by default. On vectors
    --- normalized to length 1, `inner_product` and `cosine` rank alike
    --- and the first is cheaper. Under `cosine` a zero vector, in the
    --- corpus or as the query, has no direction (SQL's `cosine_distance`
    --- of one is NULL): such rows rank after every other row, with the
    --- score `-math.huge`, and come back only when `k` outruns the rest.
    metric?: Vector.Metric
    --- A binary first pass: keep this many rows nearest to the query by
    --- the sign bits of their dimensions, then score only those exactly.
    --- Faster, and approximate: it can miss a true neighbor. The corpus
    --- builds its bit vectors on the first search that asks.
    candidates?: integer
    --- Only these ids, such as the result of `SELECT id FROM chunks WHERE
    --- ...`.
    allow?: {integer}
  end

  --- How a corpus holds its vectors; see the module's description.
  enum Storage
    "f32"
    "f16"
    "int8"
  end

  record CorpusOptions
    --- How the vectors are stored; `"f32"` by default.
    storage?: Vector.Storage
  end

  --- n vectors of one dimension count, each with an id.
  record Corpus
    --- The dimension count of every vector in the corpus.
    dims: integer
    --- How the corpus holds its vectors.
    storage: Storage
    --- The core's buffer behind the corpus; not for callers.
    handle: raw_vector.Corpus
    --- `corpus:add(id, v)`: adds the f32 vector `v` under `id`, converted
    --- to the corpus's storage. Raises on a vector of another length than
    --- `dims`, a number that is not finite, or, in an `"f16"` corpus, one
    --- of 65520 or more in magnitude. Ids are not unique: a second add of
    --- one makes a second row.
    add: function(Corpus, id: integer, v: Codec.Bytes)
    --- `corpus:count()`: how many vectors the corpus holds.
    count: function(Corpus): integer
    --- `corpus:add_block(block)`: adds every vector of a packed block, as
    --- the SQL aggregate `vector_block` makes it, converted to the corpus's
    --- storage. Raises on a string that is not a block, one of other
    --- dimensions, a block holding a number that is not finite, an int8
    --- block for an int8 corpus whose sums are not its codes', and, in an
    --- `"f16"` corpus, a number of 65520 or more in magnitude; the corpus
    --- is then as it was.
    add_block: function(Corpus, block: Codec.Bytes)
    --- `corpus:search(query, k, opts)`: the `k` nearest, as [`Vector.Hits`].
    --- Returns `nil` and a cancelled [`Failure`] ("interrupted") on a
    --- caught signal, and raises "not enough memory" when the heap
    --- refuses, as the module's description says.
    search: function(Corpus, query: Codec.Bytes, k: integer, opts?: SearchOptions): (Hits) | (nil, Failure)
  end

  record KmeansOptions
    --- Seeds the choice of the first centroids; the same seed on the same
    --- corpus picks the same centroids. 1 by default.
    seed?: integer
    --- The most Lloyd iterations; it stops sooner when no vector changes
    --- cluster. 20 by default.
    iterations?: integer
  end
end

--- A vector from its numbers, as the SQL functions store one. Raises on
--- an entry that is not a finite number or is too large for a 32-bit
--- float, and on none or more than 16000 of them.
function Vector.pack(numbers: {number}): Codec.Bytes
  return raw.pack(numbers)
end

--- The numbers of a vector, as floats widened to Lua numbers.
function Vector.unpack(v: Codec.Bytes): {number}
  return raw.unpack(v)
end

--- The vector a JSON array of numbers spells, `[0.1, 0.2]`, or `nil` and
--- a [`Failure`] saying why it is not one.
function Vector.from_json(text: string): (Codec.Bytes) | (nil, Failure)
  local v, why = raw.from_json(text)
  if v == nil then return nil, Failure.new(why) end
  return v
end

--- The Failure for `why`, a reason the core gave a search or k-means:
--- kind "cancelled" for "interrupted", a signal a guard caught.
local function core_failure(why: string): Failure
  if why == "interrupted" then return Failure.cancelled(why) end
  return Failure.new(why)
end

--- The vector scaled to length 1; all zeros stays all zeros. Normalize
--- once, where a vector is stored, and the inner product is the cosine.
function Vector.normalize(v: Codec.Bytes): Codec.Bytes
  return raw.normalize(v)
end

local function storage_named(name: string): Vector.Storage
  if name == "f16" then
    return "f16"
  elseif name == "int8" then
    return "int8"
  end
  return "f32"
end

--- Adds a vector under an id, as f32 numbers: it is converted to the
--- corpus's storage. Raises on a vector of another length than the
--- corpus's dimensions, or with a value that is not finite, or, in an
--- `"f16"` corpus, one of 65520 or more in magnitude. A second add of
--- an id makes a second row: ids are not unique to the corpus.
local function corpus_add(self: Vector.Corpus, id: integer, v: string)
  self.handle:add(id, v)
end

--- Adds every vector of `block`, a packed block as the SQL aggregate
--- `vector_block` makes it (see the [SQL guide](../doc/guides/sql.md)), in
--- the corpus's storage: a block of another storage is converted as `add`
--- converts an f32 vector. Raises on a string that is not a block, on one
--- of other dimensions than the corpus's, on a block holding a number that
--- is not finite, on an `"int8"` block for an `"int8"` corpus whose sums are
--- not its codes' (a block made by hand) and, for an `"f16"` corpus, one of
--- 65520 or more in magnitude; the corpus is as it was then. An `"f16"` or `"int8"` corpus
--- makes the bit vectors of `candidates` from the numbers it stores, since
--- a block holds no f32 to read them from.
local function corpus_add_block(self: Vector.Corpus, block: string)
  self.handle:add_block(block)
end

--- How many vectors the corpus holds.
local function corpus_count(self: Vector.Corpus): integer
  return self.handle:count()
end

--- The `k` nearest vectors to `query`, best first. Rows of equal score
--- are ordered by the lower id, so a result is stable. Raises on a query
--- of the wrong length, or `k` under 1; for a corpus with fewer than `k`
--- rows it returns them all. Returns `nil` and a cancelled Failure when
--- a signal guard caught a signal meanwhile (the corpus unchanged, the
--- signal untaken).
local function corpus_search(self: Vector.Corpus, query: string, k: integer,
                             opts?: Vector.SearchOptions): (Vector.Hits) | (nil, Failure)
  local o = opts or {}
  local metric: string = o.metric or "inner_product"
  local ids, scores = self.handle:search(query, k, metric, o.candidates, o.allow)
  if scores is string then
    return nil, core_failure(scores)
  end
  return { ids = assert(ids), scores = scores }
end

--- `k` centroids for IVF search: spherical k-means (k-means++ seeding,
--- then Lloyd iterations on vectors scaled to length 1, centroids
--- renormalized each step, so similarity is the inner product). Returns
--- k packed centroids. Raises on `k` under 1 or over the corpus's count,
--- on `iterations` under 1, and on a corpus of zero vectors alone. A
--- zero vector (or one too short to scale to length 1) has no direction:
--- it is never a seed and counts toward no cluster, and [`Vector.nearest`]
--- gives it the first centroid.
--- Cost is count x k x dims per iteration, in C. Returns `nil` and a
--- cancelled [`Failure`] ("interrupted") at the next row or centroid once a [`Signal.guard`] has
--- caught a signal (see the module's description), and raises "not enough
--- memory" when the heap refuses its scratch; the corpus is unchanged
--- either way.
function Vector.kmeans(corpus: Vector.Corpus, k: integer, opts?: Vector.KmeansOptions): ({Codec.Bytes}) | (nil, Failure)
  local o = opts or {}
  local centroids, why = corpus.handle:kmeans(k, o.seed or 1, o.iterations or 20)
  if centroids == nil then
    return nil, core_failure(assert(why))
  end
  return centroids
end

--- The 1-based index of the centroid nearest `v` by inner product (the
--- cluster to store a row under). Ties go to the lower index. Raises on
--- no centroids, on a centroid that is not a vector of `v`'s length, and
--- on `v` or a centroid holding a number that is not finite. A sum past
--- a float's range is redone in double, as `inner_product` in SQL does.
function Vector.nearest(centroids: {Codec.Bytes}, v: Codec.Bytes): integer
  return assert(raw.nearest(centroids, v, 1)[1])
end

--- The indexes of the `n` nearest centroids, nearest first: the probes of
--- a query. Fewer when there are fewer centroids.
function Vector.nearest_n(centroids: {Codec.Bytes}, v: Codec.Bytes, n: integer): {integer}
  return raw.nearest(centroids, v, n)
end

--- An empty corpus of vectors with `dims` dimensions, from 1 to 16000,
--- held as `opts.storage` (`"f32"` by default). Raises on another
--- storage.
function Vector.corpus(dims: integer, opts?: Vector.CorpusOptions): Vector.Corpus
  local storage: Vector.Storage = (opts and opts.storage) or "f32"
  return { dims = dims, storage = storage, handle = raw.corpus(dims, storage), add = corpus_add,
    count = corpus_count, search = corpus_search, add_block = corpus_add_block }
end

local function add_row(held: Vector.Corpus?, id: integer, blob: string,
                       opts?: Vector.CorpusOptions): Vector.Corpus?, string
  local at = "row " .. tostring(id) .. ": "
  local target: Vector.Corpus
  if held == nil then
    if #blob == 0 or #blob % 4 ~= 0 or #blob // 4 > 16000 then
      return nil, at .. "not a vector blob"
    end
    target = Vector.corpus(#blob // 4, opts)
  else
    target = held
  end
  local added, err = pcall(corpus_add, target, id, blob)
  if not added then
    return nil, at .. tostring(err)
  end
  return target, ""
end

--- A corpus from the rows a query yields, each an integer id and a
--- vector blob, in that order: `Vector.load(db, "SELECT id, embedding
--- FROM chunks")`. `opts` is as [`Vector.corpus`]'s. Returns `nil` and
--- a [`Failure`] (the database's own when the query fails) when the
--- query fails, yields no rows, or a row holds something else than an
--- integer id and a vector of the first row's length (or, for `"f16"`,
--- one it cannot hold).
function Vector.load(db: Sqlite.Handle, sql: string, values?: {Sqlite.Value},
                     opts?: Vector.CorpusOptions): (Vector.Corpus) | (nil, Failure)
  -- A storage the core refuses raises here, before a query is open to leak.
  if opts ~= nil and opts.storage ~= nil then
    local _ = raw.corpus(1, opts.storage)
  end
  local q, why = db:query(sql, values)
  if not q then
    return nil, why
  end
  local corpus: Vector.Corpus? = nil
  local failure = ""
  for row in q:each() do
    if row:kind(1) ~= "integer" or row:kind(2) ~= "blob" then
      failure = "load wants an integer id and a vector blob in each row"
      break
    end
    local grown, trouble = add_row(corpus, row:integer(1), row:blob(2), opts)
    if grown == nil then
      failure = trouble
      break
    end
    corpus = grown
  end
  local stopped = q:failure()
  local _, _ = q:close()
  if failure ~= "" then
    return nil, Failure.new(failure)
  end
  if stopped ~= nil then
    return nil, stopped
  end
  if corpus == nil then
    return nil, Failure.new("the query answered no rows, so there are no dimensions to read")
  end
  return corpus
end

--- A corpus from the rows a query yields, each holding in its first
--- column a packed block, as `vector_block` makes one: `Vector.load_blocks(db,
--- "SELECT vectors FROM blocks")`. It reads a block per row, not a vector,
--- and copies the block's buffers into the corpus, so it is much faster
--- than [`Vector.load`] over the same vectors one to a row. The corpus
--- takes its dimensions, and unless `opts.storage` says otherwise its
--- storage, from the first block; every block must have those
--- dimensions. Returns `nil` and a [`Failure`] (the database's own when
--- the query fails) when the query fails, a row holds
--- something else than a block (a NULL too: a group of rows without a
--- vector packs to NULL, so select `WHERE vectors IS NOT NULL`), or a
--- block cannot be added (see [`Vector.Corpus.add_block`]), and when the
--- query yields no rows.
function Vector.load_blocks(db: Sqlite.Handle, sql: string, values?: {Sqlite.Value},
                            opts?: Vector.CorpusOptions): (Vector.Corpus) | (nil, Failure)
  if opts ~= nil and opts.storage ~= nil then
    local _ = raw.corpus(1, opts.storage)
  end
  local q, why = db:query(sql, values)
  if not q then
    return nil, why
  end
  local corpus: Vector.Corpus? = nil
  local failure = ""
  local n = 0
  for row in q:each() do
    n = n + 1
    local at = "row " .. tostring(n) .. ": "
    if row:kind(1) ~= "blob" then
      failure = at .. "load_blocks wants a vector block in each row's first column"
      break
    end
    local block = row:blob(1)
    local target: Vector.Corpus
    if corpus == nil then
      local dims, named = raw.block_info(block)
      if dims == nil then
        failure = at .. named
        break
      end
      target = Vector.corpus(dims, { storage = (opts and opts.storage) or storage_named(named) })
    else
      target = corpus
    end
    local added, err = pcall(corpus_add_block, target, block)
    if not added then
      failure = at .. tostring(err)
      break
    end
    corpus = target
  end
  local stopped = q:failure()
  local _, _ = q:close()
  if failure ~= "" then
    return nil, Failure.new(failure)
  end
  if stopped ~= nil then
    return nil, stopped
  end
  if corpus == nil then
    return nil, Failure.new("the query answered no rows, so there are no dimensions to read")
  end
  return corpus
end

return Vector
