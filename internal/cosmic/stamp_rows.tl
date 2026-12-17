--- The rows of a database its stamps are functions of, as SQL: what [`internal.build.stamp`] digests to bind a
--- database's stamps to its rows, and [`cosmic.store`] to check the binary's own ([`Store.stamped`]). Here so that
--- both read one text.

local record StampRows
  --- SQL for the rows of `tbl` (those `where` keeps, where given), each as `expr` reads it, in the order `order`
  --- names, joined by newlines: "" for none. What a digest of a database's rows hashes. The rows are ordered by a
  --- subquery the join reads in turn, not by an `ORDER BY` of the `group_concat` itself, which SQLite sorts in a
  --- temporary B-tree whatever order its scan gives: a table read by its primary key costs no sort, and the digest of
  --- the binary's own rows (`content`), which every process takes, in less than half the time (7.5 ms to 3.3 ms
  --- on the tool's own, 2026-12). The text is the same either way (internal/build/stamp_test.tl).
  joined: function(expr: string, tbl: string, order: string, where?: string): string

  --- One row of one column: the digest, in lower-case hex, of the rows of a database its stamps are functions of:
  --- which compiler compiled it and the runtime basis (`meta`), each module by its kind and the hash of its source,
  --- each declaration by its source, and what each module and declaration requires.
  content: string

  --- The `meta` row that binds a database's stamps to its rows: `content`'s digest when they were made.
  of: string
end

function StampRows.joined(expr: string, tbl: string, order: string, where?: string): string
  return "coalesce((SELECT group_concat(x, char(10)) FROM (SELECT " .. expr .. " AS x FROM " .. tbl ..
    (if where ~= nil then " WHERE " .. where else "" end) .. " ORDER BY " .. order .. ")), '')"
end

local joined = StampRows.joined

StampRows.content = "SELECT lower(hex(sha256(" ..
  joined("key || '=' || value", "meta", "key", "key IN ('compiled_by', 'runtime_basis')") .. " || char(10, 10) || " ..
  joined("path || ' ' || kind || ' ' || hex(source_hash)", "modules", "path") .. " || char(10, 10) || " ..
  joined("path || ' ' || requires", "imports", "path, requires") .. " || char(10, 10) || " ..
  joined("path || ' ' || requires", "decl_imports", "path, requires") .. " || char(10, 10) || " ..
  joined("path || ' ' || hex(sha256(inflate(source)))", "decls", "path") .. ")))"

StampRows.of = "stamp_of"

return StampRows
