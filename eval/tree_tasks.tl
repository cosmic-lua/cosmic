--- The tasks of [`tree.tl`]: small fixes of cosmic that landed, each undone in the tree a run starts from. A task's
--- change is eval/testdata/files/tree-<name>/change.diff, and the tests in it grade the run, so a prompt says every
--- name, text and rule those tests hold the answer to, and not where in the tree the fault is.

local record TreeTasks
  record Task
    --- Its name, `tree-` before what it is about.
    name: string
    --- The pull request or commit it undoes.
    landed: string
    --- What is wrong, and what is right.
    about: string
  end
  all: {Task}
end

--- What every prompt says, before the fault and after it.
local HEAD <const> = "You are in a checkout of cosmic. Fix this in its source:\n\n"
local TAIL <const> = "\n\nAdd a test that fails without the fix. Run `bin/cosmic fix` on the files you changed, and the " ..
  "tests of what you changed, and stop once both pass. Do not commit, and open no pull request."

--- The whole prompt of `task`.
function TreeTasks.prompt(task: TreeTasks.Task): string
  return HEAD .. task.about .. TAIL
end

TreeTasks.all = {
  { name = "tree-cert-mode", landed = "4770980a", about = "`cosmic tailscale cert` writes a certificate chain and a " ..
      "key. Where the chain's file is there already, it is replaced and its mode set to 0644 again, though a person had " ..
      "closed it to 0600. A chain keeps the mode of the file it replaces, as other outputs of cosmic do. A new chain " ..
      "keeps the mode it has today, and the key is 0600 whatever was there. Leave the fields of the verb's `Io` record " ..
      "as they are: other tests build one." },
  { name = "tree-service-hosts", landed = "b0d81153", about = "`service_hosts` of cosmic.tailnet.admin fails on every " ..
      "Service of a real tailnet: the live API names each host by `nodeId`, and not by `stableNodeID`. Read `nodeId` " ..
      "alone. Also give each host a string field `configured`, the API's `configured` (`ready` once the host serves " ..
      "the Service), empty where the API does not say." },
  { name = "tree-invisible-names", landed = "6be9d287", about = "`cosmic archive list` and the response headers " ..
      "that `cosmic fetch` prints show names that a stranger chose. A right-to-left override (U+202E), another " ..
      "character that hides or reorders text, and a byte that is no UTF-8 reach the terminal as they are, so a name can " ..
      "read as another's. Write each byte of those as `\\xHH`, as the other verbs do: U+202E is `\\xE2\\x80\\xAE`. A " ..
      "character such as \u{E9} stays as it is." },
  { name = "tree-copy-into-itself", landed = "d5b8d4f8", about = "`Fs.copy_tree(from, to)` with a `to` two or more " ..
      "levels inside `from` copies its own copy again and again, until a path is too long, and leaves the deep tree " ..
      "behind. It must copy `from` once: the copy holds `from` as it was, without the copy itself. A copy that an " ..
      "earlier call left inside `from` is an ordinary directory, and is copied." },
  { name = "tree-ignore-stars", landed = "7a1280ae", about = "cosmic.git reads odd patterns of a `.gitignore` or " ..
      "`.gitattributes` line otherwise than git. A run of three stars or more that slashes or the pattern's ends bound " ..
      "must span directories as `**` does: `d/***/x` takes `d/x` and `d/a/b/x`. A pattern that is anchored (it has a `/` " ..
      "before its end) is compared byte for byte up to its first special character (`*`, `?`, `[` or a backslash), and " ..
      "only the rest is a glob, whose stars are then at its start: `a**/y` takes `ay` and `ab/c/y`, and not `b/y`, while " ..
      "`/s**` takes `sa` and what is in it. Where git ignores case, so does the first part. A pattern with no `/` stays " ..
      "a glob of the last name. A backslash that ends a pattern matches nothing." },
  { name = "tree-diff-names", landed = "f48895a3", about = "`diff` of a cosmic.git repository writes a file's name as it " ..
      "is, so a name with a newline forges a line of the diff. Write names as git does, on the `diff --git`, `---`, " ..
      "`+++` and `Binary files` lines. A name that holds a control byte, a double quote, a backslash or, unless the " ..
      "repository's `core.quotePath` is false, a byte past ASCII is in double quotes with its `a/` or `b/`, and those " ..
      "bytes are escaped as in C: `\\a \\b \\t \\n \\v \\f \\r`, `\\\"` and `\\\\`, and three octal digits for any " ..
      "other. On the `---` and `+++` lines alone, a tab follows a name that holds a space. `/dev/null` stays as it is." },
  { name = "tree-bounded-array", landed = "0bc668df", about = "In a generic function whose type parameter has a bound " ..
      "that is never nil (`T is Some`, `K is Key`), the checker takes an element of a `{T}` as one that may be nil where " ..
      "it knows better for a `{integer}`: `xs[i]` in `for i = 1, #xs do`, `xs[2]` after `if #xs >= 2 then`, also where " ..
      "`xs` is `{ ... }` of a `...: T`, and `xs[i]` after `if xs[i] ~= nil then`. Accept these for such a parameter. " ..
      "One with no bound may be nil, so its arrays stay as they are." },
  { name = "tree-compound-assign", landed = "7533e9c2", about = "`a += 1` is no statement of the language, and the " ..
      "parser's error does not help. Refuse it, at the operator, with the code `not_a_statement`, the words " ..
      "\"the language has no `+=`\" and a fix that is the assignment to write: \"write `a.n = a.n + 1`\". Do so for " ..
      "`+ - * / // % ^ .. | & << >>`, each before a `=`. A value of more than one token goes in parentheses: `a *= b + 1` " ..
      "gives \"write `a = a * (b + 1)`\". Where the target holds a call, a table or parentheses, or there are several " ..
      "values, the fix does not quote the source: it is the fixed words \"write the whole assignment, as " ..
      "`a = a + b`\", where only the operator is the one used (`f()[1] *= 2` gives `a = a * b`). A target such as " ..
      "`a[\"k\"]` is still written out. The parser goes on after it, so this is the only error of a file that is " ..
      "otherwise right." },
}

return TreeTasks
