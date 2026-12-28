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
--- A corpus lives in the Lua heap. The collector counts every byte of its vectors, ids and bit vectors, so a large
--- corpus triggers collection like any large value, and an unreferenced corpus frees all of its memory.
---
--- Storage: [`Vector.corpus`] stores vectors as 32-bit floats (`"f32"`, the default), 16-bit floats (`"f16"`, half
--- the memory), or 8-bit integers with one scale per vector (`"int8"`, a quarter). `corpus:add` converts the f32
--- vector it is given. A query stays f32, and every search option behaves the same for each storage. Smaller storage
--- scans faster because a scan is bound by memory. It ranks vectors as stored, so scores differ from f32 by rounding
--- and close neighbors can swap order.
---
--- - `"f16"` rounds each number to the nearest half (11 significant bits, ties to even). `add` refuses any number of
---   65520 or more in magnitude, which a half cannot hold, rather than storing infinity (pgvector's `halfvec` refuses
---   it too). A number under 2.9e-8 in magnitude becomes zero. A score is the sum over the stored halves against the
---   f32 query.
--- - `"int8"` stores `round(x / scale)` for `scale = max|x| / 127` (ties to even), so each number of a vector is
---   within half a scale of its stored value. A query is quantized the same way once per search. A row's score is the
---   exact integer dot product of the two code vectors times both scales. `cosine` divides by the lengths of the two
---   dequantized vectors, and `l2` is the distance between them. A vector, or a query, whose largest number is under
---   1.4e-36 has no direction and is held as zeros.
---
--- The f32 vector given to `add` is not kept. The binary first pass of `candidates` reads one sign bit per dimension
--- (`dims / 8` bytes a row). An `"f16"` or `"int8"` corpus builds these bit vectors in `add` from the f32 vector,
--- while an `"f32"` corpus builds them on the first search that asks.
---
--- Out of memory: a call that cannot allocate memory raises "not enough memory", like any Lua allocation, and leaves
--- the corpus unchanged. An `add` that raises adds nothing, and a later call works once memory is available. Growing
--- a corpus allocates buffers twice the size of the old ones, which are freed only when collected, so it can need up
--- to three times what it holds.
---
--- Interruption: inside a [`Signal.guard`] of [`cosmic.signal`], a pending SIGHUP, SIGINT or SIGTERM ends
--- [`Vector.Corpus.search`] and [`Vector.kmeans`] with `nil` and a [`Failure`] of kind "cancelled" and message
--- "interrupted". Interruption happens within a few hundred rows of work (milliseconds at thousands of dimensions, or
--- one centroid pass while k-means seeds). It does not consume the signal, so the guard's holder still sees it, and
--- it does not change the corpus. Every interrupted operation in the tree returns this shape, as [`cosmic.http`] and
--- [`cosmic.net`] do, with no partial result. Out of memory and a wrong argument still raise. Without an open guard,
--- nothing interrupts them.

local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")

-- The raw module behind every function here lives under the reserved `internal.cosmic.` namespace. See
-- cosmic/store.tl for why it is off the public surface.
local type raw_vector = require("internal.cosmic.vector")

local raw = require("internal.cosmic.vector")

local record Vector
  --- The k nearest, best first: ids and scores side by side. A score is the inner product or cosine similarity
  --- (higher is nearer) or, for `l2`, the distance (lower is nearer). It is summed in float, and a sum that overflows
  --- or underflows a float is redone in double, as the SQL functions do. The cosine of a vector without a direction
  --- is `-math.huge`.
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
    --- The score to rank by (`inner_product` by default). On vectors normalized to length 1, `inner_product` and
    --- `cosine` rank alike, and `inner_product` is cheaper. Under `cosine`, a zero vector in the corpus or as the
    --- query has no direction (SQL's `cosine_distance` of one is NULL). Those rows rank after every other row with
    --- score `-math.huge`, and appear only when `k` exceeds the rest.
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
    --- `corpus:add(id, v)`: adds the f32 vector `v` under `id`, converted to the corpus's storage. Raises if `v` does
    --- not have length `dims`, contains a non-finite number, or, in an `"f16"` corpus, contains a number with
    --- magnitude 65520 or more. Ids are not unique. Adding the same id again makes a second row.
    add: function(Corpus, id: integer, v: Codec.Bytes)
    --- `corpus:count()`: how many vectors the corpus holds.
    count: function(Corpus): integer
    --- `corpus:add_block(block)`: adds every vector from a packed block made by the SQL aggregate `vector_block`,
    --- converted to the corpus's storage. Raises if `block` is not a valid block, has different dimensions, or
    --- contains a non-finite number. In an int8 corpus, it also raises if an int8 block has sums that do not match
    --- its codes. In an `"f16"` corpus, it also raises on a number with magnitude 65520 or more. When it raises, the
    --- corpus is unchanged.
    add_block: function(Corpus, block: Codec.Bytes)
    --- `corpus:search(query, k, opts)`: returns the `k` nearest vectors as [`Vector.Hits`]. Returns `nil` and a
    --- cancelled [`Failure`] ("interrupted") on a caught signal. Raises "not enough memory" when the heap refuses, as
    --- the module's description says.
    search: function(Corpus, query: Codec.Bytes, k: integer, opts?: SearchOptions): (Hits) | (nil, Failure)
  end

  record KmeansOptions
    --- Seeds the choice of the first centroids; the same seed on the same
    --- corpus picks the same centroids. 1 by default.
    seed?: integer
    --- Maximum number of Lloyd iterations. Stops sooner when no vector changes cluster. Defaults to 20.
    iterations?: integer
  end
end

--- Returns a vector packed from `numbers`, in the format the SQL functions store. Raises if an entry is not a finite
--- number or is too large for a 32-bit float, or if `numbers` is empty or has more than 16000 entries.
function Vector.pack(numbers: {number}): Codec.Bytes
  return raw.pack(numbers)
end

--- Returns the numbers of `v`, as floats widened to Lua numbers.
function Vector.unpack(v: Codec.Bytes): {number}
  return raw.unpack(v)
end

--- Parses a JSON array of numbers, such as `[0.1, 0.2]`, into a vector. Returns `nil` and a [`Failure`] explaining
--- why if `text` is not valid.
function Vector.from_json(text: string): (Codec.Bytes) | (nil, Failure)
  local v, why = raw.from_json(text)
  if v == nil then return nil, Failure.new(why) end
  return v
end

--- Returns a Failure for a core search or k-means error `why`. Uses kind "cancelled" for "interrupted" (a signal
--- caught by a guard).
local function core_failure(why: string): Failure
  if why == "interrupted" then return Failure.cancelled(why) end
  return Failure.new(why)
end

--- Returns `v` scaled to length 1. An all-zero vector stays all zeros. Normalize once when storing a vector so the
--- inner product equals the cosine.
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

--- Adds the f32 vector `v` under `id`, converted to the corpus's storage. Raises if `v`'s length does not match the
--- corpus's dimensions, if a value is not finite, or if an `"f16"` corpus receives a value with magnitude 65520 or
--- more. Ids are not unique: adding an id again creates a second row.
local function corpus_add(self: Vector.Corpus, id: integer, v: string)
  self.handle:add(id, v)
end

--- Adds every vector of packed `block` (as made by the SQL aggregate `vector_block`; see the [SQL
--- guide](../doc/guides/sql.md)), in the corpus's storage. A block of another storage is converted the same way `add`
--- converts an f32 vector. Raises, leaving the corpus unchanged, on:
---
--- - a string that is not a block
--- - a block whose dimensions do not match the corpus's
--- - a block holding a number that is not finite
--- - an `"int8"` block for an `"int8"` corpus whose sums do not match its codes (a block made by hand)
--- - a number with magnitude 65520 or more in an `"f16"` corpus
---
--- An `"f16"` or `"int8"` corpus builds the bit vectors for `candidates` from the numbers it stores, because a block
--- holds no f32 values to read them from.
local function corpus_add_block(self: Vector.Corpus, block: string)
  self.handle:add_block(block)
end

--- Returns the number of vectors the corpus holds.
local function corpus_count(self: Vector.Corpus): integer
  return self.handle:count()
end

--- Returns the `k` nearest vectors to `query`, best first. Rows with equal scores are ordered by the lower id so
--- results are stable. Raises if `query` has the wrong length or `k` is less than 1. If the corpus has fewer than `k`
--- rows, returns all of them. Returns `nil` and a cancelled Failure if a signal guard catches a signal during the
--- search, leaving the corpus unchanged and the signal untaken.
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

--- Computes `k` packed centroids for IVF search using spherical k-means. It uses k-means++ seeding, then Lloyd
--- iterations on vectors scaled to length 1, renormalizing centroids at each step so similarity is the inner product.
--- Raises if `k` is less than 1 or greater than the corpus's count, if `iterations` is less than 1, or if the corpus
--- holds only zero vectors. A zero vector (or one too short to scale to length 1) has no direction. It is never a
--- seed, counts toward no cluster, and [`Vector.nearest`] assigns it the first centroid.
---
--- Cost is count x k x dims per iteration, in C. Returns `nil` and a cancelled [`Failure`] ("interrupted") at the
--- next row or centroid once a [`Signal.guard`] catches a signal (see the module's description). Raises "not enough
--- memory" when the heap refuses its scratch. The corpus is unchanged either way.
function Vector.kmeans(corpus: Vector.Corpus, k: integer, opts?: Vector.KmeansOptions): ({Codec.Bytes}) | (nil, Failure)
  local o = opts or {}
  local centroids, why = corpus.handle:kmeans(k, o.seed or 1, o.iterations or 20)
  if centroids == nil then
    return nil, core_failure(assert(why))
  end
  return centroids
end

--- Returns the 1-based index of the centroid nearest `v` by inner product (the cluster to store a row under). Ties go
--- to the lower index. Raises if `centroids` is empty, if a centroid is not a vector of `v`'s length, or if `v` or a
--- centroid holds a number that is not finite. A sum past a float's range is recomputed in double, as `inner_product`
--- in SQL does.
function Vector.nearest(centroids: {Codec.Bytes}, v: Codec.Bytes): integer
  return assert(raw.nearest(centroids, v, 1)[1])
end

--- Returns the indexes of the `n` nearest centroids, nearest first (the probes of a query). Returns fewer when there
--- are fewer than `n` centroids.
function Vector.nearest_n(centroids: {Codec.Bytes}, v: Codec.Bytes, n: integer): {integer}
  return raw.nearest(centroids, v, n)
end

--- Returns an empty corpus of vectors with `dims` dimensions (1 to 16000), stored as `opts.storage` (`"f32"` by
--- default). Raises on an unknown storage.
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

--- Loads a corpus from a query whose rows each hold an integer id and a vector blob, in that order:
--- `Vector.load(db, "SELECT id, embedding FROM chunks")`. `opts` matches [`Vector.corpus`]. Returns `nil` and a
--- [`Failure`] (the database's own when the query fails) when:
---
--- - the query fails or yields no rows
--- - a row does not hold an integer id and a vector of the first row's length
--- - for `"f16"`, a vector holds a value `"f16"` cannot represent
function Vector.load(db: Sqlite.Handle, sql: string, values?: {Sqlite.Param},
                     opts?: Vector.CorpusOptions): (Vector.Corpus) | (nil, Failure)
  -- Raise on an invalid storage before opening a query, so the query cannot leak.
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
    return nil, Failure.new("the query returned no rows, so there are no dimensions to read")
  end
  return corpus
end

--- Loads a corpus from a query whose first column holds a packed block made by `vector_block`:
--- `Vector.load_blocks(db, "SELECT vectors FROM blocks")`. It reads a block per row and copies its buffers into the
--- corpus, which is much faster than loading one vector per row with [`Vector.load`]. The corpus takes its dimensions
--- from the first block, and its storage too unless `opts.storage` sets it. Every block must have those dimensions.
---
--- Returns `nil` and a [`Failure`] (the database's own when the query fails) when:
---
--- - the query fails or yields no rows
--- - a row does not hold a block (including NULL: a group with no vectors packs to NULL, so select
---   `WHERE vectors IS NOT NULL`)
--- - a block cannot be added (see [`Vector.Corpus.add_block`])
function Vector.load_blocks(db: Sqlite.Handle, sql: string, values?: {Sqlite.Param},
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
    return nil, Failure.new("the query returned no rows, so there are no dimensions to read")
  end
  return corpus
end

return Vector
