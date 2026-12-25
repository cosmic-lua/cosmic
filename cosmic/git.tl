--- A git repository read and written in place, with no `git` program
--- and no libgit2: the object store (loose objects and packs, deltas
--- resolved), refs (loose and packed), the index, and the write side:
--- files staged and committed, branches made, merged and rebased, and
--- linked worktrees.
---
---     local Git = require("cosmic.git")
---     local repo = assert(Git.open("."))
---     assert(repo:add({"README.md"}))
---     local oid = assert(repo:commit({ message = "Say hello" }))
---
--- What it refuses rather than gets wrong: SHA-256 repositories, the
--- reftable ref store, a split or sparse index, and any repository
--- extension it does not know. Every object it reads is hashed and
--- checked against the name it was asked for. [`Repo.push`] and
--- [`Repo.fetch`] reach a remote over smart HTTP, or by a [`Git.Carrier`]
--- where a program cannot speak that. [`Git.init`] makes a repository and
--- [`Git.clone`] a copy of a remote's.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Merge = require("cosmic.merge")
local Proc = require("cosmic.proc")
local Rand = require("cosmic.rand")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local sums = require("internal.cosmic.compress")
local deltas = require("internal.cosmic.delta")
local PackIndex = require("internal.cosmic.git_pack_index")
local Heap = require("internal.cosmic.heap")
local HeldTree = require("internal.cosmic.held_tree")
local RelativeName = require("internal.cosmic.relative_name")
local Wasm = require("internal.cosmic.wasm")

local record Git
  --- What an object is.
  enum Kind
    "commit"
    "tree"
    "blob"
    "tag"
  end

  --- One object of the store, as its bytes: what `git cat-file -p`
  --- shows for a blob.
  record Object
    --- Its name: 40 lowercase hex digits.
    oid: string
    --- What the object is.
    kind: Kind
    --- Its bytes, without the `<kind> <size>\0` header.
    data: string
  end

  --- Who wrote or committed a change, and when.
  record Person
    --- The name, `Ada Lovelace`.
    name: string
    --- The address, without the angle brackets.
    email: string
    --- Unix epoch seconds.
    time: integer
    --- The offset from UTC as git writes it: `+0000`, `-0800`.
    tz: string
  end

  --- A commit, parsed.
  record Commit
    --- Its name: 40 lowercase hex digits.
    oid: string
    --- The oid of its tree.
    tree: string
    --- The oids of its parents, first parent first; none for a root.
    parents: {string}
    --- Who wrote the change.
    author: Person
    --- Who made the commit.
    committer: Person
    --- The message, its trailing newline kept.
    message: string
  end

  --- One entry of a tree.
  record TreeEntry
    --- The mode as git writes it: `100644`, `100755`, `120000` (a
    --- symbolic link), `160000` (a submodule) or `40000` (a tree).
    mode: string
    --- The entry's name in its tree: one path part, no `/`.
    name: string
    --- The oid of the blob, tree or submodule commit it names.
    oid: string
  end

  --- How a path differs between two sides.
  enum ChangeKind
    "added"
    "modified"
    "deleted"
    --- A file that became a symbolic link, or the other way.
    "typechange"
  end

  record Change
    --- The path from the top of the worktree, with `/` between parts.
    path: string
    --- How it differs.
    kind: ChangeKind
  end

  --- What `git status -uall` reports.
  record Status
    --- The branch HEAD names, `main` for `refs/heads/main`; nil when
    --- HEAD is detached.
    branch?: string
    --- HEAD's commit; nil before the first commit.
    head?: string
    --- HEAD's tree against the index: what a commit would record.
    staged: {Change}
    --- The index against the worktree: what `add` would stage. A file
    --- `git add -N` named is "added".
    unstaged: {Change}
    --- Paths with conflicts left by a merge.
    unmerged: {string}
    --- Files in the worktree that are not in the index and that no
    --- ignore rule (`.gitignore`, `info/exclude`, `core.excludesFile`)
    --- excludes, sorted, each file named as `git status -uall` names
    --- it. A nested repository is named once, as `dir/`.
    untracked: {string}
    --- Tracked files whose changes it cannot tell. A file's attributes may
    --- ask for a conversion git would run on the way in, which this module
    --- does not: a clean filter such as LFS, ident, a working-tree encoding,
    --- a line-ending conversion of a file with a carriage return. Or it is
    --- larger than 256 MiB, and the index does not record another size.
    --- They are left out of `unstaged`, and `add` refuses them.
    filtered: {string}
  end

  record OpenOptions
    --- Read none of GIT_DIR, GIT_WORK_TREE and GIT_INDEX_FILE.
    plain?: boolean
  end

  record RemoveOptions
    --- Remove the worktree even with changed or untracked files in it.
    force?: boolean
  end

  record AddOptions
    --- How long the call may take: once it passes, `add` fails with kind
    --- "timeout". It is looked at before each path and each attributes
    --- rule, so a call that reads and stores one file may end
    --- late; it then fails too, with nothing staged.
    timeout_ns?: integer
  end

  record CommitOptions
    --- The message. A newline is added if it lacks one.
    message: string
    --- Defaults to `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL` and
    --- `GIT_AUTHOR_DATE`, then to `user.name` and `user.email` in the
    --- config, at the current time in the local zone (`TZ`, else the host's).
    author?: Person
    --- As `author`, from the `GIT_COMMITTER_*` variables.
    committer?: Person
    --- Commit even when the tree is the parent's.
    allow_empty?: boolean
  end

  record LogOptions
    --- Where to start: anything `rev` reads. Default HEAD.
    from?: string
    --- The most commits to return. Default all.
    limit?: integer
    --- Commits left out with all they reach, each anything `rev` reads, as
    --- `git log HEAD ^main` leaves out what main has. A clock skew can leave
    --- in a commit that one of them reaches.
    without?: {string}
  end

  --- One ref [`Repo.push`] sets on the remote.
  record Update
    --- The remote's ref, in full: `refs/heads/feature`.
    ref: string
    --- The commit to set it to: anything `rev` reads.
    new: string
    --- The oid the remote's ref must have now, or nil when the ref must
    --- not exist: the push is refused when the remote's ref moved. Like
    --- `git push --force-with-lease`, `new` need not descend from `old`.
    old?: string
  end

  --- What a remote holds, as a [`Carrier`] tells it.
  record RemoteRefs
    --- Each ref's oid, by full name (`refs/heads/main`).
    refs: {string:string}
    --- The branch its HEAD names, `refs/heads/main`.
    head?: string
  end

  --- What [`Repo.fetch`] asks a [`Carrier`] for.
  record Wanted
    --- The commits to bring, each one [`Carrier.refs`] named or a hash the caller asked for.
    wants: {string}
    --- How many commits of history from each want, as `git fetch --depth`; nil for all the store lacks.
    depth?: integer
    --- The commits the store's history is cut at: their parents are not wanted, unless `depth` reaches past them.
    cuts: {string:boolean}
    --- Whether the store holds a commit with all it reaches, so its history is not wanted.
    has_history: function(oid: string): boolean
    --- Whether the store holds an object, so it is not wanted again.
    has: function(oid: string): boolean
  end

  --- What a [`Carrier`] brought.
  record Carried
    --- The objects, each once. Their names are not taken on trust: each is hashed here.
    objects: {Carried.Item}
    --- With a `depth`: the commits the history is now cut at.
    cut: {string}
    --- With a `depth`: the commits it was cut at, whose parents came now.
    uncut: {string}

    --- An object's kind and bytes.
    record Item
      --- What the object is.
      kind: Kind
      --- Its bytes.
      data: string
    end
  end

  --- What carries objects and refs to and from a remote in place of smart
  --- HTTP: another way into the same repository, such as a host's own API
  --- ([`cosmic.github_carrier`]). What it brings is checked as a pack from
  --- a git server is.
  interface Carrier
    --- The remote's refs.
    refs: function(Carrier): (RemoteRefs) | (nil, Failure)
    --- Brings the objects `wanted` asks for.
    bring: function(Carrier, wanted: Wanted): (Carried) | (nil, Failure)
    --- Puts the objects `oids` names, read from `repo`, on the remote, and then sets `update.ref`
    --- from `update.old` to `update.new`, only where the remote's ref can still move so.
    --- `oids` holds a commit after its parents, and a tree and a blob after the first commit that has it.
    send: function(Carrier, repo: Repo, oids: {string}, update: Update): (true) | (nil, Failure)
  end

  record PushOptions
    --- Sent with each request, as `Authorization`.
    headers?: {string:string}
    --- How long each of the two requests may take.
    timeout_ns: integer
    --- Reaches the remote in place of smart HTTP, with one update a push. `headers`, `classical` and
    --- `timeout_ns` are then its own affair.
    carrier?: Carrier
    --- True to take a server that offers no hybrid ML-KEM key exchange,
    --- as [`Http.Options.classical`] does: false by default.
    classical?: boolean
    --- For tests: the server's two replies, as [`Http.Options.script`].
    script?: {string}
    --- For tests with a `script`: what each request wrote is appended.
    sent?: mut {string}
  end

  --- Which tags [`Repo.fetch`] brings: see [`FetchOptions.tags`].
  enum FetchTags
    "follow"
    "all"
    "none"
  end

  record FetchOptions
    --- Sent with each request, as `Authorization`: none for a public repository.
    headers?: {string:string}
    --- How long each request may take: two, or a third for what
    --- [`Repo.fetch`] asks for again.
    timeout_ns: integer
    --- Reaches the remote in place of smart HTTP: `headers`, `classical` and
    --- `timeout_ns` are then its own affair.
    carrier?: Carrier
    --- True to take a server that offers no hybrid ML-KEM key exchange,
    --- as [`Http.Options.classical`] does: false by default.
    classical?: boolean
    --- The remote whose tracking refs a fetched branch sets: `origin` sets
    --- `refs/remotes/origin/main` for `refs/heads/main`. None are set where nil.
    remote?: string
    --- Bounds, lower than the defaults, for the pack the remote sends: see
    --- [`PackLimits`]. The 1 GiB of the reply read before it stays. The
    --- reply goes to a file no path names as it comes, in the store's
    --- pack directory, and is held once, as one string, when it is kept.
    limits?: PackLimits
    --- Cuts the fetched history at this many commits from each ref, as
    --- `git fetch --depth` does: the store becomes shallow, and its
    --- `shallow` file names the cut commits. On a shallow store a larger
    --- depth deepens the history. At least 1; nil fetches all history.
    depth?: integer
    --- Which tags come too, each set at `refs/tags/<name>`: `"follow"`,
    --- each tag the remote has on an object the fetch brought, as `git
    --- fetch` does by default; `"all"`, every tag the remote has, as
    --- `--tags` does; `"none"`, as `--no-tags`. nil is `"follow"` with
    --- `remote` and `"none"` without it. A tag the store has at another
    --- object stays there, and [`Fetched.held`] names it.
    tags?: FetchTags
    --- With `remote` and `refs/heads/*` among the refs: removes each of the
    --- remote's tracking refs whose branch is gone from the remote, as
    --- `git fetch --prune` does.
    prune?: boolean
    --- For tests: the server's replies in turn, as [`Http.Options.script`].
    script?: {string}
    --- For tests with a `script`: what each request wrote is appended.
    sent?: mut {string}
  end

  --- What [`Git.clone`] takes beyond where from and where to.
  record CloneOptions
    --- Sent with each request, as `Authorization`: none for a public repository.
    headers?: {string:string}
    --- How long each request may take.
    timeout_ns: integer
    --- As [`FetchOptions.classical`].
    classical?: boolean
    --- As [`FetchOptions.carrier`].
    carrier?: Carrier
    --- As [`FetchOptions.limits`].
    limits?: PackLimits
    --- The branch to check out (`main`): the one the remote's HEAD names where nil.
    branch?: string
    --- Cuts the history at this many commits, and brings the one branch alone, as `git clone --depth` does.
    depth?: integer
    --- For tests: as [`FetchOptions.script`].
    script?: {string}
    --- For tests with a `script`: as [`FetchOptions.sent`].
    sent?: mut {string}
  end

  --- Bounds lower than the ones [`Repo.index_pack`] keeps a pack to, for a
  --- caller that expects less (each nil keeps the default; one above the
  --- default is held to it).
  record PackLimits
    --- The most objects the pack may hold: 2097152 by default.
    objects?: integer
    --- The most bytes its entries may expand to: 2 GiB by default.
    inflated?: integer
    --- The most bytes of objects it may make, whole or from deltas: 8 GiB by default.
    resolved?: integer
    --- The most bytes of bases one delta chain may hold at once: 1 GiB by default.
    live?: integer
    --- The most bytes of entries kept inflated from the pass that checks
    --- them to the one that resolves them: 64 MiB by default. Each entry
    --- past it is inflated again, which costs time and not memory.
    kept?: integer
  end

  --- What git's config names on the file system ([`Git.config_paths`]).
  record ConfigPaths
    --- Each config file asked for and each that one of them includes,
    --- whether it is there or not.
    files: {string}
    --- Each value of `core.hooksPath`, `~/` read as HOME: git takes a
    --- relative one from the top of the worktree, or in a bare repository
    --- from its own directory.
    hooks: {string}
    --- Each value of `core.worktree`: git takes a relative one from the
    --- repository's own directory.
    worktrees: {string}
  end

  --- What [`Repo.fetch`] brought.
  record Fetched
    --- Each ref asked for, by its full name on the remote (`HEAD` as the
    --- branch it names there), and the commit it is at.
    refs: {string:string}
    --- The branch the remote's HEAD names, `refs/heads/main`; nil when it
    --- names none or does not say.
    head?: string
    --- How many objects the remote sent: 0 when the store held every one.
    objects: integer
    --- Each tag the fetch set, by full name, at its object.
    tags: {string:string}
    --- Each tag left where the store had it, at another object than the
    --- remote's, by full name.
    held: {string}
    --- Each tracking ref `prune` removed, by full name.
    pruned: {string}
  end

  --- An open repository. Each method reads the files it needs when it
  --- runs, so it sees what other programs wrote meanwhile.
  interface Repo
    --- The directory of the repository's own files (HEAD, index).
    gitdir: string
    --- The directory of what worktrees share (objects, refs, config):
    --- `gitdir` itself, except in a linked worktree.
    commondir: string
    --- The top of the worktree.
    worktree: string

    --- The object `oid` names, or nil and a Failure.
    read: function(Repo, oid: string): (Object) | (nil, Failure)
    --- Whether the store holds `oid`.
    has: function(Repo, oid: string): boolean
    --- Who a commit made now names as its `role`, `"author"` or `"committer"`: from `GIT_AUTHOR_NAME` and its like, or
    --- the config.
    identity: function(Repo, role: string): (Person) | (nil, Failure)
    --- The commit `oid` names, parsed.
    commit_info: function(Repo, oid: string): (Commit) | (nil, Failure)
    --- The entries of the tree `oid` names, in the tree's order.
    tree: function(Repo, oid: string): ({TreeEntry}) | (nil, Failure)
    --- The oid a revision names: `HEAD`, a branch or tag (`main`,
    --- `refs/heads/main`), 4 to 40 hex digits, each followed by any
    --- number of `^`, `^N`, `~` and `~N`.
    rev: function(Repo, spec: string): (string) | (nil, Failure)
    --- HEAD's commit, or false before the first commit.
    head: function(Repo): (string | false) | (nil, Failure)
    --- The ref HEAD names, `refs/heads/main`; false when detached.
    head_ref: function(Repo): (string | false) | (nil, Failure)
    --- Commits newest first by committer time, as `git log` lists them.
    log: function(Repo, opts?: LogOptions): ({Commit}) | (nil, Failure)
    --- The oid of a best common ancestor of the commits `a` and `b` name (each
    --- as `rev` reads it), as `git merge-base a b` names one: false when they
    --- share none. Where several are equally good (criss-cross merges) it is
    --- the one newest by committer time. A shallow clone's cut-off commits
    --- have no parents here, as in `log`.
    merge_base: function(Repo, a: string, b: string): (string | false) | (nil, Failure)
    --- Whether the repository is a shallow clone, as
    --- `git rev-parse --is-shallow-repository`.
    shallow: function(Repo): boolean
    --- Every file under the tree of the commit `rev` names, by path from the
    --- top: a [`TreeEntry`] whose `name` is the whole path (`a/b.txt`) and whose
    --- `mode` is that of a blob (`100644`, `100755`), a link (`120000`) or a
    --- submodule (`160000`); trees are entered, not listed.
    files: function(Repo, rev: string): ({string:TreeEntry}) | (nil, Failure)
    --- What `git status -uall` reports.
    status: function(Repo): (Status) | (nil, Failure)
    --- The untracked paths the worktree's own `.gitignore` files ignore, as
    --- `git ls-files --others --ignored --exclude-per-directory=.gitignore
    --- --directory` lists them: files by their path from the top, and
    --- directories, which are listed whole and not entered, as `dir/`.
    --- No `info/exclude`, `core.excludesFile` or global rule is read, and a
    --- nested repository is not entered; the configuration's `core.ignorecase`
    --- is read from the repository's own files, so a user's global setting changes nothing. Sorted.
    ignored: function(Repo): ({string}) | (nil, Failure)
    --- A unified diff of the worktree against HEAD, as `git diff HEAD` writes
    --- it, for each changed path (those of `paths` where given: a path, or a
    --- directory for all the changed paths under it; all changes where none):
    --- `diff --git`, the `new file mode`, `deleted file mode` or `old mode` and
    --- `new mode` lines, `index` with abbreviated oids, and the hunks. A new or
    --- deleted file with no lines has no hunks, a link is the text of its target,
    --- a submodule is a `Subproject commit` line, and a binary file is
    --- `Binary files a/p and b/p differ`. A type change is a deletion and then an
    --- addition. A name with a control byte, a quote, a backslash or
    --- (`core.quotePath`, true by default) a byte past ASCII is in double
    --- quotes, escaped as in C. Untracked files are not in it.
    diff: function(Repo, paths?: {string}): (string) | (nil, Failure)
    --- Stages files as `git add` does: each path, from the top of the
    --- worktree, is a file or a symbolic link to record, or a path no
    --- longer there to record as deleted: so each path `status` lists may be
    --- given, a file's where a directory or a link to one now stands too,
    --- but for a nested repository. Any other directory is refused, and so is
    --- a file larger than 256 MiB, or one that an attributes file past 1 MiB
    --- may say something of. A failure changes nothing in the index.
    add: function(Repo, paths: {string}, opts?: AddOptions): (true) | (nil, Failure)
    --- Writes the index as a tree and returns its oid.
    write_tree: function(Repo): (string) | (nil, Failure)
    --- Commits the index on top of HEAD, moves HEAD's branch (or a
    --- detached HEAD) to the new commit, and writes its reflogs.
    --- Returns the new commit's oid. Refused while git is in the middle of a
    --- merge, a cherry-pick or a revert, which git's own commit ends. No
    --- hook runs and nothing is signed.
    commit: function(Repo, opts: CommitOptions): (string) | (nil, Failure)
    --- The value of the ref `name` itself, loose or packed: an oid,
    --- `ref: <name>` for a symbolic ref (`refs/remotes/origin/HEAD`), which
    --- is not followed, or false when it does not exist.
    ref_value: function(Repo, name: string): (string | false) | (nil, Failure)
    --- The URL of the remote `name` (`origin`) to push to: its last
    --- `pushurl`, else its first `url`; nil when the config has neither. As git
    --- rewrites it: the longest `url.<base>.pushInsteadOf` that starts a
    --- `url` puts `<base>` in its place, else the longest
    --- `url.<base>.insteadOf` does; a `pushurl` takes `insteadOf` alone.
    remote_url: function(Repo, name: string): string?
    --- The URL of the remote `name` to fetch from: its first `url`, rewritten by
    --- the longest `url.<base>.insteadOf` that starts it; nil when the
    --- config has none.
    fetch_url: function(Repo, name: string): string?
    --- A pack (version 2) of the objects the commits `tips`
    --- (each as `rev` reads it) reach and the commits `haves` do not,
    --- with how many objects it holds. Each have must be a commit or
    --- tag the store holds. An object a have's commit holds at the same
    --- path is left out, so a pack may hold objects the haves reach
    --- elsewhere, but it holds every object they do not. An object a pack
    --- of the store holds goes as it is stored there, checked: a delta
    --- too, where its base is in the new pack. The others go whole.
    pack: function(Repo, tips: {string}, haves: {string}): (string, integer) | (nil, Failure)
    --- Sets refs of the repository at `url` (`https://host/owner/repo.git`)
    --- as `git push` does over smart HTTP: it reads the remote's refs,
    --- refuses an update whose `old` is not what the remote has, sends
    --- the commits the remote lacks, and returns true when the remote
    --- set every ref. An update the remote already has is skipped, so a
    --- push tried again is done. Several updates are set all or none,
    --- and a remote without `atomic` is refused them. A URL with
    --- credentials in it is refused: they go in `opts.headers`, which
    --- no error names. It does not delete refs, push tags, follow
    --- redirects, or push to a shallow remote.
    push: function(Repo, url: string, updates: {Update}, opts: PushOptions): (true) | (nil, Failure)
    --- The refs of the repository at `url` as a push sees them (its first
    --- request, which `push` makes too): full ref name to oid, so a caller
    --- learns before pushing whether a branch exists and where. Refused as
    --- `push` refuses a URL with credentials, a status of 401, 403 or 404
    --- ("refused the credentials, or there is no such repository (status
    --- N)"), a redirect, and a server that is no smart-HTTP receive-pack.
    --- `opts.script` and `opts.sent` serve this one request.
    remote_refs: function(Repo, url: string, opts: PushOptions): ({string:string}) | (nil, Failure)
    --- Reads refs of the repository at `url` and the objects they reach
    --- that the store lacks, as `git fetch` does over smart HTTP (protocol
    --- version 0, no side band): each of `refs` is a full ref name,
    --- `HEAD`, a pattern `refs/heads/*` (each ref the remote has beneath
    --- `refs/heads/`), or a commit's full hash (none means `HEAD`). A ref
    --- the remote lacks is refused, and so is a hash the remote neither
    --- advertises nor serves (`allow-reachable-sha1-in-want`). The pack the
    --- remote sends is checked and kept with its index under
    --- `objects/pack`, as `git index-pack` keeps it. With `opts.remote`, each
    --- fetched branch moves its tracking ref, as a forced refspec does.
    --- `opts.depth` cuts the history, `opts.tags` brings tags and
    --- `opts.prune` drops tracking refs of gone branches. A shallow store
    --- says so to the remote; a shallow remote's cut commits that the fetch
    --- brings become cut in the store too. A URL with credentials in it is
    --- refused, as `push` refuses it. A reply is checked before its
    --- pack is kept, and a pack once kept stays: another process may have
    --- kept the same one. Everything a tip reaches is in the store before
    --- a ref moves to it, as `git fetch` checks: what a ref of the store
    --- reaches is taken for whole, and the rest is read, all of it in a
    --- store with no ref. Where a part is missing, the pack is not kept and
    --- the remote is asked once more, for all that no ref reaches. A failure
    --- while refs move (a tracking ref, a tag) leaves the refs moved before
    --- it. A tag whose object the remote does not send (one without
    --- `include-tag`) is not followed. Where the store lacks a part of what
    --- one of the followed tags reaches, none is set of those on an object
    --- it had before: `tags = "all"` asks for each.
    fetch: function(Repo, url: string, refs: {string}, opts: FetchOptions): (Fetched) | (nil, Failure)
    --- Keeps `pack` (version 2 or 3, its trailing checksum checked) in the
    --- store with an index of version 2: every delta is resolved and every
    --- object named, each against its bytes. Refused, with nothing kept:
    --- a delta whose base is not in the pack (a thin pack, which git also
    --- refuses to keep), an object a commit, tree or tag of the pack names
    --- that neither it nor the store holds (a submodule's commit and a
    --- shallow commit's parents aside), an object held twice, more than
    --- 2097152 objects, a delta chain deeper than 4095, entries that expand to more than 2 GiB, objects that
    --- come to more than 8 GiB, or one chain's bases holding more than
    --- 1 GiB at once, or past what `limits` lowers those bounds to. The
    --- number of objects.
    index_pack: function(Repo, pack: string, limits?: PackLimits): (integer) | (nil, Failure)
    --- Moves HEAD's branch (or a detached HEAD) forward to the commit
    --- `rev` names, as `git merge --ff-only` does, and makes the index and
    --- the worktree its tree's: refused unless HEAD's commit is an ancestor
    --- of it, when a tracked file has changes, staged or not, when an
    --- untracked file is in the way, or when a submodule changes. Each
    --- worktree file is written beneath the worktree by [`Fs.Dir`], never
    --- through a link. The index's lock and the branch's are held from
    --- before the first change to the last, the index committed before
    --- the branch, as git does: either
    --- held by another program refuses it, with nothing changed. The new
    --- commit's oid; HEAD's own when it is there.
    fast_forward: function(Repo, rev: string, who?: Person): (string) | (nil, Failure)
    --- Makes the branch `name` (`refs/heads/name`) at HEAD's commit and
    --- moves HEAD to it, as `git switch -c name` does: the index and the
    --- worktree are left as they are, and both reflogs are written. A
    --- branch that exists, or HEAD before the first commit, is refused.
    --- The reflogs name `who`, by default the committer `commit` names.
    branch: function(Repo, name: string, who?: Person): (true) | (nil, Failure)
    --- Moves HEAD to the branch `name`, and the index and the worktree to
    --- its commit's files, as `git switch name` does. Where there is no such
    --- branch but `refs/remotes/origin/name` is there, the branch is made at
    --- it, with `origin`'s as its upstream where the config names none. Refused as [`fast_forward`]
    --- refuses, so with any change to a tracked file, which git would carry
    --- over where it can, and where another worktree has the branch.
    switch: function(Repo, name: string, who?: Person): (true) | (nil, Failure)
    --- Merges the commit `rev` names into HEAD's, as `git merge` does, and
    --- makes the index and the worktree the result. Returns HEAD's commit
    --- and what was done: `up to date` (HEAD has `rev`), `fast-forward`
    --- (as [`fast_forward`]) or `merge`, a commit of both as parents and the
    --- message `Merge <rev>`, its files merged path by path: a change on
    --- one side is kept, a file both changed is merged as [`Merge.three`]
    --- does, and added files, deleted files and mode changes are taken. A
    --- file one side renamed (the same blob, or at least half its lines, at
    --- a new path) takes the other side's change at its new path.
    --- `ORIG_HEAD` names where HEAD was, as git keeps it.
    --- Refused, with nothing changed, when a tracked file has changes,
    --- staged or not, when an untracked file is in the way, when a
    --- submodule changes, when another program holds the index's lock or
    --- the branch's (held, as by [`fast_forward`], to the end), or when
    --- the sides conflict (text that does not merge, a binary file, a
    --- link, a deletion against a change): the message lists the paths. `who` is the committer, by default the one
    --- `commit` names.
    merge: function(Repo, rev: string, who?: Person): (string, string) | (nil, Failure)
    --- Replays the commits HEAD has and `onto` names lacks on top of it, as
    --- `git rebase` does, each with its author and message, and moves
    --- HEAD's branch to the last: HEAD's commit and `up to date`,
    --- `fast-forward` or `rebase`. A commit whose change is already in
    --- `onto` is dropped; one that was empty to begin with is kept. Renames
    --- are followed as `merge` follows them, each commit is made at the
    --- time it is replayed, `ORIG_HEAD` names where HEAD was, and the
    --- reflogs say `rebase (finish): <branch> onto <commit>`. Refused, and nothing changed, on the conditions
    --- `merge` refuses, when a replayed commit conflicts (the message names
    --- it and its paths), or when HEAD's commits include a merge.
    rebase: function(Repo, onto: string, who?: Person): (string, string) | (nil, Failure)
    --- The linked worktrees of the repository, as `git worktree list`
    --- names them but for the main one, by name.
    worktrees: function(Repo): ({Worktree}) | (nil, Failure)
    --- Adds a linked worktree at `path`, detached at the commit `rev`
    --- names, as `git worktree add --detach path rev` does: its files
    --- under `worktrees/<name>` of the common directory (`HEAD`,
    --- `commondir`, `gitdir`, the index), `path/.git` naming them, and
    --- the commit's files written as [`fast_forward`] writes them. `path`
    --- must not exist, or be an empty directory; one a worktree already
    --- names is refused (prune it first). A failure takes out what it
    --- made. The new worktree, open.
    worktree_add: function(Repo, path: string, rev: string): (Repo) | (nil, Failure)
    --- Removes the linked worktree at `path` and its files, as `git
    --- worktree remove` does. Refused: a path no worktree of the
    --- repository is at, a locked worktree, and, unless `opts.force`, one with
    --- changes to tracked files or untracked files.
    worktree_remove: function(Repo, path: string, opts?: Git.RemoveOptions): (true) | (nil, Failure)
    --- Takes out the files of each linked worktree whose directory is
    --- gone, as `git worktree prune` does; a locked one stays. The names
    --- of those taken out.
    worktree_prune: function(Repo): ({string}) | (nil, Failure)
  end

  --- A linked worktree, as [`Repo.worktrees`] lists it.
  record Worktree
    --- Its name: its directory under `worktrees` of the common directory.
    name: string
    --- That directory, which holds its HEAD and index.
    gitdir: string
    --- The top of the worktree, from the `gitdir` file; nil where the
    --- file names none.
    path?: string
    --- Why it is locked (`git worktree lock`), "" for no reason; nil
    --- when it is not.
    locked?: string
  end
end

--- What a function of this module returns when it refuses what it
--- read or was asked: nil and a Failure of `why` under the module's
--- name. A failure it met (a read's, a write's) is passed on as it is.
local refuse <const> = Failure.refuser("git")

local ZERO_OID <const> = string.rep("0", 40)
--- The most deltas one object may stand on: git's own default depth is
--- 50, and pack-objects writes at most 4095.
local MAX_DELTA_DEPTH <const> = 4095
--- The most directories deep a tree or an index's cache tree may go: a
--- path of 4096 bytes, the longest a system takes, has no more.
local MAX_TREE_DEPTH <const> = 2048
--- The most bytes one object may expand to: a small zlib stream or
--- delta can claim far more than it holds.
local MAX_OBJECT <const> = 1 << 28
--- The most bytes of resolved pack objects kept for delta bases.
local CACHE_BYTES <const> = 1 << 26
local NS <const> = Clock.seconds(1)
local U32 <const> = 0xFFFFFFFF

local KINDS: {integer:Git.Kind} = { [1] = "commit", [2] = "tree", [3] = "blob", [4] = "tag" }
local KIND_NAMES: {string:Git.Kind} = { commit = "commit", tree = "tree", blob = "blob", tag = "tag" }

--- The raw (20-byte) form of a hex oid already checked by [`is_oid`].
local function raw_of(oid: string): string
  return Codec.unhex(oid)!
end

--- Whether `name` is a ref name git accepts (check-ref-format): HEAD,
--- or under refs/ with no `..`, `@{`, empty or dot-led part, `.lock`
--- part end, control byte or any of ` ~^:?*[\`. A branch's is
--- `refs/heads/<branch>`.
---
---     print(Git.valid_ref("refs/heads/topic"), Git.valid_ref("refs/heads/a..b"))
function Git.valid_ref(name: string): boolean
  if name == "HEAD" then return true end
  if name:find("^refs/") == nil or name:sub(-1) == "/" or name:sub(-1) == "." then return false end
  if name:find("..", 1, true) ~= nil or name:find("@{", 1, true) ~= nil or name:find("//", 1, true) ~= nil then
    return false
  end
  if name:find("[%z\1-\31\127 ~%^:%?%*%[\\]") ~= nil then return false end
  for part in name:gmatch("[^/]+") do
    if part:sub(1, 1) == "." or part:sub(-5) == ".lock" then return false end
  end
  return true
end

local valid_ref <const> = Git.valid_ref

--- Whether the last part of `path` is `.gitmodules` in a spelling a
--- case-folding, HFS+ or NTFS file system reads as it: NTFS short names
--- included, "gitmod~1" to "gitmod~4" and the hashed "gi7eba~N" form
--- git's is_ntfs_dotgitmodules names.
local function is_gitmodules(path: string): boolean
  local name = RelativeName.folded((path:gsub("^.*/", "")))
  if name == ".gitmodules" or name:find("^gitmod~[1-4]$") ~= nil then return true end
  if #name > 8 then return false end
  local stem, number = name:match("^([^~]+)~([1-9]%d*)$")
  if stem == nil or number == nil or #stem > 6 then return false end
  return ("gi7eba"):sub(1, #stem) == stem
end

--- Why git would refuse `path` as an index path (verify_path), or nil:
--- empty parts, `.` or `..`, `.git` in any spelling a case-folding,
--- HFS+ or NTFS file system reads as it, a NUL, or a backslash, which
--- Windows and the tools that map it read as a directory separator.
local function path_trouble(path: string): string?
  if path == "" then return "an empty path names no file" end
  if path:find("%z") ~= nil then return "path holds a NUL" end
  if path:find("\\", 1, true) ~= nil then return "path holds a backslash" end
  if path:sub(1, 1) == "/" or path:sub(-1) == "/" or path:find("//", 1, true) ~= nil then
    return "path holds an empty part"
  end
  -- Only a part that starts with ".", "g" or "G", or with a code point
  -- HFS+ ignores (all past ASCII), can be ".", ".." or fold to ".git"
  -- or "git~1": a path with none is looked at no further, as most are.
  if path:find("^[%.gG\128-\255]") == nil and path:find("/[%.gG\128-\255]") == nil then
    return nil
  end
  for part in path:gmatch("[^/]+") do
    local c = part:byte(1)!
    if c == 46 or c == 103 or c == 71 or c >= 128 then
      if part == "." or part == ".." or RelativeName.is_git(part) then
        return "path holds a \"" .. part .. "\" part"
      end
    end
  end
  return nil
end

local function is_oid(s: string): boolean
  return #s == 40 and s:find("^[0-9a-f]+$") ~= nil
end

--- The hex name of an object, hashed with collision detection, as git
--- does: nil and a Failure for an object that holds a block of a known
--- SHA-1 collision attack, which could share its name with another.
local function name_of(kind: string, data: string): (string) | (nil, Failure)
  local digest, trouble = Hash.sha1dc(kind .. " " .. tostring(#data) .. "\0", data)
  if digest == nil then return nil, Failure.within(trouble, "git: a " .. kind .. " object") end
  return Codec.hex(digest)
end

------------------------------------------------------------------
-- config
------------------------------------------------------------------

--- The Lua pattern class of each POSIX class a bracket may name, as
--- `[[:digit:]]`.
local POSIX_CLASSES <const>: {string:string} = {
  alnum = "%w", alpha = "%a", blank = "[ \t]", cntrl = "%c", digit = "%d", graph = "%g", lower = "%l",
  print = "[%g ]", punct = "%p", space = "%s", upper = "%u", xdigit = "%x",
}

--- Whether the bracket of the glob `p` that opens at `open` takes the character `ch`, and the position after its end:
--- 0 for one left open, or with an unknown POSIX class.
local function bracket_takes(p: string, open: integer, ch: string, fold: boolean): boolean, integer
  local i = open + 1
  local negate = p:sub(i, i) == "!" or p:sub(i, i) == "^"
  if negate then i = i + 1 end
  local matched = false
  local first = true
  -- The character a `-` after it makes a range from: none after a range or a class.
  local prev: string? = nil
  -- The next `]` from where a class was last looked for: each part of the pattern is searched for one once.
  local close = 0
  while i <= #p do
    local a = p:sub(i, i)
    if a == "]" and not first then return ch ~= "/" and matched ~= negate, i + 1 end
    first = false
    local named = a == "[" and p:sub(i + 1, i + 1) == ":"
    if named and close < i + 2 then
      local found = p:find("]", i + 2, true)
      if found == nil then return false, 0 end
      close = found
    end
    -- As git: a class ends at the first `]`, which a `:` must stand before; else the `[` stands for itself.
    if named and close > i + 2 and p:sub(close - 1, close - 1) == ":" then
      local class = POSIX_CLASSES[p:sub(i + 2, close - 2)]
      if class == nil then return false, 0 end
      -- Under ignorecase git lets [:upper:] and [:lower:] match a letter of either case.
      if ch:find(class) ~= nil or (fold and (class == "%u" or class == "%l") and ch:find("%a") ~= nil) then
        matched = true
      end
      prev = nil
      i = close + 1
    elseif a == "-" and prev ~= nil and i < #p and p:sub(i + 1, i + 1) ~= "]" then
      i = i + 1
      if p:sub(i, i) == "\\" then i = i + 1 end
      if ch >= prev and ch <= p:sub(i, i) then matched = true end
      prev = nil
      i = i + 1
    else
      if a == "\\" then
        i = i + 1
        a = p:sub(i, i)
      end
      if ch == a then matched = true end
      prev = a
      i = i + 1
    end
  end
  return false, 0
end

--- Whether `text` matches the glob `pattern` as git's wildmatch does
--- with WM_PATHNAME: `*` and `?` stop at `/`, two stars or more bounded by `/`
--- spans directories, `[...]` is a class (`!` or `^` negates, and
--- `[:digit:]` and the other POSIX classes may appear in it), and `\`
--- quotes. A bracket left open, or an unknown POSIX class, matches
--- nothing, as in git. `fold` compares ASCII letters without case.
--- Two rare patterns differ from git: it takes `**\/` for `**/` that needs a directory, and it folds no letter that is
--- quoted or in a bracket.
---
--- On a mismatch only the last `*`, then the last `**`, takes more of the
--- text: what an earlier one took ends at the first place that what
--- follows it matched, and no later place lets the rest match more. So
--- the time is at most the pattern's length times the text's, however
--- many stars a hostile pattern has.
local function wildmatch(pattern: string, text: string, fold: boolean): boolean
  local p = if fold then pattern:lower() else pattern end
  local t = if fold then text:lower() else text end
  local pi, ti = 1, 1
  -- What follows the last `*` and the last `**/`, 0 for none, and where in the text each was last let end.
  local star, star_end = 0, 1
  local span, span_end = 0, 1
  while true do
    local ahead = false
    if pi > #p then
      if ti > #t then return true end
    else
      local c = p:sub(pi, pi)
      if c == "*" then
        local after = pi
        while p:sub(after, after) == "*" do after = after + 1 end
        if after >= pi + 2 and (pi == 1 or p:sub(pi - 1, pi - 1) == "/") and
            (after > #p or p:sub(after, after) == "/") then
          if after > #p then return true end
          star, span, span_end = 0, after + 1, ti
          pi = after + 1
        else
          star, star_end = after, ti
          pi = after
        end
        ahead = true
      elseif ti > #t then
        -- The text is at its end, and the pattern asks for more.
      elseif c == "?" then
        if t:sub(ti, ti) ~= "/" then
          pi, ti = pi + 1, ti + 1
          ahead = true
        end
      elseif c == "[" then
        local takes, after = bracket_takes(p, pi, t:sub(ti, ti), fold)
        -- git's wildmatch gives up on the whole match (WM_ABORT_ALL): the pattern matches nothing.
        if after == 0 then return false end
        if takes then
          pi, ti = after, ti + 1
          ahead = true
        end
      else
        if c == "\\" then
          -- One at the end quotes nothing, and matches nothing.
          pi = pi + 1
          c = p:sub(pi, pi)
        end
        if t:sub(ti, ti) == c then
          pi, ti = pi + 1, ti + 1
          ahead = true
        end
      end
    end
    if not ahead then
      if star ~= 0 and star_end <= #t and t:sub(star_end, star_end) ~= "/" then
        star_end = star_end + 1
        pi, ti = star, star_end
      else
        local slash = if span ~= 0 then t:find("/", span_end, true) else nil end
        if slash == nil then return false end
        star, span_end = 0, slash + 1
        pi, ti = span, span_end
      end
    end
  end
end

--- A config: every value of each `section.key` (or
--- `section.subsection.key`), in the order read. Section and key
--- names are lowercased, as git compares them; a subsection keeps its
--- case.
local type Config = mut {string: mut {string}}

--- A value's text: quotes dropped, escapes read, a comment cut off.
--- As git's parse_value since 2.46: whitespace outside quotes stays as
--- it is between words, and goes at the start and the end. (Before
--- 2.46, git read each such byte as one space.)
local function config_value(raw: string): string
  local out: mut {string} = {}
  local quoted = false
  local spaces, length = "", 0
  local function put(s: string)
    if spaces ~= "" and length > 0 then out[#out + 1] = spaces end
    spaces = ""
    out[#out + 1] = s
    length = length + #s
  end
  local i = 1
  while i <= #raw do
    local c = raw:sub(i, i)
    if c == "\"" then
      put("")
      quoted = not quoted
    elseif c == "\\" then
      local n = raw:sub(i + 1, i + 1)
      put(if n == "n" then "\n" elseif n == "t" then "\t" elseif n == "b" then "\b" else n end)
      i = i + 1
    elseif (c == "#" or c == ";") and not quoted then
      break
    elseif c:find("^%s") ~= nil and not quoted then
      spaces = spaces .. c
    else
      put(c)
    end
    i = i + 1
  end
  return table.concat(out)
end

--- Where a config text came from, for its includes: the file (an
--- include is read relative to its directory), the repository's
--- gitdir and HEAD's branch (for `includeIf`), and how deep the
--- includes go, and how many files the includes of one open read.
local record ConfigSource
  file: string
  gitdir?: string
  branch?: string
  depth: integer
  included: IncludeCount
  --- For [`Git.config_paths`]: each file an include names, in the order
  --- met. Where set, every include is read whatever its condition, each
  --- file once.
  named?: IncludeNames
end

--- The files includes named, as [`ConfigSource`] `named` keeps them.
local record IncludeNames
  files: mut {string}
  seen: mut {string: integer}
end

--- How many files the includes of one open have read.
local record IncludeCount
  mut files: integer
end

--- Includes deeper than this are refused, as git refuses them.
local MAX_INCLUDE_DEPTH <const> = 10
--- The most files the includes of one open may read. git has no such
--- limit, but ten levels of twenty includes each would read 20^10.
local MAX_INCLUDED_FILES <const> = 1000

--- `text` split into logical lines, as git reads it: a UTF-8 BOM at the
--- start goes, CRLF reads as LF, and a backslash that ends a line in a
--- value (past its `=`, outside a comment) joins it to the next. One
--- that ends a line anywhere else is kept, for the line to be refused.
local function config_lines(text: string): {string}
  if text:sub(1, 3) == "\xEF\xBB\xBF" then text = text:sub(4) end
  text = text:gsub("\r\n", "\n")
  local lines: mut {string} = {}
  local current: mut {string} = {}
  local quoted, comment, value = false, false, false
  local i = 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "\n" then
      lines[#lines + 1] = table.concat(current)
      current = {}
      quoted, comment, value = false, false, false
    elseif c == "\\" and not comment then
      local n = text:sub(i + 1, i + 1)
      if n == "\n" and value then
        i = i + 1
      elseif n == "\n" then
        current[#current + 1] = c
      else
        current[#current + 1] = c .. n
        i = i + 1
      end
    else
      if c == "\"" and not comment then quoted = not quoted end
      if (c == "#" or c == ";") and not quoted then comment = true end
      if c == "=" and not quoted and not comment then value = true end
      current[#current + 1] = c
    end
    i = i + 1
  end
  lines[#lines + 1] = table.concat(current)
  return lines
end

--- `path` with a leading `~/` read as HOME.
local function expand_home(path: string): string
  if path:sub(1, 2) == "~/" then
    local home = Env.get("HOME")
    if home ~= nil then return home .. path:sub(2) end
  end
  return path
end

--- Whether the `includeIf` condition `cond` holds for `from`.
local function include_holds(cond: string, from: ConfigSource): boolean
  local kind, pattern = cond:match("^([%w/]+):(.*)$")
  if kind == nil or pattern == nil then return false end
  if kind == "gitdir" or kind == "gitdir/i" then
    local gitdir = from.gitdir
    if gitdir == nil then return false end
    pattern = expand_home(pattern)
    if pattern:sub(1, 2) == "./" then
      pattern = Fs.dirname(from.file) .. pattern:sub(2)
    elseif pattern:sub(1, 1) ~= "/" then
      pattern = "**/" .. pattern
    end
    if pattern:sub(-1) == "/" then pattern = pattern .. "**" end
    return wildmatch(pattern, gitdir, kind == "gitdir/i")
  elseif kind == "onbranch" then
    local branch = from.branch
    if branch == nil then return false end
    if pattern:sub(-1) == "/" then pattern = pattern .. "**" end
    return wildmatch(pattern, branch, false)
  end
  return false
end

--- A path a config value names, for [`Git.config_paths`]: git 2.52's
--- `:(optional)` dropped, `~/` read as HOME, and `~name/` as the home the
--- account service gives `name`, this process's user too. One that still
--- starts with `~` names an account with no home that could be looked up.
local function config_path(value: string): string
  -- git's value ends at a NUL.
  local path = value:gsub("%z.*$", ""):gsub("^:%(optional%)", "")
  local name, rest = path:match("^~([^/]+)(.*)$")
  if name ~= nil and rest ~= nil then
    local user, _ = Proc.user(name)
    local home = if user ~= nil then user.home else nil end
    if home ~= nil then return home .. rest end
  end
  return expand_home(path)
end

--- The most bytes of a config file [`Git.config_paths`] reads.
local MOST_CONFIG <const> = 1024 * 1024

--- The text of the config file `path`, false where no regular file that can
--- be read is there; refused past [`MOST_CONFIG`].
local function config_text(path: string): (string | false) | (nil, Failure)
  local st, _ = sys.stat(path)
  -- A FIFO or a device a repository's config names would hold the read.
  if st == nil or st.kind ~= "file" then return false end
  local text, _ = Fs.read(path, MOST_CONFIG + 1)
  if text == nil then return false end
  if #text > MOST_CONFIG then return refuse("config is larger than 1 MiB", path) end
  return text
end

--- A section header of a config file.
local record ConfigHeader
  --- `name` or `name.subsection`.
  section: string
  --- What follows the header on its line.
  rest: string
end

--- The header at the start of `line`, nil where it is none. A subsection may hold any character, a "]" too.
local function config_header(line: string): ConfigHeader?
  local name, at = line:match("^%[%s*([%w%.%-]+)()")
  if name == nil or at == nil then return nil end
  local section = name:lower()
  local quoted = line:match('^%s+"()', at)
  if quoted ~= nil then
    local parts: mut {string} = {}
    at = quoted
    while true do
      local stop = line:find('["\\]', at)
      if stop == nil then return nil end
      parts[#parts + 1] = line:sub(at, stop - 1)
      if line:sub(stop, stop) == '"' then
        at = stop + 1
        break
      end
      parts[#parts + 1] = line:sub(stop + 1, stop + 1)
      at = stop + 2
    end
    section = section .. "." .. table.concat(parts)
  end
  local rest = line:match("^%s*%]%s*()", at)
  if rest == nil then return nil end
  return { section = section, rest = line:sub(rest) }
end

--- Reads the config text `text` into `into`, with the files it
--- includes read in place. Refuses an include deeper than git allows and
--- a line git refuses; where `from.named` is set, passes over both.
local function parse_config(text: string, into: Config, from: ConfigSource): (true) | (nil, Failure)
  local section = ""
  for number, raw_line in ipairs(config_lines(text)) do
    local bad = Failure.at("git: bad config line, which git refuses too", number, nil, from.file)
    local line = raw_line:gsub("^%s+", "")
    while line:sub(1, 1) == "[" do
      local header = config_header(line)
      if header == nil and from.named == nil then return nil, bad end
      section, line = if header ~= nil then header.section else "" end, if header ~= nil then header.rest else "" end
    end
    if line ~= "" and line:sub(1, 1) ~= "#" and line:sub(1, 1) ~= ";" then
      local key, rest = line:match("^(%a[%w%-]*)%s*(.*)$")
      if section == "" or key == nil or rest == nil or not (rest == "" or rest:find("^[=#;]") ~= nil) then
        if from.named == nil then return nil, bad end
      else
        local value = "true"
        if rest:sub(1, 1) == "=" then value = config_value((rest:sub(2):gsub("^%s+", ""))) end
        local name = section .. "." .. key:lower()
        local list = into[name]
        if list == nil then
          into[name] = { value }
        else
          list[#list + 1] = value
        end
        local cond = section:match("^includeif%.(.*)$")
        local named = from.named
        if key:lower() == "path" and (section == "include" or
            (cond ~= nil and (named ~= nil or include_holds(cond, from)))) then
          -- Where every include is followed, whether its condition holds or not, git may never get this deep; if it
          -- does, it refuses the config and runs nothing.
          if from.depth >= MAX_INCLUDE_DEPTH and named == nil then
            return refuse("config includes nest deeper than git allows", from.file)
          end
          local target = if named ~= nil then config_path(value) else expand_home(value) end
          if named ~= nil and target:sub(1, 1) == "~" then
            return refuse("an include under the home of an account that was not found: " .. target, from.file)
          end
          if target:sub(1, 1) ~= "/" then target = Fs.dirname(from.file) .. "/" .. target end
          from.included.files = from.included.files + 1
          if from.included.files > MAX_INCLUDED_FILES then
            return refuse("config includes read more than " .. tostring(MAX_INCLUDED_FILES) .. " in all", from.file)
          end
          local included: string? = nil
          if named == nil then
            local read, _ = Fs.read(target)
            included = read
          elseif from.depth < MAX_INCLUDE_DEPTH and from.depth + 1 < (named.seen[target] or (MAX_INCLUDE_DEPTH + 1)) then
            -- Read again where it is met less deep, since more of what it includes is then in reach.
            if named.seen[target] == nil then named.files[#named.files + 1] = target end
            named.seen[target] = from.depth + 1
            local read, trouble = config_text(target)
            if read == nil then return nil, trouble end
            if read ~= false then included = read end
          end
          if included ~= nil then
            local ok, trouble = parse_config(included, into, {
              file = target, gitdir = from.gitdir, branch = from.branch, depth = from.depth + 1,
              included = from.included, named = named })
            if not ok then return nil, trouble end
          end
        end
      end
    end
  end
  return true
end

--- The last value of `name`, or nil.
local function config_get(c: Config, name: string): string?
  local list = c[name]
  if list == nil then return nil end
  return list[#list]
end

--- `url` as git rewrites it by `url.<base>.<key>` (`insteadof` or
--- `pushinsteadof`): the longest value that starts it (an empty one
--- starts every URL) is put back as its `<base>`; `url` as it is where
--- none does. Of two bases with values of one length, the smaller wins:
--- the config keeps no order across sections, which git would take.
local function rewrite_url(c: Config, url: string, key: string): string
  local best: string? = nil
  local best_base = ""
  local suffix = "." .. key
  for name, values in pairs(c) do
    if name:sub(1, 4) == "url." and name:sub(-#suffix) == suffix and #name > 4 + #suffix then
      local base = name:sub(5, -#suffix - 1)
      for _, prefix in ipairs(values) do
        if url:sub(1, #prefix) == prefix and (best == nil or #prefix > #best or
            (#prefix == #best and base < best_base)) then
          best, best_base = prefix, base
        end
      end
    end
  end
  if best == nil then return url end
  return best_base .. url:sub(#best + 1)
end

--- The first value of `name`, or nil: a remote fetches from its first url.
local function config_first(c: Config, name: string): string?
  local list = c[name]
  if list == nil then return nil end
  return list[1]
end

local function config_bool(c: Config, name: string, default: boolean): boolean
  local v = config_get(c, name)
  if v == nil then return default end
  v = v:lower()
  if v == "true" or v == "yes" or v == "on" then return true end
  if v == "false" or v == "no" or v == "off" or v == "" then return false end
  local n = math.tointeger(tonumber(v))
  if n ~= nil then return n ~= 0 end
  return default
end

--- Repository extensions this module reads correctly, as their
--- lowercased names map to what they need. Any other is refused.
local KNOWN_EXTENSIONS: {string:boolean} = {
  noop = true, preciousobjects = true, partialclone = true,
  worktreeconfig = true, objectformat = true, refstorage = true,
}

------------------------------------------------------------------
-- ignore rules
------------------------------------------------------------------

--- At most `most` bytes of the file at `path`, a link followed: nil where no regular file is there or it cannot be read.
--- A worktree holds what others put there: a FIFO is not waited for, as [`Fs.read`] would.
local function file_text(path: string, most: integer): string?
  local real, _ = sys.realpath(path)
  if real == nil then return nil end
  local dir, _ = Fs.dir(Fs.dirname(real))
  if dir == nil then return nil end
  local text, _ = dir:read(Fs.basename(real), most)
  dir:close()
  return text
end

--- The text of the small file at `path` that a repository keeps one line in, with no space at its end: nil for one
--- that cannot be read, that is empty, or that is longer than a path or a ref with its words can be.
local function small_line(path: string): string?
  local text = file_text(path, 8193)
  if text == nil or #text > 8192 then return nil end
  return text:match("^.*%S")
end

--- The git directory the file `.git` in `dir` names, or nil where it names none.
local function gitfile_names(dir: string): string?
  local line = small_line(dir .. "/.git")
  if line == nil or line:find("\n", 1, true) ~= nil then return nil end
  local named = line:match("^gitdir: *([^ ].*)$")
  if named == nil then return nil end
  return if named:sub(1, 1) == "/" then named else dir .. "/" .. named end
end

--- The directory with the objects and the branches of the git directory `gitdir`: another one for a linked worktree.
local function common_of(gitdir: string): string
  local named = small_line(gitdir .. "/commondir")
  if named == nil then return gitdir end
  return if named:sub(1, 1) == "/" then named else gitdir .. "/" .. named end
end

--- What the packed-refs file in `common` gives the ref `ref`, or nil.
local function packed_oid(common: string, ref: string): string?
  local packed = file_text(common .. "/packed-refs", MAX_OBJECT + 1)
  if packed == nil or #packed > MAX_OBJECT then return nil end
  for line in packed:gmatch("[^\n]+") do
    local oid, name = line:match("^(%x+) (.+)$")
    if name == ref then return oid end
  end
  return nil
end

--- Whether the directory `dir` is the worktree of a repository of its
--- own, as git's is_nonbare_repository_dir tells: `dir/.git` is a
--- directory, or a file naming one (`gitdir: path`), that holds HEAD,
--- objects and refs.
local function holds_repository(dir: string): boolean
  local dotgit = dir .. "/.git"
  local st, _ = sys.lstat(dotgit)
  if st == nil then return false end
  if st.kind == "file" then
    local named = gitfile_names(dir)
    if named == nil then return false end
    dotgit = named
  elseif st.kind ~= "dir" then
    return false
  end
  local common = common_of(dotgit)
  local head, _ = sys.stat(dotgit .. "/HEAD")
  local objects, _ = sys.stat(common .. "/objects")
  local refs, _ = sys.stat(common .. "/refs")
  return head ~= nil and head.kind == "file" and objects ~= nil and objects.kind == "dir" and refs ~= nil and
    refs.kind == "dir"
end

--- The commit HEAD names in the repository checked out at `dir`, or nil where it cannot be told (no HEAD, an unborn
--- branch, an unreadable ref). It reads the files and opens nothing, so it works for a submodule git absorbed
--- (its gitdir under the superproject's, with `core.worktree` set) and ignores GIT_DIR and the like, which git clears
--- for a submodule.
local function submodule_head(dir: string): string?
  local gitdir = dir .. "/.git"
  local st, _ = sys.lstat(gitdir)
  if st ~= nil and st.kind == "file" then
    local named = gitfile_names(dir)
    if named == nil then return nil end
    gitdir = named
  end
  local common = common_of(gitdir)
  local value = small_line(gitdir .. "/HEAD")
  -- As git, a ref that names another is followed five times.
  for _ = 0, 5 do
    if value == nil then return nil end
    local ref = value:match("^ref: *(.+)$")
    if ref == nil then return if is_oid(value:lower()) then value:lower() else nil end end
    if not valid_ref(ref) then return nil end
    local loose, _ = sys.lstat(common .. "/" .. ref)
    -- A loose ref that cannot be read stands before a packed one all the same.
    value = if loose == nil or loose.kind == "dir" then packed_oid(common, ref) else small_line(common .. "/" .. ref) end
  end
  return nil
end

--- Whether the pattern of an ignore or attributes line matches `path`, from the directory of its file: the whole path
--- where it is `anchored`, else the last name. As git, it compares what an anchored pattern starts with before its first
--- special character as it stands, and only the rest is a glob: so the `**` of `a**/x` is at its start, and spans
--- directories.
local function rule_matches(pattern: string, anchored: boolean, path: string, fold: boolean): boolean
  if not anchored then return wildmatch(pattern, path:match("[^/]*$") or path, fold) end
  local plain = pattern:match("^[^*?%[\\]*") or ""
  local start = path:sub(1, #plain)
  if start ~= plain and not (fold and start:lower() == plain:lower()) then return false end
  if #plain == #pattern then return #path == #plain end
  return wildmatch(pattern:sub(#plain + 1), path:sub(#plain + 1), fold)
end

--- The most bytes of an attributes file or an ignore file this module reads. git passes over an attributes file of
--- 100 MiB, whose rules take gigabytes, and has no limit for the other. What a larger file than this may say something
--- of is refused instead.
local MAX_RULES <const> = 1 << 20

--- One line of an ignore file.
local record IgnoreRule
  pattern: string
  --- A `!` line: it puts back what an earlier line excluded.
  negate: boolean
  --- A line that ended in `/`: it matches only directories.
  dir_only: boolean
  --- A line with a `/` before its end: matched against the path from
  --- `base`, not against the last part alone.
  anchored: boolean
  --- The directory of the file that holds it, from the top of the
  --- worktree: `""` or `src/lib/`.
  base: string
end

--- The rules of an ignore file's text, for paths under `base`.
local function parse_ignore(text: string, base: string, into: mut {IgnoreRule})
  if text:sub(1, 3) == "\xEF\xBB\xBF" then text = text:sub(4) end
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    -- Trailing spaces go, but for a first one that a backslash quotes, itself not quoted by another.
    local stop = #line
    while line:byte(stop) == 0x20 do stop = stop - 1 end
    if stop < #line then
      local slashes = 0
      while line:byte(stop - slashes) == 0x5C do slashes = slashes + 1 end
      line = line:sub(1, stop + slashes % 2)
    end
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local negate = false
      if line:sub(1, 1) == "!" then
        negate = true
        line = line:sub(2)
      end
      local dir_only = false
      if line:sub(-1) == "/" then
        dir_only = true
        line = line:sub(1, -2)
      end
      local anchored = line:find("/", 1, true) ~= nil
      if line:sub(1, 1) == "/" then line = line:sub(2) end
      if line ~= "" then
        into[#into + 1] = { pattern = line, negate = negate, dir_only = dir_only, anchored = anchored, base = base }
      end
    end
  end
end

--- The ignore rules in force in a directory: those of its own file, and those of the directories above it.
local record Ignores
  rules: {IgnoreRule}
  above?: Ignores
  --- The bytes of all the files they are from.
  size: integer
end

--- Whether `ignores` exclude `path` (from the top of the worktree): the
--- last rule that matches decides, the nearest file's first.
local function is_ignored(ignores: Ignores, path: string, is_dir: boolean, fold: boolean): boolean
  local at: Ignores? = ignores
  while at ~= nil do
    local rules = at.rules
    for i = #rules, 1, -1 do
      local r = rules[i]!
      if (is_dir or not r.dir_only) and path:sub(1, #r.base) == r.base then
        local rel = path:sub(#r.base + 1)
        if rule_matches(r.pattern, r.anchored, rel, fold) then return not r.negate end
      end
    end
    at = at.above
  end
  return false
end

------------------------------------------------------------------
-- attributes
------------------------------------------------------------------

--- One attribute a line of a .gitattributes file gives a path.
local record AttrSetting
  name: string
  --- "set" (`text`), "unset" (`-text`), "unspecified" (`!text`) or
  --- "value" (`eol=lf`).
  how: string
  value: string
end

--- One line of an attributes file: what it gives the paths its pattern
--- matches.
local record AttrRule
  pattern: string
  anchored: boolean
  --- The directory of the file that holds it, from the top of the worktree.
  base: string
  settings: {AttrSetting}
end

--- What an attributes file says.
local record AttrFile
  rules: {AttrRule}
  --- The settings each macro it defines (`[attr]name settings`) stands for.
  macros: {string:{AttrSetting}}
  --- Whether it is past [`MAX_RULES`]: then nothing of it is here.
  large: boolean
end

--- The macro git defines itself.
local BINARY <const>: {AttrSetting} = {
  { name = "diff", how = "unset", value = "" }, { name = "merge", how = "unset", value = "" },
  { name = "text", how = "unset", value = "" },
}

--- The settings of `words`, the line after its pattern; a macro is one by its name.
local function attr_settings(words: {string}): {AttrSetting}
  local out: mut {AttrSetting} = {}
  for _, word in ipairs(words) do
    local how, name, value = "set", word, ""
    if word:sub(1, 1) == "-" then
      how, name = "unset", word:sub(2)
    elseif word:sub(1, 1) == "!" then
      how, name = "unspecified", word:sub(2)
    else
      local n, v = word:match("^([^=]+)=(.*)$")
      if n ~= nil and v ~= nil then how, name, value = "value", n, v end
    end
    out[#out + 1] = { name = name, how = how, value = value }
  end
  return out
end

--- What an attributes file's text says of paths under `base`; nil is a
--- file that is not there. Macros are defined only in a file with no
--- `base`. As git, it leaves out a line of 2048 bytes or more, and a
--- pattern git refuses (one ending in `/`, or with a negation).
local function parse_attributes(text: string?, base: string): AttrFile
  local rules: mut {AttrRule} = {}
  local macros: mut {string:{AttrSetting}} = {}
  if text == nil then return { rules = rules, macros = macros, large = false } end
  if #text > MAX_RULES then return { rules = rules, macros = macros, large = true } end
  if text:sub(1, 3) == "\xEF\xBB\xBF" then text = text:sub(4) end
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    if #line >= 2048 then continue end
    line = line:gsub("^%s+", "")
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local pattern, rest = line:match("^(%S+)%s*(.*)$")
      if pattern == nil then
        pattern = line
        rest = ""
      end
      if pattern:sub(1, 1) == '"' then
        local quoted, tail = line:match('^"([^"\\]*)"%s*(.*)$')
        pattern, rest = quoted, tail
      end
      local words: mut {string} = {}
      for word in (rest or ""):gmatch("%S+") do
        words[#words + 1] = word
      end
      if pattern ~= nil and #pattern > 6 and pattern:sub(1, 6) == "[attr]" then
        if base == "" then macros[pattern:sub(7)] = attr_settings(words) end
      elseif pattern ~= nil and pattern:sub(-1) ~= "/" and pattern:sub(1, 1) ~= "!" and #words > 0 then
        local anchored = pattern:find("/", 1, true) ~= nil
        if pattern:sub(1, 1) == "/" then pattern = pattern:sub(2) end
        local settings = attr_settings(words)
        rules[#rules + 1] = { pattern = pattern, anchored = anchored, base = base, settings = settings }
      end
    end
  end
  return { rules = rules, macros = macros, large = false }
end

--- The setting of each attribute that `files`, the lowest in rank first,
--- give `path`: the last line that names it and whose pattern matches
--- decides. A macro a line sets gives what it stands for, by the
--- definition highest in rank, wherever a later line does not say. Each
--- name is settled once, as in git, so macros that name each other take
--- no more time than their own words. Nil and a Failure once `deadline`
--- passes.
local function attr_values(files: {AttrFile}, path: string, fold: boolean,
                           deadline?: integer): ({string:AttrSetting}) | (nil, Failure)
  local found: mut {string:AttrSetting} = {}
  local function macro(name: string): {AttrSetting}?
    for i = #files, 1, -1 do
      local own = files[i]!.macros[name]
      if own ~= nil then return own end
    end
    return if name == "binary" then BINARY else nil end
  end
  local function settle(settings: {AttrSetting})
    -- The last is settled first, and what a macro stands for right after it.
    local waiting: mut {AttrSetting} = table.move(settings, 1, #settings, 1, {})
    while #waiting > 0 do
      local setting = table.remove(waiting)!
      if found[setting.name] == nil then
        found[setting.name] = setting
        local inner = if setting.how == "set" then macro(setting.name) else nil end
        if inner ~= nil then table.move(inner, 1, #inner, #waiting + 1, waiting) end
      end
    end
  end
  for i = #files, 1, -1 do
    local rules = files[i]!.rules
    for k = #rules, 1, -1 do
      if deadline ~= nil and Clock.monotonic_ns() >= deadline then
        return nil, Failure.timeout("git: timed out", path)
      end
      local r = rules[k]!
      if path:sub(1, #r.base) == r.base then
        local rel = path:sub(#r.base + 1)
        if rule_matches(r.pattern, r.anchored, rel, fold) then settle(r.settings) end
      end
    end
  end
  return found
end

------------------------------------------------------------------
-- quoted paths
------------------------------------------------------------------

--- The letter git writes after a backslash for a byte, where it has one.
local QUOTED_BYTES <const>: {integer:string} = {
  [0x07] = "a", [0x08] = "b", [0x09] = "t", [0x0A] = "n", [0x0B] = "v", [0x0C] = "f", [0x0D] = "r", [0x22] = '"',
  [0x5C] = "\\",
}

--- `name` as git writes one in a diff: as it is, or in double quotes, its
--- unusual bytes escaped as in C, where it holds a control byte, a quote,
--- a backslash or, with `high` (core.quotePath), a byte past ASCII.
local function quoted_name(name: string, high: boolean): string
  local unusual = if high then '[%c"\\\x80-\xFF]' else '[%c"\\]' end
  if name:find(unusual) == nil then return name end
  return '"' .. name:gsub(unusual, function(c: string): string
    local byte = c:byte()!
    return "\\" .. (QUOTED_BYTES[byte] or string.format("%03o", byte))
  end) .. '"'
end

------------------------------------------------------------------
-- byte helpers
------------------------------------------------------------------

--- Git's offset varint (OFS_DELTA, index v4 prefixes): big-endian
--- base 128, each continuation adding one. The value, held to 2^48 before
--- each shift so that one of many bytes stays past any file's size, and
--- the position after it.
local function offset_varint(s: string, at: integer): integer, integer
  local c = s:byte(at) or 0
  local value = c & 0x7F
  at = at + 1
  while (c & 0x80) ~= 0 do
    c = s:byte(at) or 0
    at = at + 1
    value = ((math.min(value, 1 << 48) + 1) << 7) | (c & 0x7F)
  end
  return value, at
end

--- `base` with the delta `delta` applied.
local function apply_delta(base: string, delta: string): (string) | (nil, Failure)
  local result, why = deltas.apply(base, delta, MAX_OBJECT)
  if result == nil then return refuse(why) end
  return result
end

------------------------------------------------------------------
-- packs
------------------------------------------------------------------

local type Pack = PackIndex.Pack

local function load_pack(idx_path: string): (Pack) | (nil, Failure)
  local idx, trouble = Fs.read(idx_path)
  if idx == nil then return nil, trouble end
  local p, why = PackIndex.parse(idx, idx_path)
  if p == nil then return refuse(why, idx_path) end
  local st, _, errno = sys.stat(p.path)
  if st == nil then return nil, Failure.system(errno, p.path) end
  return p
end

--- Whether the file at `path` is there and ends with `bytes`.
local function ends_with(path: string, bytes: string): boolean
  local opened, _ = Fs.open_read(path)
  if opened == nil then return false end
  local file <close> = opened
  local st, _ = sys.fstat(file.fd)
  if st == nil or st.size < #bytes then return false end
  return (Fs.take_at(file.fd, #bytes, st.size - #bytes, path)) == bytes
end

local pack_oid <const> = PackIndex.oid
local pack_find <const> = PackIndex.find

--- Where the entry at `offset` ends: the next entry's offset, or the
--- pack's trailing checksum.
local function pack_entry_end(p: Pack, offset: integer): (integer) | (nil, Failure)
  local sorted = p.sorted
  local size = p.size
  if size == nil then
    local st, trouble = Fs.stat(p.path)
    if st == nil then return nil, trouble end
    size = st.size
    p.size = size
  end
  local lo, hi = 1, #sorted + 1
  while lo < hi do
    local mid = (lo + hi) // 2
    if sorted[mid]! <= offset then lo = mid + 1 else hi = mid end
  end
  return if lo <= #sorted then sorted[lo]! else size - 20 end
end

------------------------------------------------------------------
-- the index
------------------------------------------------------------------

local record Entry
  ctime: integer
  ctime_ns: integer
  mtime: integer
  mtime_ns: integer
  dev: integer
  ino: integer
  --- The mode as an integer: 0o100644, 0o100755, 0o120000, 0o160000.
  mode: integer
  uid: integer
  gid: integer
  size: integer
  --- The raw (20-byte) oid.
  oid: string
  --- The flags less the name length: assume-valid, extended, stage.
  flags: integer
  --- The extended flags (skip-worktree, intent-to-add); 0 if none.
  xflags: integer
  path: string
end

local FLAG_EXTENDED <const> = 0x4000
local XFLAG_SKIP_WORKTREE <const> = 0x4000
local XFLAG_INTENT_TO_ADD <const> = 0x2000

local function stage_of(e: Entry): integer
  return (e.flags >> 12) & 3
end

--- Whether `a` sorts before `b` in the index: by path, then stage.
local function entry_before(a: Entry, b: Entry): boolean
  if a.path ~= b.path then return a.path < b.path end
  return stage_of(a) < stage_of(b)
end

local record Index
  entries: {Entry}
  --- The version it was read as (2 where there was no file): `add` writes it back as it was.
  mut version: integer
  --- The index file's mtime, for telling racily clean entries.
  mtime: integer
  mtime_ns: integer
  --- Its bytes, "" where there was no file: a writer that read it before taking the lock checks that it is still the
  --- index it read. Not the checksum alone, which git writes as zeros under index.skipHash.
  bytes: string
  --- The extensions a writer may keep, each its bytes; nil where the index had none: the cache
  --- tree (TREE), the resolve-undo list (REUC) and the untracked cache (UNTR).
  cache_tree?: string
  resolve_undo?: string
  untracked_cache?: string
end

--- Whether `e`'s stat data says nothing of its content: its file changed at or after `index` was written, so a change
--- within the same tick of the clock leaves the stat data as it was ("racily clean").
local function racy_in(e: Entry, index: Index): boolean
  return e.mtime > index.mtime or (e.mtime == index.mtime and e.mtime_ns >= index.mtime_ns)
end

--- What one index file holds, as it stands in the file.
local record IndexFile
  version: integer
  entries: {Entry}
  --- How many entries have no path, as only a split index's replacements do.
  nameless: integer
  --- Each extension's bytes, by its signature.
  extensions: {string:string}
  --- The file's trailing 20 bytes: its checksum, or zeros where git left it out.
  sum: string
end

--- The index file `data`, read from `path`.
local function parse_index(data: string, path: string): (IndexFile) | (nil, Failure)
  if #data < 32 or data:sub(1, 4) ~= "DIRC" then return refuse("not an index file", path) end
  local body = data:sub(1, -21)
  local sum = data:sub(-20)
  if sum ~= string.rep("\0", 20) and Hash.digest("unsafe-sha1", body) ~= sum then
    return refuse("index checksum mismatch", path)
  end
  local version, count = string.unpack(">I4I4", data, 5)
  if version < 2 or version > 4 then
    return refuse("index version " .. tostring(version) .. " is not supported", path)
  end
  local entries: mut {Entry} = {}
  local nameless = 0
  local at = 13
  local previous = ""
  for _ = 1, count do
    if at + 62 > #body then return refuse("index is truncated", path) end
    local ctime, ctime_ns, mtime, mtime_ns, dev, ino, mode, uid, gid, size, oid, flags, next_at =
      string.unpack(">I4I4I4I4I4I4I4I4I4I4c20I2", body, at)
    at = next_at
    local xflags = 0
    if (flags & FLAG_EXTENDED) ~= 0 then
      if version < 3 then return refuse("extended flags in a version 2 index", path) end
      if at + 1 > #body then return refuse("index is truncated", path) end
      xflags, at = string.unpack(">I2", body, at)
    end
    local entry_path: string
    if version == 4 then
      local strip: integer
      strip, at = offset_varint(body, at)
      local nul = body:find("\0", at, true)
      if nul == nil or strip > #previous then return refuse("index entry is malformed", path) end
      entry_path = previous:sub(1, #previous - strip) .. body:sub(at, nul - 1)
      at = nul + 1
    else
      local nul = body:find("\0", at, true)
      if nul == nil then return refuse("index entry is malformed", path) end
      local start = at
      entry_path = body:sub(at, nul - 1)
      local fixed = if (flags & FLAG_EXTENDED) ~= 0 then 64 else 62 end
      local len = fixed + #entry_path
      at = start + ((len + 8) // 8) * 8 - fixed
    end
    previous = entry_path
    -- Another tool may have written the index: a path git refuses
    -- would have status and diff read beside or outside the worktree.
    if entry_path == "" then nameless = nameless + 1 end
    local bad = if entry_path ~= "" then path_trouble(entry_path) else nil end
    if bad ~= nil then return refuse("the index holds a path git refuses: " .. bad, entry_path) end
    entries[#entries + 1] = {
      ctime = ctime, ctime_ns = ctime_ns, mtime = mtime, mtime_ns = mtime_ns,
      dev = dev, ino = ino, mode = mode, uid = uid, gid = gid, size = size,
      oid = oid, flags = flags & 0xF000, xflags = xflags, path = entry_path,
    }
  end
  local extensions: mut {string:string} = {}
  while at + 7 <= #body do
    local sig, len = string.unpack(">c4I4", body, at)
    local first = sig:byte(1)!
    if (first < 65 or first > 90) and sig ~= "link" and sig ~= "sdir" then
      return refuse("index extension \"" .. sig .. "\" is not supported", path)
    end
    if sig == "sdir" then return refuse("a sparse index is not supported", path) end
    if at + 8 + len > #body + 1 then return refuse("index is truncated", path) end
    extensions[sig] = body:sub(at + 8, at + 7 + len)
    at = at + 8 + len
  end
  return { version = version, entries = entries, nameless = nameless, extensions = extensions, sum = sum }
end

--- What [`bitmap_at`] reads.
local record Bitmap
  --- The positions (0-based) it sets, in order.
  set: {integer}
  --- Where the byte after it is.
  stop: integer
end

--- The positions set in the EWAH bitmap that starts at `at` in
--- `data`, as git writes one: its length in bits, its count of 64-bit
--- words, the words, and the position of the last marker word. A marker
--- says how many words of its lowest bit follow it (32 bits), then how
--- many literal words do (31 bits). Nil where it is malformed or sets a
--- position of `count` or more.
local function bitmap_at(data: string, at: integer, count: integer): Bitmap?
  if at + 7 > #data then return nil end
  local _, words, from = string.unpack(">I4I4", data, at)
  local stop = from + 8 * words
  if stop + 3 > #data then return nil end
  local set: mut {integer} = {}
  local bit = 0
  while from < stop do
    local marker, literals_at = string.unpack(">I8", data, from)
    from = literals_at
    local run = 64 * ((marker >> 1) & U32)
    if (marker & 1) ~= 0 then
      if bit + run > count then return nil end
      for i = bit, bit + run - 1 do
        set[#set + 1] = i
      end
    end
    bit = bit + run
    local literals = marker >> 33
    if from + 8 * literals > stop then return nil end
    for _ = 1, literals do
      local word, next_at = string.unpack(">I8", data, from)
      from = next_at
      for i = 0, 63 do
        if ((word >> i) & 1) ~= 0 then
          if bit + i >= count then return nil end
          set[#set + 1] = bit + i
        end
      end
      bit = bit + 64
    end
  end
  return { set = set, stop = stop + 4 }
end

--- The entries of a split index (core.splitIndex): `file`, read from
--- `path`, holds the changes to the shared index its `link` extension
--- names, `sharedindex.<oid>` in `gitdir`: which of the shared entries are
--- deleted, which are replaced (by its first entries, which leave out
--- their paths), and then the entries added.
local function split_entries(file: IndexFile, link: string, path: string, gitdir: string): ({Entry}) | (nil, Failure)
  local function malformed(): (nil, Failure)
    return refuse("the index's link extension is malformed", path)
  end
  if #link < 20 then return malformed() end
  local oid = link:sub(1, 20)
  -- No shared index: the file holds every entry.
  if oid == string.rep("\0", 20) then
    if file.nameless > 0 then return malformed() end
    return file.entries
  end
  local shared_path = gitdir .. "/sharedindex." .. Codec.hex(oid)
  local data, trouble = Fs.read(shared_path)
  if data == nil then return nil, trouble end
  local shared, strouble = parse_index(data, shared_path)
  if shared == nil then return nil, strouble end
  if shared.sum ~= oid then
    return refuse("the shared index is not the one its name says", shared_path)
  end
  if shared.nameless > 0 or shared.extensions["link"] ~= nil then
    return refuse("the shared index is malformed", shared_path)
  end
  local deletes, replaces: {integer}, {integer} = {}, {}
  if #link > 20 then
    local d = bitmap_at(link, 21, #shared.entries)
    if d == nil then return malformed() end
    local r = bitmap_at(link, d.stop, #shared.entries)
    if r == nil or r.stop ~= #link + 1 then return malformed() end
    deletes, replaces = d.set, r.set
  end
  local gone: mut {integer:boolean} = {}
  for _, i in ipairs(deletes) do
    gone[i + 1] = true
  end
  local replaced: mut {integer:Entry} = {}
  for n, i in ipairs(replaces) do
    local e = file.entries[n]
    if e == nil or e.path ~= "" then return malformed() end
    replaced[i + 1] = { ...e, path = shared.entries[i + 1]!.path }
  end
  if file.nameless ~= #replaces then return malformed() end
  -- An added entry takes the place of a shared one of its path and
  -- stage, and one of stage 0 of every stage, as git's add_index_entry
  -- puts it in.
  local added: mut {string:mut {integer:boolean}} = {}
  local entries: mut {Entry} = {}
  for n = #replaces + 1, #file.entries do
    local e = file.entries[n]!
    local stages = added[e.path] or {}
    stages[stage_of(e)] = true
    added[e.path] = stages
    entries[#entries + 1] = e
  end
  for i, e in ipairs(shared.entries) do
    local now = replaced[i] or e
    local over = added[now.path]
    if gone[i] == nil and (over == nil or (over[0] == nil and over[stage_of(now)] == nil)) then
      entries[#entries + 1] = now
    end
  end
  table.sort(entries, entry_before)
  return entries
end

--- The index at `path`, of the worktree whose own directory is `gitdir`:
--- what a split index's shared part is in.
local function read_index(path: string, gitdir: string): (Index) | (nil, Failure)
  local data, trouble = Fs.read(path)
  if data == nil then
    if trouble.errno == sys.ENOENT then
      return { entries = {}, version = 2, mtime = 0, mtime_ns = 0, bytes = "" }
    end
    return nil, trouble
  end
  local st, strouble = Fs.stat(path)
  if st == nil then return nil, strouble end
  local file, ftrouble = parse_index(data, path)
  if file == nil then return nil, ftrouble end
  local entries = file.entries
  local link = file.extensions["link"]
  if link ~= nil then
    local joined, jtrouble = split_entries(file, link, path, gitdir)
    if joined == nil then return nil, jtrouble end
    entries = joined
  elseif file.nameless > 0 then
    return refuse("the index holds a path git refuses: " .. path_trouble("")!, path)
  end
  return {
    entries = entries, version = file.version, mtime = st.mtime, mtime_ns = st.mtime_ns, bytes = data,
    cache_tree = file.extensions["TREE"], resolve_undo = file.extensions["REUC"],
    untracked_cache = file.extensions["UNTR"],
  }
end

--- `tree`, a cache tree's bytes, for an index whose entries at the paths
--- `changed` changed: each directory on the way to one says its tree is
--- not known, so git writes it again, and one that stood where a file now
--- does goes. Nil where `tree` is malformed. A node is its name and a NUL,
--- its count of entries (-1: not known), a space, its count of
--- subtrees, a newline, its tree's raw oid where known, and its subtrees.
local function cache_tree_without(tree: string, changed: {string:boolean}): string?
  local stale: mut {string:boolean} = { [""] = true }
  for path in pairs(changed) do
    local dir = Fs.dirname(path)
    while dir ~= "." and stale[dir] == nil do
      stale[dir] = true
      dir = Fs.dirname(dir)
    end
  end
  local at = 1
  -- The node at `at`, whose directory is under `above`: its bytes, "" for one that goes.
  local function node(above: string, depth: integer): string?
    local nul = tree:find("\0", at, true)
    if nul == nil or depth > MAX_TREE_DEPTH then return nil end
    local name = tree:sub(at, nul - 1)
    local dir = if above == "" then name else above .. "/" .. name end
    local count, subtrees, after = tree:match("^(%-?%d+) (%d+)\n()", nul + 1)
    if count == nil or subtrees == nil or after == nil then return nil end
    local known = count:sub(1, 1) ~= "-"
    at = if known then after + 20 else after end
    if at > #tree + 1 then return nil end
    local oid = if known then tree:sub(after, at - 1) else "" end
    local below: mut {string} = {}
    for _ = 1, math.tointeger(tonumber(subtrees)) or 0 do
      local sub = node(dir, depth + 1)
      if sub == nil then return nil end
      if sub ~= "" then below[#below + 1] = sub end
    end
    if dir ~= "" and changed[dir] == true then return "" end
    if stale[dir] == true then count, oid = "-1", "" end
    return name .. "\0" .. count .. " " .. tostring(#below) .. "\n" .. oid .. table.concat(below)
  end
  local top = node("", 0)
  if top == nil or at ~= #tree + 1 then return nil end
  return top
end

--- The offset varint of `n`: what [`offset_varint`] reads.
local function offset_varint_bytes(n: integer): string
  local out: mut {string} = { string.char(n & 0x7F) }
  n = n >> 7
  while n > 0 do
    n = n - 1
    table.insert(out, 1, string.char(0x80 | (n & 0x7F)))
    n = n >> 7
  end
  return table.concat(out)
end

--- The index's bytes in `version` (4 for path-compressed entries, as a
--- repository with index.version 4 keeps them); version 2, or 3 when an
--- entry has extended flags, otherwise. `extensions` is written after the
--- entries ([`extension`]). The others an index may hold are left out: the
--- file system monitor token (FSMN) and the entry offset tables (EOIE,
--- IEOT) are caches git rebuilds, and a split index (link) is written
--- whole, for git to split again. An entry whose path is in
--- `smudged` is written with size 0, so its content is checked next time.
local function index_bytes(entries: {Entry}, smudged: {string:boolean}, version: integer, extensions: string): string
  local compressed = version == 4
  version = 2
  if compressed then version = 4 end
  for _, e in ipairs(entries) do
    if e.xflags ~= 0 and version == 2 then version = 3 end
  end
  local parts: mut {string} = { string.pack(">c4I4I4", "DIRC", version, #entries) }
  local previous = ""
  for _, e in ipairs(entries) do
    local size = if smudged[e.path] == true then 0 else e.size end
    local flags = (e.flags & 0x3000) | (if #e.path < 0xFFF then #e.path else 0xFFF end)
    if e.xflags ~= 0 then flags = flags | FLAG_EXTENDED end
    local fixed = 62
    parts[#parts + 1] = string.pack(">I4I4I4I4I4I4I4I4I4I4c20I2",
      e.ctime & U32, e.ctime_ns & U32, e.mtime & U32, e.mtime_ns & U32, e.dev & U32, e.ino & U32,
      e.mode, e.uid & U32, e.gid & U32, size & U32, e.oid, flags)
    if e.xflags ~= 0 then
      parts[#parts + 1] = string.pack(">I2", e.xflags)
      fixed = 64
    end
    if compressed then
      local common = 0
      local limit = math.min(#previous, #e.path)
      while common < limit and previous:byte(common + 1) == e.path:byte(common + 1) do
        common = common + 1
      end
      parts[#parts + 1] = offset_varint_bytes(#previous - common) .. e.path:sub(common + 1) .. "\0"
      previous = e.path
    else
      local len = fixed + #e.path
      parts[#parts + 1] = e.path .. string.rep("\0", ((len + 8) // 8) * 8 - len)
    end
  end
  parts[#parts + 1] = extensions
  local body = table.concat(parts)
  return body .. Hash.digest("unsafe-sha1", body)
end

--- The index extension `signature` of the bytes `data`, as a file holds it; "" where `data` is nil.
local function extension(signature: string, data: string?): string
  if data == nil then return "" end
  return string.pack(">c4s4", signature, data)
end

--- The paths of `entries`, carried from `index` into a new one, whose stat data `index` could not vouch for (see
--- [`racy_in`]). The new index is written later, so its mtime would make them look clean: they are written with
--- size 0, as git smudges them, and their content is read next time. An entry whose file was just read has stat data
--- taken before the read, and the new index's own mtime covers a change in the tick it is written in; a change in the
--- tick of the lstat with the index written in a later one is missed, as git misses it.
local function carried_racy(entries: {Entry}, index: Index): {string:boolean}
  local smudged: mut {string:boolean} = {}
  for _, e in ipairs(entries) do
    if racy_in(e, index) then smudged[e.path] = true end
  end
  return smudged
end

--- The offset from UTC of the local zone at `time` (Unix seconds), as
--- git writes it: `+0000`, `-0800`. The zone is `TZ`'s, or the host's
--- (/etc/localtime) where `TZ` is unset, as git reads them. UTC where
--- `local_zone` of cosmic.time fails, as for a zone the binary does not carry: git
--- would read the host's own file there. The offset says only where a commit
--- was made, and its time is right either way.
local function local_offset(time: integer): string
  local Time = require("cosmic.time")
  local tz = Env.get("TZ")
  local zone, _ = Time.local_zone({ tz = tz, unset = tz == nil })
  if zone == nil then return "+0000" end
  local seconds = Time.civil(time * NS, zone).offset
  local sign = if seconds < 0 then "-" else "+" end
  seconds = math.abs(seconds)
  return string.format("%s%02d%02d", sign, seconds // 3600, (seconds % 3600) // 60)
end

------------------------------------------------------------------
-- files under a lock
------------------------------------------------------------------

--- The modes git makes a file it may write again, and a directory or a
--- program, with: less the umask, so under 002 a group shares them.
local FILE_MODE <const> = 0x1b6
local DIR_MODE <const> = 0x1ff

--- The mode git gives a file of mode `mode` under core.sharedRepository
--- (calc_shared_perm): what `group` or `all` may do is added, and an
--- octal mode stands in place of the permission bits. False where the
--- umask's mode stands (`umask`, `false`, or not set). A directory its
--- group may use also takes the setgid bit, so that what is made in it is
--- the group's.
local function shared_mode(c: Config, mode: integer, is_dir?: boolean): (integer | false) | (nil, Failure)
  local value = config_get(c, "core.sharedrepository")
  if value == nil or value == "umask" then return false end
  local bits: integer
  local replaces = false
  local octal = if value:find("^[0-7]+$") ~= nil then tonumber(value, 8) else nil end
  if value == "group" then
    bits = 0x1B0
  elseif value == "all" or value == "world" or value == "everybody" then
    bits = 0x1B4
  elseif octal == nil then
    if not config_bool(c, "core.sharedrepository", false) then return false end
    bits = 0x1B0
  elseif octal == 0 then
    return false
  elseif octal == 1 then
    bits = 0x1B0
  elseif octal == 2 then
    bits = 0x1B4
  else
    bits, replaces = math.tointeger(octal)! & 0x1B6, true
    if (bits & 0x180) ~= 0x180 then
      return refuse("core.sharedRepository is " .. value .. ", which leaves the owner unable to read or write")
    end
  end
  if (mode & 0x80) == 0 then bits = bits & ~0x92 end
  if (mode & 0x40) ~= 0 then bits = bits | ((bits & 0x124) >> 2) end
  if is_dir == true and (bits & 0x30) ~= 0 then bits = bits | 0x400 end
  return if replaces then (mode & ~0x1FF) | bits else mode | bits end
end

--- Gives `path`, a file or directory this process has just made, the mode
--- core.sharedRepository in `c` asks for. Where the setgid bit is refused
--- (a sandbox without `setid`), a directory goes without it; one that has
--- it from its parent keeps it and its mode, since the group's members
--- could not read what is made in it otherwise.
local function share_path(c: Config, path: string): (true) | (nil, Failure)
  if config_get(c, "core.sharedrepository") == nil then return true end
  local st, _, errno = sys.lstat(path)
  if st == nil then return nil, Failure.system(errno, path) end
  local mode, trouble = shared_mode(c, st.mode & 0xFFF, st.kind == "dir")
  if mode == nil then return nil, trouble end
  if mode == false or mode == (st.mode & 0xFFF) then return true end
  local set, _, set_errno = sys.chmod(path, mode)
  if set then return true end
  if set_errno ~= sys.EPERM or (mode & 0x400) == 0 then
    return nil, Failure.system(set_errno, path)
  end
  if (st.mode & 0x400) ~= 0 then return true end
  local rest, _, rest_errno = sys.chmod(path, mode & ~0x400)
  if not rest then return nil, Failure.system(rest_errno, path) end
  return true
end

--- Makes the directory `dir` and those above it that are missing, each
--- with the mode core.sharedRepository in `c` asks for. One that is there
--- keeps its mode. As in git, a directory has the umask's mode for the
--- moment before it gets this one, and refuses another member's write then.
local function shared_dirs(c: Config, dir: string): (true) | (nil, Failure)
  local missing: mut {string} = {}
  if config_get(c, "core.sharedrepository") ~= nil then
    local at = dir
    while at ~= "" and at ~= "/" and at ~= "." do
      local st, _ = sys.stat(at)
      if st ~= nil then break end
      missing[#missing + 1] = at
      at = Fs.dirname(at)
    end
  end
  for i = #missing, 1, -1 do
    local made, _, errno = sys.mkdir(missing[i]!, DIR_MODE)
    if made then
      local shared, trouble = share_path(c, missing[i]!)
      if not shared then return nil, trouble end
    elseif errno ~= sys.EEXIST then
      return nil, Failure.system(errno, missing[i]!)
    end
  end
  return Fs.mkdirs(dir, DIR_MODE)
end

--- Makes the store's file at `path` with `write`, which writes the file it
--- is given the name of. Where core.sharedRepository is set in `c`, that is
--- a name of its own (`tmp_obj_`, which `git gc` takes out), and the file has
--- its mode before it is renamed to `path`: another member of the group may
--- read `path` at once, or rename the same object onto it, and only a file's
--- owner may change its mode.
local function store_file(c: Config, path: string, write: function(string): (true) | (nil, Failure)): (true) | (nil, Failure)
  if config_get(c, "core.sharedrepository") == nil then return write(path) end
  local token, rtrouble = Rand.entropy(8)
  if token == nil then return nil, Failure.new("git: " .. tostring(rtrouble)) end
  local staged = Fs.dirname(path) .. "/tmp_obj_" .. Codec.hex(token)
  local wrote, wtrouble = write(staged)
  if not wrote then return nil, wtrouble end
  local shared, strouble = share_path(c, staged)
  if not shared then
    local _, _ = sys.unlink(staged)
    return nil, strouble
  end
  local moved, _, errno = sys.rename(staged, path)
  if not moved then
    local _, _ = sys.unlink(staged)
    return nil, Failure.system(errno, path)
  end
  -- What `write` made sure of is the name `staged`.
  return Fs.sync_dir(Fs.dirname(path))
end

--- Takes `path`'s lock as git does: creates `path.lock`, which no
--- other writer may then create, with the mode core.sharedRepository in
--- `c` asks for, and writes `data` to it. The lock is committed with
--- [`commit_lock`] or dropped with [`drop_lock`].
local function take_lock(c: Config, path: string, data: string): (string) | (nil, Failure)
  local lock = path .. ".lock"
  local fd, _, errno = sys.open(lock, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, FILE_MODE)
  if fd == nil then
    if errno == sys.EEXIST then
      return refuse("another git process holds the lock; remove it if none runs", lock)
    end
    return nil, Failure.system(errno, lock)
  end
  local file = Fs.from_fd(fd)
  local function share(): (true) | (nil, Failure)
    local st, _, st_errno = sys.fstat(fd)
    if st == nil then return nil, Failure.system(st_errno, lock) end
    local mode, trouble = shared_mode(c, st.mode & 0xFFF)
    if mode == nil then return nil, trouble end
    if mode ~= false and mode ~= (st.mode & 0xFFF) then
      local set, _, set_errno = sys.fchmod(fd, mode)
      if not set then return nil, Failure.system(set_errno, lock) end
    end
    return file:write(data)
  end
  local ok, trouble = share()
  local closed, ctrouble = file:close()
  if not ok then
    local _, _ = Fs.remove(lock)
    return nil, trouble
  end
  if not closed then
    local _, _ = Fs.remove(lock)
    return nil, ctrouble
  end
  return lock
end

--- Writes `data` in place of what the held lock `lock` holds, which
--- makes the lock a new file: it gets a shared repository's mode again.
local function write_locked(c: Config, lock: string, data: string): (true) | (nil, Failure)
  local wrote, trouble = Fs.write(lock, data, FILE_MODE)
  if not wrote then return nil, trouble end
  return share_path(c, lock)
end

--- Appends `line` to the reflog at `path`, made where it is missing. It
--- gets a shared repository's mode each time, as in git; one that is
--- another member's keeps the mode it has.
local function append_log(c: Config, path: string, line: string): (true) | (nil, Failure)
  local logged, trouble = Fs.append(path, line, FILE_MODE)
  if not logged then return nil, trouble end
  local shared, strouble = share_path(c, path)
  if not shared and strouble.errno ~= sys.EPERM then return nil, strouble end
  return true
end

--- Puts what `lock` holds in the place of the file it locks, on storage: a loss of power leaves the old file or the
--- new, never an empty one, which for a ref or the index is a repository that does not open. The new one is there to
--- stay unless `may_go`. Where that alone fails, the new file is in place all the same.
local function commit_lock(lock: string, may_go?: boolean): (true) | (nil, Failure)
  local path = lock:sub(1, -6)
  local function moved(): (true) | (nil, Failure)
    local file, trouble = Fs.open_read(lock)
    if file == nil then return nil, trouble end
    local synced, strouble = file:sync()
    local _, _ = file:close()
    if not synced then return nil, Failure.within(strouble, lock) end
    return Fs.rename(lock, path)
  end
  local ok, trouble = moved()
  if not ok then
    local _, _ = Fs.remove(lock)
    return nil, trouble
  end
  if may_go == true then return true end
  return Fs.sync_dir(Fs.dirname(path))
end

local function drop_lock(lock: string)
  local _, _ = Fs.remove(lock)
end

--- `value` as a config file's value, quoted: nil where one line cannot hold it.
local function config_quoted(value: string): string?
  if value:find("[%c]") ~= nil then return nil end
  return '"' .. value:gsub('[\\"]', "\\%0") .. '"'
end

--- What the config says of the branch `name` that follows `origin`'s of
--- that name, one [`valid_ref`] takes, which holds no control character.
local function upstream(name: string): string
  return "[branch " .. config_quoted(name)! .. "]\n\tremote = origin\n\tmerge = " .. config_quoted("refs/heads/" .. name)! .. "\n"
end

--- Removes the directory `path` and those in it, which hold no file: one that does is refused.
local function remove_empty(path: string): (true) | (nil, Failure)
  local names, trouble = Fs.list(path)
  if names == nil then return nil, trouble end
  for _, name in ipairs(names) do
    local st, _ = sys.lstat(path .. "/" .. name)
    if st ~= nil and st.kind == "dir" then
      local gone, why = remove_empty(path .. "/" .. name)
      if not gone then return nil, why end
    end
  end
  local gone, _, errno = sys.rmdir(path)
  if not gone then return nil, Failure.system(errno, path) end
  return true
end

--- Puts what `change` makes of the config file at `path` in its place,
--- under its lock and with its mode: `change` is given the text, "" for no
--- file, its last line ended. A link stays a link to the file changed.
local function change_config(path: string, change: function(text: string): string): (true) | (nil, Failure)
  local real, _ = Fs.absolute(path)
  local link, _ = sys.lstat(path)
  if real == nil and link ~= nil then return refuse("a link to a file that is not there", path) end
  local file = real or path
  local lock, ltrouble = take_lock({}, file, "")
  if lock == nil then return nil, ltrouble end
  local text, trouble = Fs.read(file)
  if text == nil then
    if trouble.errno ~= sys.ENOENT then
      drop_lock(lock)
      return nil, trouble
    end
    text = ""
  end
  if text ~= "" and text:sub(-1) ~= "\n" then text = text .. "\n" end
  local old, _ = sys.stat(file)
  local mode = if old ~= nil then old.mode & 0x1FF else nil end
  local wrote, wtrouble = Fs.write(lock, change(text), mode or FILE_MODE)
  if not wrote then
    drop_lock(lock)
    return nil, wtrouble
  end
  local new, _ = sys.lstat(lock)
  if mode ~= nil and new ~= nil and (new.mode & 0x1FF) ~= mode then
    local set, _, errno = sys.chmod(lock, mode)
    if not set then
      drop_lock(lock)
      return nil, Failure.system(errno, lock)
    end
  end
  return commit_lock(lock)
end

------------------------------------------------------------------
-- objects
------------------------------------------------------------------

local function parse_person(line: string): Git.Person?
  local name, email, time, tz = line:match("^(.-) <(.-)> (%-?%d+) ([%+%-]%d%d%d%d)$")
  if name == nil or email == nil or time == nil or tz == nil then return nil end
  return { name = name, email = email, time = math.tointeger(tonumber(time)) or 0, tz = tz }
end

local function format_person(p: Git.Person): string
  return p.name .. " <" .. p.email .. "> " .. tostring(p.time) .. " " .. p.tz
end

local function parse_commit(oid: string, data: string): (Git.Commit) | (nil, Failure)
  local header_end = data:find("\n\n", 1, true)
  local header = if header_end ~= nil then data:sub(1, header_end) else data .. "\n" end
  local message = if header_end ~= nil then data:sub(header_end + 2) else "" end
  local tree: string?
  local parents: mut {string} = {}
  local author, committer: Git.Person?, Git.Person?
  for line in header:gmatch("([^\n]*)\n") do
    local key, value = line:match("^(%S+) (.*)$")
    if key == nil or value == nil then
      -- a continuation line of a multi-line header (gpgsig, mergetag)
    elseif key == "tree" and tree == nil then
      tree = value
    elseif key == "parent" then
      parents[#parents + 1] = value
    elseif key == "author" and author == nil then
      author = parse_person(value)
    elseif key == "committer" and committer == nil then
      committer = parse_person(value)
    end
  end
  if tree == nil or not is_oid(tree) or author == nil or committer == nil then
    return refuse("commit " .. oid .. " is malformed")
  end
  return {
    oid = oid, tree = tree, parents = parents,
    author = author, committer = committer, message = message,
  }
end

local function parse_tree(oid: string, data: string): ({Git.TreeEntry}) | (nil, Failure)
  local entries: mut {Git.TreeEntry} = {}
  local at = 1
  while at <= #data do
    local space = data:find(" ", at, true)
    local nul = space and data:find("\0", space, true)
    if space == nil or nul == nil or nul + 20 > #data then
      return refuse("tree " .. oid .. " is malformed")
    end
    entries[#entries + 1] = {
      mode = data:sub(at, space - 1),
      name = data:sub(space + 1, nul - 1),
      oid = Codec.hex(data:sub(nul + 1, nul + 20)),
    }
    at = nul + 21
  end
  return entries
end

--- Whether a tree entry's mode is a tree's, which old histories write
--- with a zero before it.
local function is_tree_mode(mode: string): boolean
  return mode == "40000" or mode:find("^0+40000$") ~= nil
end

--- The mode in a tree entry as the integer an index entry holds.
local function mode_number(mode: string): integer
  return math.tointeger(tonumber(mode, 8)) or 0
end

local function mode_text(mode: integer): string
  return string.format("%o", mode)
end

--- A tree's entries sort by name, a subtree's name as if it ended in `/`.
local function tree_key(name: string, mode: integer): string
  return if mode == 0x4000 then name .. "/" else name end
end

------------------------------------------------------------------
-- the repository
------------------------------------------------------------------

--- A path and what is recorded for it: the mode and raw oid.
local record Recorded
  mode: integer
  oid: string
end

--- What is at a worktree path.
local record Seen
  --- Its lstat; nil when nothing is there.
  st?: sys.Stat
  --- Its bytes as a blob (a link's target); nil unless a file or link.
  blob?: string
  --- What `add` would record for it; nil unless a file or link.
  recorded?: Recorded
end

--- The directory that holds `path`, a path beneath the worktree `top`, and
--- the path's last name: each directory on the way is opened from the one
--- above it ([`Fs.Dir`]), so a link swapped in on the way after a check
--- fails, and what is read by the name lies in the tree. A process that
--- serves a sandboxed one reads by this what that one may change.
local function open_beneath(top: string, path: string): (Fs.Dir, string) | (nil, Failure)
  local real, why = sys.realpath(top)
  if real == nil then return nil, Failure.new(why, top) end
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  local at, trouble = Fs.dir(real)
  if at == nil then return nil, trouble end
  for i = 1, #parts - 1 do
    local inner, next_trouble = at:dir(parts[i]!)
    at:close()
    if inner == nil then return nil, next_trouble end
    at = inner
  end
  return at, parts[#parts]!
end

--- The bytes of the file at `path` beneath the worktree `top`
--- ([`open_beneath`]). With `limit`, at most that many bytes.
local function read_beneath(top: string, path: string, limit?: integer): (string) | (nil, Failure)
  local dir, name = open_beneath(top, path)
  if dir == nil then return nil, name end
  local data, trouble = dir:read(name, limit)
  dir:close()
  if data == nil then return nil, trouble end
  return data
end

--- What the link at `path` beneath the worktree `top` leads to
--- ([`open_beneath`]), and what the link itself is.
local function link_beneath(top: string, path: string): (string, sys.Stat) | (nil, Failure)
  local dir, name = open_beneath(top, path)
  if dir == nil then return nil, name end
  local target, trouble = dir:readlink(name)
  local st, why, errno = sys.fstatat(dir.fd, name)
  dir:close()
  if target == nil then return nil, trouble end
  if st == nil then return nil, Failure.of_errno(errno, why, path) end
  return target, st
end

--- `above` and then the rules of `text`, the ignore file `file`, for the paths under `base`; refused once the files
--- in force together are past [`MAX_RULES`].
local function more_ignores(above: Ignores, text: string, base: string, file: string): (Ignores) | (nil, Failure)
  local size = above.size + #text
  if size > MAX_RULES then
    return nil, Failure.new("git: with this ignore file, more than 1 MiB of them hold for one directory, the most " ..
        "this module reads", file)
  end
  local rules: mut {IgnoreRule} = {}
  parse_ignore(text, base, rules)
  return { rules = rules, above = above, size = size }
end

--- `above` and then the rules of the .gitignore of the directory `dir` (`""`, `src/`) of the worktree `top`.
local function ignores_of(top: string, dir: string, above: Ignores): (Ignores) | (nil, Failure)
  local name = dir .. ".gitignore"
  -- git reads no .gitignore that is a symbolic link (O_NOFOLLOW): its text would come from outside the tree.
  local st, _ = sys.lstat(top .. "/" .. name)
  if st == nil or st.kind ~= "file" then return above end
  local text, _ = read_beneath(top, name, MAX_RULES + 1)
  if text == nil then return above end
  return more_ignores(above, text, dir, name)
end

--- Which directories of a worktree are real ones, asked once each.
local record RealDirs
  top: string
  mut known: mut {string:boolean}
end

--- Whether each directory `path` is in, from the worktree's top, is a
--- directory there and no link: only then does git take what is at `path`
--- for the worktree's own.
local function in_real_dirs(dirs: RealDirs, path: string): boolean
  local dir = path:match("^(.*)/[^/]*$")
  if dir == nil then return true end
  local known = dirs.known[dir]
  if known == nil then
    known = false
    if in_real_dirs(dirs, dir) then
      local st, _ = sys.lstat(dirs.top .. "/" .. dir)
      known = st ~= nil and st.kind == "dir"
    end
    dirs.known[dir] = known
  end
  return known
end

--- The failure of a file larger than an object this module reads.
local function too_large(path: string): Failure
  return Failure.new("git: a file larger than 256 MiB, the most this module reads of one", path)
end

--- The attributes files read so far for one `add` or `status`.
local record AttrCache
  --- Those under the worktree, by directory (`""`, `src/`).
  mut dirs: mut {string:AttrFile}
  --- The global file and the repository's own (info/attributes), the
  --- lowest and the highest in rank; nil until read.
  mut global?: AttrFile
  mut info?: AttrFile
  --- When, on the monotonic clock, the work ends undone; nil for never.
  deadline?: integer
end

------------------------------------------------------------------
-- push: pkt-lines, the ref advertisement, packs
------------------------------------------------------------------

local KIND_CODES: {Git.Kind:integer} = { commit = 1, tree = 2, blob = 3, tag = 4 }
--- The most bytes one pkt-line may hold, its 4 length digits too.
local MAX_PKT <const> = 65520
--- The most bytes of a reply `push` reads: a remote's refs can be many.
local MAX_REPLY <const> = 1 << 26

--- `line` as a pkt-line: its length, with the 4 digits, as hex.
local function pkt(line: string): string
  return ("%04x"):format(#line + 4) .. line
end

--- The pkt-lines of `data`, each without its trailing newline, a flush
--- as "". `what` names the data in a refusal. An empty pkt-line
--- ("0004"), which git sends none of, is refused.
local function pkt_lines(data: string, what: string): ({string}) | (nil, Failure)
  local out: mut {string} = {}
  local at = 1
  while at <= #data do
    local digits = data:sub(at, at + 3)
    local n = if digits:find("^%x%x%x%x$") ~= nil then math.tointeger(tonumber(digits, 16)) else nil end
    if n == nil or (n ~= 0 and n <= 4) or n > MAX_PKT or at + math.max(n, 4) - 1 > #data then
      return refuse(what .. " is not pkt-lines at byte " .. tostring(at))
    end
    if n == 0 then
      out[#out + 1] = ""
      at = at + 4
    else
      out[#out + 1] = (data:sub(at + 4, at + n - 1):gsub("\n$", ""))
      at = at + n
    end
  end
  return out
end

--- What a remote's `git-receive-pack` or `git-upload-pack` advertises.
local record Advertisement
  --- Each ref's oid, by full name.
  refs: {string:string}
  --- Objects the remote holds through its alternates (`.have` lines).
  haves: {string}
  --- The capabilities, by name (`report-status`, `atomic`).
  caps: {string:boolean}
  --- What each symbolic ref the remote names (`symref=HEAD:refs/heads/main`) points at.
  symrefs: {string:string}
  --- The commits a shallow remote's history is cut at (`shallow` lines),
  --- which an upload-pack alone may send.
  shallow: {string}
end

local function parse_advertisement(body: string, url: string, service?: string): (Advertisement) | (nil, Failure)
  service = service or "git-receive-pack"
  local lines, trouble = pkt_lines(body, url .. "'s refs")
  if lines == nil then return nil, trouble end
  if lines[1] ~= "# service=" .. service or lines[2] ~= "" then
    return refuse(url .. " sent no " .. service .. " advertisement")
  end
  local refs: mut {string:string} = {}
  local haves: mut {string} = {}
  local caps: mut {string:boolean} = {}
  local symrefs: mut {string:string} = {}
  local shallow: mut {string} = {}
  for i = 3, #lines do
    local line = lines[i]!
    if line == "" then break end
    if i == 3 then
      local nul = line:find("\0", 1, true)
      if nul == nil then return refuse(url .. "'s first ref names no capabilities") end
      for cap in line:sub(nul + 1):gmatch("%S+") do
        caps[(cap:gsub("=.*", ""))] = true
        local from, to = cap:match("^symref=([^:]+):(.+)$")
        if from ~= nil and to ~= nil then symrefs[from] = to end
      end
      line = line:sub(1, nul - 1)
    end
    local oid, name = line:match("^(%x+) (.+)$")
    local cut = line:match("^shallow (%x+)$")
    if line:find("^shallow ") ~= nil and service ~= "git-upload-pack" then
      -- A pack pushed is cut against the haves' whole history, which a
      -- shallow remote lacks.
      return refuse(url .. " is a shallow repository")
    elseif cut ~= nil and is_oid(cut) then
      shallow[#shallow + 1] = cut
    elseif oid == nil or name == nil or not is_oid(oid) then
      return refuse(url .. " sent a malformed ref line: " .. line:sub(1, 100))
    elseif name == ".have" then
      haves[#haves + 1] = oid
    elseif name ~= "capabilities^{}" then
      refs[name] = oid
    end
  end
  return { refs = refs, haves = haves, caps = caps, symrefs = symrefs, shallow = shallow }
end

--- `n` bytes, in the largest unit that holds it whole: "2 GiB", "512 KiB".
local function size_text(n: integer): string
  local units: {string} = { "KiB", "MiB", "GiB" }
  for i = #units, 1, -1 do
    local shift = 10 * i
    if n >= (1 << shift) and n % (1 << shift) == 0 then
      return tostring(n >> shift) .. " " .. units[i]!
    end
  end
  return String.counted(n, "byte")
end

--- One smart-HTTP conversation with a remote: what each request of
--- `push`, [`remote_refs`] and `fetch` shares.
local record Remote
  url: string
  --- `url` less trailing slashes.
  base: string
  headers: {string:string}
  timeout_ns: integer
  classical?: boolean
  --- The replies still to serve, as [`Http.Options.script`]: each
  --- request takes the first.
  mut script?: {string}
  sent?: mut {string}
  --- The clause that ends a redirect's refusal: "push to that URL".
  redirected: string
  carrier?: Git.Carrier
end

--- What a remote answered one request.
local record RemoteReply
  status: integer
  --- The reply, or "" where it was staged in `file`.
  body: string
  headers: {string:string}
  --- Where a staged reply was asked for: the unnamed file that holds
  --- it, `size` bytes, which the caller closes.
  file?: integer
  size: integer
end

--- The fields `push`, [`remote_refs`] and `fetch` take alike.
local interface RemoteOptions
  headers?: {string:string}
  timeout_ns: integer
  classical?: boolean
  script?: {string}
  sent?: mut {string}
  carrier?: Git.Carrier
end

--- A conversation with the remote at `url`; refused when the URL holds
--- credentials, which go in `opts.headers` so no error names them.
local function remote_of(url: string, opts: RemoteOptions, redirected: string): (Remote) | (nil, Failure)
  local scheme, userinfo, rest = url:match("^(%a[%w+.-]*://)([^/@]*)@(.*)$")
  if scheme ~= nil and userinfo ~= nil and rest ~= nil then
    return refuse(scheme .. rest .. " has credentials in its URL; send them in opts.headers")
  end
  local headers: mut {string:string} = {}
  local named = false
  for k, v in pairs(opts.headers or {}) do
    headers[k] = v
    named = named or k:lower() == "user-agent"
  end
  if not named then headers["User-Agent"] = "git/cosmic" end
  return {
    url = url, base = (url:gsub("/+$", "")), headers = headers, timeout_ns = opts.timeout_ns,
    classical = opts.classical, script = opts.script, sent = opts.sent, redirected = redirected,
    carrier = opts.carrier,
  }
end

--- A file in `dir` that no other path names: made new and unlinked at
--- once, so nothing is left of it when it is closed, whatever stops. Its
--- name starts `tmp_`, which `git gc` takes out of a pack directory, for
--- the one case it stays: an unlink that fails.
local function unnamed_file(dir: string): (integer) | (nil, Failure)
  local token, rtrouble = Rand.entropy(8)
  if token == nil then return nil, Failure.new("git: " .. tostring(rtrouble)) end
  local path = dir .. "/tmp_reply_" .. Codec.hex(token)
  local fd, _, errno = sys.open(path, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, 0x180)
  if fd == nil then return nil, Failure.system(errno, path) end
  local unlinked, _, uerrno = sys.unlink(path)
  if not unlinked then
    local _, _ = sys.close(fd)
    return nil, Failure.system(uerrno, path)
  end
  return fd
end

--- One request to `path` beneath the remote, its reply read whole up to
--- `most` bytes: a POST of `body` with `content_type` where given, else
--- a GET. What it wrote goes to `r.sent`. A redirect is refused, not
--- followed: a POST it turned into a GET would not push. With `stage`, a
--- directory, the reply goes to an unnamed file there as it comes, and
--- that file is the reply's `file`: the reply is never held whole. The
--- file is made before the request, so a store it cannot be made in
--- sends nothing.
local function remote_exchange(r: Remote, path: string, most: integer, body?: string, content_type?: string, accept?: string,
                               stage?: string): (RemoteReply) | (nil, Failure)
  local Http = require("cosmic.http")
  local target = r.base .. path
  local staged: integer? = nil
  if stage ~= nil then
    local fd, strouble = unnamed_file(stage)
    if fd == nil then return nil, strouble end
    staged = fd
  end
  -- The file is closed however the block ends, a raise (memory, at the
  -- read back of a large reply) included.
  local _ <close> = Defer.new(function()
    local fd = staged
    staged = nil
    if fd ~= nil then local _, _ = sys.close(fd) end
  end)
  local headers: mut {string:string} = {}
  for k, v in pairs(r.headers) do
    headers[k] = v
  end
  if content_type ~= nil then headers["Content-Type"] = content_type end
  if accept ~= nil then headers["Accept"] = accept end
  local script = r.script
  if script ~= nil then r.script = { table.unpack(script, 2) } end
  local response, trouble = Http.open(target, {
    method = if body ~= nil then "POST" else nil end, body = body, headers = headers,
    timeout_ns = r.timeout_ns, classical = r.classical, script = script, follow = false,
  })
  if response == nil then return nil, trouble end
  local open = true
  local _ <close> = Defer.new(function()
    if open then
      open = false
      local _, _ = response:close()
    end
  end)
  local parts: mut {string} = {}
  local got = 0
  while true do
    local chunk, rtrouble = response:read(1 << 16)
    if chunk == nil then return nil, rtrouble end
    if chunk == false then break end
    got = got + #chunk
    if got > most then return refuse(target .. " sent more than " .. size_text(most)) end
    local fd = staged
    if fd ~= nil then
      local wrote, wtrouble = Fs.from_fd(fd):write(chunk)
      if not wrote then return nil, Failure.within(wtrouble, "git: a fetch's reply") end
    else
      parts[#parts + 1] = chunk
    end
  end
  local record_to = r.sent
  if record_to ~= nil then
    local wrote = response:sent()
    record_to[#record_to + 1] = wrote
  end
  open = false
  local _, _ = response:close()
  if response.status // 100 == 3 then
    return refuse(target .. " redirects to " .. tostring(response.headers["location"]) .. "; " .. r.redirected)
  end
  -- One part is that part, not a copy of it.
  local whole_body = if #parts == 1 then parts[1]! else table.concat(parts) end
  -- The staged file is the caller's to close from here.
  local file = staged
  staged = nil
  return { status = response.status, body = whole_body, headers = response.headers, file = file, size = got }
end

--- The remote's refs for `service` (git-receive-pack or git-upload-pack),
--- from its first request. Refused: a status of 401, 403 or 404, which
--- GitHub answers for a repository the credentials cannot see, another
--- status but 200, and a server that is no smart-HTTP one.
local function remote_advertisement(r: Remote, service: string): (Advertisement) | (nil, Failure)
  local carrier = r.carrier
  if carrier ~= nil then
    local told, why = carrier:refs()
    if told == nil then return nil, why end
    for name, oid in pairs(told.refs) do
      if not is_oid(oid) then return refuse(r.url .. " names no commit for " .. name) end
    end
    local refs: mut {string:string} = {}
    for name, oid in pairs(told.refs) do
      refs[name] = oid
    end
    local symrefs: mut {string:string} = {}
    local head = told.head
    local at_head = if head ~= nil then refs[head] else nil end
    if head ~= nil and at_head ~= nil then
      symrefs["HEAD"] = head
      refs["HEAD"] = at_head
    end
    return { refs = refs, haves = {}, caps = { ["report-status"] = true, shallow = true, ["allow-any-sha1-in-want"] = true },
      symrefs = symrefs, shallow = {} }
  end
  local got, trouble = remote_exchange(r, "/info/refs?service=" .. service, MAX_REPLY)
  if got == nil then return nil, trouble end
  local status = got.status
  if status == 401 or status == 403 or status == 404 then
    return refuse(r.url .. " refused the credentials, or there is no such repository (status " ..
        tostring(status) .. ")")
  end
  if status ~= 200 then return refuse(r.url .. " answered status " .. tostring(status)) end
  local want = "application/x-" .. service .. "-advertisement"
  local content_type = got.headers["content-type"]
  if (content_type or ""):sub(1, #want) ~= want then
    return refuse(r.url .. " is not a git smart-HTTP server (content-type " .. tostring(content_type) .. ")")
  end
  return parse_advertisement(got.body, r.url, service)
end

--- The header of one pack entry: the kind's code and the size, 4 bits
--- in the first byte and 7 in each one after.
local function pack_entry_header(code: integer, size: integer): string
  local out: mut {string} = {}
  local b = (code << 4) | (size & 15)
  size = size >> 4
  while size > 0 do
    out[#out + 1] = string.char(b | 0x80)
    b = size & 0x7f
    size = size >> 7
  end
  out[#out + 1] = string.char(b)
  return table.concat(out)
end

--- What a carrier brought, in the words a git server answers a fetch
--- with, so that both are read, checked and kept in one way.
local function carried_reply(carried: Git.Carried): (string) | (nil, Failure)
  local parts: mut {string} = {}
  for _, oid in ipairs(carried.cut) do
    local line = pkt("shallow " .. oid)
    parts[#parts + 1] = line
  end
  for _, oid in ipairs(carried.uncut) do
    local line = pkt("unshallow " .. oid)
    parts[#parts + 1] = line
  end
  if #parts > 0 then parts[#parts + 1] = "0000" end
  local nak = pkt("NAK\n")
  parts[#parts + 1] = nak
  local hasher, htrouble = Hash.hasher("unsafe-sha1")
  if hasher == nil then return nil, htrouble end
  local h <close> = hasher
  local function send(part: string)
    parts[#parts + 1] = part
    h:update(part)
  end
  send("PACK" .. string.pack(">I4I4", 2, #carried.objects))
  for _, object in ipairs(carried.objects) do
    local packed, ctrouble = Compress.encode("zlib", object.data)
    if packed == nil then return nil, ctrouble end
    send(pack_entry_header(KIND_CODES[object.kind]!, #object.data))
    send(packed)
  end
  local sum = h:digest()!
  parts[#parts + 1] = sum
  return table.concat(parts)
end
------------------------------------------------------------------
-- fetch: reading a pack a remote sent
------------------------------------------------------------------

--- The most bytes of a pack `fetch` reads.
local MAX_FETCH <const> = 1 << 30
--- The new objects of one `add` or one tree that wait to be put in the store together.
local record Batch
  record Held
    oid: string
    kind: Git.Kind
    data: string
  end
  mut objects: mut {Held}
  --- The names of `objects`.
  mut held: mut {string:boolean}
  --- The bytes of data in `objects`.
  mut bytes: integer
end

local function new_batch(): Batch
  return { objects = {}, held = {}, bytes = 0 }
end

--- The fewest objects of a batch that go in a pack: fewer are loose, two syncs each.
local PACK_FROM <const> = 32
--- The most bytes a batch holds before it is put in the store. A `git repack -a -d` that runs before the index
--- names those objects can take them out, as it can those of a large `git add`.
local BATCH_BYTES <const> = 32 << 20
--- The most bytes of an object that waits in a batch: the write of a larger one costs more than its syncs.
local BATCH_OBJECT <const> = 512 << 10

--- The most bytes the entries of a pack [`index_pack`] keeps expand to.
local MAX_INFLATED <const> = 1 << 31
--- The most objects a pack [`index_pack`] keeps may hold.
local MAX_PACK_OBJECTS <const> = 1 << 21
--- The most bytes of objects [`index_pack`] makes from a pack, whole or
--- from deltas: what bounds its work.
local MAX_RESOLVED <const> = 1 << 33
--- The most bytes of bases [`index_pack`] holds at once along one delta chain.
local MAX_LIVE <const> = 1 << 30
--- The most bytes of entries [`index_pack`] keeps inflated from its first
--- pass, first come; past them each is inflated again when resolved, so a
--- large pack costs time and not memory.
local KEEP_INFLATED <const> = 1 << 26

--- The zlib stream that starts at `at` in `data` and expands to `size`
--- bytes: the position after the stream. What it expands to is appended
--- to `out`, or dropped where `out` is nil, so a caller that only needs
--- the stream's end holds none of it. Positions in messages count from
--- `first`, the pack's byte 0.
local function inflate_at(data: Fs.Positional, at: integer, size: integer, limit: integer, first: integer,
                          out: mut {string}?): (integer) | (nil, Failure)
  local decoder, dtrouble = Compress.decoder("zlib")
  if decoder == nil then return nil, dtrouble end
  local d <close> = decoder
  local where = "at byte " .. tostring(at - first)
  local got = 0
  local fed = at
  -- A stream is about as long as what it expands to, and a few bytes
  -- more: feed that, then more while it has not ended.
  local chunk = math.min(size + 64, 1 << 16)
  while not d:done() do
    if fed > limit then return refuse("a pack entry is truncated, " .. where) end
    local stop = math.min(fed + chunk - 1, limit)
    local piece, trouble = d:update(data.sub(fed, stop))
    if piece == nil then
      return nil, Failure.within(trouble, "git: the pack entry " .. where)
    end
    fed = stop + 1
    while true do
      got = got + #piece
      if got > size then
        return refuse("a pack entry expands past its size, " .. where)
      end
      if out ~= nil then out[#out + 1] = piece end
      if not d:pending() then break end
      local more, mtrouble = d:update("")
      if more == nil then
        return nil, Failure.within(mtrouble, "git: the pack entry " .. where)
      end
      piece = more
    end
    chunk = 1 << 16
  end
  if got ~= size then
    return refuse("a pack entry has the wrong size, " .. where)
  end
  return fed - #d:rest()
end

--- One entry of a pack being indexed.
local record PackEntry
  --- Where it starts, from the pack's first byte (0).
  offset: integer
  --- Where it ends: the offset of the byte after it.
  stop: integer
  --- Its type code: 1 to 4, or 6 (OFS_DELTA) or 7 (REF_DELTA).
  code: integer
  --- Where its zlib stream starts, an index of the bytes read, and what
  --- it expands to: the object's size, or the delta's.
  at: integer
  size: integer
  --- What it expands to, kept from the first pass while the pack's kept
  --- bytes stay under KEEP_INFLATED; nil once used, or never kept.
  mut data?: string
  --- An OFS_DELTA's base, by offset.
  base_offset?: integer
  --- A REF_DELTA's base, by oid.
  base_oid?: string
  --- Once resolved: what it is and its name.
  mut kind?: Git.Kind
  mut oid?: string
end

--- The most pairs of a dropped and an added path a merge compares by
--- their lines to find a rename, and the most bytes of a blob it reads
--- for that; past them, only renames of the same blob are found.
local RENAME_PAIRS <const> = 10000
local RENAME_BYTES <const> = 1 << 20
--- The most bytes of blobs one side's rename search reads in all.
local RENAME_BUDGET <const> = 64 << 20
--- The empty blob, which git's merge pairs with nothing.
local EMPTY_BLOB <const> = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"

--- A dropped path, an added one, and how alike their lines are.
local record RenamePair
  from: string
  to: string
  score: number
end

--- The sides of a merge with their renames carried: see `renamed`.
local record Renamed
  base: {string:Git.TreeEntry}
  ours: {string:Git.TreeEntry}
  theirs: {string:Git.TreeEntry}
  --- Paths both sides moved, each to its own new name.
  clashes: {string}
end

--- How many links `place` has made, so each temporary name is new.
local links_placed = 0

--- A worktree file [`checkout_tree`] has written beside its path, to be
--- renamed into place once nothing can refuse.
local record StagedWrite
  path: string
  temporary: string
  leaf: string
  --- For a file of the tree: its path in the tree, and its stat data once staged.
  of?: string
  st?: sys.Stat
end

--- Writes `data` as `name` in `d`, a name nothing has: a file of `mode`
--- (`100644`, `100755`), less the umask, or a link (`120000`, `data` its
--- target). A failure leaves nothing there.
local function write_entry(d: Fs.Dir, name: string, mode: string, data: string): (true) | (nil, Failure)
  if mode ~= "120000" then
    local fd, _, errno = sys.openat(d.fd, name, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL,
      if mode == "100755" then DIR_MODE else FILE_MODE end)
    if fd == nil then return nil, Failure.system(errno, d.path .. "/" .. name) end
    local file = Fs.from_fd(fd)
    local wrote, wtrouble = file:write(data)
    local closed, ctrouble = file:close()
    if wrote and closed then return true end
    local _, _ = d:remove(name)
    return nil, Failure.within(if not wrote then wtrouble else ctrouble! end, d.path .. "/" .. name)
  end
  links_placed = links_placed + 1
  local temporary = ".linking." .. tostring(sys.getpid()) .. "." .. tostring(links_placed)
  local made, mtrouble = d:symlink(data, temporary)
  if made == nil then return nil, mtrouble end
  local moved, _, errno = sys.renameat(d.fd, temporary, name)
  if not moved then
    local _, _ = d:remove(temporary)
    return nil, Failure.system(errno, d.path .. "/" .. name)
  end
  return true
end

--- `path`, taken from `dir` where it is relative.
local function from_dir(dir: string, path: string): string
  return if path:sub(1, 1) == "/" then path else dir .. "/" .. path end
end

--- `path` with no link and no `..` in it, as [`Fs.absolute`] makes it,
--- where its last parts may not exist yet: the longest part of it that
--- does is resolved, and the rest, which may hold no `.` or `..`, put
--- after it.
local function absolute_new(path: string): (string) | (nil, Failure)
  local rest: mut {string} = {}
  local at = path:gsub("/+$", "")
  if at == "" then at = "/" end
  while true do
    local real, trouble = Fs.absolute(at)
    if real ~= nil then
      for i = #rest, 1, -1 do
        real = (if real == "/" then "" else real end) .. "/" .. rest[i]!
      end
      return real
    end
    if trouble.errno ~= sys.ENOENT then return nil, trouble end
    local leaf = at:match("[^/]+$")
    if leaf == nil or leaf == "." or leaf == ".." then
      return refuse(path .. " holds a . or .. part that does not exist")
    end
    rest[#rest + 1] = leaf
    at = at:sub(1, #at - #leaf):gsub("/+$", "")
    if at == "" then at = if path:sub(1, 1) == "/" then "/" else "." end end
  end
end

--- The bytes of `path` where it is a regular file of 4 KiB or less, as
--- git reads a gitdir file: no link followed, no pipe or device opened.
local function read_small(path: string): (string) | (nil, Failure)
  local st, _, errno = sys.lstat(path)
  if st == nil then return nil, Failure.system(errno, path) end
  if st.kind ~= "file" then return refuse(path .. " is not a regular file") end
  if st.size > 4096 then return refuse(path .. " is larger than 4 KiB") end
  return Fs.read(path)
end

--- What a pack entry holds, its deltas applied, its name not checked.
local record Resolved
  kind: Git.Kind
  data: string
end

--- Where a pack holds an object.
local record Stored
  pack: Pack
  offset: integer
end

--- A pack entry as the pack stores it.
local record StoredEntry
  --- Its type code: 1 to 4 for a whole object ([`KINDS`]), 6 or 7 for a delta.
  code: integer
  --- What its stream expands to: the object's size, or the delta's.
  size: integer
  --- A delta's base: where it is in the same pack (6), or its name (7).
  base_offset?: integer
  base_oid?: string
  --- Its zlib stream.
  stream: string
end

--- The entry at `offset` of the pack at `path` from its bytes `raw`, which
--- start there: its `stream` is the rest of them.
local function stored_entry(path: string, offset: integer, raw: string): (StoredEntry) | (nil, Failure)
  local c = raw:byte(1)!
  local kind_number = (c >> 4) & 7
  local size = c & 0x0F
  local shift = 4
  local at = 2
  while (c & 0x80) ~= 0 do
    c = raw:byte(at) or 0
    at = at + 1
    size = size | ((c & 0x7F) << shift)
    shift = shift + 7
  end
  if size < 0 or size > MAX_OBJECT or shift > 60 then
    return refuse("pack entry too large", path)
  end
  local base_offset: integer? = nil
  local base_oid: string? = nil
  if kind_number == 6 then
    local back: integer
    back, at = offset_varint(raw, at)
    if back <= 0 or back > offset then return refuse("delta base outside the pack", path) end
    base_offset = offset - back
  elseif kind_number == 7 then
    if #raw < at + 19 then return refuse("pack entry is truncated", path) end
    base_oid = Codec.hex(raw:sub(at, at + 19))
    at = at + 20
  elseif KINDS[kind_number] == nil then
    return refuse("pack entry of unknown type " .. tostring(kind_number), path)
  end
  return { code = kind_number, size = size, base_offset = base_offset, base_oid = base_oid, stream = raw:sub(at) }
end

--- The most times [`Repository.peek_object`] looks: enough for HEAD's
--- commit, a tag on it and its tree. A caller that reads more is better
--- served by the parsed indexes.
local PEEKS <const> = 4
--- The most bytes [`peek`] reads of an entry, and the most it expands to.
local PEEK_BYTES <const> = 1 << 16

--- What the entry at `offset` of the pack at `path` holds: nil where it is
--- a delta, where one read does not hold all of it, or where anything is
--- wrong. Where the entry ends is not known, so the caller checks the
--- object's name.
local function peek(path: string, offset: integer): Resolved?
  if offset < 12 then return nil end
  local opened, _ = Fs.open_read(path)
  if opened == nil then return nil end
  local raw: string? = nil
  do
    local file <close> = opened
    local got, _ = sys.pread(file.fd, PEEK_BYTES, offset)
    raw = got
  end
  if raw == nil or raw == "" then return nil end
  local entry, _ = stored_entry(path, offset, raw)
  local kind = if entry ~= nil then KINDS[entry.code] else nil end
  if entry == nil or kind == nil or entry.size > PEEK_BYTES then return nil end
  local decoder, _ = Compress.decoder("zlib")
  if decoder == nil then return nil end
  local d <close> = decoder
  local data, _ = d:update(entry.stream, entry.size + 1)
  if data == nil or #data ~= entry.size then return nil end
  return { kind = kind, data = data }
end

--- The key of the entry at `offset` of `p` in a table of entries.
local function place_key(p: Pack, offset: integer): string
  return p.path .. "@" .. tostring(offset)
end

--- What a method calls that is made after the methods: `open`, the
--- repository found from a path, as [`Git.open`] opens it.
local record Late end

--- Why a fetch that brings the commits `kept` cut is refused where one of
--- them is no cut of `cuts` any more; nil where each is.
local function lost_cut(cuts: {string:boolean}, kept: {string}): Failure?
  for _, oid in ipairs(kept) do
    if cuts[oid] == nil then
      return Failure.new("git: the cut at " .. oid ..
          " went while the fetch ran (the history was deepened, or pruned); fetch again")
    end
  end
  return nil
end

--- What a fetch asks a remote for.
local record Asking
  remote: Remote
  ad: Advertisement
  --- Each ref asked for and the object it is at there, and their order.
  found: {string:string}
  order: {string}
  --- Every ref the remote has, sorted.
  names: {string}
  --- The branch the remote's HEAD names.
  head?: string
  tags: Git.FetchTags
end

--- What a fetch has [`Repository.keep_pack_bytes`] do on the way: a
--- refusal of `settle` or `land` adds nothing to the store.
local record KeepSteps
  --- Called once the pack is whole and before any of it is in the store,
  --- with what tells the kind of an object the pack holds, and what the
  --- pack names that the store holds and it does not: commits and what
  --- tags are on, then trees.
  settle: function((function(string): Git.Kind?), {string}, {string}): (true) | (nil, Failure)
  --- Called once the pack is written under a temporary name, where the
  --- close to come may still fail, or is found in the store.
  land: function(): (true) | (nil, Failure)
  --- Called before a pack is refused that names what neither it nor the
  --- store holds.
  lacks: function()
end

--- What the remote sent for an [`Asking`].
local record Brought
  objects: integer
  --- The kind of an object the pack holds; nil where no pack came.
  arrived?: function(string): Git.Kind?
end

--- The objects the refs `order` are at in `found`.
local function wanted_tips(order: {string}, found: {string:string}): {string}
  local tips: mut {string} = {}
  for _, ref in ipairs(order) do
    tips[#tips + 1] = found[ref]!
  end
  return tips
end

--- A commit to walk, the `turn`th put in the queue.
local record Queued
  commit: Git.Commit
  turn: integer
end

--- Whether `a` is walked before `b`: the newer commit, and of those made
--- in one second the one queued first, so that a tip's parent waits for
--- the haves that may reach it.
local function walked_before(a: Queued, b: Queued): boolean
  local x, y = a.commit.committer.time, b.commit.committer.time
  if x ~= y then return x > y end
  return a.turn < b.turn
end

local class Repository is Git.Repo
  gitdir: string
  commondir: string
  worktree: string
  --- The index file: `gitdir`/index, or GIT_INDEX_FILE.
  index_file: string
  config: Config
  --- Only the repository's own files (no global or system file): what a read that must not depend on the user's host takes.
  local_config: Config
  --- Every object directory: the repository's, then its alternates.
  object_dirs: {string}
  --- The packs of each object directory, read when first needed.
  mut packs?: {Pack}
  --- The paths of the indexes `packs` was listed from, joined.
  mut listed?: string
  --- What [`peek_object`] finds objects by while `packs` is nil, and how
  --- many times it has looked.
  mut names?: {PackIndex.Names}
  mut peeks: integer
  --- Commits whose parents a shallow clone left out.
  mut shallow_cache?: {string:boolean}
  --- Resolved pack objects by "<pack path>@<offset>", for delta bases.
  mut cache: mut {string:Resolved}
  --- The bytes of data `cache` holds.
  mut cached: integer
  --- Why the first pack that could not be read was skipped, to name
  --- when an object is then not found.
  mut pack_trouble?: Failure

  function list_packs(self): {Pack}
    local packs = self.packs
    if packs ~= nil then return packs end
    self.names = nil
    local found: mut {Pack} = {}
    local paths = self:pack_indexes()
    for _, path in ipairs(paths) do
      -- A pack whose index cannot be read is skipped, as git skips
      -- it: the other packs and the loose objects still read.
      local p, trouble = load_pack(path)
      if p ~= nil then
        found[#found + 1] = p
      elseif self.pack_trouble == nil then
        self.pack_trouble = trouble
      end
    end
    self.packs = found
    self.listed = table.concat(paths, "\0")
    return found
  end

  --- The paths of the index of each pack in the store now.
  function pack_indexes(self): {string}
    local paths: mut {string} = {}
    for _, dir in ipairs(self.object_dirs) do
      local names, _ = sys.readdir(dir .. "/pack")
      local sorted: mut {string} = {}
      for name in pairs(names or {}) do
        if name:find("%.idx$") then sorted[#sorted + 1] = name end
      end
      table.sort(sorted)
      for _, name in ipairs(sorted) do
        paths[#paths + 1] = dir .. "/pack/" .. name
      end
    end
    return paths
  end

  --- Forgets the packs listed where others are in the store now, as another program or another [`Repo`] may have added
  --- one: whether it did.
  function forget_moved_packs(self): boolean
    if self.packs == nil then return false end
    -- An index that did not read may be a new one of the same name now.
    if self.pack_trouble == nil and table.concat(self:pack_indexes(), "\0") == self.listed then
      return false
    end
    self.packs = nil
    self.pack_trouble = nil
    self.cache = {}
    self.cached = 0
    return true
  end

  --- The object `oid` as the first pack that names it holds it, read with
  --- no index parsed: parsing looks at every entry, and a caller may want
  --- one commit. nil where a look is not enough, for
  --- [`find_packed`] to find the object or to say what is wrong.
  function peek_object(self, oid: string): Git.Object?
    if self.packs ~= nil or self.peeks >= PEEKS then return nil end
    self.peeks = self.peeks + 1
    local names = self.names
    if names == nil then
      local found: mut {PackIndex.Names} = {}
      for _, path in ipairs(self:pack_indexes()) do
        local idx, _ = Fs.read(path)
        local pack = if idx ~= nil then (PackIndex.names(idx, path)) else nil end
        if pack ~= nil then found[#found + 1] = pack end
      end
      self.names = found
      names = found
    end
    local raw = raw_of(oid)
    for _, pack in ipairs(names) do
      local offset = PackIndex.find(pack, raw)
      if offset ~= nil then
        local found = peek(pack.path, offset)
        if found == nil or (name_of(found.kind, found.data)) ~= oid then return nil end
        return { oid = oid, kind = found.kind, data = found.data }
      end
    end
    return nil
  end

  --- Where a pack holds `oid`: the first that does, false where none does.
  function find_packed(self, oid: string): Stored | false
    local packs = self:list_packs()
    local raw = raw_of(oid)
    for _, p in ipairs(packs) do
      local offset = pack_find(p, raw)
      if offset ~= nil then return { pack = p, offset = offset } end
    end
    return false
  end

  --- The pack entry at `offset` as the pack stores it, its base not looked at.
  function pack_entry(self, p: Pack, offset: integer): (StoredEntry) | (nil, Failure)
    local stop, strouble = pack_entry_end(p, offset)
    if stop == nil then return nil, strouble end
    if stop <= offset then return refuse("pack entry has no end", p.path) end
    local opened, otrouble = Fs.open_read(p.path)
    if opened == nil then return nil, otrouble end
    local raw, rtrouble: string?, Failure?
    do
      local file <close> = opened
      raw, rtrouble = Fs.take_at(file.fd, stop - offset, offset, p.path)
    end
    if raw == nil then return nil, rtrouble! end
    return stored_entry(p.path, offset, raw)
  end

  --- What the pack entry at `offset` holds, its deltas applied. Its name
  --- is not checked: a caller that gives it to another hashes it, once,
  --- and a wrong base makes that hash wrong.
  function read_packed(self, p: Pack, offset: integer, depth: integer): (Resolved) | (nil, Failure)
    if depth > MAX_DELTA_DEPTH then return refuse("delta chain too deep", p.path) end
    local key = place_key(p, offset)
    local hit = self.cache[key]
    if hit ~= nil then return hit end
    local entry, etrouble = self:pack_entry(p, offset)
    if entry == nil then return nil, etrouble end
    local base: Resolved? = nil
    local base_offset, base_oid = entry.base_offset, entry.base_oid
    if base_offset ~= nil then
      local b, btrouble = self:read_packed(p, base_offset, depth + 1)
      if b == nil then return nil, btrouble end
      base = b
    elseif base_oid ~= nil then
      local b, btrouble = self:read_object(base_oid, depth + 1)
      if b == nil then return nil, btrouble end
      base = { kind = b.kind, data = b.data }
    end
    local data, dtrouble = Compress.decode("zlib", entry.stream, { max_bytes = entry.size })
    if data == nil then return nil, dtrouble end
    if #data ~= entry.size then return refuse("pack entry size mismatch", p.path) end
    local object: Resolved
    if base ~= nil then
      local result, atrouble = apply_delta(base.data, data)
      if result == nil then return nil, atrouble end
      object = { kind = base.kind, data = result }
    else
      object = { kind = KINDS[entry.code]!, data = data }
    end
    if self.cached + #object.data > CACHE_BYTES then
      self.cache = {}
      self.cached = 0
    end
    self.cache[key] = object
    self.cached = self.cached + #object.data
    return object
  end

  function read_loose(self, oid: string): (Git.Object | false) | (nil, Failure)
    for _, dir in ipairs(self.object_dirs) do
      local path = dir .. "/" .. oid:sub(1, 2) .. "/" .. oid:sub(3)
      local packed, trouble = Fs.read(path)
      if packed ~= nil then
        local raw, dtrouble = Compress.decode("zlib", packed, { max_bytes = MAX_OBJECT })
        if raw == nil then return nil, dtrouble end
        local kind_name, size, nul = raw:match("^(%a+) (%d+)()\0")
        local kind = KIND_NAMES[kind_name or ""]
        if kind == nil or nul == nil then
          return refuse("loose object is malformed", path)
        end
        local data = raw:sub(nul + 1)
        if tonumber(size) ~= #data then return refuse("loose object size mismatch", path) end
        return { oid = oid, kind = kind, data = data }
      elseif trouble.errno ~= sys.ENOENT and trouble.errno ~= sys.ENOTDIR then
        return nil, trouble
      end
    end
    return false
  end

  function read_object(self, oid: string, depth: integer, rescanned?: boolean): (Git.Object) | (nil, Failure)
    if not is_oid(oid) then return refuse("not an object name: " .. oid) end
    local loose, ltrouble = self:read_loose(oid)
    if loose == nil then return nil, ltrouble end
    local object: Git.Object? = if loose ~= false then loose else nil end
    if object == nil then
      local peeked = if rescanned ~= true then self:peek_object(oid) else nil end
      if peeked ~= nil then return peeked end
      local stored = self:find_packed(oid)
      if stored ~= false then
        local found, trouble = self:read_packed(stored.pack, stored.offset, depth)
        if found == nil then return nil, trouble end
        object = { oid = oid, kind = found.kind, data = found.data }
      end
    end
    if object == nil and self.packs ~= nil and rescanned ~= true then
      -- Another program may have repacked since the packs were listed:
      -- list them again, once.
      self.packs = nil
      self.pack_trouble = nil
      self.cache = {}
      self.cached = 0
      return self:read_object(oid, depth, true)
    end
    if object == nil then
      local skipped = self.pack_trouble
      if skipped ~= nil then
        return refuse("object " .. oid .. " is not in the store, and a pack was skipped: " .. tostring(skipped))
      end
      return refuse("object " .. oid .. " is not in the store")
    end
    local named, ntrouble = name_of(object.kind, object.data)
    if named == nil then return nil, ntrouble end
    if named ~= oid then
      return refuse("object " .. oid .. " is corrupt: its content hashes to another name")
    end
    return object
  end

  function read(self, oid: string): (Git.Object) | (nil, Failure)
    return self:read_object(oid, 0)
  end

  function has(self, oid: string): boolean
    return self:holds(oid) or (self:forget_moved_packs() and self:holds(oid))
  end

  --- What [`has`] says from the packs listed before. For a writer, which only stores an object of a newer pack twice,
  --- and for a loop over many objects, after one [`forget_moved_packs`]: a look at the store for each one absent is slow.
  function holds(self, oid: string): boolean
    if not is_oid(oid) then return false end
    for _, dir in ipairs(self.object_dirs) do
      local st, _ = sys.lstat(dir .. "/" .. oid:sub(1, 2) .. "/" .. oid:sub(3))
      if st ~= nil then return true end
    end
    return self:find_packed(oid) ~= false
  end

  function read_kind(self, oid: string, kind: Git.Kind): (Git.Object) | (nil, Failure)
    local object, trouble = self:read(oid)
    if object == nil then return nil, trouble end
    if object.kind ~= kind then
      return refuse(oid .. " is a " .. object.kind .. ", not a " .. kind)
    end
    return object
  end

  function commit_info(self, oid: string): (Git.Commit) | (nil, Failure)
    local object, trouble = self:read_kind(oid, "commit")
    if object == nil then return nil, trouble end
    return parse_commit(oid, object.data)
  end

  function tree(self, oid: string): ({Git.TreeEntry}) | (nil, Failure)
    local object, trouble = self:read_kind(oid, "tree")
    if object == nil then return nil, trouble end
    return parse_tree(oid, object.data)
  end

  --- Writes an object to the store, unless it is there already, and
  --- returns its oid. With `batch` it may wait there: it is in the store
  --- once [`keep_batch`] returns true.
  function write_object(self, kind: Git.Kind, data: string, batch?: Batch): (string) | (nil, Failure)
    local oid, ntrouble = name_of(kind, data)
    if oid == nil then return nil, ntrouble end
    if (batch ~= nil and batch.held[oid] ~= nil) or self:holds(oid) then return oid end
    if batch == nil or #data > BATCH_OBJECT then
      local ok, trouble = self:write_loose(oid, kind, data)
      if not ok then return nil, trouble end
      return oid
    end
    batch.objects[#batch.objects + 1] = { oid = oid, kind = kind, data = data }
    batch.held[oid] = true
    batch.bytes = batch.bytes + #data
    if batch.bytes >= BATCH_BYTES then
      local ok, trouble = self:keep_batch(batch)
      if not ok then return nil, trouble end
    end
    return oid
  end

  --- Puts what waits in `batch` in the store and empties it: many objects as one pack, which costs the syncs of two
  --- files, and a few as loose objects, so that small commits do not fill the store with packs.
  function keep_batch(self, batch: Batch): (true) | (nil, Failure)
    local objects = batch.objects
    batch.objects, batch.held, batch.bytes = {}, {}, 0
    if #objects < PACK_FROM then
      for _, object in ipairs(objects) do
        local ok, trouble = self:write_loose(object.oid, object.kind, object.data)
        if not ok then return nil, trouble end
      end
      return true
    end
    local hasher, htrouble = Hash.hasher("unsafe-sha1")
    if hasher == nil then return nil, htrouble end
    local h <close> = hasher
    local head = "PACK" .. string.pack(">I4I4", 2, #objects)
    h:update(head)
    local parts: mut {string} = { head }
    local offset = #head
    local indexed: mut {PackIndex.Object} = {}
    for _, object in ipairs(objects) do
      local packed, ctrouble = Compress.encode("zlib", object.data)
      if packed == nil then return nil, ctrouble end
      local entry = pack_entry_header(KIND_CODES[object.kind]!, #object.data) .. packed
      h:update(entry)
      parts[#parts + 1] = entry
      indexed[#indexed + 1] = { raw = raw_of(object.oid), offset = offset, crc = sums.crc32(entry) }
      offset = offset + #entry
    end
    local checksum, strouble = h:digest()
    if checksum == nil then return nil, Failure.within(strouble, "git") end
    parts[#parts + 1] = checksum
    local stored, trouble = self:store_pack(checksum, indexed, function(file: Fs.Staged): (true) | (nil, Failure)
      for _, part in ipairs(parts) do
        local wrote, wtrouble = file:write(part)
        if not wrote then return nil, wtrouble end
      end
      return true
    end)
    if stored == nil then return nil, trouble end
    return true
  end

  --- Writes an object that is not in the store there, as a file of its own.
  function write_loose(self, oid: string, kind: Git.Kind, data: string): (true) | (nil, Failure)
    local dir = self.object_dirs[1]! .. "/" .. oid:sub(1, 2)
    local made, mtrouble = shared_dirs(self.config, dir)
    if not made then return nil, mtrouble end
    local packed, ctrouble = Compress.encode("zlib", kind .. " " .. tostring(#data) .. "\0" .. data)
    if packed == nil then return nil, ctrouble end
    local path = dir .. "/" .. oid:sub(3)
    return store_file(self.config, path, function(at: string): (true) | (nil, Failure)
      -- Saved: an object that a loss of power cut short would be taken for one already there.
      return Fs.save(at, packed, 0x124)
    end)
  end

  ----------------------------------------------------------------
  -- refs
  ----------------------------------------------------------------

  --- Where a ref's loose file lives: HEAD and per-worktree refs in the
  --- gitdir, the rest in the commondir.
  function ref_path(self, name: string): string
    if name == "HEAD" or name:find("^refs/") == nil or name:find("^refs/bisect/") ~= nil or
        name:find("^refs/worktree/") ~= nil or name:find("^refs/rewritten/") ~= nil then
      return self.gitdir .. "/" .. name
    end
    return self.commondir .. "/" .. name
  end

  function ref_value(self, name: string): (string | false) | (nil, Failure)
    local text, trouble = Fs.read(self:ref_path(name))
    if text ~= nil then
      text = text:gsub("%s+$", "")
      if text:find("^ref: ") ~= nil or is_oid(text) then return text end
      return refuse("ref " .. name .. " is malformed")
    end
    if trouble.errno ~= sys.ENOENT and trouble.errno ~= sys.ENOTDIR and trouble.errno ~= sys.EISDIR then
      return nil, trouble
    end
    local packed, ptrouble = Fs.read(self.commondir .. "/packed-refs")
    if packed == nil then
      if ptrouble.errno == sys.ENOENT then return false end
      return nil, ptrouble
    end
    for line in packed:gmatch("[^\n]+") do
      local oid, ref = line:match("^(%x+) (.+)$")
      if ref == name and oid ~= nil and is_oid(oid) then return oid end
    end
    return false
  end

  --- Follows symbolic refs from `name` to an oid; false when the last
  --- ref does not exist (an unborn branch). The second result is the
  --- last ref's name.
  function resolve_ref(self, name: string): (string | false, string) | (nil, Failure)
    for _ = 1, 10 do
      local value, trouble = self:ref_value(name)
      if value == nil then return nil, trouble end
      if value == false then return false, name end
      if not value:find("^ref: ") then return value, name end
      name = value:sub(6)
      if not valid_ref(name) then return refuse("symbolic ref to a malformed name: " .. name) end
    end
    return refuse("symbolic refs loop at " .. name)
  end

  function head(self): (string | false) | (nil, Failure)
    local oid, trouble = self:resolve_ref("HEAD")
    if oid == nil then return nil, trouble end
    return oid
  end

  function head_ref(self): (string | false) | (nil, Failure)
    local value, trouble = self:ref_value("HEAD")
    if value == nil then return nil, trouble end
    if value == false then return refuse("HEAD is missing") end
    if value:find("^ref: ") then
      local name = value:sub(6)
      if not valid_ref(name) then return refuse("HEAD names a malformed ref: " .. name) end
      return name
    end
    return false
  end

  --- The single oid starting with `prefix` (4 to 39 hex digits).
  function expand_prefix(self, prefix: string): (string) | (nil, Failure)
    local found: mut {string:boolean} = {}
    for _, dir in ipairs(self.object_dirs) do
      local names, _ = sys.readdir(dir .. "/" .. prefix:sub(1, 2))
      if names ~= nil then
        for name in pairs(names) do
          local oid = prefix:sub(1, 2) .. name
          if is_oid(oid) and oid:sub(1, #prefix) == prefix then found[oid] = true end
        end
      end
    end
    local _ = self:forget_moved_packs()
    local packs = self:list_packs()
    local even = prefix:sub(1, (#prefix // 2) * 2)
    local raw_low = raw_of(even .. string.rep("0", 40 - #even))
    for _, p in ipairs(packs) do
      local range = PackIndex.range(p, raw_low)
      local i, stop = range.first, range.stop
      while i < stop do
        local oid = Codec.hex(pack_oid(p, i))
        if oid:sub(1, #prefix) ~= prefix then
          if oid:sub(1, #even) ~= even then break end
        else
          found[oid] = true
        end
        i = i + 1
      end
    end
    local only: string?
    for oid in pairs(found) do
      if only ~= nil then return refuse("short name " .. prefix .. " is ambiguous") end
      only = oid
    end
    if only == nil then return refuse("no object starts with " .. prefix) end
    return only
  end

  --- What a name with no suffixes means, tried as git tries it.
  function rev_name(self, name: string): (string) | (nil, Failure)
    if is_oid(name) then return name end
    local candidates = { name, "refs/" .. name, "refs/tags/" .. name, "refs/heads/" .. name,
      "refs/remotes/" .. name, "refs/remotes/" .. name .. "/HEAD" }
    if name == "HEAD" or name:find("^refs/") ~= nil then candidates = { name } end
    for _, ref in ipairs(candidates) do
      if ref == "HEAD" or ref:find("^refs/") ~= nil then
        local oid, trouble = self:resolve_ref(ref)
        if oid == nil then return nil, trouble end
        if oid ~= false then return oid end
      end
    end
    if name == "HEAD" then return refuse("HEAD has no commit yet") end
    if #name >= 4 and #name < 40 and name:find("^%x+$") ~= nil then
      return self:expand_prefix(name:lower())
    end
    return refuse("unknown revision " .. name)
  end

  --- The commit `oid` stands for, peeling annotated tags.
  function peel(self, oid: string): (string) | (nil, Failure)
    for _ = 1, 10 do
      local object, trouble = self:read(oid)
      if object == nil then return nil, trouble end
      if object.kind == "commit" then return oid end
      if object.kind ~= "tag" then
        return refuse(oid .. " is a " .. object.kind .. ", not a commit")
      end
      local target = object.data:match("^object (%x+)\n")
      if target == nil then return refuse("tag " .. oid .. " is malformed") end
      oid = target
    end
    return refuse("tags nest too deep at " .. oid)
  end

  function rev(self, spec: string): (string) | (nil, Failure)
    local name = spec:match("^[^%^~]+")
    if name == nil then return refuse("unknown revision " .. spec) end
    local oid, trouble = self:rev_name(name)
    if oid == nil then return nil, trouble end
    local at = #name + 1
    while at <= #spec do
      local op = spec:sub(at, at)
      local digits = spec:match("^%d*", at + 1) or ""
      local n = if digits == "" then 1 else math.tointeger(tonumber(digits)) end
      if n == nil then return refuse("revision count out of range in " .. spec) end
      at = at + 1 + #digits
      if op ~= "^" and op ~= "~" then return refuse("unknown revision " .. spec) end
      local steps = if op == "~" then n else 1 end
      local parent_index = if op == "^" then n else 1 end
      for _ = 1, steps do
        local peeled, ptrouble = self:peel(oid)
        if peeled == nil then return nil, ptrouble end
        if op == "^" and n == 0 then
          oid = peeled
        else
          local c, ctrouble = self:commit_info(peeled)
          if c == nil then return nil, ctrouble end
          local parent = c.parents[parent_index]
          if parent == nil then
            return refuse(spec .. ": " .. peeled .. " has no parent " .. tostring(parent_index))
          end
          oid = parent
        end
      end
    end
    return oid
  end

  function shallow_set(self): {string:boolean}
    local set = self.shallow_cache
    if set ~= nil then return set end
    local made: mut {string:boolean} = {}
    local text, _ = Fs.read(self.commondir .. "/shallow")
    if text ~= nil then
      for line in text:gmatch("%x+") do
        made[line] = true
      end
    end
    self.shallow_cache = made
    return made
  end

  function log(self, opts?: Git.LogOptions): ({Git.Commit}) | (nil, Failure)
    local from = (opts and opts.from) or "HEAD"
    local limit = (opts and opts.limit) or math.maxinteger
    local start, trouble = self:rev(from)
    if start == nil then return nil, trouble end
    local peeled, ptrouble = self:peel(start)
    if peeled == nil then return nil, ptrouble end
    local only: {string:boolean}? = nil
    local without = if opts ~= nil then opts.without else nil end
    if without ~= nil then
      local haves: mut {string} = {}
      for _, each in ipairs(without) do
        local oid, rtrouble = self:rev(each)
        if oid == nil then return nil, rtrouble end
        local have, htrouble = self:peel(oid)
        if have == nil then return nil, htrouble end
        haves[#haves + 1] = have
      end
      local fresh, ntrouble = self:new_commits({ peeled }, haves)
      if fresh == nil then return nil, ntrouble end
      local kept: mut {string:boolean} = {}
      for _, each in ipairs(fresh) do
        kept[each.oid] = true
      end
      if kept[peeled] == nil then return {} end
      only = kept
    end
    local shallow = self:shallow_set()
    local seen: mut {string:boolean} = { [peeled] = true }
    local first, ftrouble = self:commit_info(peeled)
    if first == nil then return nil, ftrouble end
    local queue: mut {Git.Commit} = { first }
    local out: mut {Git.Commit} = {}
    while #queue > 0 and #out < limit do
      local c = table.remove(queue, 1)!
      out[#out + 1] = c
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          if seen[parent] == nil and (only == nil or only[parent] ~= nil) then
            seen[parent] = true
            local pc, pctrouble = self:commit_info(parent)
            if pc == nil then return nil, pctrouble end
            local i = #queue + 1
            while i > 1 and queue[i - 1]!.committer.time < pc.committer.time do i = i - 1 end
            table.insert(queue, i, pc)
          end
        end
      end
    end
    return out
  end

  function merge_base(self, a: string, b: string): (string | false) | (nil, Failure)
    local ra, ta = self:rev(a)
    if ra == nil then return nil, ta end
    local rb, tb = self:rev(b)
    if rb == nil then return nil, tb end
    local pa, pta = self:peel(ra)
    if pa == nil then return nil, pta end
    local pb, ptb = self:peel(rb)
    if pb == nil then return nil, ptb end
    if pa == pb then return pa end
    local shallow = self:shallow_set()
    -- git's paint_down_to_common: each commit carries the sides it was reached from (1: a, 2: b); one both sides
    -- reach is a result and goes stale, so what lies under it is painted stale in turn, and the walk stops once
    -- only stale commits are left. With clock skew a result may come after a commit that is one of its ancestors,
    -- so the results are then thinned of any that another result reaches.
    local flags: mut {string:integer} = { [pa] = 1, [pb] = 2 }
    local known: mut {string:Git.Commit} = {}
    local queued: mut {string:boolean} = {}
    local queue: mut {Git.Commit} = {}
    local function enqueue(oid: string): (true) | (nil, Failure)
      local c = known[oid]
      if c == nil then
        local read, trouble = self:commit_info(oid)
        if read == nil then return nil, trouble end
        known[oid] = read
        c = read
      end
      local i = #queue + 1
      while i > 1 and queue[i - 1]!.committer.time < c.committer.time do i = i - 1 end
      table.insert(queue, i, c)
      queued[oid] = true
      return true
    end
    local started, strouble = enqueue(pa)
    if started == nil then return nil, strouble end
    local also, atrouble = enqueue(pb)
    if also == nil then return nil, atrouble end
    local STALE = 4
    local results: mut {string:boolean} = {}
    local function live(): boolean
      for _, q in ipairs(queue) do
        if ((flags[q.oid] or 0) & STALE) == 0 then return true end
      end
      return false
    end
    while live() do
      local c = table.remove(queue, 1)!
      queued[c.oid] = nil
      local f = (flags[c.oid] or 0) & 7
      if (f & 3) == 3 then
        results[c.oid] = true
        f = f | STALE
      end
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          local had = flags[parent] or 0
          if (had & f) ~= f then
            flags[parent] = had | f
            if queued[parent] == nil then
              local ok, etrouble = enqueue(parent)
              if ok == nil then return nil, etrouble end
            end
          end
        end
      end
    end
    local best: Git.Commit? = nil
    local alive: mut {Git.Commit} = {}
    for oid in pairs(results) do
      if (flags[oid]! & STALE) == 0 and known[oid] ~= nil then
        alive[#alive + 1] = known[oid]!
      end
    end
    -- A result another result reaches is no best base.
    local function reaches(from: string, target: string): (boolean) | (nil, Failure)
      local seen: mut {string:boolean} = { [from] = true }
      local todo: mut {string} = { from }
      while #todo > 0 do
        local oid = table.remove(todo)!
        if oid == target then return true end
        if shallow[oid] == nil then
          local c, trouble = self:commit_info(oid)
          if c == nil then return nil, trouble end
          for _, parent in ipairs(c.parents) do
            if seen[parent] == nil then
              seen[parent] = true
              todo[#todo + 1] = parent
            end
          end
        end
      end
      return false
    end
    for _, c in ipairs(alive) do
      local covered = false
      if #alive > 1 then
        for _, other in ipairs(alive) do
          if other.oid ~= c.oid then
            local got, rtrouble = reaches(other.oid, c.oid)
            if got == nil then return nil, rtrouble end
            if got then
              covered = true
              break
            end
          end
        end
      end
      if not covered and (best == nil or c.committer.time > best.committer.time or
          (c.committer.time == best.committer.time and c.oid < best.oid)) then best = c end
    end
    if best == nil then return false end
    return best.oid
  end

  function shallow(self): boolean
    local text, _ = Fs.read(self.commondir .. "/shallow")
    return text ~= nil
  end

  function files(self, spec: string): ({string:Git.TreeEntry}) | (nil, Failure)
    local oid, trouble = self:rev(spec)
    if oid == nil then return nil, trouble end
    local peeled, ptrouble = self:peel(oid)
    if peeled == nil then return nil, ptrouble end
    local commit, ctrouble = self:commit_info(peeled)
    if commit == nil then return nil, ctrouble end
    local found: mut {string:Recorded} = {}
    local ok, ftrouble = self:flatten(commit.tree, "", found)
    if not ok then return nil, ftrouble end
    local out: mut {string:Git.TreeEntry} = {}
    for path, recorded in pairs(found) do
      out[path] = { mode = mode_text(recorded.mode), name = path, oid = Codec.hex(recorded.oid) }
    end
    return out
  end

  ----------------------------------------------------------------
  -- trees, the index and the worktree
  ----------------------------------------------------------------

  --- Every blob, link and submodule under a tree, by path. `depth` is how
  --- many directories the tree is in: one deeper than git goes by default
  --- (core.maxTreeDepth) is refused, as git refuses it.
  function flatten(self, tree_oid: string, prefix: string, into: mut {string:Recorded},
                   depth?: integer): (true) | (nil, Failure)
    local above = depth or 0
    if above > MAX_TREE_DEPTH then
      return refuse("a tree is more than " .. tostring(MAX_TREE_DEPTH) .. " directories deep")
    end
    -- The tree's bytes are read here, not through parse_tree: its oids stay raw, and only a subtree's is spelled
    -- in hex, so a tree of thousands of files costs no hex round trip for each.
    local object, trouble = self:read_kind(tree_oid, "tree")
    if object == nil then return nil, trouble end
    local data = object.data
    local at = 1
    while at <= #data do
      local space = data:find(" ", at, true)
      local nul = space and data:find("\0", space, true)
      if space == nil or nul == nil or nul + 20 > #data then
        return refuse("tree " .. tree_oid .. " is malformed")
      end
      local mode = mode_number(data:sub(at, space - 1))
      local name = data:sub(space + 1, nul - 1)
      local oid = data:sub(nul + 1, nul + 20)
      at = nul + 21
      if mode == 0x4000 then
        local ok, ftrouble = self:flatten(Codec.hex(oid), prefix .. name .. "/", into, above + 1)
        if not ok then return nil, ftrouble end
      else
        into[prefix .. name] = { mode = mode, oid = oid }
      end
    end
    return true
  end

  function index_path(self): string
    return self.index_file
  end

  --- What is at the worktree's `path`, and what `add` would record
  --- for it. `keep_mode` is the mode to keep where core.filemode is
  --- false, and a link's where core.symlinks is: a file with the target
  --- as its text is then the link.
  function hash_worktree(self, path: string, keep_mode?: integer): (Seen) | (nil, Failure)
    local full = self.worktree .. "/" .. path
    local st, _, errno = sys.lstat(full)
    if st == nil then
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return {} end
      return nil, Failure.system(errno, full)
    end
    if st.kind == "link" then
      local target, link = link_beneath(self.worktree, path)
      if target == nil then return nil, link end
      local oid, ntrouble = name_of("blob", target)
      if oid == nil then return nil, ntrouble end
      return { st = link, blob = target, recorded = { mode = 0xA000, oid = raw_of(oid) } }
    end
    if st.kind ~= "file" then return { st = st } end
    -- A file that grows while it is read is no reason to take all of memory.
    if st.size > MAX_OBJECT then return nil, too_large(path) end
    local data, trouble = read_beneath(self.worktree, path, MAX_OBJECT + 1)
    if data == nil then return nil, trouble end
    if #data > MAX_OBJECT then return nil, too_large(path) end
    local mode = 0x81A4
    if config_bool(self.config, "core.filemode", true) then
      if (st.mode & 0x40) ~= 0 then mode = 0x81ED end
    elseif keep_mode ~= nil and (keep_mode & 0xF000) == 0x8000 then
      mode = keep_mode
    end
    if keep_mode == 0xA000 and not config_bool(self.config, "core.symlinks", true) then
      mode = 0xA000
    end
    local oid, ntrouble = name_of("blob", data)
    if oid == nil then return nil, ntrouble end
    return { st = st, blob = data, recorded = { mode = mode, oid = raw_of(oid) } }
  end

  --- How a submodule's directory differs from the commit its gitlink
  --- entry names: "modified" where the submodule's HEAD is another
  --- commit, "deleted" where the directory is gone, "typechange" where a
  --- file or a link is in its place, false where it is
  --- the same, or an empty directory or not yet cloned (git, too, says
  --- nothing of a submodule it has not set up). What is changed inside
  --- the submodule is not looked at.
  function submodule_change(self, e: Entry): (Git.ChangeKind | false) | (nil, Failure)
    local full = self.worktree .. "/" .. e.path
    local st, _, errno = sys.lstat(full)
    if st == nil then
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return "deleted" end
      return nil, Failure.system(errno, full)
    end
    if st.kind ~= "dir" then return "typechange" end
    if not holds_repository(full) then return false end
    local head = submodule_head(full)
    if head == nil then return false end
    if head ~= Codec.hex(e.oid) then return "modified" end
    return false
  end

  --- Reads into `cache` the global attributes file and the repository's
  --- own (info/attributes), once.
  function attr_bases(self, cache: AttrCache): AttrFile, AttrFile
    local users, info = cache.global, cache.info
    if users == nil or info == nil then
      local file = config_get(self.config, "core.attributesfile")
      if file == nil then
        local xdg = Env.get("XDG_CONFIG_HOME")
        local home = Env.get("HOME")
        file = if xdg ~= nil and xdg ~= "" then xdg .. "/git/attributes" elseif home ~= nil then home .. "/.config/git/attributes" else nil end
      end
      local text: string? = nil
      if file ~= nil then
        local got, _ = Fs.read(expand_home(file), MAX_RULES + 1)
        text = got
      end
      users = parse_attributes(text, "")
      local info_text, _ = Fs.read(self.commondir .. "/info/attributes", MAX_RULES + 1)
      info = parse_attributes(info_text, "")
      cache.global = users
      cache.info = info
    end
    return users, info
  end

  --- The attributes of `path` that make `add` record other bytes than
  --- the file holds, as a reason in words; false where git would record
  --- `content` as it is. This module runs no filter, so a path git would
  --- change by one is refused rather than hashed as it lies. Nil and a
  --- Failure once the cache's deadline passes.
  function filter_trouble(self, cache: AttrCache, path: string, content: string): (string | false) | (nil, Failure)
    local fold = config_bool(self.config, "core.ignorecase", false)
    local autocrlf = (config_get(self.config, "core.autocrlf") or "false"):lower()
    local users, info = self:attr_bases(cache)
    local files: mut {AttrFile} = { users }
    local dirs: mut {string} = { "" }
    local at = 0
    while true do
      local slash = path:find("/", at + 1, true)
      if slash == nil then break end
      dirs[#dirs + 1] = path:sub(1, slash)
      at = slash
    end
    for _, dir in ipairs(dirs) do
      local found = cache.dirs[dir]
      if found == nil then
        -- git reads no .gitattributes that is a symbolic link: its text would come from outside the tree.
        local text, _ = read_beneath(self.worktree, dir .. ".gitattributes", MAX_RULES + 1)
        found = parse_attributes(text, dir)
        cache.dirs[dir] = found
      end
      files[#files + 1] = found
    end
    files[#files + 1] = info
    for _, file in ipairs(files) do
      if file.large then return "an attributes file past 1 MiB, which this module does not read" end
    end
    local settings, trouble = attr_values(files, path, fold, cache.deadline)
    if settings == nil then return nil, trouble end
    local function setting(name: string): AttrSetting?
      local found = settings[name]
      if found ~= nil and found.how == "unspecified" then return nil end
      return found
    end
    local filter = setting("filter")
    if filter ~= nil and filter.how == "value" then
      local name = filter.value
      if name == "lfs" or config_get(self.config, "filter." .. name .. ".clean") ~= nil or
          config_get(self.config, "filter." .. name .. ".process") ~= nil then
        return "the " .. name .. " filter, which this module does not run"
      end
    end
    local ident = setting("ident")
    if ident ~= nil and ident.how == "set" then
      return "the ident attribute, which this module does not run"
    end
    local encoding = setting("working-tree-encoding")
    if encoding ~= nil and encoding.how == "value" then
      local named = encoding.value:lower():gsub("[^%w]", "")
      if named ~= "utf8" then
        return "working-tree-encoding " .. encoding.value .. ", which this module does not run"
      end
    end
    if content:find("\r", 1, true) == nil then return false end
    -- A file with a carriage return is the only one a line-ending conversion changes on its way in. Git's auto mode
    -- (text=auto, core.autocrlf) leaves a file it takes for binary, one with a NUL or a lone CR.
    local binaryish = content:find("\0", 1, true) ~= nil or content:find("\r[^\n]") ~= nil or
      content:sub(-1) == "\r"
    local text, eol, crlf = setting("text"), setting("eol"), setting("crlf")
    local converts = false
    -- git reads `text`, then the older `crlf`, then `eol` (lf or crlf alone), then core.autocrlf.
    local action = "unspecified"
    if text ~= nil and text.how == "set" then
      action = "text"
    elseif text ~= nil and text.how == "unset" then
      action = "binary"
    elseif text ~= nil and text.how == "value" and text.value == "auto" then
      action = "auto"
    elseif crlf ~= nil and crlf.how == "set" then
      action = "text"
    elseif crlf ~= nil and crlf.how == "unset" then
      action = "binary"
    elseif crlf ~= nil and crlf.how == "value" and crlf.value == "input" then
      action = "text"
    elseif eol ~= nil and eol.how == "value" and (eol.value == "lf" or eol.value == "crlf") then
      action = "text"
    end
    if action == "unspecified" then
      if autocrlf == "input" or config_bool(self.config, "core.autocrlf", false) then
        action = "auto"
      end
    end
    if action == "text" then
      converts = true
    elseif action == "auto" then
      converts = not binaryish
    end
    if converts then
      return "a line-ending conversion (text, eol or core.autocrlf), which this module does not run"
    end
    return false
  end

  --- How the worktree's `path` differs from its index entry, or nil
  --- when it does not.
  --- An entry whose file holds what it records but whose stat data did not show it is added to `fresh` with the
  --- file's stat data.
  function worktree_change(self, e: Entry, index: Index, attrs: AttrCache, dirs: RealDirs,
                           filtered: mut {string}, fresh: mut {Entry}): (Git.ChangeKind | false) | (nil, Failure)
    if (e.xflags & XFLAG_SKIP_WORKTREE) ~= 0 then return false end
    -- What a link where its directory was leads to is not it.
    if not in_real_dirs(dirs, e.path) then return "deleted" end
    if e.mode == 0xE000 then return self:submodule_change(e) end
    local full = self.worktree .. "/" .. e.path
    local st, _, errno = sys.lstat(full)
    if st == nil then
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return "deleted" end
      return nil, Failure.system(errno, full)
    end
    local is_link = e.mode == 0xA000
    -- git takes a repository with a commit for a submodule in the file's place, and any other directory for one
    -- whose files are paths of their own.
    local submodule = st.kind == "dir" and holds_repository(full) and submodule_head(full) ~= nil
    if st.kind == "dir" and not submodule then return "deleted" end
    -- `git add -N` records that a file is to be added, not what it holds.
    if (e.xflags & XFLAG_INTENT_TO_ADD) ~= 0 then return "added" end
    local as_text = is_link and st.kind == "file" and not config_bool(self.config, "core.symlinks", true)
    if submodule or ((st.kind == "link") ~= is_link and not as_text) then return "typechange" end
    if not is_link and config_bool(self.config, "core.filemode", true) and
        ((st.mode & 0x40) ~= 0) ~= (e.mode == 0x81ED) then
      return "modified"
    end
    local racy = racy_in(e, index)
    -- A size of 0 for a blob that is not empty is a smudge ([`carried_racy`]): it says nothing, as git reads it, and a
    -- file truncated to nothing would otherwise match it.
    local smudged = e.size == 0 and Codec.hex(e.oid) ~= EMPTY_BLOB
    local same_stat = not smudged and e.mtime == (st.mtime & U32) and e.mtime_ns == (st.mtime_ns & U32) and
      e.size == (st.size & U32) and e.ino == (st.ino & U32) and e.ctime == (st.ctime & U32)
    if same_stat and not racy then return false end
    if st.kind == "file" and st.size > MAX_OBJECT then
      if e.size ~= 0 and e.size ~= (st.size & U32) then return "modified" end
      filtered[#filtered + 1] = e.path
      return false
    end
    local seen, trouble = self:hash_worktree(e.path, e.mode)
    if seen == nil then return nil, trouble end
    local now = seen.recorded
    if now == nil then return "deleted" end
    -- Where the index holds what the file holds, git converts nothing on the way in: it is clean. The stat data is
    -- taken before the read. A change during the read in a later tick of the clock moves the mtime, and one in the same
    -- tick is caught where the new index is written in that tick too; one in the same tick as the lstat with the index
    -- written in a later tick is missed, as git misses it.
    if now.oid == e.oid then
      fresh[#fresh + 1] = {
        ctime = st.ctime, ctime_ns = st.ctime_ns, mtime = st.mtime, mtime_ns = st.mtime_ns,
        dev = st.dev, ino = st.ino, mode = e.mode, uid = st.uid, gid = st.gid, size = st.size,
        oid = e.oid, flags = e.flags, xflags = e.xflags, path = e.path,
      }
      return false
    end
    if seen.blob ~= nil and not is_link then
      local why, ftrouble = self:filter_trouble(attrs, e.path, seen.blob)
      if why == nil then return nil, ftrouble end
      if why ~= false then
        filtered[#filtered + 1] = e.path
        return false
      end
    end
    if e.size ~= 0 and e.size ~= (st.size & U32) then return "modified" end
    if now.oid ~= e.oid then return "modified" end
    return false
  end

  function status(self): (Git.Status) | (nil, Failure)
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    local recorded: mut {string:Recorded} = {}
    if head ~= false then
      local c, ctrouble = self:commit_info(head)
      if c == nil then return nil, ctrouble end
      local ok, ftrouble = self:flatten(c.tree, "", recorded)
      if not ok then return nil, ftrouble end
    end
    local index, itrouble = read_index(self:index_path(), self.gitdir)
    if index == nil then return nil, itrouble end
    local staged: mut {Git.Change} = {}
    local unstaged: mut {Git.Change} = {}
    local unmerged: mut {string} = {}
    local filtered: mut {string} = {}
    local attrs: AttrCache = { dirs = {} }
    local fresh: mut {Entry} = {}
    local dirs: RealDirs = { top = self.worktree, known = {} }
    local in_index: mut {string:boolean} = {}
    for _, e in ipairs(index.entries) do
      if stage_of(e) ~= 0 then
        if in_index[e.path] == nil then unmerged[#unmerged + 1] = e.path end
        in_index[e.path] = true
      else
        -- A path only to be added is not in the index's tree.
        local intended = (e.xflags & XFLAG_INTENT_TO_ADD) ~= 0
        in_index[e.path] = not intended
        local was = recorded[e.path]
        if intended then
          -- Only its file is told, below.
        elseif was == nil then
          staged[#staged + 1] = { path = e.path, kind = "added" }
        elseif (was.mode & 0xF000) ~= (e.mode & 0xF000) then
          staged[#staged + 1] = { path = e.path, kind = "typechange" }
        elseif was.oid ~= e.oid or was.mode ~= e.mode then
          staged[#staged + 1] = { path = e.path, kind = "modified" }
        end
        local change, wtrouble = self:worktree_change(e, index, attrs, dirs, filtered, fresh)
        if change == nil then return nil, wtrouble end
        if change ~= false then unstaged[#unstaged + 1] = { path = e.path, kind = change } end
      end
    end
    for path in pairs(recorded) do
      if in_index[path] ~= true then staged[#staged + 1] = { path = path, kind = "deleted" } end
    end
    table.sort(staged, function(a: Git.Change, b: Git.Change): boolean return a.path < b.path end)
    if #fresh > 0 then self:refresh_index(index, fresh) end
    local untracked, utrouble = self:untracked(index)
    if untracked == nil then return nil, utrouble end
    return {
      untracked = untracked,
      branch = if ref ~= false then ref:gsub("^refs/heads/", "") else nil end,
      head = if head ~= false then head else nil end,
      staged = staged, unstaged = unstaged, unmerged = unmerged, filtered = filtered,
    }
  end

  --- Writes `fresh`, entries of `index` with their files' stat data, into the index, so that the next status takes
  --- their stat data as it is and reads none of those files again, as `git status` does. It is a cache: where another
  --- holds the lock, the index is no longer `index`, or a write fails, nothing is written and status goes on.
  function refresh_index(self, index: Index, fresh: {Entry})
    local path = self:index_path()
    local lock, _ = take_lock(self.config, path, "")
    if lock == nil then return end
    local current, _ = read_index(path, self.gitdir)
    if current == nil or current.bytes ~= index.bytes then
      drop_lock(lock)
      return
    end
    local by_path: mut {string:Entry} = {}
    for _, e in ipairs(fresh) do
      by_path[e.path] = e
    end
    local carried: mut {Entry} = {}
    local entries: mut {Entry} = {}
    for _, e in ipairs(index.entries) do
      local now = if stage_of(e) == 0 then by_path[e.path] else nil end
      if now == nil then carried[#carried + 1] = e end
      entries[#entries + 1] = now or e
    end
    local smudged = carried_racy(carried, index)
    local fd, _, _ = sys.open(lock, sys.O_WRONLY | sys.O_TRUNC)
    if fd == nil then
      drop_lock(lock)
      return
    end
    -- Only stat data changes, which no extension kept holds.
    local kept = extension("TREE", index.cache_tree) .. extension("REUC", index.resolve_undo) ..
      extension("UNTR", index.untracked_cache)
    local file = Fs.from_fd(fd)
    local ok, _ = file:write(index_bytes(entries, smudged, index.version, kept))
    local closed, _ = file:close()
    if ok and closed then
      local _, _ = commit_lock(lock, true)
    else
      drop_lock(lock)
    end
  end

  --- The worktree's untracked files, as `git status -uall` lists them.
  function untracked(self, index: Index): ({string}) | (nil, Failure)
    local tracked: mut {string:boolean} = {}
    local tracked_dirs: mut {string:boolean} = {}
    local gitlinks: mut {string:boolean} = {}
    local fold = config_bool(self.config, "core.ignorecase", false)
    -- Under ignorecase git finds a tracked path whatever its case: the sets are keyed by the folded name.
    local function key(path: string): string
      return if fold then path:lower() else path end
    end
    for _, e in ipairs(index.entries) do
      local epath = key(e.path)
      tracked[epath] = true
      if e.mode == 0xE000 then gitlinks[epath] = true end
      local at = 0
      while true do
        local slash = epath:find("/", at + 1, true)
        if slash == nil then break end
        tracked_dirs[epath:sub(1, slash - 1)] = true
        at = slash
      end
    end
    local base: Ignores = { rules = {}, size = 0 }
    local excludes = config_get(self.config, "core.excludesfile")
    if excludes == nil then
      local xdg = Env.get("XDG_CONFIG_HOME")
      local home = Env.get("HOME")
      excludes = if xdg ~= nil and xdg ~= "" then xdg .. "/git/ignore" elseif home ~= nil then home .. "/.config/git/ignore" else nil end
    end
    local user_file = if excludes ~= nil then expand_home(excludes) else "" end
    for _, file in ipairs({ user_file, self.commondir .. "/info/exclude" }) do
      if file ~= "" then
        local text, _ = Fs.read(file, MAX_RULES + 1)
        if text ~= nil then
          local more, mtrouble = more_ignores(base, text, "", file)
          if more == nil then return nil, mtrouble end
          base = more
        end
      end
    end
    local found: mut {string} = {}
    local function walk(dir: string, above: Ignores): (true) | (nil, Failure)
      local full = if dir == "" then self.worktree else self.worktree .. "/" .. dir:sub(1, -2) end
      local rules, rtrouble = ignores_of(self.worktree, dir, above)
      if rules == nil then return nil, rtrouble end
      -- readdir names each entry's kind as lstat would (it asks lstat where the file system does not say), so
      -- the walk needs no lstat of its own.
      local kinds, _, lerrno = sys.readdir(full)
      -- git warns of a directory it cannot open below the top, and goes on.
      if kinds == nil then
        if dir == "" then return nil, Failure.system(lerrno, full) end
        return true
      end
      local names: mut {string} = {}
      for name in pairs(kinds) do
        names[#names + 1] = name
      end
      table.sort(names)
      for _, name in ipairs(names) do
        local path = dir .. name
        local kind = kinds[name]!
        if name ~= ".git" then
          if kind == "dir" then
            if gitlinks[key(path)] == nil and not is_ignored(rules, path, true, fold) then
              if tracked_dirs[key(path)] == nil and holds_repository(full .. "/" .. name) then
                -- In a tracked file's place it is that file's change of type.
                if tracked[key(path)] ~= nil and submodule_head(full .. "/" .. name) ~= nil then
                  continue
                end
                found[#found + 1] = path .. "/"
              else
                local ok, wtrouble = walk(path .. "/", rules)
                if not ok then return nil, wtrouble end
              end
            end
          elseif tracked[key(path)] == nil and not is_ignored(rules, path, false, fold) then
            found[#found + 1] = path
          end
        end
      end
      return true
    end
    local ok, trouble = walk("", base)
    if not ok then return nil, trouble end
    table.sort(found)
    return found
  end

  function ignored(self): ({string}) | (nil, Failure)
    local index, itrouble = read_index(self:index_path(), self.gitdir)
    if index == nil then return nil, itrouble end
    local tracked: mut {string:boolean} = {}
    local tracked_dirs: mut {string:boolean} = {}
    local gitlinks: mut {string:boolean} = {}
    local fold = config_bool(self.local_config, "core.ignorecase", false)
    -- Under ignorecase git finds a tracked path whatever its case: the sets are keyed by the folded name.
    local function key(path: string): string
      return if fold then path:lower() else path end
    end
    for _, e in ipairs(index.entries) do
      local epath = key(e.path)
      tracked[epath] = true
      if e.mode == 0xE000 then gitlinks[epath] = true end
      local at = 0
      while true do
        local slash = epath:find("/", at + 1, true)
        if slash == nil then break end
        tracked_dirs[epath:sub(1, slash - 1)] = true
        at = slash
      end
    end
    local found: mut {string} = {}
    local function walk(dir: string, above: Ignores): (true) | (nil, Failure)
      local full = if dir == "" then self.worktree else self.worktree .. "/" .. dir:sub(1, -2) end
      local rules, rtrouble = ignores_of(self.worktree, dir, above)
      if rules == nil then return nil, rtrouble end
      local kinds, _, lerrno = sys.readdir(full)
      if kinds == nil then
        if dir == "" then return nil, Failure.system(lerrno, full) end
        return true
      end
      local names: mut {string} = {}
      for name in pairs(kinds) do
        names[#names + 1] = name
      end
      table.sort(names)
      for _, name in ipairs(names) do
        local path = dir .. name
        local kind = kinds[name]!
        if name ~= ".git" then
          if kind == "dir" then
            if gitlinks[key(path)] == nil then
              if tracked_dirs[key(path)] == nil and is_ignored(rules, path, true, fold) then
                found[#found + 1] = path .. "/"
              elseif tracked_dirs[key(path)] == nil and holds_repository(full .. "/" .. name) then
                -- A nested repository is not this one's to read.
              else
                local ok, wtrouble = walk(path .. "/", rules)
                if not ok then return nil, wtrouble end
              end
            end
          elseif tracked[key(path)] == nil and is_ignored(rules, path, false, fold) then
            found[#found + 1] = path
          end
        end
      end
      return true
    end
    local ok, trouble = walk("", { rules = {}, size = 0 })
    if not ok then return nil, trouble end
    table.sort(found)
    return found
  end

  --- The text of what `r` records or the worktree holds, for a diff: a blob's bytes, or a submodule's commit line.
  function diff_side(self, r: Recorded?, blob: string?): (string) | (nil, Failure)
    if r == nil then return "" end
    if r.mode == 0xE000 then return "Subproject commit " .. Codec.hex(r.oid) .. "\n" end
    if blob ~= nil then return blob end
    local object, trouble = self:read(Codec.hex(r.oid))
    if object == nil then return nil, trouble end
    if object.kind ~= "blob" then return refuse("is not a blob", Codec.hex(r.oid)) end
    return object.data
  end

  function diff(self, paths?: {string}): (string) | (nil, Failure)
    local Diff = require("cosmic.diff")
    local status, strouble = self:status()
    if status == nil then return nil, strouble end
    local changed: mut {string:boolean} = {}
    for _, c in ipairs(status.staged) do
      changed[c.path] = true
    end
    for _, c in ipairs(status.unstaged) do
      changed[c.path] = true
    end
    local wanted: mut {string:boolean} = {}
    if paths == nil or #paths == 0 then
      wanted = changed
    else
      for _, given in ipairs(paths) do
        local named = given:gsub("^%./", ""):gsub("/+$", "")
        if named == "." then named = "" end
        for path in pairs(changed) do
          if named == "" or path == named or path:sub(1, #named + 1) == named .. "/" then
            wanted[path] = true
          end
        end
      end
    end
    local ordered: mut {string} = {}
    for path in pairs(wanted) do
      ordered[#ordered + 1] = path
    end
    table.sort(ordered)
    local recorded: mut {string:Recorded} = {}
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    if head ~= false then
      local c, ctrouble = self:commit_info(head)
      if c == nil then return nil, ctrouble end
      local ok, ftrouble = self:flatten(c.tree, "", recorded)
      if not ok then return nil, ftrouble end
    end
    local function abbrev(r: Recorded?): string
      if r == nil then return "0000000" end
      return Codec.hex(r.oid):sub(1, 7)
    end
    -- One side's file: its mode and bytes; a submodule's directory is its HEAD commit.
    local dirs: RealDirs = { top = self.worktree, known = {} }
    local function now(path: string): (Seen) | (nil, Failure)
      if not in_real_dirs(dirs, path) then return {} end
      local full = self.worktree .. "/" .. path
      local st, _ = sys.lstat(full)
      if st ~= nil and st.kind == "dir" and holds_repository(full) then
        local sub = submodule_head(full)
        if sub == nil then return {} end
        return { recorded = { mode = 0xE000, oid = raw_of(sub) } }
      end
      local seen, trouble = self:hash_worktree(path, if recorded[path] ~= nil then recorded[path]!.mode else nil end)
      if seen == nil then return nil, trouble end
      return seen
    end
    local high = config_bool(self.config, "core.quotepath", true)
    local out: mut {string} = {}
    -- One diff of `path` from `old` to `new` (either may be nil: absent).
    local function one(path: string, old: Recorded?, old_text: string?, new: Recorded?, new_text: string?)
      local a_name, b_name = quoted_name("a/" .. path, high), quoted_name("b/" .. path, high)
      local head_lines: mut {string} = { "diff --git " .. a_name .. " " .. b_name }
      if old == nil and new ~= nil then
        head_lines[#head_lines + 1] = string.format("new file mode %o", new.mode)
      elseif new == nil and old ~= nil then
        head_lines[#head_lines + 1] = string.format("deleted file mode %o", old.mode)
      elseif old ~= nil and new ~= nil and old.mode ~= new.mode then
        head_lines[#head_lines + 1] = string.format("old mode %o", old.mode)
        head_lines[#head_lines + 1] = string.format("new mode %o", new.mode)
      end
      local same_oid = old ~= nil and new ~= nil and old.oid == new.oid
      if not same_oid then
        local line = "index " .. abbrev(old) .. ".." .. abbrev(new)
        if old ~= nil and new ~= nil and old.mode == new.mode then
          line = line .. string.format(" %o", new.mode)
        end
        head_lines[#head_lines + 1] = line
      end
      local before = old_text or ""
      local after = new_text or ""
      if not same_oid and (before:find("\0", 1, true) ~= nil or after:find("\0", 1, true) ~= nil) then
        head_lines[#head_lines + 1] = "Binary files " .. (if old == nil then "/dev/null" else a_name end) ..
          " and " .. (if new == nil then "/dev/null" else b_name end) .. " differ"
        local text = table.concat(head_lines, "\n") .. "\n"
        out[#out + 1] = text
        return
      end
      local hunks: {Diff.Hunk} = {}
      if not same_oid then hunks = Diff.lines(before, after) end
      -- git ends a name that holds a space with a tab, so that a reader sees where it stops.
      local tab = if path:find(" ", 1, true) ~= nil then "\t" else "" end
      local names: Diff.Names = {
        old_name = if old == nil then "/dev/null" else a_name .. tab end,
        new_name = if new == nil then "/dev/null" else b_name .. tab end,
      }
      local text = table.concat(head_lines, "\n") .. "\n" .. Diff.unified(hunks, names)
      out[#out + 1] = text
    end
    for _, path in ipairs(ordered) do
      local old = recorded[path]
      local seen, ntrouble = now(path)
      if seen == nil then return nil, ntrouble end
      local new, new_blob = seen.recorded, seen.blob
      local old_text, otrouble = self:diff_side(old, nil)
      if old_text == nil then return nil, otrouble end
      local new_text, wtrouble = self:diff_side(new, new_blob)
      if new_text == nil then return nil, wtrouble end
      if old ~= nil and new ~= nil and old.oid == new.oid and old.mode == new.mode then
        -- Staged, then put back as HEAD has it: git writes nothing.
      elseif old ~= nil and new ~= nil and (old.mode & 0xF000) ~= (new.mode & 0xF000) then
        -- A change of type is a deletion and an addition, as git writes it.
        one(path, old, old_text, nil, nil)
        one(path, nil, nil, new, new_text)
      elseif old ~= nil or new ~= nil then
        one(path, old, old_text, new, new_text)
      end
    end
    return table.concat(out)
  end

  --- `path` as an index path: relative to the top of the worktree,
  --- with no `.`, `..` or `.git` part. One of `indexed` whose directory is
  --- now a link or a file is a path no longer there.
  function index_name(self, path: string, indexed: function(path: string): boolean): (string) | (nil, Failure)
    if path:sub(1, 1) == "/" then
      local inside, _ = Fs.relative(path, self.worktree)
      if inside == nil or not Fs.within(path, self.worktree) then
        return refuse("path is outside the worktree", path)
      end
      path = inside
    end
    path = path:gsub("^%./", ""):gsub("/+$", "")
    local bad = path_trouble(path)
    if bad ~= nil then return refuse(bad, path) end
    -- Every directory on the way must be a real one: a link there would
    -- read, and record, a file from wherever it points.
    local walked = self.worktree
    local parts: mut {string} = {}
    for part in path:gmatch("[^/]+") do
      parts[#parts + 1] = part
    end
    for i = 1, #parts - 1 do
      walked = walked .. "/" .. parts[i]!
      local st, _, errno = sys.lstat(walked)
      if st == nil then
        if errno == sys.ENOENT or errno == sys.ENOTDIR then break end
        return nil, Failure.system(errno, walked)
      end
      if st.kind ~= "dir" then
        if indexed(path) then break end
        return refuse("path goes through a symbolic link or a file", path)
      end
    end
    return path
  end

  function add(self, paths: {string}, opts?: Git.AddOptions): (true) | (nil, Failure)
    local limit = if opts ~= nil then opts.timeout_ns else nil end
    local deadline = Clock.deadline(limit)
    local lock, ltrouble = take_lock(self.config, self:index_path(), "")
    if lock == nil then return nil, ltrouble end
    -- Dropped where the work raises too, as it does with no memory left: a lock left there refuses each later `add`.
    local held: string? = lock
    local _ <close> = Defer.new(function()
      local left = held
      if left ~= nil then drop_lock(left) end
    end)
    local ok, trouble = self:add_held(lock, paths, nil, deadline)
    if not ok then return nil, trouble end
    -- The last file's own work can pass the limit.
    if deadline ~= nil and Clock.monotonic_ns() >= deadline then
      return nil, Failure.timeout("git: timed out", nil)
    end
    held = nil
    return commit_lock(lock)
  end

  --- What `add` does with the index's lock held: the new index is
  --- written to `lock`, which the caller commits or drops. `written`,
  --- for a checkout, holds the new entry of each of `paths` whose file it
  --- wrote and nothing touched since: none is read again. It ends with
  --- nothing written once `deadline` passes.
  function add_held(self, lock: string, paths: {string}, written?: {string:Entry},
                    deadline?: integer): (true) | (nil, Failure)
    local index_file = self:index_path()
    local index, itrouble = read_index(index_file, self.gitdir)
    if index == nil then return nil, itrouble end
    local by_path: mut {string:Entry} = {}
    local unmerged: mut {string:boolean} = {}
    for _, e in ipairs(index.entries) do
      if stage_of(e) == 0 then by_path[e.path] = e else unmerged[e.path] = true end
    end
    if index.mtime == 0 and #index.entries == 0 then
      local wanted = config_get(self.config, "index.version")
      if wanted == "4" or (wanted == nil and config_bool(self.config, "feature.manyfiles", false)) then
        index.version = 4
      end
    end
    local attrs: AttrCache = { dirs = {}, deadline = deadline }
    local drop: mut {string:boolean} = {}
    local put: mut {string:Entry} = {}
    local known: {string:Entry} = written or {}
    local dirs: RealDirs = { top = self.worktree, known = {} }
    local batch = new_batch()
    local function indexed(path: string): boolean
      return by_path[path] ~= nil or unmerged[path] ~= nil
    end
    for _, given in ipairs(paths) do
      local ready = known[given]
      if ready ~= nil then
        drop[given] = true
        put[given] = ready
        continue
      end
      if deadline ~= nil and Clock.monotonic_ns() >= deadline then
        return nil, Failure.timeout("git: timed out", given)
      end
      local path, ntrouble = self:index_name(given, indexed)
      if path == nil then return nil, ntrouble end
      local old = by_path[path]
      local seen: Seen = {}
      if in_real_dirs(dirs, path) then
        local found, strouble = self:hash_worktree(path, if old ~= nil then old.mode else nil end)
        if found == nil then return nil, strouble end
        seen = found
      end
      drop[path] = true
      local now, st, blob = seen.recorded, seen.st, seen.blob
      if now ~= nil and now.mode == 0xA000 and is_gitmodules(path) then
        return nil, Failure.new("git: .gitmodules may not be a symbolic link", path)
      end
      if now ~= nil and st ~= nil and blob ~= nil then
        local why: string | false = false
        if now.mode ~= 0xA000 then
          local found, ftrouble = self:filter_trouble(attrs, path, blob)
          if found == nil then return nil, ftrouble end
          why = found
        end
        if why ~= false then
          return nil, Failure.new("git: not added: " .. path .. " needs " .. why, path)
        end
        local oid, wtrouble = self:write_object("blob", blob, batch)
        if oid == nil then return nil, wtrouble end
        put[path] = {
          ctime = st.ctime, ctime_ns = st.ctime_ns, mtime = st.mtime, mtime_ns = st.mtime_ns,
          dev = st.dev, ino = st.ino, mode = now.mode, uid = st.uid, gid = st.gid, size = st.size,
          oid = now.oid, flags = 0, xflags = 0, path = path,
        }
      elseif st ~= nil and st.kind == "dir" and indexed(path) and (old == nil or old.mode ~= 0xE000) and
          not holds_repository(self.worktree .. "/" .. path) then
        -- A directory where the index has a file: the file is gone, and the files beneath are paths of their own.
      elseif st ~= nil then
        return nil, Failure.new("git: not a file or a symbolic link; name the files in a directory", path)
      elseif old == nil and unmerged[path] == nil then
        return nil, Failure.new("git: no such file, and none in the index", path)
      end
    end
    -- Before the index names them.
    local settled, btrouble = self:keep_batch(batch)
    if not settled then return nil, btrouble end
    -- The directories a put file is in.
    local put_dirs: mut {string:boolean} = {}
    for path in pairs(put) do
      local dir = Fs.dirname(path)
      while dir ~= "." and put_dirs[dir] == nil do
        put_dirs[dir] = true
        dir = Fs.dirname(dir)
      end
    end
    -- Whether a directory is, or is in, a path now put as a file, by directory.
    local covered: mut {string:boolean} = { ["."] = false }
    local function is_covered(dir: string): boolean
      local seen = covered[dir]
      if seen == nil then
        seen = put[dir] ~= nil or is_covered(Fs.dirname(dir))
        covered[dir] = seen
      end
      return seen
    end
    local entries: mut {Entry} = {}
    for _, e in ipairs(index.entries) do
      -- A file put where a directory was drops the directory's
      -- entries, and a file put under what was a file drops the file.
      if drop[e.path] == nil and put_dirs[e.path] == nil and not is_covered(Fs.dirname(e.path)) then
        entries[#entries + 1] = e
      end
    end
    local smudged = carried_racy(entries, index)
    for _, e in pairs(put) do
      entries[#entries + 1] = e
    end
    table.sort(entries, entry_before)
    -- The untracked cache holds as long as no path comes or goes: git
    -- checks what else it stands on. A checkout ends what was to undo.
    local same_paths = #entries == #index.entries
    for path in pairs(drop) do
      if put[path] == nil or by_path[path] == nil then same_paths = false end
    end
    local tree = index.cache_tree
    local kept = extension("TREE", if tree ~= nil then cache_tree_without(tree, drop) else nil end) ..
      extension("REUC", if written == nil then index.resolve_undo else nil end) ..
      extension("UNTR", if same_paths then index.untracked_cache else nil end)
    local fd, _, errno = sys.open(lock, sys.O_WRONLY | sys.O_TRUNC)
    if fd == nil then return nil, Failure.system(errno, lock) end
    local file = Fs.from_fd(fd)
    local ok, wtrouble = file:write(index_bytes(entries, smudged, index.version, kept))
    local closed, ctrouble = file:close()
    if not ok then return nil, wtrouble end
    if not closed then return nil, ctrouble end
    return true
  end

  function write_tree(self): (string) | (nil, Failure)
    local index, trouble = read_index(self:index_path(), self.gitdir)
    if index == nil then return nil, trouble end
    return self:tree_of(index.entries)
  end

  --- Writes the trees the entries make and returns the top one's oid.
  function tree_of(self, entries: {Entry}): (string) | (nil, Failure)
    local record Node
      files: mut {string:Recorded}
      dirs: mut {string:Node}
    end
    local top: Node = { files = {}, dirs = {} }
    for _, e in ipairs(entries) do
      if stage_of(e) ~= 0 then return refuse("the index has unmerged paths: " .. e.path) end
      if (e.xflags & XFLAG_INTENT_TO_ADD) == 0 then
        local bad = path_trouble(e.path)
        if bad ~= nil then return refuse("a tree may not hold this path: " .. bad, e.path) end
        local kind = e.mode & 0xF000
        local mode = if kind == 0x8000 then (if (e.mode & 0x49) ~= 0 then 0x81ED else 0x81A4 end)
          elseif kind == 0xA000 or kind == 0xE000 then kind else 0 end
        if mode == 0 then return refuse("the index holds an entry of unknown mode", e.path) end
        -- As add and checkout refuse it: another tool may have written
        -- the index, or a merge may bring it, and git clients refuse a
        -- linked .gitmodules.
        if mode == 0xA000 and is_gitmodules(e.path) then
          return refuse("a tree may not hold a .gitmodules that is a symbolic link", e.path)
        end
        local node = top
        local parts: mut {string} = {}
        for part in e.path:gmatch("[^/]+") do
          parts[#parts + 1] = part
        end
        for i = 1, #parts - 1 do
          local part = parts[i]!
          if node.files[part] ~= nil then
            return refuse("the index holds a file and a directory at once", e.path)
          end
          local next_node = node.dirs[part]
          if next_node == nil then
            next_node = { files = {}, dirs = {} }
            node.dirs[part] = next_node
          end
          node = next_node
        end
        local leaf = parts[#parts]!
        if node.files[leaf] ~= nil or node.dirs[leaf] ~= nil then
          return refuse("the index holds a path twice, or a file and a directory at once", e.path)
        end
        node.files[leaf] = { mode = mode, oid = e.oid }
      end
    end
    local batch = new_batch()
    local function write(node: Node): (string) | (nil, Failure)
      local keys: mut {string} = {}
      local bytes: mut {string:string} = {}
      for name, f in pairs(node.files) do
        local key = tree_key(name, f.mode)
        keys[#keys + 1] = key
        bytes[key] = mode_text(f.mode) .. " " .. name .. "\0" .. f.oid
      end
      for name, sub in pairs(node.dirs) do
        local oid, trouble = write(sub)
        if oid == nil then return nil, trouble end
        keys[#keys + 1] = name .. "/"
        bytes[name .. "/"] = "40000 " .. name .. "\0" .. raw_of(oid)
      end
      table.sort(keys)
      local body: mut {string} = {}
      for _, key in ipairs(keys) do
        body[#body + 1] = bytes[key]!
      end
      return self:write_object("tree", table.concat(body), batch)
    end
    local tree, trouble = write(top)
    if tree == nil then return nil, trouble end
    local stored, ktrouble = self:keep_batch(batch)
    if not stored then return nil, ktrouble end
    return tree
  end

  --- Who did something, from the environment or the config.
  function identity(self, role: string): (Git.Person) | (nil, Failure)
    local upper = role:upper()
    local name = Env.get("GIT_" .. upper .. "_NAME") or config_get(self.config, "user.name")
    local email = Env.get("GIT_" .. upper .. "_EMAIL") or config_get(self.config, "user.email")
    if name == nil or email == nil or name == "" then
      return refuse("no " .. role .. " identity: git config --global user.name \"Your Name\" says who commits, and user.email the same way")
    end
    local time = Clock.now_ns() // NS
    local tz = local_offset(time)
    local date = Env.get("GIT_" .. upper .. "_DATE")
    if date ~= nil then
      local secs, zone = date:match("^@?(%d+) ([%+%-]%d%d%d%d)$")
      if secs == nil or zone == nil then
        return refuse("GIT_" .. upper .. "_DATE must be \"<seconds> <+zone>\"")
      end
      time = math.tointeger(tonumber(secs)) or time
      tz = zone
    end
    return { name = name, email = email, time = time, tz = tz }
  end

  --- Moves `ref` from `old` (an oid, or nil for one that must not
  --- exist) to `new` under its lock, and logs the move.
  --- `head_log` false leaves HEAD's reflog alone (a branch made, not
  --- one HEAD names).
  function update_ref(self, ref: string, old: string?, new: string, reason: string,
                      who: Git.Person, head_log?: boolean): (true) | (nil, Failure)
    local lock, ltrouble = self:lock_ref(ref, old, new)
    if lock == nil then return nil, ltrouble end
    return self:finish_ref(lock, ref, old, new, reason, who, head_log)
  end

  --- Takes `ref`'s lock, holding `new`, once it is at `old` (nil: not
  --- there): the first half of [`update_ref`], for a caller that must
  --- know the ref will move before it changes anything else.
  function lock_ref(self, ref: string, old: string?, new: string): (string) | (nil, Failure)
    if not valid_ref(ref) then return refuse("not a ref name: " .. ref) end
    local path = self:ref_path(ref)
    local made, mtrouble = shared_dirs(self.config, Fs.dirname(path))
    if not made then return nil, mtrouble end
    local lock, ltrouble = take_lock(self.config, path, new .. "\n")
    if lock == nil then return nil, ltrouble end
    local current, ctrouble = self:ref_value(ref)
    if current == nil then
      drop_lock(lock)
      return nil, ctrouble
    end
    if (if current == false then nil else current end) ~= old then
      drop_lock(lock)
      return refuse(ref .. " moved while committing; nothing was changed")
    end
    return lock
  end

  --- Logs the move [`lock_ref`] locked and commits it: the lock is gone
  --- either way.
  function finish_ref(self, lock: string, ref: string, old: string?, new: string, reason: string,
                      who: Git.Person, head_log?: boolean): (true) | (nil, Failure)
    -- The reflog is written under the lock, before the ref moves, as git
    -- does: a failure leaves the ref where it was.
    local line = (old or ZERO_OID) .. " " .. new .. " " .. format_person(who) .. "\t" ..
      reason:gsub("\n.*", "") .. "\n"
    local logs: {string} = { ref }
    if ref ~= "HEAD" and head_log ~= false then logs = { ref, "HEAD" } end
    local log_all = config_bool(self.config, "core.logallrefupdates", true)
    for _, name in ipairs(logs) do
      local log_path = (if name == "HEAD" then self.gitdir else self.commondir end) .. "/logs/" .. name
      local present, _ = sys.lstat(log_path)
      if log_all or present ~= nil then
        local dir_ok, dtrouble = shared_dirs(self.config, Fs.dirname(log_path))
        if not dir_ok then
          drop_lock(lock)
          return nil, dtrouble
        end
        local logged, atrouble = append_log(self.config, log_path, line)
        if not logged then
          drop_lock(lock)
          return nil, atrouble
        end
      end
    end
    return commit_lock(lock)
  end

  function branch(self, name: string, given?: Git.Person): (true) | (nil, Failure)
    local ref = "refs/heads/" .. name
    if name == "" or name == "HEAD" or name:sub(1, 1) == "-" or not valid_ref(ref) then
      return refuse("not a branch name: " .. name)
    end
    local from, ftrouble = self:head_ref()
    if from == nil then return nil, ftrouble end
    local oid, otrouble = self:head()
    if oid == nil then return nil, otrouble end
    if oid == false then return refuse("HEAD has no commit yet to make a branch at") end
    local present, ptrouble = self:ref_value(ref)
    if present == nil then return nil, ptrouble end
    if present ~= false then return refuse("the branch " .. name .. " exists") end
    local room, rtrouble = self:room_for(ref)
    if not room then return nil, rtrouble end
    local who = self:actor(given)
    local head_path = self:ref_path("HEAD")
    local lock, ltrouble = take_lock(self.config, head_path, "ref: " .. ref .. "\n")
    if lock == nil then return nil, ltrouble end
    -- The branch is made last but for HEAD, so a failure leaves no
    -- branch, at most a line of HEAD's reflog.
    local was = if from ~= false then from:gsub("^refs/heads/", "") else oid end
    local logs, log_trouble = shared_dirs(self.config, self.gitdir .. "/logs")
    if not logs then
      drop_lock(lock)
      return nil, log_trouble
    end
    local logged, atrouble = append_log(self.config, self.gitdir .. "/logs/HEAD", oid .. " " .. oid .. " " .. format_person(who) ..
        "\tcheckout: moving from " .. was .. " to " .. name .. "\n")
    if not logged then
      drop_lock(lock)
      return nil, atrouble
    end
    local made, mtrouble = self:update_ref(ref, nil, oid, "branch: Created from HEAD", who, false)
    if not made then
      drop_lock(lock)
      return nil, mtrouble
    end
    return commit_lock(lock)
  end

  --- Refused where a worktree other than this one is on the branch `ref`:
  --- a commit in one would leave the other's files behind its HEAD.
  function elsewhere(self, ref: string): (true) | (nil, Failure)
    local listed, trouble = self:worktrees()
    if listed == nil then return nil, trouble end
    -- Each one's directory of git's files, and where its own are.
    local places: mut {string:string} = {}
    for _, w in ipairs(listed) do
      places[w.gitdir] = w.path or w.gitdir
    end
    -- A bare repository's HEAD has no files.
    if not config_bool(self.config, "core.bare", false) then
      places[self.commondir] = Fs.dirname(self.commondir)
    end
    local own, _ = Fs.absolute(self.gitdir)
    for dir, place in pairs(places) do
      local at, _ = Fs.absolute(dir)
      if at ~= own then
        local head, _ = read_small(dir .. "/HEAD")
        if head ~= nil and head:gsub("%s+$", "") == "ref: " .. ref then
          return refuse("the branch " .. ref:gsub("^refs/heads/", "") .. " is checked out in another worktree, " .. place)
        end
      end
    end
    return true
  end

  --- Refused where the new ref `ref` cannot stand beside those there: git
  --- keeps no `a` beside an `a/b`. The empty directory a removed `a/b`
  --- leaves is taken out.
  function room_for(self, ref: string): (true) | (nil, Failure)
    local beneath, trouble = self:refs_under(ref .. "/")
    if beneath == nil then return nil, trouble end
    local other = beneath[1]
    local above = ref:match("^(refs/[^/]+/.+)/[^/]+$")
    while other == nil and above ~= nil do
      local value, vtrouble = self:ref_value(above)
      if value == nil then return nil, vtrouble end
      if value ~= false then other = above end
      above = above:match("^(refs/[^/]+/.+)/[^/]+$")
    end
    if other ~= nil then
      return refuse(ref:gsub("^refs/heads/", "") .. " cannot be a branch beside " .. other:gsub("^refs/heads/", ""))
    end
    for _, path in ipairs({ self:ref_path(ref), self.commondir .. "/logs/" .. ref }) do
      local there, _ = sys.lstat(path)
      if there ~= nil and there.kind == "dir" then
        local gone, gtrouble = remove_empty(path)
        if not gone then return nil, gtrouble end
      end
    end
    return true
  end

  function switch(self, name: string, given?: Git.Person): (true) | (nil, Failure)
    local ref = "refs/heads/" .. name
    if name == "" or name == "HEAD" or name:sub(1, 1) == "-" or not valid_ref(ref) then
      return refuse("not a branch name: " .. name)
    end
    local from, ftrouble = self:head_ref()
    if from == nil then return nil, ftrouble end
    if from == ref then return true end
    local free, mtrouble = self:midway()
    if not free then return nil, mtrouble end
    local alone, etrouble = self:elsewhere(ref)
    if not alone then return nil, etrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    if head == false then return refuse("HEAD has no commit yet to switch from") end
    local who = self:actor(given)
    local target, ttrouble = self:resolve_ref(ref)
    if target == nil then return nil, ttrouble end
    local made = false
    if target == false then
      local tracked, trtrouble = self:resolve_ref("refs/remotes/origin/" .. name)
      if tracked == nil then return nil, trtrouble end
      if tracked == false then
        return refuse("no branch " .. name .. ", here or fetched from origin")
      end
      local room, rtrouble = self:room_for(ref)
      if not room then return nil, rtrouble end
      target = tracked
      made = true
    end
    local old, otrouble = self:files(head)
    if old == nil then return nil, otrouble end
    local new, ntrouble = self:files(target)
    if new == nil then return nil, ntrouble end
    local index_lock, itrouble = take_lock(self.config, self:index_path(), "")
    if index_lock == nil then return nil, itrouble end
    local index_held = true
    local _ <close> = Defer.new(function()
      if index_held then drop_lock(index_lock) end
    end)
    local head_lock, ltrouble = take_lock(self.config, self:ref_path("HEAD"), "ref: " .. ref .. "\n")
    if head_lock == nil then return nil, ltrouble end
    local head_held = true
    local _ <close> = Defer.new(function()
      if head_held then drop_lock(head_lock) end
    end)
    -- Held before a file changes: a branch that cannot be made leaves them all.
    local made_lock: string? = nil
    if made then
      local lock, rtrouble = self:lock_ref(ref, nil, target)
      if lock == nil then return nil, rtrouble end
      made_lock = lock
    end
    local _ <close> = Defer.new(function()
      local lock = made_lock
      if lock ~= nil then drop_lock(lock) end
    end)
    local wrote, wtrouble = self:checkout_tree(old, new, "switch", index_lock)
    if wrote == nil then return nil, wtrouble end
    if wrote then
      index_held = false
      local committed, ctrouble = commit_lock(index_lock)
      if not committed then return nil, ctrouble end
    end
    if made_lock ~= nil then
      local lock = made_lock
      made_lock = nil
      local set, strouble = self:finish_ref(lock, ref, nil, target, "branch: Created from origin/" .. name, who, false)
      if not set then return nil, strouble end
    end
    local was = if from ~= false then from:gsub("^refs/heads/", "") else head end
    local logs, log_trouble = shared_dirs(self.config, self.gitdir .. "/logs")
    if not logs then return nil, log_trouble end
    local logged, atrouble = append_log(self.config, self.gitdir .. "/logs/HEAD", head .. " " .. target .. " " ..
        format_person(who) .. "\tcheckout: moving from " .. was .. " to " .. name .. "\n")
    if not logged then return nil, atrouble end
    head_held = false
    local there, there_trouble = commit_lock(head_lock)
    if not there then return nil, there_trouble end
    if not made or config_first(self.config, "branch." .. name .. ".merge") ~= nil then
      return true
    end
    local up, uptrouble = change_config(self.commondir .. "/config", function(text: string): string
      return text .. upstream(name)
    end)
    if not up then
      return nil, Failure.within(uptrouble, "git: on " .. name .. ", but its upstream was not written")
    end
    return true
  end

  --- Holds the index's lock for the whole commit, as git does, so no
  --- `git add` changes the index between the tree written and HEAD
  --- moved.
  function commit(self, opts: Git.CommitOptions): (string) | (nil, Failure)
    local lock, ltrouble = take_lock(self.config, self:index_path(), "")
    if lock == nil then return nil, ltrouble end
    local _ <close> = Defer.new(function() drop_lock(lock) end)
    local oid, trouble = self:commit_held(opts)
    if oid == nil then return nil, trouble end
    return oid
  end

  --- Refused in the middle of what git ends with a commit of its own: of
  --- two parents, or of another's author.
  function midway(self): (true) | (nil, Failure)
    for name, what in pairs({ MERGE_HEAD = "merge", CHERRY_PICK_HEAD = "cherry-pick", REVERT_HEAD = "revert" }) do
      local there, _ = sys.lstat(self.gitdir .. "/" .. name)
      if there ~= nil then
        return refuse("git is in the middle of a " .. what .. ": end it with git, or drop it with `git " .. what .. " --abort`")
      end
    end
    return true
  end

  function commit_held(self, opts: Git.CommitOptions): (string) | (nil, Failure)
    if opts.message:gsub("%s", "") == "" then return refuse("an empty commit message") end
    local free, mtrouble = self:midway()
    if not free then return nil, mtrouble end
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local target = if ref ~= false then ref else "HEAD" end
    local parent, ptrouble = self:resolve_ref(target)
    if parent == nil then return nil, ptrouble end
    local tree, ttrouble = self:write_tree()
    if tree == nil then return nil, ttrouble end
    local parent_oid: string? = if parent ~= false then parent else nil end
    if parent_oid ~= nil and opts.allow_empty ~= true then
      local pc, pctrouble = self:commit_info(parent_oid)
      if pc == nil then return nil, pctrouble end
      if pc.tree == tree then return refuse("nothing to commit: the index matches HEAD") end
    end
    local author = opts.author
    if author == nil then
      local a, atrouble = self:identity("author")
      if a == nil then return nil, atrouble end
      author = a
    end
    local committer = opts.committer
    if committer == nil then
      local c, ctrouble = self:identity("committer")
      if c == nil then return nil, ctrouble end
      committer = c
    end
    for _, who in ipairs({ author, committer }) do
      if (who.name .. who.email):find("[<>\n%z]") ~= nil or who.name == "" then
        return refuse("an identity may not hold <, >, a newline or a NUL: " .. who.name .. " <" .. who.email .. ">")
      end
      if who.tz:find("^[%+%-]%d%d%d%d$") == nil or who.time < 0 then
        return refuse("an identity's time must be seconds and a +hhmm zone: " .. who.tz)
      end
    end
    local message = opts.message
    if message:find("%z") ~= nil then return refuse("a commit message may not hold a NUL") end
    if message:sub(-1) ~= "\n" then message = message .. "\n" end
    local lines: mut {string} = { "tree " .. tree }
    if parent_oid ~= nil then lines[#lines + 1] = "parent " .. parent_oid end
    lines[#lines + 1] = "author " .. format_person(author)
    lines[#lines + 1] = "committer " .. format_person(committer)
    local oid, wtrouble = self:write_object("commit", table.concat(lines, "\n") .. "\n\n" .. message)
    if oid == nil then return nil, wtrouble end
    local reason = (if parent_oid == nil then "commit (initial): " else "commit: " end) .. message
    local ok, utrouble = self:update_ref(target, parent_oid, oid, reason, committer)
    if not ok then return nil, utrouble end
    return oid
  end

  ----------------------------------------------------------------
  -- push
  ----------------------------------------------------------------

  function remote_url(self, name: string): string?
    local push = config_get(self.config, "remote." .. name .. ".pushurl")
    if push ~= nil then return rewrite_url(self.config, push, "insteadof") end
    local url = config_first(self.config, "remote." .. name .. ".url")
    if url == nil then return nil end
    local pushed = rewrite_url(self.config, url, "pushinsteadof")
    if pushed ~= url then return pushed end
    return rewrite_url(self.config, url, "insteadof")
  end

  function fetch_url(self, name: string): string?
    local url = config_first(self.config, "remote." .. name .. ".url")
    if url == nil then return nil end
    return rewrite_url(self.config, url, "insteadof")
  end

  --- The commits the refs are at, a tag's its object's.
  function ref_commits(self): ({string}) | (nil, Failure)
    local refs, trouble = self:ref_oids()
    if refs == nil then return nil, trouble end
    local out: mut {string} = {}
    for oid in pairs(refs) do
      local peeled, _ = self:peel(oid)
      if peeled ~= nil then out[#out + 1] = peeled end
    end
    return out
  end

  --- Which of `oids`, commits the store holds, have a history that ends
  --- short of a root and of `cuts`: the store lacks a commit of it. What a
  --- ref reaches is taken for whole. One walk serves them all.
  function ends_short(self, oids: {string}, cuts: {string:boolean}): ({string:boolean}) | (nil, Failure)
    local short: mut {string:boolean} = {}
    if #oids == 0 then return short end
    local haves, rtrouble = self:ref_commits()
    if haves == nil then return nil, rtrouble end
    local fresh, trouble = self:new_commits(oids, haves, cuts, short)
    if fresh == nil then return nil, trouble end
    -- From each commit lost, to all that descend from it.
    local children: mut {string: mut {string}} = {}
    for _, c in ipairs(fresh) do
      if cuts[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          local list = children[parent] or {}
          list[#list + 1] = c.oid
          children[parent] = list
        end
      end
    end
    local pending: mut {string} = {}
    for oid in pairs(short) do
      pending[#pending + 1] = oid
    end
    while #pending > 0 do
      for _, child in ipairs(children[table.remove(pending)!] or {}) do
        if short[child] == nil then
          short[child] = true
          pending[#pending + 1] = child
        end
      end
    end
    return short
  end

  --- The commits `tips` reach and `haves` do not, each a commit oid. It
  --- walks newest first by committer time, as merge_base does, and
  --- stops once every commit left to visit is reached from a have: a
  --- clock skew, or commits of one second, can then leave in a commit a
  --- have reaches, never leave out one it does not. With `lost`, a commit
  --- of the tips' history that cannot be read is put there, and its own
  --- history left out; without it, that is a Failure.
  function new_commits(self, tips: {string}, haves: {string}, cuts?: {string:boolean},
                       lost?: mut {string:boolean}): ({Git.Commit}) | (nil, Failure)
    local shallow = cuts or self:shallow_set()
    -- 1: reached from a tip; 2: reached from a have.
    local flags: mut {string:integer} = {}
    local known: mut {string:Git.Commit} = {}
    local queued: mut {string:boolean} = {}
    -- A heap, as a store may have a ref at each of many thousand commits.
    local queue: mut {integer:Queued} = {}
    local size, turns = 0, 0
    local function enqueue(oid: string): (true) | (nil, Failure)
      local c = known[oid]
      if c == nil then
        local read, trouble = self:commit_info(oid)
        if read == nil then return nil, trouble end
        known[oid] = read
        c = read
      end
      size = size + 1
      turns = turns + 1
      Heap.push(queue, size, { commit = c, turn = turns }, walked_before)
      queued[oid] = true
      return true
    end
    local function seed(oids: {string}, bit: integer): (true) | (nil, Failure)
      for _, oid in ipairs(oids) do
        flags[oid] = (flags[oid] or 0) | bit
        if queued[oid] == nil then
          local ok, trouble = enqueue(oid)
          if ok == nil then return nil, trouble end
        end
      end
      return true
    end
    local seeded, strouble = seed(tips, 1)
    if seeded == nil then return nil, strouble end
    local also, atrouble = seed(haves, 2)
    if also == nil then return nil, atrouble end
    local interesting = 0
    for oid in pairs(queued) do
      if flags[oid] == 1 then interesting = interesting + 1 end
    end
    while interesting > 0 do
      local c = Heap.pop(queue, size, walked_before).commit
      size = size - 1
      queued[c.oid] = nil
      local f = flags[c.oid]!
      if f == 1 then interesting = interesting - 1 end
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          local had = flags[parent] or 0
          if (had | f) ~= had then
            if had == 1 and queued[parent] == true then interesting = interesting - 1 end
            flags[parent] = had | f
            if queued[parent] == nil then
              local ok, trouble = enqueue(parent)
              -- History the haves reach that cannot be read ends there, as in git.
              if ok == nil and (f & 2) == 0 then
                if lost == nil then return nil, trouble end
                lost[parent] = true
              end
            end
            if (had | f) == 1 and known[parent] ~= nil then interesting = interesting + 1 end
          end
        end
      end
    end
    local out: mut {Git.Commit} = {}
    for oid, f in pairs(flags) do
      local c = known[oid]
      if f == 1 and c ~= nil then out[#out + 1] = c end
    end
    table.sort(out, function(a: Git.Commit, b: Git.Commit): boolean return a.oid < b.oid end)
    return out
  end

  --- Adds to `into` the tree `oid` and what it holds, leaving out an
  --- object one of the `bases` (trees at the same path) holds at the
  --- same name, and each oid `sent` already has. Submodules' commits
  --- are not in this store and are left out.
  function tree_objects(self, oid: string, bases: {string}, sent: mut {string:boolean},
                        into: mut {string}): (true) | (nil, Failure)
    if sent[oid] == true then return true end
    for _, base in ipairs(bases) do
      if base == oid then return true end
    end
    sent[oid] = true
    into[#into + 1] = oid
    local entries, trouble = self:tree(oid)
    if entries == nil then return nil, trouble end
    local base_entries: mut {{string:Git.TreeEntry}} = {}
    for _, base in ipairs(bases) do
      local list, btrouble = self:tree(base)
      if list == nil then return nil, btrouble end
      local by_name: mut {string:Git.TreeEntry} = {}
      for _, e in ipairs(list) do
        by_name[e.name] = e
      end
      base_entries[#base_entries + 1] = by_name
    end
    for _, e in ipairs(entries) do
      if e.mode ~= "160000" and sent[e.oid] == nil then
        local same = false
        local subs: mut {string} = {}
        for _, by_name in ipairs(base_entries) do
          local be = by_name[e.name]
          if be ~= nil then
            if be.oid == e.oid then
              same = true
            elseif is_tree_mode(be.mode) then
              subs[#subs + 1] = be.oid
            end
          end
        end
        if same then
          -- the base holds it, and so does the remote
        elseif is_tree_mode(e.mode) then
          local ok, strouble = self:tree_objects(e.oid, subs, sent, into)
          if ok == nil then return nil, strouble end
        else
          sent[e.oid] = true
          into[#into + 1] = e.oid
        end
      end
    end
    return true
  end

  function pack(self, tips: {string}, haves: {string}): (string, integer) | (nil, Failure)
    local parts, count = self:pack_parts(tips, haves)
    if parts == nil then return nil, count end
    return table.concat(parts), count
  end

  --- The objects [`pack`] puts in a pack, in its order: each commit, then
  --- the trees and blobs it is the first to have.
  function pack_oids(self, tips: {string}, haves: {string}): ({string}) | (nil, Failure)
    local tip_commits: mut {string} = {}
    for _, spec in ipairs(tips) do
      local oid, trouble = self:rev(spec)
      if oid == nil then return nil, trouble end
      local peeled, ptrouble = self:peel(oid)
      if peeled == nil then return nil, ptrouble end
      if peeled ~= oid then return refuse("pack takes commits, and " .. spec .. " is a tag") end
      tip_commits[#tip_commits + 1] = peeled
    end
    local have_commits: mut {string} = {}
    for _, oid in ipairs(haves) do
      local peeled, trouble = self:peel(oid)
      if peeled == nil then return nil, trouble end
      have_commits[#have_commits + 1] = peeled
    end
    local commits, wtrouble = self:new_commits(tip_commits, have_commits)
    if commits == nil then return nil, wtrouble end
    local shallow = self:shallow_set()
    local sent: mut {string:boolean} = {}
    local oids: mut {string} = {}
    for _, c in ipairs(commits) do
      sent[c.oid] = true
      oids[#oids + 1] = c.oid
      local bases: mut {string} = {}
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          local pc, trouble = self:commit_info(parent)
          if pc == nil then return nil, trouble end
          bases[#bases + 1] = pc.tree
        end
      end
      local ok, trouble = self:tree_objects(c.tree, bases, sent, oids)
      if ok == nil then return nil, trouble end
    end
    return oids
  end

  --- What [`pack`] returns, in parts to be joined, so that a push joins
  --- them once, with what it sends before them.
  function pack_parts(self, tips: {string}, haves: {string}): ({string}, integer) | (nil, Failure)
    local oids, otrouble = self:pack_oids(tips, haves)
    if oids == nil then return nil, otrouble end
    -- Where a pack of the store holds each object, and which object is at
    -- each place: what it stores is sent as it stands.
    local places: mut {string:Stored} = {}
    local at_place: mut {string:string} = {}
    for _, oid in ipairs(oids) do
      local stored = self:find_packed(oid)
      if stored ~= false then
        places[oid] = stored
        at_place[place_key(stored.pack, stored.offset)] = oid
      end
    end
    local hasher, htrouble = Hash.hasher("unsafe-sha1")
    if hasher == nil then return nil, htrouble end
    local h <close> = hasher
    local parts: mut {string} = {}
    local function send(part: string)
      parts[#parts + 1] = part
      h:update(part)
    end
    -- Whether the entry at each oid's place is that object: a damaged
    -- pack, or index, may have another there.
    local sound: mut {string:boolean} = {}
    local function is_sound(oid: string, stored: Stored): boolean
      local known = sound[oid]
      if known ~= nil then return known end
      local found, _ = self:read_packed(stored.pack, stored.offset, 0)
      local named: string? = nil
      if found ~= nil then named = (name_of(found.kind, found.data)) end
      sound[oid] = named == oid
      return named == oid
    end
    --- Sends `oid` as its pack stores it: false where it cannot, and
    --- nothing is sent. A delta goes only where its base goes too, from an
    --- earlier place in the same pack, so none stands on itself, even
    --- where a damaged pack's deltas name each other.
    local function reused(oid: string): boolean
      local stored = places[oid]
      if stored == nil then return false end
      local entry, _ = self:pack_entry(stored.pack, stored.offset)
      if entry == nil then return false end
      local base: string? = nil
      local base_offset, base_oid = entry.base_offset, entry.base_oid
      if base_offset ~= nil then
        base = at_place[place_key(stored.pack, base_offset)]
      elseif base_oid ~= nil then
        local there = places[base_oid]
        if there ~= nil and there.pack == stored.pack and there.offset < stored.offset then
          base = base_oid
        end
      end
      if base == nil and KINDS[entry.code] == nil then return false end
      -- What is not sound is not sent: the object may be whole elsewhere.
      if not is_sound(oid, stored) then return false end
      if base ~= nil and not is_sound(base, places[base]!) then return false end
      if base ~= nil then
        send(pack_entry_header(7, entry.size) .. raw_of(base))
      else
        send(pack_entry_header(entry.code, entry.size))
      end
      send(entry.stream)
      return true
    end
    send("PACK" .. string.pack(">I4I4", 2, #oids))
    for _, oid in ipairs(oids) do
      if not reused(oid) then
        local object, trouble = self:read(oid)
        if object == nil then return nil, trouble end
        local packed, ctrouble = Compress.encode("zlib", object.data)
        if packed == nil then return nil, ctrouble end
        send(pack_entry_header(KIND_CODES[object.kind]!, #object.data))
        send(packed)
      end
    end
    local sum = h:digest()!
    parts[#parts + 1] = sum
    return parts, #oids
  end

  function push(self, url: string, updates: {Git.Update}, opts: Git.PushOptions): (true) | (nil, Failure)
    local r, why_not = remote_of(url, opts, "push to that URL")
    if r == nil then return nil, why_not end
    local ad, atrouble = remote_advertisement(r, "git-receive-pack")
    if ad == nil then return nil, atrouble end
    if ad.caps["report-status"] == nil then
      return refuse(url .. " does not offer report-status")
    end
    if #updates > 1 and ad.caps["atomic"] == nil then
      return refuse(url .. " does not offer atomic, so it could set some refs and not others; push one at a time")
    end
    local commands: mut {string} = {}
    local tips: mut {string} = {}
    local named: mut {string:boolean} = {}
    for _, u in ipairs(updates) do
      if u.ref:find("^refs/") == nil or not valid_ref(u.ref) then
        return refuse("not a full ref name: " .. u.ref)
      end
      if named[u.ref] ~= nil then return refuse(u.ref .. " is in the updates twice") end
      named[u.ref] = true
      local new, ntrouble = self:rev(u.new)
      if new == nil then return nil, ntrouble end
      local peeled, ptrouble = self:peel(new)
      if peeled == nil then return nil, ptrouble end
      if peeled ~= new then return refuse("push sends commits, and " .. u.new .. " is a tag") end
      local there = ad.refs[u.ref]
      if there ~= u.old and there ~= new then
        if there == nil then
          return refuse(u.ref .. " is not on " .. url .. ", and the update expects " .. u.old!)
        elseif u.old == nil then
          return refuse(u.ref .. " is on " .. url .. " already, at " .. there)
        end
        return refuse(u.ref .. " is at " .. there .. " on " .. url .. ", not " .. u.old)
      end
      if there ~= new then
        commands[#commands + 1] = (there or ZERO_OID) .. " " .. new .. " " .. u.ref
        tips[#tips + 1] = new
      end
    end
    if #commands == 0 then return true end
    local haves: mut {string} = {}
    local _ = self:forget_moved_packs()
    for _, oid in pairs(ad.refs) do
      if self:holds(oid) then
        local peeled, _ = self:peel(oid)
        if peeled ~= nil then haves[#haves + 1] = peeled end
      end
    end
    for _, oid in ipairs(ad.haves) do
      if self:holds(oid) then
        local peeled, _ = self:peel(oid)
        if peeled ~= nil then haves[#haves + 1] = peeled end
      end
    end
    local carrier = r.carrier
    if carrier ~= nil then
      local oids, otrouble = self:pack_oids(tips, haves)
      if oids == nil then return nil, otrouble end
      local ref = commands[1]!:sub(83)
      return carrier:send(self, oids, { ref = ref, old = ad.refs[ref], new = tips[1]! })
    end
    local data, ptrouble = self:pack_parts(tips, haves)
    if data == nil then return nil, ptrouble end
    local caps = "report-status agent=git/cosmic"
    if #commands > 1 then
      caps = "report-status atomic agent=git/cosmic"
    end
    local request: mut {string} = { pkt(commands[1]! .. "\0" .. caps) }
    for i = 2, #commands do
      request[#request + 1] = pkt(commands[i]!)
    end
    request[#request + 1] = "0000"
    table.move(data, 1, #data, #request + 1, request)
    local sent, strouble = remote_exchange(r, "/git-receive-pack", MAX_REPLY, table.concat(request),
      "application/x-git-receive-pack-request", "application/x-git-receive-pack-result")
    if sent == nil then return nil, strouble end
    if sent.status ~= 200 then
      return refuse(url .. " answered the push with status " .. tostring(sent.status))
    end
    local report, rtrouble = pkt_lines(sent.body, url .. "'s report")
    if report == nil then return nil, rtrouble end
    if report[1] ~= "unpack ok" then
      return refuse(url .. " could not unpack the push: " .. (report[1] or "no report"))
    end
    local done: mut {string:boolean} = {}
    local refused: mut {string} = {}
    for i = 2, #report do
      local line = report[i]!
      if line == "" then break end
      local ok_ref = line:match("^ok (.+)$")
      local ng_ref, why = line:match("^ng (%S+) ?(.*)$")
      if ok_ref ~= nil then
        done[ok_ref] = true
      elseif ng_ref ~= nil then
        refused[#refused + 1] = ng_ref .. " (" .. (if why ~= nil and why ~= "" then why else "no reason given" end) .. ")"
      end
    end
    for _, command in ipairs(commands) do
      local ref = command:sub(83)
      if done[ref] == nil and #refused == 0 then refused[#refused + 1] = ref .. " (no report)" end
    end
    if #refused > 0 then return refuse(url .. " refused " .. table.concat(refused, ", ")) end
    return true
  end

  function remote_refs(self, url: string, opts: Git.PushOptions): ({string:string}) | (nil, Failure)
    local r, why_not = remote_of(url, opts, "use that URL")
    if r == nil then return nil, why_not end
    local ad, atrouble = remote_advertisement(r, "git-receive-pack")
    if ad == nil then return nil, atrouble end
    return ad.refs
  end

  function index_pack(self, pack: string, limits?: Git.PackLimits): (integer) | (nil, Failure)
    return self:keep_pack(pack, 1, limits)
  end

  --- What [`index_pack`] does with the pack that starts at byte `first` of
  --- `bytes` and runs to its end, so `fetch` keeps a pack after the lines
  --- before it with no copy. What it holds beside `bytes` is at most
  --- KEEP_INFLATED of entries kept from the first pass, and one chain's
  --- bases: an entry past that is inflated again when it is resolved.
  function keep_pack(self, bytes: string, first: integer, limits?: Git.PackLimits): (integer) | (nil, Failure)
    return self:keep_pack_bytes(Fs.positional_string(bytes), first, limits)
  end

  --- What [`keep_pack`] does with the pack in `pack` from byte `first`
  --- on, read a window at a time where `pack` is a file: what it holds
  --- of the pack is a window, not the whole. A pack once in the store is
  --- never taken out, as another process may have kept the same one and
  --- moved its refs to it.
  function keep_pack_bytes(self, pack: Fs.Positional, first: integer, limits?: Git.PackLimits,
                           steps?: KeepSteps): (integer) | (nil, Failure)
    local kept, trouble = self:keep_pack_from(pack, first, limits, steps)
    local failed = pack.failed()
    if failed ~= nil then return nil, failed end
    if kept == nil then return nil, trouble end
    return kept
  end

  function keep_pack_from(self, pack: Fs.Positional, first: integer, limits?: Git.PackLimits,
                          steps?: KeepSteps): (integer) | (nil, Failure)
    local given: Git.PackLimits = limits or {}
    local max_objects = math.min(MAX_PACK_OBJECTS, given.objects or MAX_PACK_OBJECTS)
    local max_inflated = math.min(MAX_INFLATED, given.inflated or MAX_INFLATED)
    local max_resolved = math.min(MAX_RESOLVED, given.resolved or MAX_RESOLVED)
    local max_live = math.min(MAX_LIVE, given.live or MAX_LIVE)
    local max_kept = math.min(KEEP_INFLATED, given.kept or KEEP_INFLATED)
    if pack.size - first + 1 < 32 or pack.sub(first, first + 3) ~= "PACK" then
      return refuse("not a pack")
    end
    local head = pack.sub(first + 4, first + 11)
    if #head ~= 8 then return refuse("not a pack") end
    local version, count = string.unpack(">I4I4", head)
    if version ~= 2 and version ~= 3 then return refuse("pack version " .. tostring(version)) end
    -- `limit` is the index of the last byte before the checksum; an
    -- entry's offset counts from `first`, the pack's byte 0.
    local limit = pack.size - 20
    local checksum = pack.sub(pack.size - 19, pack.size)
    -- Hashed and written a MiB at a time: a copy of the pack would
    -- double what it holds.
    local function pieces(each: function(string): (true) | (nil, Failure), through: integer): (true) | (nil, Failure)
      local from = first
      while from <= through do
        local stop = math.min(from + (1 << 20) - 1, through)
        local piece = pack.sub(from, stop)
        local failed = pack.failed()
        if failed ~= nil then return nil, failed end
        local ok, trouble = each(piece)
        if not ok then return nil, trouble end
        from = stop + 1
      end
      return true
    end
    do
      local hasher, htrouble = Hash.hasher("unsafe-sha1")
      if hasher == nil then return nil, htrouble end
      local h <close> = hasher
      local hashed, read_trouble = pieces(function(piece: string): (true) | (nil, Failure)
        h:update(piece)
        return true
      end, limit)
      if not hashed then return nil, read_trouble end
      local sum, strouble = h:digest()
      if sum == nil then return nil, Failure.within(strouble, "git") end
      if sum ~= checksum then
        return refuse("the pack's checksum is not its bytes'")
      end
    end
    -- The smallest entry is 9 bytes: a header byte and an empty zlib stream.
    local room = (limit - first + 1 - 12) // 9
    if count > max_objects or count > room then
      return refuse("the pack says it holds " .. String.counted(count, "object") .. ", more than the " ..
          tostring(math.min(max_objects, room)) .. " it can")
    end
    local entries: mut {PackEntry} = {}
    local by_offset: mut {integer:integer} = {}
    local inflated = 0
    local at = first + 12
    local kept = 0
    for _ = 1, count do
      if at > limit then return refuse("the pack holds fewer entries than its header says") end
      local start = at
      local c = pack.sub(at, at):byte() or 0
      local code = (c >> 4) & 7
      local size = c & 0x0F
      local shift = 4
      at = at + 1
      while (c & 0x80) ~= 0 do
        c = pack.sub(at, at):byte() or 0
        at = at + 1
        size = size | ((c & 0x7F) << shift)
        shift = shift + 7
        if shift > 60 then return refuse("pack entry too large") end
      end
      if size > MAX_OBJECT then return refuse("pack entry too large") end
      local base_offset: integer? = nil
      local base_oid: string? = nil
      if code == 6 then
        local spread = 0
        while ((pack.sub(at + spread, at + spread):byte() or 0) & 0x80) ~= 0 do
          spread = spread + 1
          if spread >= 9 then return refuse("delta base outside the pack") end
        end
        local back: integer
        local next_at: integer
        back, next_at = offset_varint(pack.sub(at, at + 9), 1)
        at = at + next_at - 1
        if back <= 0 or back > start - first then return refuse("delta base outside the pack") end
        base_offset = start - first - back
        if by_offset[base_offset] == nil then
          return refuse("delta base is not an entry of the pack")
        end
      elseif code == 7 then
        if at + 19 > limit then
          return refuse("a pack entry is truncated, at byte " .. tostring(start - first))
        end
        base_oid = Codec.hex(pack.sub(at, at + 19))
        at = at + 20
      elseif KINDS[code] == nil then
        return refuse("pack entry of unknown type " .. tostring(code))
      end
      inflated = inflated + size
      if inflated > max_inflated then
        return refuse("the pack expands to more than " .. size_text(max_inflated))
      end
      -- Inflated to check it and find its end; kept while there is room.
      local out: mut {string}? = nil
      if kept + size <= max_kept then out = {} end
      local stop, strouble = inflate_at(pack, at, size, limit, first, out)
      if stop == nil then return nil, strouble end
      local entry: PackEntry = { offset = start - first, stop = stop - first, code = code, at = at, size = size,
        base_offset = base_offset, base_oid = base_oid }
      if out ~= nil then
        entry.data = table.concat(out)
        kept = kept + size
      end
      at = stop
      entries[#entries + 1] = entry
      by_offset[entry.offset] = #entries
    end
    if at ~= limit + 1 then return refuse("the pack holds bytes after its last entry") end
    -- Each delta is resolved from its base's bytes in hand, base before
    -- delta, so each object is made once. Children are found by the
    -- base's offset or name.
    local by_oid: mut {string:integer} = {}
    local by_base_offset: mut {integer:mut {integer}} = {}
    local by_base_oid: mut {string:mut {integer}} = {}
    for i, e in ipairs(entries) do
      if e.base_offset ~= nil then
        local key = e.base_offset!
        local list = by_base_offset[key] or {}
        by_base_offset[key] = list
        list[#list + 1] = i
      elseif e.base_oid ~= nil then
        local key = e.base_oid!
        local list = by_base_oid[key] or {}
        by_base_oid[key] = list
        list[#list + 1] = i
      end
    end
    -- What a new commit, tree or tag names, which must be in the pack or
    -- in the store, so a ref moved to a fetched commit reaches only
    -- objects that are there.
    local names: mut {string:boolean} = {}
    -- Those of them that name more: commits and what a tag is on, and trees.
    local roots: mut {string:boolean} = {}
    local trees: mut {string:boolean} = {}
    local shallow = self:shallow_set()
    local resolved = 0
    -- The bytes of the bases being resolved, along one chain.
    local live = 0
    -- An entry's bytes, kept or inflated again: the object, or the delta.
    -- Each is used once, so a kept one is let go.
    local function inflate(e: PackEntry): (string) | (nil, Failure)
      local held = e.data
      if held ~= nil then
        e.data = nil
        return held
      end
      local out: mut {string} = {}
      local stop, trouble = inflate_at(pack, e.at, e.size, limit, first, out)
      if stop == nil then return nil, trouble end
      return table.concat(out)
    end
    local function resolve(i: integer, kind: Git.Kind, data: string, depth: integer): (true) | (nil, Failure)
      local e = entries[i]!
      resolved = resolved + #data
      if resolved > max_resolved then
        return refuse("the pack's objects come to more than " .. size_text(max_resolved))
      end
      local oid, ntrouble = name_of(kind, data)
      if oid == nil then return nil, ntrouble end
      e.kind = kind
      e.oid = oid
      if kind == "commit" then
        local c, ctrouble = parse_commit(oid, data)
        if c == nil then return nil, ctrouble end
        names[c.tree] = true
        trees[c.tree] = true
        if shallow[oid] ~= true then
          for _, p in ipairs(c.parents) do
            names[p] = true
            roots[p] = true
          end
        end
      elseif kind == "tree" then
        local listed, ttrouble = parse_tree(oid, data)
        if listed == nil then return nil, ttrouble end
        for _, t in ipairs(listed) do
          if t.mode ~= "160000" then names[t.oid] = true end
          if is_tree_mode(t.mode) then trees[t.oid] = true end
        end
      elseif kind == "tag" then
        local target = data:match("^object (%x+)\n")
        if target == nil or not is_oid(target) then
          return refuse("tag " .. oid .. " names no object")
        end
        names[target] = true
        roots[target] = true
      end
      -- Every entry is indexed, so a reader finds where each ends: an
      -- object held twice is refused, as git sends none.
      if by_oid[oid] ~= nil then return refuse("the pack holds " .. oid .. " twice") end
      by_oid[oid] = i
      local children: {integer} = by_base_offset[e.offset] or {}
      local more = by_base_oid[oid]
      if more ~= nil then
        local all: mut {integer} = {}
        for _, c in ipairs(children) do
          all[#all + 1] = c
        end
        for _, c in ipairs(more) do
          all[#all + 1] = c
        end
        children = all
      end
      if #children == 0 then return true end
      if depth >= MAX_DELTA_DEPTH then return refuse("delta chain too deep") end
      live = live + #data
      if live > max_live then
        return refuse("a delta chain of the pack holds more than " .. size_text(max_live))
      end
      for _, c in ipairs(children) do
        local child = entries[c]!
        if child.oid == nil then
          local delta, dtrouble = inflate(child)
          if delta == nil then return nil, dtrouble end
          local result, atrouble = apply_delta(data, delta)
          if result == nil then return nil, atrouble end
          local ok, rtrouble = resolve(c, kind, result, depth + 1)
          if not ok then return nil, rtrouble end
        end
      end
      live = live - #data
      return true
    end
    for i, e in ipairs(entries) do
      if e.code < 6 then
        local whole, wtrouble = inflate(e)
        if whole == nil then return nil, wtrouble end
        local ok, trouble = resolve(i, KINDS[e.code]!, whole, 0)
        if not ok then return nil, trouble end
      end
    end
    -- What is left stands on an object the pack does not hold: a thin
    -- pack, which no fetch asks for, and which git refuses on disk.
    for _, e in ipairs(entries) do
      if e.oid == nil then return refuse("a delta's base is not in the pack") end
    end
    local absent: mut {string} = {}
    for oid in pairs(names) do
      if by_oid[oid] == nil and not self:has(oid) then absent[#absent + 1] = oid end
    end
    if #absent > 0 then
      if steps ~= nil then steps.lacks() end
      table.sort(absent)
      return refuse("the pack names " .. String.counted(#absent, "object") .. " neither it nor the store holds, " ..
          absent[1]! .. " first")
    end
    -- Each entry's CRC-32, a MiB at a time: a long entry is not held whole.
    local objects: mut {PackIndex.Object} = {}
    for _, e in ipairs(entries) do
      local crc = 0
      local from = first + e.offset
      local through = first + e.stop - 1
      while from <= through do
        local stop = math.min(from + (1 << 20) - 1, through)
        crc = sums.crc32(pack.sub(from, stop), crc)
        from = stop + 1
      end
      objects[#objects + 1] = { raw = raw_of(e.oid!), offset = e.offset, crc = crc }
    end
    -- A read that failed reads as no bytes: nothing is kept of it.
    local read_failed = pack.failed()
    if read_failed ~= nil then return nil, read_failed end
    if steps ~= nil then
      local function stored(named: {string:boolean}): {string}
        local out: mut {string} = {}
        for oid in pairs(named) do
          if by_oid[oid] == nil then out[#out + 1] = oid end
        end
        return out
      end
      local settled, strouble = steps.settle(function(oid: string): Git.Kind?
        local i = by_oid[oid]
        return if i ~= nil then entries[i]!.kind else nil end
      end, stored(roots), stored(trees))
      if not settled then return nil, strouble end
    end
    local stored, ptrouble = self:store_pack(checksum, objects, function(file: Fs.Staged): (true) | (nil, Failure)
      local wrote, wtrouble = pieces(function(piece: string): (true) | (nil, Failure)
        return file:write(piece)
      end, pack.size)
      if not wrote then return nil, wtrouble end
      if steps == nil then return true end
      return steps.land()
    end)
    if stored == nil then return nil, ptrouble end
    if stored == false and steps ~= nil then
      local landing, ltrouble = steps.land()
      if not landing then return nil, ltrouble end
    end
    return #entries
  end

  --- Puts the pack that `fill` writes in the store, then its index, which says where its `objects` are: both are on
  --- storage once this returns. False, and nothing written, where the store holds the pack with this checksum. One with
  --- another index, or cut short, or with no more than its index, is written again: its objects are out of reach.
  function store_pack(self, checksum: string, objects: {PackIndex.Object},
                      fill: function(Fs.Staged): (true) | (nil, Failure)): (boolean) | (nil, Failure)
    local dir = self.object_dirs[1]! .. "/pack"
    local made, mtrouble = shared_dirs(self.config, dir)
    if not made then return nil, mtrouble end
    -- Listed again at the next look: the pack may be another program's, kept since the last.
    self.packs = nil
    self.pack_trouble = nil
    local name = dir .. "/pack-" .. Codec.hex(checksum)
    local index = PackIndex.write(objects, checksum)
    if (Fs.read(name .. ".idx")) == index and ends_with(name .. ".pack", checksum) then
      return false
    end
    local packed, ptrouble = store_file(self.config, name .. ".pack", function(target: string): (true) | (nil, Failure)
      local file, ftrouble = Fs.create(target, 0x124)
      if file == nil then return nil, ftrouble end
      local ok, trouble = fill(file)
      if ok ~= nil then ok, trouble = file:sync() end
      if ok == nil then
        local _, _ = file:abort()
        return nil, trouble!
      end
      return file:close()
    end)
    if not packed then return nil, ptrouble end
    local indexed, itrouble = store_file(self.config, name .. ".idx", function(target: string): (true) | (nil, Failure)
      return Fs.save(target, index, 0x124)
    end)
    -- The pack stays without an index, unread until one is written: another process may be about to index the same one.
    if not indexed then return nil, itrouble end
    return true
  end

  --- The full names of the refs beneath `prefix` (`refs/remotes/origin/`),
  --- loose or packed, sorted.
  function refs_under(self, prefix: string): ({string}) | (nil, Failure)
    local names: mut {string:boolean} = {}
    local top = self.commondir .. "/" .. prefix
    local loose, ltrouble = Fs.walk(top)
    if loose == nil then
      if ltrouble.errno ~= sys.ENOENT and ltrouble.errno ~= sys.ENOTDIR then
        return nil, ltrouble
      end
      loose = {}
    end
    for _, path in ipairs(loose) do
      if path:sub(-5) ~= ".lock" and valid_ref(prefix .. path) then names[prefix .. path] = true end
    end
    local packed, ptrouble = Fs.read(self.commondir .. "/packed-refs")
    if packed == nil and ptrouble.errno ~= sys.ENOENT then return nil, ptrouble end
    for line in (packed or ""):gmatch("[^\n]+") do
      local oid, name = line:match("^(%x+) (.+)$")
      if oid ~= nil and name ~= nil and name:sub(1, #prefix) == prefix and valid_ref(name) then
        names[name] = true
      end
    end
    local out: mut {string} = {}
    for name in pairs(names) do
      out[#out + 1] = name
    end
    table.sort(out)
    return out
  end

  --- Removes `ref`, which must be at `old`, loose and packed, with its
  --- reflog, under its lock and packed-refs' lock, as `git update-ref -d`
  --- does.
  function delete_ref(self, ref: string, old: string): (true) | (nil, Failure)
    local lock, ltrouble = self:lock_ref(ref, old, old)
    if lock == nil then return nil, ltrouble end
    local packed_path = self.commondir .. "/packed-refs"
    local plock, pltrouble = take_lock(self.config, packed_path, "")
    if plock == nil then
      drop_lock(lock)
      return nil, pltrouble
    end
    local packed, ptrouble = Fs.read(packed_path)
    if packed == nil and ptrouble.errno ~= sys.ENOENT then
      drop_lock(plock)
      drop_lock(lock)
      return nil, ptrouble
    end
    local rewrite = false
    if packed ~= nil then
      local kept: mut {string} = {}
      local dropped = false
      local skip_peel = false
      for line in packed:gmatch("[^\n]*\n?") do
        if line ~= "" then
          local _, name = line:match("^(%x+) ([^\n]+)")
          if name == ref then
            dropped, skip_peel = true, true
          elseif skip_peel and line:sub(1, 1) == "^" then
            skip_peel = false
          else
            skip_peel = false
            kept[#kept + 1] = line
          end
        end
      end
      if dropped then
        local wrote, wtrouble = write_locked(self.config, plock, table.concat(kept))
        if not wrote then
          drop_lock(plock)
          drop_lock(lock)
          return nil, wtrouble
        end
        rewrite = true
      end
    end
    if rewrite then
      local ok, ctrouble = commit_lock(plock)
      if not ok then
        drop_lock(lock)
        return nil, ctrouble
      end
    else
      drop_lock(plock)
    end
    local removed, rtrouble = Fs.remove(self:ref_path(ref))
    if removed then removed, rtrouble = Fs.sync_dir(Fs.dirname(self:ref_path(ref))) end
    if not removed and rtrouble.errno ~= sys.ENOENT then
      drop_lock(lock)
      return nil, rtrouble
    end
    local _, _ = Fs.remove(self.commondir .. "/logs/" .. ref)
    drop_lock(lock)
    -- Directories the ref and its log leave empty go too, up to refs/
    -- and logs/refs/, so a ref of that name can be made later.
    for _, top in ipairs({ self.commondir .. "/", self.commondir .. "/logs/" }) do
      local dir = Fs.dirname(ref)
      while dir:find("/", 1, true) ~= nil do
        local gone, _ = sys.rmdir(top .. dir)
        if not gone then break end
        dir = Fs.dirname(dir)
      end
    end
    return true
  end

  --- Adds the cuts `added` to the store's `shallow` file and takes out
  --- `removed`, as git keeps the commits a shallow history is cut at:
  --- read under its lock, which then holds what the file is to be, "" for
  --- no file. [`commit_shallow`] puts it in place; [`drop_lock`] leaves the
  --- file as it was. Refused where a cut of `kept` is no longer there.
  function stage_shallow(self, added: {string}, removed: {string}, kept: {string}): (string) | (nil, Failure)
    local path = self.commondir .. "/shallow"
    local lock, ltrouble = take_lock(self.config, path, "")
    if lock == nil then return nil, ltrouble end
    local text, rtrouble = Fs.read(path)
    if text == nil and rtrouble.errno ~= sys.ENOENT then
      drop_lock(lock)
      return nil, rtrouble
    end
    local set: mut {string:boolean} = {}
    for oid in (text or ""):gmatch("%x+") do
      set[oid] = true
    end
    local gone = lost_cut(set, kept)
    if gone ~= nil then
      drop_lock(lock)
      return nil, gone
    end
    for _, oid in ipairs(added) do
      set[oid] = true
    end
    for _, oid in ipairs(removed) do
      set[oid] = nil
    end
    local cuts: mut {string} = {}
    for oid in pairs(set) do
      cuts[#cuts + 1] = oid
    end
    table.sort(cuts)
    if #cuts == 0 then return lock end
    local wrote, wtrouble = write_locked(self.config, lock, table.concat(cuts, "\n") .. "\n")
    if not wrote then
      drop_lock(lock)
      return nil, wtrouble
    end
    return lock
  end

  --- Makes what [`stage_shallow`] left in `lock` the store's `shallow`
  --- file, and drops the lock.
  function commit_shallow(self, lock: string): (true) | (nil, Failure)
    self.shallow_cache = nil
    local st, _, errno = sys.lstat(lock)
    if st == nil then
      drop_lock(lock)
      return nil, Failure.system(errno, lock)
    end
    if st.size > 0 then return commit_lock(lock) end
    local gone, gtrouble = Fs.remove(self.commondir .. "/shallow")
    drop_lock(lock)
    if not gone and gtrouble.errno ~= sys.ENOENT then return nil, gtrouble end
    return true
  end

  --- Every object a ref of the store is at, HEAD among them.
  function ref_oids(self): ({string:boolean}) | (nil, Failure)
    local out: mut {string:boolean} = {}
    local at, _ = self:head()
    if at ~= nil and at ~= false then out[at] = true end
    local names, ntrouble = self:refs_under("refs/")
    if names == nil then return nil, ntrouble end
    local packed, ptrouble = Fs.read(self.commondir .. "/packed-refs")
    if packed == nil and ptrouble.errno ~= sys.ENOENT then return nil, ptrouble end
    local packed_at: mut {string:string} = {}
    for line in (packed or ""):gmatch("[^\n]+") do
      local oid, name = line:match("^(%x+) (.+)$")
      if oid ~= nil and name ~= nil then packed_at[name] = oid end
    end
    for _, name in ipairs(names) do
      -- A loose ref stands before a packed one. A symbolic one names a ref
      -- that is listed too.
      local text, trouble = Fs.read(self.commondir .. "/" .. name)
      if text == nil and trouble.errno ~= sys.ENOENT and trouble.errno ~= sys.ENOTDIR and trouble.errno ~= sys.EISDIR then
        return nil, trouble
      end
      local oid = if text ~= nil then (text:gsub("%s+$", "")) else packed_at[name] end
      if oid ~= nil and is_oid(oid) then out[oid] = true end
    end
    return out
  end

  --- True where the store holds everything `roots` and `trees` reach, as
  --- git's check_connected finds before a ref moves; else the first thing
  --- it lacks. What a ref reaches is taken for whole, though a part of it
  --- be missing, so the walk ends where it meets that; history ends at the
  --- commits `cuts`. `roots` are of any kind, `trees` are trees.
  ---
  --- The trees of the commits where new history meets a ref's are read
  --- first, but not beneath one of `trees`: a pack leaves out the trees it
  --- shares with those, so what is read is about what changed.
  function reaches_whole(self, roots: {string}, trees: {string}, cuts: {string:boolean}): (true) | (nil, Failure)
    if #roots == 0 and #trees == 0 then return true end
    local refs, rtrouble = self:ref_oids()
    if refs == nil then return nil, rtrouble end
    -- Trees not known to be whole, and how many.
    local open: mut {string:boolean} = {}
    local left = 0
    local function unproven(tree: string)
      if open[tree] == nil then
        open[tree] = true
        left = left + 1
      end
    end
    for _, tree in ipairs(trees) do
      unproven(tree)
    end
    -- Commits no ref is at, and those a ref reaches.
    local commits: mut {string} = {}
    local edge: mut {string} = {}
    local pending: mut {string} = table.move(roots, 1, #roots, 1, {})
    local seen: mut {string:boolean} = {}
    while #pending > 0 do
      local oid = table.remove(pending)!
      if seen[oid] == nil then
        seen[oid] = true
        if refs[oid] == true then
          edge[#edge + 1] = oid
        else
          local object, trouble = self:read(oid)
          if object == nil then return nil, trouble end
          if object.kind == "commit" then
            commits[#commits + 1] = oid
          elseif object.kind == "tree" then
            unproven(oid)
          elseif object.kind == "tag" then
            local target = object.data:match("^object (%x+)\n")
            if target == nil then return refuse("tag " .. oid .. " is malformed") end
            pending[#pending + 1] = target
          end
        end
      end
    end
    if #commits > 0 then
      local haves, htrouble = self:ref_commits()
      if haves == nil then return nil, htrouble end
      local fresh, ftrouble = self:new_commits(commits, haves, cuts)
      if fresh == nil then return nil, ftrouble end
      local is_fresh: mut {string:boolean} = {}
      for _, c in ipairs(fresh) do
        is_fresh[c.oid] = true
      end
      for _, oid in ipairs(commits) do
        if is_fresh[oid] == nil then edge[#edge + 1] = oid end
      end
      for _, c in ipairs(fresh) do
        unproven(c.tree)
        if cuts[c.oid] == nil then
          for _, parent in ipairs(c.parents) do
            if is_fresh[parent] == nil then edge[#edge + 1] = parent end
          end
        end
      end
    end
    local known: mut {string:boolean} = {}
    for _, oid in ipairs(edge) do
      if left == 0 then return true end
      local peeled, _ = self:peel(oid)
      local c = if peeled ~= nil then (self:commit_info(peeled)) else nil end
      local stack: mut {string} = if c ~= nil then { c.tree } else {} end
      while left > 0 and #stack > 0 do
        local tree = table.remove(stack)!
        if known[tree] == nil then
          known[tree] = true
          if open[tree] == true then
            open[tree] = nil
            left = left - 1
          else
            local entries, _ = self:tree(tree)
            for _, e in ipairs(entries or {}) do
              if is_tree_mode(e.mode) then
                stack[#stack + 1] = e.oid
              elseif e.mode ~= "160000" then
                known[e.oid] = true
              end
            end
          end
        end
      end
    end
    local stack: mut {string} = {}
    for tree in pairs(open) do
      stack[#stack + 1] = tree
    end
    while #stack > 0 do
      local tree = table.remove(stack)!
      if known[tree] == nil then
        known[tree] = true
        local entries, trouble = self:tree(tree)
        if entries == nil then return nil, trouble end
        for _, e in ipairs(entries) do
          if is_tree_mode(e.mode) then
            stack[#stack + 1] = e.oid
          elseif e.mode ~= "160000" and known[e.oid] == nil then
            if not self:has(e.oid) then
              return refuse("object " .. e.oid .. " is not in the store")
            end
            known[e.oid] = true
          end
        end
      end
    end
    return true
  end

  --- Has the remote send what the store lacks of what `asking` found, and
  --- keeps it, once the store would hold all that each tip reaches.
  --- A commit the store holds is first taken to have its whole history
  --- here. Where one has not, nothing is kept and the remote is asked once
  --- more, `again`, with only what a ref reaches taken for whole.
  function bring(self, asking: Asking, opts: Git.FetchOptions, again?: boolean): (Brought) | (nil, Failure)
    local url, r, ad, found, order = asking.remote.url, asking.remote, asking.ad, asking.found, asking.order
    local depth, remote = opts.depth, opts.remote
    local _ = self:forget_moved_packs()
    local reached: {string:boolean}? = nil
    if again == true then
      local refs, rtrouble = self:ref_oids()
      if refs == nil then return nil, rtrouble end
      reached = refs
    end
    local wants: mut {string} = {}
    local wanted: mut {string:boolean} = {}
    for _, name in ipairs(order) do
      local oid = found[name]!
      -- Deepening asks again for what the store has: its cut moves.
      local taken = self:holds(oid) and (reached == nil or reached[oid] == true)
      if wanted[oid] == nil and (depth ~= nil or not taken) then
        wanted[oid] = true
        wants[#wants + 1] = oid
      end
    end
    if #wants == 0 then
      self.shallow_cache = nil
      local whole, wtrouble = self:reaches_whole(wanted_tips(order, found), {}, self:shallow_set())
      if whole then return { objects = 0 } end
      if again ~= true then return self:bring(asking, opts, true) end
      return nil, wtrouble
    end
    -- What the store has that the remote may share: HEAD, the tracking
    -- and local branches of each ref asked for, and each ref the remote
    -- has that the store holds too.
    local haves: mut {string} = {}
    local had: mut {string:boolean} = {}
    local function have(oid: string?)
      if oid == nil then return end
      if had[oid] == true or not self:holds(oid) then return end
      local peeled, _ = self:peel(oid)
      if peeled == nil then return end
      if had[peeled] == true then return end
      had[oid] = true
      had[peeled] = true
      haves[#haves + 1] = peeled
    end
    local mine, _ = self:head()
    if mine ~= nil and mine ~= false then have(mine) end
    for _, ref in ipairs(order) do
      local branch = (if ref == "HEAD" then asking.head or "" else ref end):match("^refs/heads/(.+)$")
      if branch ~= nil then
        for _, local_ref in ipairs({ "refs/heads/" .. branch, "refs/remotes/" .. (remote or "origin") .. "/" .. branch }) do
          local oid, _ = self:resolve_ref(local_ref)
          if oid is string then have(oid) end
        end
      end
    end
    for _, name in ipairs(asking.names) do
      if #haves >= 256 then break end
      local oid = ad.refs[name]!
      if reached == nil or reached[oid] == true then have(oid) end
    end
    local caps = "ofs-delta agent=git/cosmic"
    -- Read again, as another process may have cut or deepened the history.
    self.shallow_cache = nil
    local shallow = self:shallow_set()
    local cuts: mut {string} = {}
    for oid in pairs(shallow) do
      cuts[#cuts + 1] = oid
    end
    table.sort(cuts)
    if #cuts > 0 or depth ~= nil then
      if ad.caps["shallow"] == nil then
        return refuse(url .. " cannot fetch " .. (if depth ~= nil then "a cut history" else "into a shallow repository" end))
      end
      caps = caps .. " shallow"
    end
    if asking.tags == "follow" and ad.caps["include-tag"] ~= nil then
      caps = caps .. " include-tag"
    end
    local request: mut {string} = { pkt("want " .. wants[1]! .. " " .. caps .. "\n") }
    for i = 2, #wants do
      request[#request + 1] = pkt("want " .. wants[i]! .. "\n")
    end
    for _, oid in ipairs(cuts) do
      request[#request + 1] = pkt("shallow " .. oid .. "\n")
    end
    if depth ~= nil then request[#request + 1] = pkt("deepen " .. tostring(depth) .. "\n") end
    request[#request + 1] = "0000"
    for _, oid in ipairs(haves) do
      request[#request + 1] = pkt("have " .. oid .. "\n")
    end
    do
      local v = pkt("done\n")
      request[#request + 1] = v
    end
    local packs = self.object_dirs[1]! .. "/pack"
    local made, mtrouble = shared_dirs(self.config, packs)
    if not made then return nil, mtrouble end
    local asked = table.concat(request)
    local function answer(): (RemoteReply) | (nil, Failure)
      local carrier = r.carrier
      if carrier == nil then
        return remote_exchange(r, "/git-upload-pack", MAX_FETCH, asked,
          "application/x-git-upload-pack-request", "application/x-git-upload-pack-result", packs)
      end
      local carried, ctrouble = carrier:bring({ wants = wants, depth = depth, cuts = shallow,
        has_history = function(oid: string): boolean
          return self:holds(oid) and (reached == nil or reached[oid] == true)
        end,
        has = function(oid: string): boolean return again ~= true and self:holds(oid) end })
      if carried == nil then return nil, ctrouble end
      local body, btrouble = carried_reply(carried)
      if body == nil then return nil, btrouble end
      return { status = 200, body = body, headers = {}, size = #body }
    end
    local sent, strouble = answer()
    if sent == nil then return nil, strouble end
    local reply_file = sent.file
    local _ <close> = Defer.new(function()
      local fd = reply_file
      reply_file = nil
      if fd ~= nil then local _, _ = sys.close(fd) end
    end)
    if sent.status ~= 200 then
      return refuse(url .. " answered the fetch with status " .. tostring(sent.status))
    end
    -- pkt-lines (shallow and unshallow lines, a flush, NAK, ACK), then
    -- the pack.
    local cut_now: mut {string:boolean} = {}
    for oid in pairs(shallow) do
      cut_now[oid] = true
    end
    local unshallowed: mut {string} = {}
    -- Read from the staged file a window at a time: the pack is kept
    -- from it with no copy of it held.
    local body = Fs.positional_string(sent.body)
    local staged_fd = sent.file
    if staged_fd ~= nil then body = Fs.positional(staged_fd, sent.size, "a fetch's reply") end
    local at = 1
    while body.sub(at, at + 3) ~= "PACK" do
      local failed = body.failed()
      if failed ~= nil then return nil, failed end
      local digits = body.sub(at, at + 3)
      local n = if digits:find("^%x%x%x%x$") ~= nil then math.tointeger(tonumber(digits, 16)) else nil end
      if n == nil or (n ~= 0 and n <= 4) or at + math.max(n, 4) - 1 > body.size then
        return refuse(url .. " sent no pack")
      end
      if n == 0 then
        at = at + 4
      else
        local line = body.sub(at + 4, at + n - 1)
        if line:find("^ERR ") ~= nil then
          return refuse(url .. " refused the fetch: " .. (line:sub(5):gsub("\n$", "")))
        end
        local word, oid = line:match("^(%a+) (%x+)\n?$")
        if word == "shallow" or word == "unshallow" then
          -- A server cuts a history only where it was asked to.
          if depth == nil or oid == nil or not is_oid(oid) then
            return refuse(url .. " sent a " .. word .. " line the fetch did not ask for")
          end
          if word == "shallow" then
            cut_now[oid] = true
          else
            cut_now[oid] = nil
            unshallowed[#unshallowed + 1] = oid
          end
        end
        at = at + n
      end
    end
    -- Another process may have kept a pack since the packs were listed.
    self.packs = nil
    self.pack_trouble = nil
    -- A shallow remote's own cuts stay cuts here, for the commits this
    -- fetch brings and for those whose history the store holds in part
    -- alone: a commit the store holds with its whole history keeps it,
    -- which another process may have cut there since.
    self.shallow_cache = nil
    local cut_since = self:shallow_set()
    local held_there: mut {string} = {}
    for _, oid in ipairs(ad.shallow) do
      local c = if cut_since[oid] == nil and self:holds(oid) then (self:commit_info(oid)) else nil end
      local parented = c ~= nil
      if c ~= nil then
        for _, parent in ipairs(c.parents) do
          if not self:holds(parent) then parented = false end
        end
      end
      if parented then held_there[#held_there + 1] = oid else cut_now[oid] = true end
    end
    local short, shtrouble = self:ends_short(held_there, cut_since)
    if short == nil then return nil, shtrouble end
    for _, oid in ipairs(held_there) do
      if short[oid] == true then cut_now[oid] = true end
    end
    -- The pack is checked against the cut it makes, as a cut commit's
    -- parents may be missing, and every refusal comes before the pack is
    -- in the store. Where the cuts change, `shallow` is locked while the
    -- pack and its index get their names, so `git gc` drops no cut whose
    -- commit is about to land. A fetch that brings an old cut again and
    -- changes none takes no lock, as in git, and only sees it is there.
    -- A process killed between the index's rename and shallow's, or a
    -- refusal of the second, leaves a commit that is uncut and lacks its
    -- parents, as in git: [`reaches_whole`] keeps a ref from moving to it.
    if body.size - at + 1 < 32 then return refuse(url .. " sent no pack") end
    local staged_cuts: string? = nil
    local _ <close> = Defer.new(function()
      self.shallow_cache = nil
      local lock = staged_cuts
      if lock ~= nil then drop_lock(lock) end
    end)
    local added: mut {string} = {}
    local removed: mut {string} = {}
    -- Old cuts the pack brings again: each is to be there still.
    local kept: mut {string} = {}
    local arrived: (function(string): Git.Kind?)? = nil
    local partial = false
    local function settle(arriving: function(string): Git.Kind?, roots: {string}, trees: {string}): (true) | (nil, Failure)
      arrived = arriving
      local function held(oid: string): boolean
        return arriving(oid) ~= nil or self:holds(oid)
      end
      for _, oid in ipairs(wants) do
        if not held(oid) then return refuse(url .. " sent a pack without " .. oid) end
      end
      -- A commit no longer cut has its parents now. One the pack holds
      -- has them already: a pack that names an object neither it nor the
      -- store holds is refused before this.
      for _, oid in ipairs(unshallowed) do
        local whole = arriving(oid) == "commit" and cut_now[oid] == nil
        if arriving(oid) == nil then
          local c, _ = self:commit_info(oid)
          whole = c ~= nil
          if c ~= nil then
            for _, parent in ipairs(c.parents) do
              if not held(parent) then whole = false end
            end
          end
        end
        if not whole then
          partial = true
          return refuse(url .. " uncut " .. oid .. " but sent no parents of it")
        end
      end
      -- Cuts the store will not hold are no cuts of its history; one
      -- that is no commit is refused.
      for oid in pairs(cut_now) do
        if shallow[oid] ~= nil then
          if arriving(oid) ~= nil then kept[#kept + 1] = oid end
        elseif held(oid) then
          local kind = arriving(oid)
          if kind == nil then
            local c, _ = self:read_kind(oid, "commit")
            if c ~= nil then kind = "commit" end
          end
          if kind ~= "commit" then
            return refuse(url .. " cut the history at " .. oid .. ", which is no commit")
          end
          added[#added + 1] = oid
        end
      end
      for oid in pairs(shallow) do
        if cut_now[oid] == nil then removed[#removed + 1] = oid end
      end
      -- What the pack holds names only what it or the store holds, so
      -- what is left to look at is in the store: the tips it had, what
      -- the pack names there, and the parents of a commit uncut there.
      -- The walk stops at the old cuts too, as refs reach past one only
      -- through a commit this fetch uncuts.
      local starts: mut {string} = table.move(roots, 1, #roots, 1, {})
      for _, oid in ipairs(wanted_tips(order, found)) do
        if arriving(oid) == nil then starts[#starts + 1] = oid end
      end
      for _, oid in ipairs(unshallowed) do
        if arriving(oid) == nil then
          local c, ctrouble = self:commit_info(oid)
          if c == nil then return nil, ctrouble end
          for _, parent in ipairs(c.parents) do
            if arriving(parent) == nil then starts[#starts + 1] = parent end
          end
        end
      end
      local cuts_seen: mut {string:boolean} = {}
      for _, set in ipairs({ shallow, cut_since, cut_now }) do
        for oid in pairs(set) do
          cuts_seen[oid] = true
        end
      end
      local whole, wtrouble = self:reaches_whole(starts, trees, cuts_seen)
      if not whole then
        partial = true
        return nil, wtrouble
      end
      return true
    end
    local function land(): (true) | (nil, Failure)
      if #added == 0 and #removed == 0 then
        self.shallow_cache = nil
        local gone = lost_cut(self:shallow_set(), kept)
        if gone ~= nil then return nil, gone end
        return true
      end
      local lock, ltrouble = self:stage_shallow(added, removed, kept)
      if lock == nil then return nil, ltrouble end
      staged_cuts = lock
      return true
    end
    self.shallow_cache = cut_now
    local indexed, itrouble = self:keep_pack_bytes(body, at, opts.limits, { settle = settle, land = land, lacks = function()
      partial = true
    end })
    if indexed == nil then
      if partial and again ~= true then return self:bring(asking, opts, true) end
      return nil, itrouble
    end
    local lock = staged_cuts
    staged_cuts = nil
    if lock ~= nil then
      local cut, ctrouble = self:commit_shallow(lock)
      if not cut then return nil, ctrouble end
    end
    return { objects = indexed, arrived = arrived }
  end

  function fetch(self, url: string, refs: {string}, opts: Git.FetchOptions): (Git.Fetched) | (nil, Failure)
    local r, why_not = remote_of(url, opts, "fetch from that URL")
    if r == nil then return nil, why_not end
    local remote = opts.remote
    if remote ~= nil and not valid_ref("refs/remotes/" .. remote .. "/x") then
      return refuse("not a remote name: " .. remote)
    end
    local depth = opts.depth
    if depth ~= nil and (depth < 1 or depth > 0x7fffffff) then
      return refuse("a fetch's depth is from 1 to 2147483647, not " .. tostring(depth))
    end
    local tags: Git.FetchTags = opts.tags or (if remote ~= nil then "follow" else "none" end)
    if opts.prune == true and remote == nil then
      return refuse("opts.prune removes a remote's tracking refs, so it needs opts.remote")
    end
    local asked: {string} = if #refs == 0 then { "HEAD" } else refs end
    for _, ref in ipairs(asked) do
      if ref ~= "HEAD" and ref ~= "refs/heads/*" and not is_oid(ref) and
          (ref:find("^refs/") == nil or not valid_ref(ref)) then
        return refuse("not a full ref name, refs/heads/* or a commit's full hash: " .. ref)
      end
    end
    local ad, atrouble = remote_advertisement(r, "git-upload-pack")
    if ad == nil then return nil, atrouble end
    -- The remote names its HEAD's branch; one that is no branch name is
    -- taken for none, since it becomes a path under refs/.
    local named_head = ad.symrefs["HEAD"]
    local head: string? = nil
    if named_head ~= nil and named_head:find("^refs/heads/.") ~= nil and valid_ref(named_head) then
      head = named_head
    end
    -- Each ref the remote has, by name, sorted; peeled tags (`^{}`) aside.
    local names: mut {string} = {}
    local advertised_oids: mut {string:boolean} = {}
    for name, oid in pairs(ad.refs) do
      if name == "HEAD" or valid_ref(name) then
        advertised_oids[oid] = true
        names[#names + 1] = name
      end
    end
    table.sort(names)
    local found: mut {string:string} = {}
    local order: mut {string} = {}
    local function take(name: string, oid: string)
      if found[name] == nil then
        found[name] = oid
        order[#order + 1] = name
      end
    end
    local by_hash = ad.caps["allow-reachable-sha1-in-want"] == true or ad.caps["allow-any-sha1-in-want"] == true or
      ad.caps["allow-tip-sha1-in-want"] == true
    local branches_asked = false
    for _, ref in ipairs(asked) do
      if ref == "refs/heads/*" then
        branches_asked = true
        for _, name in ipairs(names) do
          -- One named HEAD would be kept where the remote's HEAD is.
          if name:find("^refs/heads/.") ~= nil and name ~= "refs/heads/HEAD" then
            take(name, ad.refs[name]!)
          end
        end
      elseif is_oid(ref) then
        if advertised_oids[ref] == nil and not by_hash then
          return refuse(url .. " serves no commit by its hash alone, and advertises no ref at " .. ref)
        end
        take(ref, ref)
      else
        local oid = ad.refs[ref]
        if oid == nil then return refuse(ref .. " is not on " .. url) end
        take(ref, oid)
      end
    end
    if tags == "all" then
      for _, name in ipairs(names) do
        if name:find("^refs/tags/.") ~= nil then take(name, ad.refs[name]!) end
      end
    end
    local asking: Asking = { remote = r, ad = ad, found = found, order = order, names = names, head = head, tags = tags }
    local brought, btrouble = self:bring(asking, opts)
    if brought == nil then return nil, btrouble end
    local arrived = brought.arrived
    local who, _ = self:identity("committer")
    if who == nil then
      who = { name = "cosmic", email = "cosmic@localhost", time = Clock.now_ns() // NS, tz = "+0000" }
    end
    local pruned: mut {string} = {}
    if remote ~= nil then
      -- A branch is at a commit; one the remote puts elsewhere moves no ref.
      for _, ref in ipairs(order) do
        if (if ref == "HEAD" then head or "" else ref end):find("^refs/heads/") ~= nil then
          local c, ctrouble = self:read_kind(found[ref]!, "commit")
          if c == nil then
            return nil, Failure.within(ctrouble, "git: " .. url .. " names " .. ref .. " at no commit")
          end
        end
      end
      -- Gone branches first, as git prunes: a branch renamed to a name
      -- that held a directory (feature/x to feature) needs it gone.
      if opts.prune == true and branches_asked then
        local prefix = "refs/remotes/" .. remote .. "/"
        local tracked, ttrouble = self:refs_under(prefix)
        if tracked == nil then return nil, ttrouble end
        for _, tracking in ipairs(tracked) do
          local branch = tracking:sub(#prefix + 1)
          if branch ~= "HEAD" and ad.refs["refs/heads/" .. branch] == nil then
            local current, ctrouble = self:ref_value(tracking)
            if current == nil then return nil, ctrouble end
            if current is string and is_oid(current) then
              local gone, gtrouble = self:delete_ref(tracking, current)
              if not gone then return nil, gtrouble end
              pruned[#pruned + 1] = tracking
            end
          end
        end
      end
      for _, ref in ipairs(order) do
        local branch = (if ref == "HEAD" then head or "" else ref end):match("^refs/heads/(.+)$")
        if branch ~= nil then
          local tracking = "refs/remotes/" .. remote .. "/" .. branch
          local current, ctrouble = self:ref_value(tracking)
          if current == nil then return nil, ctrouble end
          local old: string? = if current is string and is_oid(current) then current else nil end
          if old ~= found[ref] then
            local moved, mtrouble = self:update_ref(tracking, old, found[ref]!,
              "fetch: " .. (if old == nil then "storing head" else "forced-update" end), who!, false)
            if not moved then return nil, mtrouble end
          end
        end
      end
    end
    -- Tags: those asked for, or each the remote has on an object the
    -- store now holds. A tag is never moved.
    local set_tags: mut {string:string} = {}
    local held: mut {string} = {}
    local new_tags: mut {string} = {}
    -- Tags' objects known to be whole, and those the store had.
    local proven: mut {string:boolean} = {}
    local followed: mut {string} = {}
    if tags ~= "none" then
      for _, name in ipairs(names) do
        local oid = ad.refs[name]!
        if name:find("^refs/tags/.") ~= nil and (found[name] ~= nil or (tags == "follow" and self:holds(oid))) then
          local current, ctrouble = self:ref_value(name)
          if current == nil then return nil, ctrouble end
          if current == false then
            if self:holds(oid) then
              new_tags[#new_tags + 1] = name
              -- What was asked for was found whole before a ref moved.
              if found[name] ~= nil or (arrived ~= nil and arrived(oid) ~= nil) then
                proven[oid] = true
              else
                followed[#followed + 1] = oid
              end
            end
          elseif current ~= oid then
            held[#held + 1] = name
          end
        end
      end
    end
    -- One walk for them all, as the remote says how many there are.
    local follow = self:reaches_whole(followed, {}, self:shallow_set()) == true
    for _, name in ipairs(new_tags) do
      local oid = ad.refs[name]!
      if follow or proven[oid] == true then
        local moved, mtrouble = self:update_ref(name, nil, oid, "fetch: storing head", who!, false)
        if not moved then return nil, mtrouble end
        set_tags[name] = oid
      end
    end
    return { refs = found, head = head, objects = brought.objects, tags = set_tags, held = held, pruned = pruned }
  end

  function fast_forward(self, rev: string, given?: Git.Person): (string) | (nil, Failure)
    local target, ttrouble = self:rev(rev)
    if target == nil then return nil, ttrouble end
    local peeled, ptrouble = self:peel(target)
    if peeled == nil then return nil, ptrouble end
    target = peeled
    local commit, ctrouble = self:commit_info(target)
    if commit == nil then return nil, ctrouble end
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    if head == target then return target end
    if head ~= false then
      local common, mtrouble = self:merge_base(head, target)
      if common == nil then return nil, mtrouble end
      if common ~= head then return refuse(rev .. " is not ahead of HEAD: not a fast-forward") end
    end
    local old: {string:Git.TreeEntry} = {}
    if head ~= false then
      local files, ftrouble = self:files(head)
      if files == nil then return nil, ftrouble end
      old = files
    end
    local new, ntrouble = self:files(target)
    if new == nil then return nil, ntrouble end
    local moved, mtrouble = self:move_head(old, new, "fast_forward", if ref ~= false then ref else "HEAD" end,
      if head ~= false then head else nil end, target, "merge " .. rev .. ": Fast-forward", self:actor(given))
    if not moved then return nil, mtrouble end
    return target
  end

  --- What would stay beneath the worktree's directory `dir` once the
  --- tracked files `going` names go (`going_dirs`: their directories):
  --- the first file, link or directory of none of them, or false when
  --- nothing would. Keys are folded where `fold`. Read by path, for a
  --- check before any change.
  function left_in(self, dir: string, going: {string:boolean}, going_dirs: {string:boolean},
                   fold: boolean): (string | false) | (nil, Failure)
    local full = self.worktree .. "/" .. dir
    local kinds, _, errno = sys.readdir(full)
    if kinds == nil then
      -- mutation: race: each caller read `dir` as a directory just before; only one removed since is gone here
      if errno == sys.ENOENT then return false end
      return nil, Failure.system(errno, full)
    end
    local names: mut {string} = {}
    for name in pairs(kinds) do
      names[#names + 1] = name
    end
    table.sort(names)
    for _, name in ipairs(names) do
      local path = dir .. "/" .. name
      local key = if fold then path:lower() else path end
      if kinds[name] == "dir" then
        -- A directory no tracked file is in, empty or not, stays.
        if going_dirs[key] ~= true then return path end
        local left, trouble = self:left_in(path, going, going_dirs, fold)
        if left == nil then return nil, trouble end
        if left ~= false then return left end
      elseif going[key] ~= true then
        return path
      end
    end
    return false
  end

  --- Makes the index and the worktree the files of `new`, which stand
  --- for the tree of a commit HEAD is about to move to, from `old`, the
  --- files of HEAD's tree. Refused, with nothing written, when a tracked
  --- file has changes, when an untracked file or a link is in the way,
  --- when an untracked or ignored file would stay in a directory that
  --- becomes a file, when a submodule changes, when a blob is missing, or
  --- when a path would be one `add` refuses under the new tree's
  --- attributes (`verb` names the caller in that message). Each part of a
  --- path is reached from the one above ([`internal.cosmic.held_tree`]),
  --- never through a link. The caller holds the index's lock,
  --- `index_lock`, which gets the new index: true when it was written,
  --- false when the index does not change; the caller commits or drops the
  --- lock either way. Each write is staged beside its path first, so a
  --- failure while staging (a full disk) changes nothing; a file that
  --- becomes a directory has the directory staged whole under a name of its
  --- own beside it. A failure after that, while files are removed or
  --- renamed into place, can leave the worktree partly written; the staged
  --- names it holds are taken out where they can be.
  function checkout_tree(self, old: {string:Git.TreeEntry}, new: {string:Git.TreeEntry}, verb: string,
                         index_lock: string, fresh?: boolean): (boolean) | (nil, Failure)
    -- A worktree just made holds nothing to keep: its HEAD names the
    -- commit it is about to hold, which status would read as deleted.
    local st: Git.Status = { staged = {}, unstaged = {}, unmerged = {}, untracked = {}, filtered = {} }
    if fresh ~= true then
      local seen, strouble = self:status()
      if seen == nil then return nil, strouble end
      st = seen
    end
    if #st.staged > 0 or #st.unstaged > 0 or #st.unmerged > 0 or #st.filtered > 0 then
      return refuse("the worktree has changes to tracked files; commit them or set them aside first")
    end
    local writes: mut {string} = {}
    local removes: mut {string} = {}
    for path, e in pairs(new) do
      local trouble = path_trouble(path)
      if trouble ~= nil then return refuse(path .. ": " .. trouble) end
      local was = old[path]
      if was == nil or was.oid ~= e.oid or was.mode ~= e.mode then
        if e.mode == "160000" or (was ~= nil and was.mode == "160000") then
          return refuse(path .. " is a submodule, which " .. verb .. " does not move")
        end
        -- No call that names it would reach it once it is written.
        if #self.worktree + 1 + #path > 4095 then
          return refuse("a path would be longer than 4095 bytes in the worktree: " .. path:sub(1, 64) .. "...")
        end
        writes[#writes + 1] = path
      end
    end
    for path, e in pairs(old) do
      if new[path] == nil then
        -- HEAD's tree may come from a remote too: what it names is
        -- removed only where git would have written it.
        local trouble = path_trouble(path)
        if trouble ~= nil then return refuse(path .. ": " .. trouble) end
        if e.mode == "160000" then
          return refuse(path .. " is a submodule, which " .. verb .. " does not move")
        end
        removes[#removes + 1] = path
      end
    end
    table.sort(writes)
    table.sort(removes)
    local fold = config_bool(self.config, "core.ignorecase", false)
    local links = config_bool(self.config, "core.symlinks", true)
    -- What goes, by path and by its case-folded path, and each directory
    -- of it: a directory all of whose files are tracked goes with them.
    local going: mut {string:boolean} = {}
    local going_folded: mut {string:boolean} = {}
    local tracked_dirs: mut {string:boolean} = {}
    -- What goes, keyed as the worktree's names compare, and the
    -- directories it is in.
    local going_keys: mut {string:boolean} = {}
    local going_dirs: mut {string:boolean} = {}
    for _, path in ipairs(removes) do
      going[path] = true
      going_folded[path:lower()] = true
      local key = if fold then path:lower() else path end
      going_keys[key] = true
      local dir = Fs.dirname(key)
      while dir ~= "." and dir ~= "" and dir ~= "/" do
        going_dirs[dir] = true
        dir = Fs.dirname(dir)
      end
    end
    -- Those of them that keep a tracked file.
    local staying_dirs: mut {string:boolean} = {}
    for path in pairs(old) do
      local stays = going[path] == nil
      local dir = Fs.dirname(path)
      while dir ~= "." and dir ~= "" and dir ~= "/" do
        tracked_dirs[dir] = true
        if stays then staying_dirs[dir] = true end
        dir = Fs.dirname(dir)
      end
    end
    local untracked_dirs: mut {string:boolean} = {}
    for _, listed in ipairs(st.untracked) do
      local path = (listed:gsub("/+$", ""))
      untracked_dirs[path] = true
      local dir = Fs.dirname(path)
      while dir ~= "." and dir ~= "" and dir ~= "/" do
        untracked_dirs[dir] = true
        dir = Fs.dirname(dir)
      end
    end
    -- What the system refuses to make is refused before any change: a
    -- name past 255 bytes, a link target that is empty, holds a NUL or
    -- passes 4095 bytes, and, on a case-folding worktree, two paths that
    -- differ in case alone.
    local folded: mut {string:string} = {}
    for path, e in pairs(new) do
      for part in path:gmatch("[^/]+") do
        if #part > 255 then return refuse(path .. " has a name longer than 255 bytes") end
      end
      if fold then
        local other = folded[path:lower()]
        if other ~= nil then
          return refuse(path .. " and " .. other .. " differ in case alone, which this worktree folds")
        end
        folded[path:lower()] = path
      end
      if e.mode == "120000" then
        local target, ttrouble = self:read_kind(e.oid, "blob")
        if target == nil then return nil, ttrouble end
        if target.data == "" or target.data:find("%z") ~= nil or #target.data > 4095 then
          return refuse(path .. " is a link whose target is empty, holds a NUL or is longer than 4095 bytes")
        end
      end
    end
    -- A file and a directory may not stand at one path: a link written
    -- at `a` would stop `a/b` partway through.
    for path in pairs(new) do
      local prefix = ""
      for part in path:gmatch("[^/]+") do
        if prefix ~= "" and new[prefix] ~= nil then
          return refuse(prefix .. " is both a file and a directory in the tree " .. verb .. " moves to")
        end
        prefix = if prefix == "" then part else prefix .. "/" .. part end
      end
    end
    -- Every refusal comes before the first change: each blob is read,
    -- and what `add` would refuse is refused here.
    local blobs: mut {string:string} = {}
    -- The attributes are the new tree's, as `add` reads them once its
    -- .gitattributes files are written: a filter one of them asks for
    -- is refused now, not by `add` after the worktree has moved.
    local attrs: AttrCache = { dirs = {} }
    local attr_dirs: mut {string} = {}
    local listed: mut {string:boolean} = {}
    for _, files in ipairs({ old, new }) do
      for path in pairs(files) do
        local dir, leaf = path:match("^(.-)([^/]*)$")
        if leaf == ".gitattributes" and dir ~= nil and listed[dir] == nil then
          listed[dir] = true
          attr_dirs[#attr_dirs + 1] = dir
        end
      end
    end
    for _, dir in ipairs(attr_dirs) do
      local own = parse_attributes(nil, dir)
      local e = new[dir .. ".gitattributes"]
      if e ~= nil and (e.mode == "100644" or e.mode == "100755") then
        local text, ttrouble = self:read_kind(e.oid, "blob")
        if text == nil then return nil, ttrouble end
        own = parse_attributes(text.data, dir)
      end
      attrs.dirs[dir] = own
    end
    for _, path in ipairs(writes) do
      local e = new[path]!
      local blob, btrouble = self:read_kind(e.oid, "blob")
      if blob == nil then return nil, btrouble end
      blobs[path] = blob.data
      if e.mode == "120000" then
        if is_gitmodules(path) then
          return refuse(path .. ": .gitmodules may not be a symbolic link")
        end
      else
        local why, ftrouble = self:filter_trouble(attrs, path, blob.data)
        if why == nil then return nil, ftrouble end
        if why ~= false then
          return refuse(path .. " needs " .. why .. ", which " .. verb .. " does not apply")
        end
      end
    end
    -- Nothing untracked may stand where a new file goes, or where one of
    -- its directories goes; each part is looked at from the one above,
    -- and a link where a directory goes is in the way.
    local opened, held_trouble = HeldTree.open(self.worktree)
    if opened == nil then return nil, held_trouble end
    local held <close> = opened
    -- Each directory of a new file already looked at: true where it is
    -- there and stays, false where nothing beneath it can be in the way.
    local passed: mut {string:boolean} = {}
    for _, path in ipairs(writes) do
      if old[path] == nil then
        local prefix = ""
        for part in path:gmatch("[^/]+") do
          prefix = if prefix == "" then part else prefix .. "/" .. part end
          local known = passed[prefix]
          if known == false then break end
          if known == true then continue end
          passed[prefix] = false
          local d, leaf = held:parent(prefix)
          if d == nil then
            if leaf.errno ~= sys.ENOENT then
              return refuse(prefix .. " is in the way of " .. path .. ": " .. leaf.message)
            end
            break
          end
          local seen, seen_trouble = d:status(leaf)
          if seen == nil then return nil, seen_trouble end
          if not seen.exists then break end
          -- A tracked file there goes first, and nothing stands beneath
          -- it; so does one whose case alone differs, on a folding
          -- system, and a directory of tracked files that all go.
          if old[prefix] ~= nil or (fold and going_folded[prefix:lower()] == true) then break end
          if seen.is_dir and tracked_dirs[prefix] == true and untracked_dirs[prefix] == nil then
            -- An ignored file left there would stop the directory's
            -- removal, and so the write, after the first change.
            if staying_dirs[prefix] == nil then
              local left, ltrouble = self:left_in(prefix, going_keys, going_dirs, fold)
              if left == nil then return nil, ltrouble end
              if left ~= false then
                return refuse(left .. " is untracked or ignored and stays in " .. prefix .. ", in the way of " .. path)
              end
              break
            end
          end
          if prefix == path or not seen.is_dir then
            return refuse(prefix .. " is untracked and in the way of " .. path)
          end
          passed[prefix] = true
        end
      end
    end
    -- Every write is staged first, beside where it goes, under a name
    -- of its own; a failure then (a full disk, a directory it may not
    -- write) takes out what was staged and the directories made for
    -- it, and the worktree is as it was. A write whose directory is now
    -- a file that goes is staged in a directory made under a name of
    -- its own beside that file, renamed into its place once the file
    -- is removed.
    local staged: mut {StagedWrite} = {}
    local made_dirs: mut {string} = {}
    local made_dir: mut {string:boolean} = {}
    -- The directories that were there, and stay while writes are staged.
    local there_dir: mut {string:boolean} = {}
    -- Each file that becomes a directory, and the staged name of the
    -- directory, in the order they are made.
    local dir_swaps: mut {StagedWrite} = {}
    local dir_swap_of: mut {string:string} = {}
    -- How many staged writes are renamed into place: the rest are
    -- taken out on a failure.
    local swapped = 0
    --- Removes the empty directory `dir`.
    local function drop_dir(dir: string): (true) | (nil, Failure)
      local up, leaf = held:parent(dir)
      if up == nil then return nil, leaf end
      return up:rmdir(leaf)
    end
    local function drop_staged()
      for i = #staged, swapped + 1, -1 do
        local w = staged[i]!
        local d, _ = held:parent(w.path)
        if d ~= nil then
          local _, _ = d:remove(w.temporary)
        end
      end
    end
    -- Staged names are new to the worktree: none a tree or the user
    -- could have named.
    local nonce, ntrouble = Rand.entropy(8)
    if nonce == nil then return nil, ntrouble end
    local stage_prefix = ".cosmic-checkout-" .. Codec.hex(nonce) .. "-"
    local function unstage(_: nil, trouble: Failure): (nil, Failure)
      drop_staged()
      for i = #made_dirs, 1, -1 do
        local _, _ = drop_dir(made_dirs[i]!)
      end
      return nil, trouble
    end
    for n, path in ipairs(writes) do
      -- Where it is staged: beside its path, or, beneath a file that
      -- goes, in that file's staged directory.
      local target = path
      local done = false
      while not done do
        done = true
        -- The directories it goes in: made where missing, unless one is
        -- a file now (which a removal takes out first).
        local missing: mut {string} = {}
        local prefix = ""
        local parts: mut {string} = {}
        for part in target:gmatch("[^/]+") do
          parts[#parts + 1] = part
        end
        for i = 1, #parts - 1 do
          prefix = if prefix == "" then parts[i]! else prefix .. "/" .. parts[i]! end
          if made_dir[prefix] == nil and there_dir[prefix] == nil then
            local d, leaf = held:parent(prefix)
            if d == nil then
              if leaf.errno ~= sys.ENOENT then return unstage(nil, leaf) end
              missing[#missing + 1] = prefix
            else
              local seen, seen_trouble = d:status(leaf)
              if seen == nil then return unstage(nil, seen_trouble) end
              if not seen.exists then
                missing[#missing + 1] = prefix
              elseif not seen.is_dir then
                -- A file that goes (any other was refused above): the
                -- directory is staged beside it, and the write in that.
                -- One staged directory for the names a folding
                -- worktree reads as one.
                local swap_key = if fold then prefix:lower() else prefix end
                local swap = dir_swap_of[swap_key]
                if swap == nil then
                  local up = Fs.dirname(prefix)
                  swap = (if up == "." or up == "" then "" else up .. "/" end) .. stage_prefix .. "d" .. tostring(#dir_swaps + 1)
                  dir_swap_of[swap_key] = swap
                  local made_swap: StagedWrite = { path = prefix, temporary = swap, leaf = parts[i]! }
                  dir_swaps[#dir_swaps + 1] = made_swap
                end
                target = swap .. target:sub(#prefix + 1)
                done = false
                break
              else
                there_dir[prefix] = true
              end
            end
          end
        end
        if done then
          for _, dir in ipairs(missing) do
            local up, leaf = held:parent(dir)
            if up == nil then return unstage(nil, leaf) end
            local made, mtrouble = up:mkdir(leaf, DIR_MODE)
            if not made then return unstage(nil, mtrouble) end
            made_dir[dir] = true
            made_dirs[#made_dirs + 1] = dir
          end
        end
      end
      local d, leaf = held:parent(target)
      if d == nil then return unstage(nil, leaf) end
      local there, ttrouble = d:status(leaf)
      if there == nil then
        return unstage(nil, ttrouble)
      end
      -- A directory there goes with the removals; one that stays is
      -- refused before the first change.
      if there.exists and there.is_dir and going_dirs[if fold then path:lower() else path end] == nil then
        return unstage(refuse(path .. " is a directory in the worktree"))
      end
      local temporary = stage_prefix .. tostring(n)
      local taken, ktrouble = d:status(temporary)
      if taken == nil or taken.exists then
        if taken == nil then return unstage(nil, ktrouble) end
        return unstage(refuse(path .. ": its staged name " .. temporary .. " is taken"))
      end
      local e = new[path]!
      local mode = if e.mode == "120000" and not links then "100644" else e.mode end
      local wrote, wtrouble = write_entry(d, temporary, mode, blobs[path]!)
      local now, _ = d:status(temporary)
      if not wrote then return unstage(nil, wtrouble) end
      staged[#staged + 1] = {
        path = target, temporary = temporary, leaf = leaf, of = path, st = if now ~= nil then now.stat else nil end,
      }
    end
    -- How many staged directories are renamed into place.
    local dirs_swapped = 0
    local function late(_: nil, trouble: Failure): (nil, Failure)
      drop_staged()
      -- A staged directory not yet in place goes, with what was renamed
      -- into it: no staged name stays in the worktree.
      for i = 1, swapped do
        local w = staged[i]!
        for j = dirs_swapped + 1, #dir_swaps do
          local swap = dir_swaps[j]!.temporary
          if w.path:sub(1, #swap + 1) == swap .. "/" then
            local d, _ = held:parent(w.path)
            if d ~= nil then
              local _, _ = d:remove(w.leaf)
            end
          end
        end
      end
      for i = #made_dirs, 1, -1 do
        local dir = made_dirs[i]!
        for j = dirs_swapped + 1, #dir_swaps do
          local swap = dir_swaps[j]!.temporary
          if dir == swap or dir:sub(1, #swap + 1) == swap .. "/" then
            local _, _ = drop_dir(dir)
          end
        end
      end
      return nil, trouble
    end
    for _, path in ipairs(removes) do
      local d, name = held:parent(path)
      if d == nil then
        if name.errno ~= sys.ENOENT then return late(nil, name) end
      else
        local gone, gtrouble = d:remove(name)
        if gone == nil and gtrouble.errno ~= sys.ENOENT then return late(nil, gtrouble) end
        -- Directories left empty go too, as git removes them.
        local dir = Fs.dirname(path)
        while dir ~= "." and dir ~= "" and dir ~= "/" do
          local emptied, _ = drop_dir(dir)
          if emptied == nil then break end
          dir = Fs.dirname(dir)
        end
      end
    end
    -- The swap: each staged write renamed into place, in its directory.
    for _, w in ipairs(staged) do
      local d, dtrouble = held:parent(w.path)
      if d == nil then return late(nil, dtrouble) end
      local moved, _, errno = sys.renameat(d.fd, w.temporary, w.leaf)
      if not moved then return late(nil, Failure.system(errno, w.path)) end
      swapped = swapped + 1
    end
    -- Each staged directory renamed to the file it replaces, now gone.
    for _, w in ipairs(dir_swaps) do
      local d, dtrouble = held:parent(w.path)
      if d == nil then return late(nil, dtrouble) end
      -- A rename replaces an empty directory: one made there since the
      -- removal is refused, not taken over.
      local there, ttrouble = d:status(w.leaf)
      if there == nil or there.exists then
        if there == nil then return late(nil, ttrouble) end
        return late(refuse(w.path .. " was made again while " .. verb .. " replaced it"))
      end
      local moved, _, errno = sys.renameat(d.fd, w.temporary:match("[^/]*$")!, w.leaf)
      if not moved then return late(nil, Failure.system(errno, w.path)) end
      dirs_swapped = dirs_swapped + 1
    end
    -- On a folding worktree a directory whose case alone changes (D/f
    -- to d/g) keeps its old name, since the write went into it: it is
    -- renamed to the new case, as git, which makes it afresh, leaves it.
    -- Only where both names are one directory, and no new path keeps
    -- the old case.
    if fold then
      local new_dirs: mut {string:boolean} = {}
      for path in pairs(new) do
        local dir = Fs.dirname(path)
        while dir ~= "." and dir ~= "" and dir ~= "/" do
          new_dirs[dir] = true
          dir = Fs.dirname(dir)
        end
      end
      local old_by_folded: mut {string:string} = {}
      for dir in pairs(tracked_dirs) do
        if new_dirs[dir] == nil then old_by_folded[dir:lower()] = dir end
      end
      local recased: mut {string} = {}
      for dir in pairs(new_dirs) do
        local was = old_by_folded[dir:lower()]
        if was ~= nil and was:match("[^/]*$") ~= dir:match("[^/]*$") then
          recased[#recased + 1] = dir
        end
      end
      table.sort(recased, function(a: string, b: string): boolean
        if #a ~= #b then return #a < #b end
        return a < b
      end)
      for i, dir in ipairs(recased) do
        local d, leaf = held:parent(dir)
        if d == nil then return nil, leaf end
        local was_leaf = old_by_folded[dir:lower()]!:match("[^/]*$")!
        local a, atrouble = d:status(was_leaf)
        if a == nil then
          return nil, atrouble
        end
        local b, btrouble = d:status(leaf)
        if b == nil then
          return nil, btrouble
        end
        local sa, sb = a.stat, b.stat
        if sa ~= nil and sb ~= nil and a.is_dir and sa.ino == sb.ino and sa.dev == sb.dev then
          -- Through a name of its own: a file system that folds may
          -- take a rename from one spelling to the other as no change.
          local between = stage_prefix .. "r" .. tostring(i)
          local moved, _, errno = sys.renameat(d.fd, was_leaf, between)
          if not moved then
            return nil, Failure.system(errno, dir)
          end
          local placed, _, place_errno = sys.renameat(d.fd, between, leaf)
          if not placed then
            local _, _ = sys.renameat(d.fd, between, was_leaf)
            return nil, Failure.system(place_errno, dir)
          end
        end
      end
    end
    -- A removed path at or beneath a written one, or above one, leaves
    -- the index with the write: `add` drops it then, and could not
    -- reach it through what now stands there.
    -- Keyed as the worktree's names compare.
    local function key_of(p: string): string
      return if fold then p:lower() else p end
    end
    local paths: mut {string} = {}
    local written: mut {string:boolean} = {}
    local new_keys: mut {string:boolean} = {}
    for p in pairs(new) do
      new_keys[key_of(p)] = true
    end
    for _, p in ipairs(writes) do
      paths[#paths + 1] = p
      written[key_of(p)] = true
      local dir = Fs.dirname(p)
      while dir ~= "." and dir ~= "" and dir ~= "/" do
        written[key_of(dir)] = true
        dir = Fs.dirname(dir)
      end
    end
    for _, p in ipairs(removes) do
      local covered = written[key_of(p)] == true
      local dir = Fs.dirname(p)
      while not covered and dir ~= "." and dir ~= "" and dir ~= "/" do
        if written[key_of(dir)] == true and new_keys[key_of(dir)] ~= nil then covered = true end
        dir = Fs.dirname(dir)
      end
      if not covered then paths[#paths + 1] = p end
    end
    if #paths == 0 then return false end
    -- Each file's entry is what the tree records and the file's stat data,
    -- as git's checkout writes it. The lstat is of the file staged where its
    -- inode, size and mtime are the staged file's: any other, one a
    -- program changed since, is left out, and [`add_held`] reads it.
    local entries: mut {string:Entry} = {}
    for _, w in ipairs(staged) do
      local of, was = w.of, w.st
      if of ~= nil and was ~= nil then
        local now, _ = sys.lstat(self.worktree .. "/" .. of)
        if now ~= nil and now.kind == was.kind and now.ino == was.ino and now.dev == was.dev and
            now.size == was.size and now.mode == was.mode and now.mtime == was.mtime and
            now.mtime_ns == was.mtime_ns then
          local e = new[of]!
          entries[of] = {
            ctime = now.ctime, ctime_ns = now.ctime_ns, mtime = now.mtime, mtime_ns = now.mtime_ns,
            dev = now.dev, ino = now.ino, uid = now.uid, gid = now.gid, size = now.size,
            mode = if e.mode == "120000" then 0xA000 elseif e.mode == "100755" then 0x81ED else 0x81A4 end,
            oid = raw_of(e.oid), flags = 0, xflags = 0, path = of,
          }
        end
      end
    end
    local added, atrouble = self:add_held(index_lock, paths, entries)
    if not added then return nil, atrouble end
    return true
  end

  --- Moves the worktree and the index from the files `old` to `new`, as
  --- [`checkout_tree`] does, and `ref` from `head` (nil: none yet) to
  --- `target`, holding the index's lock and the ref's from before the
  --- first change to the last, as git does: a `git add` meanwhile is
  --- refused, not lost, and a ref another program holds or moved is
  --- refused before the worktree changes. The index is committed first,
  --- then the ref.
  function move_head(self, old: {string:Git.TreeEntry}, new: {string:Git.TreeEntry}, verb: string,
                     ref: string, head: string?, target: string, reason: string, who: Git.Person): (true) | (nil, Failure)
    local index_lock, itrouble = take_lock(self.config, self:index_path(), "")
    if index_lock == nil then return nil, itrouble end
    local ref_lock, rtrouble = self:lock_ref(ref, head, target)
    if ref_lock == nil then
      drop_lock(index_lock)
      return nil, rtrouble
    end
    -- Where HEAD was, as git keeps it for `git reset ORIG_HEAD`: written
    -- first, as git writes it, so a failure to keep it changes nothing.
    if head ~= nil then
      local orig_lock, otrouble = take_lock(self.config, self.gitdir .. "/ORIG_HEAD", head .. "\n")
      if orig_lock == nil then
        drop_lock(ref_lock)
        drop_lock(index_lock)
        return nil, otrouble
      end
      local kept, ktrouble = commit_lock(orig_lock)
      if not kept then
        drop_lock(ref_lock)
        drop_lock(index_lock)
        return nil, ktrouble
      end
    end
    local wrote, atrouble = self:checkout_tree(old, new, verb, index_lock)
    if wrote == nil then
      drop_lock(ref_lock)
      drop_lock(index_lock)
      return nil, atrouble
    end
    -- The index goes before the ref, as git commits them: a ref that
    -- then fails to move leaves the worktree and the index agreeing.
    -- An index lock nothing was written to holds no index.
    if wrote then
      local committed, ctrouble = commit_lock(index_lock)
      if not committed then
        drop_lock(ref_lock)
        return nil, ctrouble
      end
    else
      drop_lock(index_lock)
    end
    return self:finish_ref(ref_lock, ref, head, target, reason, who)
  end

  --- Who a merge or rebase writes as: `given`, else the committer the
  --- configuration names, else a placeholder, as [`fast_forward`] does.
  function actor(self, given?: Git.Person): Git.Person
    if given ~= nil then return given end
    local found, _ = self:identity("committer")
    return found or { name = "cosmic", email = "cosmic@localhost", time = Clock.now_ns() // NS, tz = "+0000" }
  end

  --- Writes a commit of `tree` over `parents` and returns its oid.
  function commit_object(self, tree: string, parents: {string}, author: Git.Person, committer: Git.Person,
                         message: string): (string) | (nil, Failure)
    local lines: mut {string} = { "tree " .. tree }
    for _, p in ipairs(parents) do
      lines[#lines + 1] = "parent " .. p
    end
    lines[#lines + 1] = "author " .. format_person(author)
    lines[#lines + 1] = "committer " .. format_person(committer)
    if message:sub(-1) ~= "\n" then message = message .. "\n" end
    return self:write_object("commit", table.concat(lines, "\n") .. "\n\n" .. message)
  end

  --- Writes the tree `files` make and returns its oid.
  function tree_of_files(self, files: {string:Git.TreeEntry}): (string) | (nil, Failure)
    local entries: mut {Entry} = {}
    for path, e in pairs(files) do
      entries[#entries + 1] = { ctime = 0, ctime_ns = 0, mtime = 0, mtime_ns = 0, dev = 0, ino = 0,
        mode = mode_number(e.mode), uid = 0, gid = 0, size = 0, oid = raw_of(e.oid), flags = 0, xflags = 0,
        path = path }
    end
    table.sort(entries, entry_before)
    return self:tree_of(entries)
  end

  --- The three sides of a merge with each rename one side made carried
  --- to the other two: the base's and the other side's entry at the old
  --- path move to the new one. A path both sides moved, to two places,
  --- is a clash.
  function renamed(self, base: {string:Git.TreeEntry}, ours: {string:Git.TreeEntry},
                   theirs: {string:Git.TreeEntry}): (Renamed) | (nil, Failure)
    local function moves(side: {string:Git.TreeEntry}): ({string:string}) | (nil, Failure)
      local gone: mut {string} = {}
      local added: mut {string} = {}
      for path, e in pairs(base) do
        if side[path] == nil and (e.mode == "100644" or e.mode == "100755" or e.mode == "120000") then
          gone[#gone + 1] = path
        end
      end
      for path, e in pairs(side) do
        if base[path] == nil and (e.mode == "100644" or e.mode == "100755" or e.mode == "120000") then
          added[#added + 1] = path
        end
      end
      table.sort(gone)
      table.sort(added)
      local out: mut {string:string} = {}
      if #gone == 0 or #added == 0 then return out end
      local taken: mut {string:boolean} = {}
      -- The same blob first.
      local by_oid: mut {string:string} = {}
      -- Keyed by kind too: a link pairs with a link alone. An empty
      -- blob pairs with nothing, as git's merge pairs none.
      local function key_of(e: Git.TreeEntry): string
        return (if e.mode == "120000" then "l" else "f" end) .. e.oid
      end
      for _, path in ipairs(added) do
        local e = side[path]!
        if by_oid[key_of(e)] == nil and e.oid ~= EMPTY_BLOB then by_oid[key_of(e)] = path end
      end
      local left: mut {string} = {}
      for _, path in ipairs(gone) do
        local to = by_oid[key_of(base[path]!)]
        if to ~= nil and taken[to] == nil then
          out[path] = to
          taken[to] = true
        else
          left[#left + 1] = path
        end
      end
      -- Then like text, for as many pairs as stay cheap.
      local fresh: mut {string} = {}
      for _, path in ipairs(added) do
        if taken[path] == nil and side[path]!.mode ~= "120000" and side[path]!.oid ~= EMPTY_BLOB then
          fresh[#fresh + 1] = path
        end
      end
      if #left == 0 or #fresh == 0 or #left * #fresh > RENAME_PAIRS then return out end
      -- Each blob's lines, read while their bytes stay under the budget.
      local budget = RENAME_BUDGET
      local function lines_of(oid: string): ({string:integer}, integer) | (nil, Failure)
        local counts: mut {string:integer} = {}
        if budget <= 0 then return counts, 0 end
        local blob, btrouble = self:read_kind(oid, "blob")
        if blob == nil then return nil, btrouble end
        local n = 0
        budget = budget - #blob.data
        if #blob.data > RENAME_BYTES or budget < 0 or blob.data:find("%z") ~= nil then
          return counts, 0
        end
        for line in blob.data:gmatch("[^\n]*\n?") do
          if line ~= "" then
            counts[line] = (counts[line] or 0) + 1
            n = n + 1
          end
        end
        return counts, n
      end
      -- The files of `fresh` that hold each line, each followed by how often: a pair costs the lines both hold.
      local holders: mut {string:mut {integer}} = {}
      local fresh_counts: mut {integer} = {}
      for i, path in ipairs(fresh) do
        local counts, n = lines_of(side[path]!.oid)
        if counts == nil then return nil, n end
        for line, k in pairs(counts) do
          local held: mut {integer} = holders[line] or {}
          held[#held + 1] = i
          held[#held + 1] = k
          holders[line] = held
        end
        fresh_counts[i] = n
      end
      -- Every pair at least half alike, as git scores them (the lines
      -- both hold over the larger file's), best first.
      local pairs_found: mut {RenamePair} = {}
      for _, path in ipairs(left) do
        if base[path]!.mode ~= "120000" and base[path]!.oid ~= EMPTY_BLOB then
          local counts, n = lines_of(base[path]!.oid)
          if counts == nil then return nil, n end
          local shared: mut {integer:integer} = {}
          for line, k in pairs(counts) do
            local held = holders[line]
            if held ~= nil then
              for at = 1, #held, 2 do
                local i = held[at]!
                shared[i] = (shared[i] or 0) + math.min(k, held[at + 1]!)
              end
            end
          end
          for i, both in pairs(shared) do
            local score = both / math.max(n, fresh_counts[i]!)
            if score >= 0.5 then
              pairs_found[#pairs_found + 1] = { from = path, to = fresh[i]!, score = score }
            end
          end
        end
      end
      table.sort(pairs_found, function(x: RenamePair, y: RenamePair): boolean
        if x.score ~= y.score then return x.score > y.score end
        if x.from ~= y.from then return x.from < y.from end
        return x.to < y.to
      end)
      for _, pair in ipairs(pairs_found) do
        if out[pair.from] == nil and taken[pair.to] == nil then
          out[pair.from] = pair.to
          taken[pair.to] = true
        end
      end
      return out
    end
    local ours_moves, otrouble = moves(ours)
    if ours_moves == nil then return nil, otrouble end
    local theirs_moves, ttrouble = moves(theirs)
    if theirs_moves == nil then return nil, ttrouble end
    local nb: mut {string:Git.TreeEntry} = {}
    local no: mut {string:Git.TreeEntry} = {}
    local nt: mut {string:Git.TreeEntry} = {}
    for k, v in pairs(base) do
      nb[k] = v
    end
    for k, v in pairs(ours) do
      no[k] = v
    end
    for k, v in pairs(theirs) do
      nt[k] = v
    end
    local clashes: mut {string} = {}
    local function carry(from: string, to: string, other: mut {string:Git.TreeEntry}, mover: string, deleter: string)
      -- The other side deleted what this one moved: git's rename/delete.
      if other[from] == nil then
        clashes[#clashes + 1] = from .. " (renamed to " .. to .. " in " .. mover .. ", deleted in " .. deleter .. ")"
        return
      end
      local e = nb[from]!
      nb[from] = nil
      nb[to] = { mode = e.mode, name = to:match("[^/]*$")!, oid = e.oid }
      local o = other[from]
      other[from] = nil
      if o ~= nil then other[to] = { mode = o.mode, name = to:match("[^/]*$")!, oid = o.oid } end
    end
    local olds: mut {string} = {}
    for from in pairs(ours_moves) do
      olds[#olds + 1] = from
    end
    for from in pairs(theirs_moves) do
      if ours_moves[from] == nil then olds[#olds + 1] = from end
    end
    table.sort(olds)
    for _, from in ipairs(olds) do
      local o_to, t_to = ours_moves[from], theirs_moves[from]
      if o_to ~= nil and t_to ~= nil then
        -- Both moved it: to one place, the move stands on both sides;
        -- to two, it is a clash.
        if o_to == t_to then
          local e = nb[from]!
          nb[from] = nil
          nb[o_to] = { mode = e.mode, name = o_to:match("[^/]*$")!, oid = e.oid }
        else
          clashes[#clashes + 1] = from .. " (renamed to " .. o_to .. " in ours and to " .. t_to .. " in theirs)"
        end
      elseif o_to ~= nil then
        -- A path the other side added at the new name too is no move.
        if nt[o_to] == nil then carry(from, o_to, nt, "ours", "theirs") end
      elseif t_to ~= nil then
        if no[t_to] == nil then carry(from, t_to, no, "theirs", "ours") end
      end
    end
    return { base = nb, ours = no, theirs = nt, clashes = clashes }
  end

  --- The files of `ours` and `theirs`, each a change of `base`'s, merged
  --- as `git merge` does, path by path: a change on one side is taken; a
  --- file both changed is merged by [`Merge.three`] and its modes by the
  --- side that changed them. Refused, listing the paths, where both sides
  --- changed a path in ways that do not merge (a binary or symbolic link
  --- or submodule, a deletion against a change, text that conflicts, a
  --- file against a directory). Writes only the merged blobs.
  function merge_files(self, base: {string:Git.TreeEntry}, ours: {string:Git.TreeEntry},
                       theirs: {string:Git.TreeEntry}, what: string): ({string:Git.TreeEntry}) | (nil, Failure)
    local function same(a: Git.TreeEntry?, b: Git.TreeEntry?): boolean
      if a == nil or b == nil then return a == nil and b == nil end
      return a.oid == b.oid and a.mode == b.mode
    end
    local function plain(e: Git.TreeEntry?): boolean
      return e ~= nil and (e.mode == "100644" or e.mode == "100755")
    end
    -- Renames, as git finds them: a path one side dropped and another it
    -- added with the same blob, or with at least half its lines, is one
    -- file moved, so the other side's change to it follows it.
    local renames, rtrouble = self:renamed(base, ours, theirs)
    if renames == nil then return nil, rtrouble end
    base, ours, theirs = renames.base, renames.ours, renames.theirs
    local paths: mut {string:boolean} = {}
    for _, side in ipairs({ base, ours, theirs }) do
      for path in pairs(side) do
        paths[path] = true
      end
    end
    local names: mut {string} = {}
    for path in pairs(paths) do
      names[#names + 1] = path
    end
    table.sort(names)
    local merged: mut {string:Git.TreeEntry} = {}
    local conflicts: mut {string} = {}
    for _, path in ipairs(renames.clashes) do
      conflicts[#conflicts + 1] = path
    end
    for _, path in ipairs(names) do
      local b, o, t = base[path], ours[path], theirs[path]
      local took: Git.TreeEntry? = nil
      local clash = false
      if same(o, t) or same(b, t) then
        took = o
      elseif same(b, o) then
        took = t
      elseif o ~= nil and t ~= nil and plain(o) and plain(t) and (b == nil or plain(b)) then
        local om, tm = o.mode, t.mode
        local mode: string? = nil
        if om == tm then
          mode = om
        elseif b ~= nil and om == b.mode then
          mode = tm
        elseif b ~= nil and tm == b.mode then
          mode = om
        end
        local blobs: mut {string} = {}
        local function text_of(e: Git.TreeEntry?): (string) | (nil, Failure)
          if e == nil then return "" end
          local blob, btrouble = self:read_kind(e.oid, "blob")
          if blob == nil then return nil, btrouble end
          return blob.data
        end
        local bt, bw = text_of(b)
        if bt == nil then return nil, bw end
        local ot, ow = text_of(o)
        if ot == nil then return nil, ow end
        local tt, tw = text_of(t)
        if tt == nil then return nil, tw end
        blobs = { bt, ot, tt }
        local binary = false
        for _, text in ipairs(blobs) do
          if text:find("%z") ~= nil then binary = true end
        end
        if mode == nil or binary then
          clash = true
        else
          local result = Merge.three(blobs[1]!, blobs[2]!, blobs[3]!)
          if result.conflicts > 0 then
            clash = true
          else
            local oid, wtrouble = self:write_object("blob", result.text)
            if oid == nil then return nil, wtrouble end
            took = { mode = mode, name = path, oid = oid }
          end
        end
      else
        clash = true
      end
      if clash then conflicts[#conflicts + 1] = path end
      if took ~= nil then merged[path] = took end
    end
    -- A file and a directory may not stand at one path.
    for path in pairs(merged) do
      local prefix = ""
      for part in path:gmatch("[^/]+") do
        if prefix ~= "" and merged[prefix] ~= nil then
          conflicts[#conflicts + 1] = prefix
        end
        prefix = if prefix == "" then part else prefix .. "/" .. part end
      end
    end
    if #conflicts > 0 then
      table.sort(conflicts)
      return refuse(what .. " conflicts in " .. table.concat(conflicts, ", ") .. "; nothing was changed")
    end
    return merged
  end

  function merge(self, rev: string, given?: Git.Person): (string, string) | (nil, Failure)
    local target, ttrouble = self:rev(rev)
    if target == nil then return nil, ttrouble end
    local peeled, ptrouble = self:peel(target)
    if peeled == nil then return nil, ptrouble end
    target = peeled
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    if head == false then
      local oid, ftrouble = self:fast_forward(rev, given)
      if oid == nil then return nil, ftrouble end
      return oid, "fast-forward"
    end
    local common, mtrouble = self:merge_base(head, target)
    if common == nil then return nil, mtrouble end
    if common == target then return head, "up to date" end
    if common == head then
      local oid, ftrouble = self:fast_forward(rev, given)
      if oid == nil then return nil, ftrouble end
      return oid, "fast-forward"
    end
    if common == false then return refuse(rev .. " shares no history with HEAD") end
    local st, strouble = self:status()
    if st == nil then return nil, strouble end
    if #st.staged > 0 or #st.unstaged > 0 or #st.unmerged > 0 or #st.filtered > 0 then
      return refuse("the worktree has changes to tracked files; commit them or set them aside first")
    end
    local base_files, bf = self:files(common)
    if base_files == nil then return nil, bf end
    local ours_files, ouf = self:files(head)
    if ours_files == nil then return nil, ouf end
    local theirs_files, tf = self:files(target)
    if theirs_files == nil then return nil, tf end
    local merged, mgtrouble = self:merge_files(base_files, ours_files, theirs_files, "merging " .. rev)
    if merged == nil then return nil, mgtrouble end
    local tree, wtrouble = self:tree_of_files(merged)
    if tree == nil then return nil, wtrouble end
    local who = self:actor(given)
    local oid, ctrouble = self:commit_object(tree, { head, target }, who, who, "Merge " .. rev)
    if oid == nil then return nil, ctrouble end
    local held_ref: string = if ref ~= false then ref else "HEAD" end
    local moved, utrouble = self:move_head(ours_files, merged, "merge", held_ref, head, oid,
      "merge " .. rev .. ": Merge made by the three-way strategy", who)
    if not moved then return nil, utrouble end
    return oid, "merge"
  end

  function rebase(self, onto: string, given?: Git.Person): (string, string) | (nil, Failure)
    local target, ttrouble = self:rev(onto)
    if target == nil then return nil, ttrouble end
    local peeled, ptrouble = self:peel(target)
    if peeled == nil then return nil, ptrouble end
    target = peeled
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    if head == false then
      local oid, ftrouble = self:fast_forward(onto, given)
      if oid == nil then return nil, ftrouble end
      return oid, "fast-forward"
    end
    local common, mtrouble = self:merge_base(head, target)
    if common == nil then return nil, mtrouble end
    if common == target then return head, "up to date" end
    if common == head then
      local oid, ftrouble = self:fast_forward(onto, given)
      if oid == nil then return nil, ftrouble end
      return oid, "fast-forward"
    end
    if common == false then return refuse(onto .. " shares no history with HEAD") end
    local st, strouble = self:status()
    if st == nil then return nil, strouble end
    if #st.staged > 0 or #st.unstaged > 0 or #st.unmerged > 0 or #st.filtered > 0 then
      return refuse("the worktree has changes to tracked files; commit them or set them aside first")
    end
    -- HEAD's commits since the common ancestor, newest first.
    local replay: mut {Git.Commit} = {}
    local at = head
    while at ~= common do
      local c, ctrouble = self:commit_info(at)
      if c == nil then return nil, ctrouble end
      if #c.parents ~= 1 then
        return refuse("rebase replays a line of commits, and " .. at:sub(1, 7) .. " is a merge or a root")
      end
      replay[#replay + 1] = c
      at = c.parents[1]!
    end
    local old_files, ouf = self:files(head)
    if old_files == nil then return nil, ouf end
    local tip = target
    local tip_files, tf = self:files(target)
    if tip_files == nil then return nil, tf end
    local who = self:actor(given)
    for i = #replay, 1, -1 do
      local c = replay[i]!
      -- Each commit is made when it is replayed, as git makes it.
      who = self:actor(given)
      local parent_files, pf = self:files(c.parents[1]!)
      if parent_files == nil then return nil, pf end
      local c_files, cf = self:files(c.oid)
      if c_files == nil then return nil, cf end
      local subject = c.message:match("^[^\n]*") or ""
      local merged, mgtrouble = self:merge_files(parent_files, tip_files, c_files,
        "replaying " .. c.oid:sub(1, 7) .. " " .. subject)
      if merged == nil then return nil, mgtrouble end
      local tree, wtrouble = self:tree_of_files(merged)
      if tree == nil then return nil, wtrouble end
      local tip_commit, tcrouble = self:commit_info(tip)
      if tip_commit == nil then return nil, tcrouble end
      -- A commit whose change is already there is dropped, as git does;
      -- one that was empty to begin with is kept, as git keeps it.
      local parent_commit, pctrouble = self:commit_info(c.parents[1]!)
      if parent_commit == nil then return nil, pctrouble end
      if tree ~= tip_commit.tree or c.tree == parent_commit.tree then
        local oid, ctrouble = self:commit_object(tree, { tip }, c.author, who, c.message)
        if oid == nil then return nil, ctrouble end
        tip = oid
        tip_files = merged
      end
    end
    local held_ref: string = if ref ~= false then ref else "HEAD" end
    local moved, utrouble = self:move_head(old_files, tip_files, "rebase", held_ref, head, tip,
      "rebase (finish): " .. held_ref .. " onto " .. target, who)
    if not moved then return nil, utrouble end
    return tip, "rebase"
  end

  --- The common directory with no link and no `..` in it, and the main
  --- worktree's top where it can tell (`core.worktree` of its own config
  --- names it, as in a submodule; else a common directory named `.git` is
  --- in it), for the checks that keep a removal out of them.
  function common_and_main(self): (string, string?) | (nil, Failure)
    local common, trouble = Fs.absolute(self.commondir)
    if common == nil then return nil, trouble end
    local main: string? = nil
    if common:match("/%.git$") ~= nil then main = Fs.dirname(common) end
    -- Read here, not taken from `local_config`: a linked worktree does not
    -- read the main one's config.worktree.
    local config: Config = {}
    for _, name in ipairs({ "config", "config.worktree" }) do
      local file = common .. "/" .. name
      local text, _ = Fs.read(file)
      if text ~= nil and (name == "config" or config_bool(config, "extensions.worktreeconfig", false)) then
        local ok, ptrouble = parse_config(text, config, { file = file, gitdir = common, depth = 0, included = { files = 0 } })
        if not ok then return nil, ptrouble end
      end
    end
    local named = config_get(config, "core.worktree")
    if named ~= nil then
      local real, _ = sys.realpath(from_dir(common, named))
      main = real or main
    end
    return common, main
  end

  --- Refused where `top` is, holds or lies in the repository's own
  --- files, holds the main worktree or this one, or holds another linked
  --- worktree than `own`: what a worktree may be made at or removed from.
  function worktree_trouble(self, top: string, listed: {Git.Worktree}, own?: string): (true) | (nil, Failure)
    local common, main = self:common_and_main()
    if common == nil then return nil, main end
    for _, kept in ipairs({ common, main or common, self.worktree }) do
      if Fs.within(kept, top) or (kept == common and Fs.within(top, common)) then
        return refuse(top .. " is, holds or lies in this repository's own files or main worktree")
      end
    end
    for _, w in ipairs(listed) do
      local other = w.path
      if w.name ~= own and other ~= nil then
        local real, _ = absolute_new(other)
        if real ~= nil and Fs.within(real, top) then
          return refuse(top .. " holds the worktree " .. w.name)
        end
      end
    end
    return true
  end

  function worktrees(self): ({Git.Worktree}) | (nil, Failure)
    local common, ctrouble = Fs.absolute(self.commondir)
    if common == nil then return nil, ctrouble end
    local dir = common .. "/worktrees"
    local names, ltrouble = Fs.list(dir)
    if names == nil then
      if ltrouble.errno == sys.ENOENT then return {} end
      return nil, ltrouble
    end
    local out: mut {Git.Worktree} = {}
    for _, name in ipairs(names) do
      local admin = dir .. "/" .. name
      local st, _ = sys.lstat(admin)
      -- A link or a file there is no worktree's: it is left as it is.
      if st ~= nil and st.kind == "dir" then
        -- As git reads it: trailing white space dropped, and a relative
        -- path taken from the worktree's own files.
        local named, _ = read_small(admin .. "/gitdir")
        local dotgit = if named ~= nil then (named:gsub("%s+$", "")) else "" end
        local path: string? = nil
        if dotgit ~= "" then
          if dotgit:sub(1, 1) ~= "/" then dotgit = admin .. "/" .. dotgit end
          path = Fs.dirname(dotgit)
        end
        local locked: string? = nil
        local lock_st, _ = sys.lstat(admin .. "/locked")
        if lock_st ~= nil then
          local why, _ = read_small(admin .. "/locked")
          locked = why or ""
        end
        out[#out + 1] = { name = name, gitdir = admin, path = path, locked = locked }
      end
    end
    return out
  end

  function worktree_add(self, path: string, rev: string): (Git.Repo) | (nil, Failure)
    local named, rtrouble = self:rev(rev)
    if named == nil then return nil, rtrouble end
    local oid, ptrouble = self:peel(named)
    if oid == nil then return nil, ptrouble end
    local commit, ctrouble = self:commit_info(oid)
    if commit == nil then return nil, ctrouble end
    local files, ftrouble = self:files(oid)
    if files == nil then return nil, ftrouble end
    local top, atrouble = absolute_new(path)
    if top == nil then return nil, atrouble end
    local common, mtrouble = self:common_and_main()
    if common == nil then return nil, mtrouble end
    local listed, wtrouble = self:worktrees()
    if listed == nil then return nil, wtrouble end
    for _, w in ipairs(listed) do
      local real: string? = nil
      if w.path ~= nil then real = absolute_new(w.path!) end
      if real == top then
        return refuse(top .. " is already the worktree " .. w.name .. "; remove or prune it first")
      end
    end
    local fit, fit_trouble = self:worktree_trouble(top, listed)
    if not fit then return nil, fit_trouble end
    if Fs.within(top, common) then return refuse(top .. " lies in this repository's own files") end
    -- Made here, and only so: a directory another made meanwhile is
    -- refused, not shared.
    local there, _ = sys.lstat(top)
    local made_top = false
    if there == nil then
      local parents, ptrouble2 = shared_dirs(self.config, Fs.dirname(top))
      if not parents then return nil, ptrouble2 end
      local made, _, errno = sys.mkdir(top, DIR_MODE)
      if not made then return nil, Failure.system(errno, top) end
      made_top = true
      local shared_top, shared_trouble = share_path(self.config, top)
      if not shared_top then
        local _, _ = sys.rmdir(top)
        return nil, shared_trouble
      end
    else
      if there.kind ~= "dir" then return refuse(top .. " exists and is not a directory") end
      local inside, itrouble = Fs.list(top)
      if inside == nil then return nil, itrouble end
      if #inside > 0 then return refuse(top .. " exists and is not empty") end
    end
    -- Named for the directory, as git names it: a name a ref could hold,
    -- and a number after it where that name is taken.
    local base = (top:match("[^/]*$") or ""):gsub("[^%w%._%-]", "-"):gsub("%.%.+", "."):gsub("^[%.%-]+", "")
      :gsub("%.lock$", ""):gsub("%.+$", "")
    if base == "" then base = "worktree" end
    local admins = common .. "/worktrees"
    local made_admins, matrouble = shared_dirs(self.config, admins)
    if not made_admins then
      if made_top then local _, _ = sys.rmdir(top) end
      return nil, matrouble
    end
    local name = base
    local admin = admins .. "/" .. name
    local n = 1
    while true do
      local made, _, errno = sys.mkdir(admin, DIR_MODE)
      if made then break end
      if errno ~= sys.EEXIST then
        if made_top then local _, _ = sys.rmdir(top) end
        return nil, Failure.system(errno, admin)
      end
      name = base .. tostring(n)
      admin = admins .. "/" .. name
      n = n + 1
    end
    -- Whatever fails from here takes out what this made: the worktree's
    -- files, and the directory it made, or what it put in the empty one
    -- given, which stays.
    local function undo(_: nil, trouble: Failure): (nil, Failure)
      local _, _ = Fs.remove_tree(admin)
      if made_top then
        local _, _ = Fs.remove_tree(top)
      else
        local inside, _ = Fs.list(top)
        for _, entry in ipairs(inside or {}) do
          local _, _ = Fs.remove_tree(top .. "/" .. entry)
        end
      end
      return nil, trouble
    end
    -- Locked while it is made, as git locks it, so a prune meanwhile
    -- leaves it be.
    local locked, ltrouble = Fs.write(admin .. "/locked", "initializing\n", FILE_MODE)
    if not locked then return undo(nil, ltrouble) end
    for _, f in ipairs({ { top .. "/.git", "gitdir: " .. admin .. "\n" }, { admin .. "/gitdir", top .. "/.git\n" },
        { admin .. "/commondir", "../..\n" }, { admin .. "/HEAD", oid .. "\n" } }) do
      local wrote, trouble = Fs.write(f[1]!, f[2]!, FILE_MODE)
      if not wrote then return undo(nil, trouble) end
    end
    local shared, share_trouble = share_path(self.config, admin .. "/HEAD")
    if not shared then return undo(nil, share_trouble) end
    local wt, otrouble = Late.open(top, { plain = true })
    if wt == nil then return undo(nil, otrouble) end
    local lock, ktrouble = take_lock(wt.config, wt:index_path(), "")
    if lock == nil then return undo(nil, ktrouble!) end
    local wrote, writrouble = wt:checkout_tree({}, files, "worktree add", lock, true)
    if wrote == nil then
      drop_lock(lock)
      return undo(nil, writrouble)
    end
    if wrote then
      local committed, cmtrouble = commit_lock(lock)
      if not committed then return undo(nil, cmtrouble) end
    else
      drop_lock(lock)
    end
    local unlocked, utrouble = Fs.remove(admin .. "/locked")
    if not unlocked then return undo(nil, utrouble) end
    return wt
  end

  function worktree_remove(self, path: string, opts?: Git.RemoveOptions): (true) | (nil, Failure)
    local top, atrouble = absolute_new(path)
    if top == nil then return nil, atrouble end
    local listed, wtrouble = self:worktrees()
    if listed == nil then return nil, wtrouble end
    local found: Git.Worktree? = nil
    for _, w in ipairs(listed) do
      local real: string? = nil
      if w.path ~= nil then real = absolute_new(w.path!) end
      if real == top then found = w end
    end
    if found == nil then return refuse(top .. " is no linked worktree of this repository") end
    if found.locked ~= nil then
      local why = (found.locked:gsub("%s+$", ""))
      return refuse("the worktree " .. found.name .. " is locked" .. (if why ~= "" then ": " .. why else "" end) ..
          "; unlock it first")
    end
    local fit, fit_trouble = self:worktree_trouble(top, listed, found.name)
    if not fit then return nil, fit_trouble end
    -- A directory already gone leaves its files alone to take out, as
    -- git takes them.
    local there, _ = sys.lstat(top)
    if there == nil then return Fs.remove_tree(found.gitdir) end
    if there.kind ~= "dir" then return refuse(top .. " is not a directory") end
    -- The directory removed is the one whose .git, a small regular
    -- file, names this worktree's files.
    local dotgit, dtrouble = read_small(top .. "/.git")
    if dotgit == nil then return nil, dtrouble end
    local names = dotgit:match("^gitdir: *([^\n]-)%s*$")
    local names_real: string? = nil
    if names ~= nil then
      if names:sub(1, 1) ~= "/" then names = top .. "/" .. names end
      local real, _ = sys.realpath(names)
      names_real = real
    end
    local own_real, _ = sys.realpath(found.gitdir)
    if names_real == nil or names_real ~= own_real then
      return refuse(top .. "/.git names " .. tostring(names) .. ", not the worktree's files " .. found.gitdir)
    end
    if opts == nil or opts.force ~= true then
      local wt, otrouble = Late.open(top, { plain = true })
      if wt == nil then return nil, otrouble end
      local st, strouble = wt:status()
      if st == nil then return nil, strouble end
      if #st.staged > 0 or #st.unstaged > 0 or #st.unmerged > 0 or #st.untracked > 0 or #st.filtered > 0 then
        return refuse(top .. " has changes or untracked files; pass { force = true } to remove them too")
      end
    end
    local removed, rtrouble = Fs.remove_tree(top)
    if not removed then return nil, rtrouble end
    return Fs.remove_tree(found.gitdir)
  end

  function worktree_prune(self): ({string}) | (nil, Failure)
    local listed, wtrouble = self:worktrees()
    if listed == nil then return nil, wtrouble end
    local pruned: mut {string} = {}
    for _, w in ipairs(listed) do
      if w.locked == nil then
        -- Gone, as git finds it: no gitdir file, or none of what it
        -- names (a link followed).
        local gone = w.path == nil
        if not gone then
          local st, _ = sys.stat(w.path! .. "/.git")
          gone = st == nil
        end
        if gone then
          local removed, rtrouble = Fs.remove_tree(w.gitdir)
          if not removed then return nil, rtrouble end
          pruned[#pruned + 1] = w.name
        end
      end
    end
    -- An empty worktrees directory goes too, as git takes it out.
    local common, _ = Fs.absolute(self.commondir)
    if common ~= nil then local _, _ = sys.rmdir(common .. "/worktrees") end
    return pruned
  end
end

------------------------------------------------------------------
-- opening
------------------------------------------------------------------

--- The gitdir a `.git` path names: itself when a directory, or the
--- directory a `gitdir: ` file points at.
local function gitdir_of(dot_git: string): (string | false) | (nil, Failure)
  local st, _, errno = sys.stat(dot_git)
  if st == nil then
    if errno == sys.ENOENT or errno == sys.ENOTDIR then return false end
    return nil, Failure.system(errno, dot_git)
  end
  if st.kind == "dir" then
    -- A directory with no HEAD is no repository, as for git; a sandbox
    -- makes an empty `.git` to guard the path.
    local head, _, herrno = sys.stat(dot_git .. "/HEAD")
    if head == nil and (herrno == sys.ENOENT or herrno == sys.ENOTDIR) then return false end
    return dot_git
  end
  if st.kind ~= "file" then return refuse("neither a directory nor a file", dot_git) end
  local text, trouble = Fs.read(dot_git)
  if text == nil then return nil, trouble end
  local target = text:match("^gitdir: (.-)%s*$")
  if target == nil then return refuse("a .git file without a gitdir line", dot_git) end
  if target:sub(1, 1) ~= "/" then target = Fs.dirname(dot_git) .. "/" .. target end
  return target
end

--- The user's own config files, in the order git reads them, whether each
--- is there or not.
local function user_config_files(): {string}
  local home = Env.get("HOME")
  local xdg = Env.get("XDG_CONFIG_HOME")
  if xdg == nil or xdg == "" then xdg = home and (home .. "/.config") end
  local global_file = Env.get("GIT_CONFIG_GLOBAL")
  local files: mut {string} = {}
  for _, file in ipairs(if global_file ~= nil then { global_file } else {
      (xdg and (xdg .. "/git/config")) or "", (home and (home .. "/.gitconfig")) or "" } end) do
    if file ~= "" then files[#files + 1] = file end
  end
  return files
end

--- The system's config files: git reads the one it was built to, which this
--- process cannot ask it for.
local function system_config_files(): {string}
  local given = Env.get("GIT_CONFIG_SYSTEM")
  if given ~= nil and given ~= "" then return { given } end
  return { "/etc/gitconfig", "/opt/homebrew/etc/gitconfig", "/usr/local/etc/gitconfig" }
end

--- What [`Git.open`] does, its repository as this module makes it.
function Late.open(path?: string, opts?: Git.OpenOptions): (Repository) | (nil, Failure)
  local plain = opts ~= nil and opts.plain == true
  local start, atrouble = Fs.absolute(path or ".")
  if start == nil then return nil, atrouble end
  local top = start:gsub("/+$", "")
  local gitdir: string
  local given_dir = if plain then nil else Env.get("GIT_DIR") end
  if given_dir ~= nil and given_dir ~= "" then
    local named, ntrouble = Fs.absolute(given_dir)
    if named == nil then return nil, ntrouble end
    local found, trouble = gitdir_of(named)
    if found == nil then return nil, trouble end
    if found == false then return refuse("GIT_DIR names no repository", given_dir) end
    gitdir = found
  else
    while true do
      local found, trouble = gitdir_of((if top == "" then "" else top end) .. "/.git")
      if found == nil then return nil, trouble end
      if found ~= false then
        gitdir = found
        break
      end
      if top == "" then return refuse("not inside a git worktree", start) end
      top = top:match("^(.*)/[^/]*$") or ""
    end
  end
  local given_tree = if plain then "" else Env.get("GIT_WORK_TREE") or "" end
  local env_tree = given_tree ~= ""
  if env_tree then
    local named, ntrouble = Fs.absolute(given_tree)
    if named == nil then return nil, ntrouble end
    top = named:gsub("/+$", "")
  end
  if top == "" then top = "/" end
  -- By its real name, so that a link swapped later on the way there does not change which repository this is.
  local real_gitdir, _ = Fs.absolute(gitdir)
  if real_gitdir ~= nil then gitdir = real_gitdir end
  local index_file = gitdir .. "/index"
  local given_index = if plain then nil else Env.get("GIT_INDEX_FILE") end
  if given_index ~= nil and given_index ~= "" then
    local named, ntrouble = Fs.absolute(given_index)
    if named == nil then return nil, ntrouble end
    index_file = named
  end
  local commondir = gitdir
  local common_text, _ = Fs.read(gitdir .. "/commondir")
  if common_text ~= nil then
    local named = common_text:gsub("%s+$", "")
    commondir = if named:sub(1, 1) == "/" then named else gitdir .. "/" .. named end
    local real, _ = Fs.absolute(commondir)
    if real ~= nil then commondir = real end
  end
  local config: Config = {}
  local head_text, _ = Fs.read(gitdir .. "/HEAD")
  local branch: string? = if head_text ~= nil then head_text:match("^ref: refs/heads/(%S+)") else nil end
  local included: IncludeCount = { files = 0 }
  local function source(file: string): ConfigSource
    return { file = file, gitdir = gitdir, branch = branch, depth = 0, included = included }
  end
  for _, file in ipairs(user_config_files()) do
    local text, _ = Fs.read(file)
    if text ~= nil then
      local ok, trouble = parse_config(text, config, source(file))
      if not ok then return nil, trouble end
    end
  end
  local repo_config: Config = {}
  local text, ctrouble = Fs.read(commondir .. "/config")
  if text == nil then return nil, ctrouble end
  local parsed, ptrouble = parse_config(text, repo_config, source(commondir .. "/config"))
  if not parsed then return nil, ptrouble end
  if config_bool(repo_config, "extensions.worktreeconfig", false) then
    local wt, _ = Fs.read(gitdir .. "/config.worktree")
    if wt ~= nil then
      local ok, trouble = parse_config(wt, repo_config, source(gitdir .. "/config.worktree"))
      if not ok then return nil, trouble end
    end
  end
  local version = config_get(repo_config, "core.repositoryformatversion") or "0"
  if version ~= "0" and version ~= "1" then
    return refuse("repository format version " .. version .. " is not supported", commondir)
  end
  for name, values in pairs(repo_config) do
    local ext = name:match("^extensions%.(.+)$")
    if ext ~= nil and version == "1" then
      if KNOWN_EXTENSIONS[ext] == nil then
        return refuse("repository extension " .. ext .. " is not supported", commondir)
      end
      local value = (values[#values] or ""):lower()
      if ext == "objectformat" and value ~= "sha1" then
        return refuse("object format " .. value .. " is not supported", commondir)
      end
      if ext == "refstorage" and value ~= "files" then
        return refuse("ref storage " .. value .. " is not supported", commondir)
      end
    end
  end
  if config_bool(repo_config, "core.bare", false) and common_text == nil and not env_tree then
    return refuse("a bare repository has no worktree", commondir)
  end
  -- git writes core.worktree in each submodule it makes, and may honor any
  -- directory there. Here the worktree is always the one `.git` was found
  -- in, so a config cannot lead a checkout elsewhere. Git passes over the
  -- main worktree's in a linked one, but not under extensions.worktreeConfig.
  local config_tree = config_get(repo_config, "core.worktree")
  if config_tree ~= nil and not env_tree and
      (common_text == nil or config_bool(repo_config, "extensions.worktreeconfig", false)) then
    local named, _ = sys.realpath(from_dir(gitdir, config_tree))
    local real_top, _ = sys.realpath(top)
    if named == nil or named ~= real_top then
      return refuse("core.worktree is " .. config_tree .. ", not " .. top, commondir)
    end
  end
  for name, values in pairs(repo_config) do
    local list = config[name]
    if list == nil then
      config[name] = values
    else
      for _, v in ipairs(values) do
        list[#list + 1] = v
      end
    end
  end
  local object_dirs: mut {string} = { commondir .. "/objects" }
  local alternates, _ = Fs.read(commondir .. "/objects/info/alternates")
  if alternates ~= nil then
    for line in alternates:gmatch("[^\n]+") do
      if line:sub(1, 1) ~= "#" then
        object_dirs[#object_dirs + 1] = if line:sub(1, 1) == "/" then line else commondir .. "/objects/" .. line end
      end
    end
  end
  local repo: Repository = {
    gitdir = gitdir, commondir = commondir, worktree = top, index_file = index_file, config = config, local_config = repo_config,
    object_dirs = object_dirs, packs = nil, listed = nil, names = nil, peeks = 0, shallow_cache = nil, cache = {}, cached = 0, pack_trouble = nil,
  }
  return repo
end

--- Opens the repository whose worktree holds `path` (default the
--- current directory), looking up from it for `.git` as git does. A
--- bare repository is refused: this module works on a worktree. So is
--- one whose `core.worktree` names another directory than the worktree
--- found so; a submodule's, as git writes it, names that one. It is not
--- looked at where GIT_WORK_TREE names the worktree, nor in a linked
--- worktree, except with `extensions.worktreeConfig`, as git does.
---
--- The environment says what it does to git. GIT_DIR names the
--- repository's own directory, and the worktree is then `path` (git:
--- the current directory) unless GIT_WORK_TREE names it; GIT_WORK_TREE
--- alone moves the worktree of the repository found by looking up from
--- `path`; GIT_INDEX_FILE names the index file. With `opts.plain` true none of
--- the three is read: the repository is the one found by looking up from `path`.
function Git.open(path?: string, opts?: Git.OpenOptions): (Git.Repo) | (nil, Failure)
  return Late.open(path, opts)
end

--- Makes an empty repository at `path`, as `git init` does, its HEAD naming
--- the branch `branch` (`main` where nil), which has no commit yet. `path`
--- and the directories above it are made where they are missing; one that
--- holds a `.git` is refused, and the files of one that does not are left
--- as they are, untracked.
function Git.init(path: string, branch?: string): (Git.Repo) | (nil, Failure)
  local ref = "refs/heads/" .. (branch or "main")
  if ref:find("^refs/heads/%-") ~= nil or not valid_ref(ref) then
    return refuse("not a branch name: " .. tostring(branch))
  end
  local top, trouble = absolute_new(path)
  if top == nil then return nil, trouble end
  local dirs, dtrouble = Fs.mkdirs(top)
  if not dirs then return nil, dtrouble end
  local gitdir = (if top == "/" then "" else top end) .. "/.git"
  -- Made here and only so: one that another program makes meanwhile is refused.
  local made, _, errno = sys.mkdir(gitdir, DIR_MODE)
  if not made then
    if errno == sys.EEXIST then return refuse(top .. " holds a repository already") end
    return nil, Failure.system(errno, gitdir)
  end
  local function undo(_: nil, why: Failure): (nil, Failure)
    local _, _ = Fs.remove_tree(gitdir)
    return nil, why
  end
  for _, dir in ipairs({ "/objects/info", "/objects/pack", "/refs/heads", "/refs/tags" }) do
    local ok, why = Fs.mkdirs(gitdir .. dir)
    if not ok then return undo(nil, why) end
  end
  -- What the file system keeps is tried, as git tries it: a browser's keeps no mode.
  local file = gitdir .. "/config"
  local wrote, wtrouble = Fs.write(file, "", FILE_MODE)
  if not wrote then return undo(nil, wtrouble) end
  local before, _ = sys.lstat(file)
  local mode = if before ~= nil then before.mode & 0x1FF else FILE_MODE end
  local set, _ = sys.chmod(file, mode ~ 0x40)
  local after, _ = sys.lstat(file)
  local modes = set == true and after ~= nil and (after.mode & 0x1FF) == (mode ~ 0x40)
  if modes then
    local put_back, _, mode_errno = sys.chmod(file, mode)
    if not put_back then return undo(nil, Failure.system(mode_errno, file)) end
  end
  local config = "[core]\n\trepositoryformatversion = 0\n\tfilemode = " .. tostring(modes) ..
    "\n\tbare = false\n\tlogallrefupdates = true\n"
  local linked, _ = sys.symlink("config", gitdir .. "/link")
  if linked then
    local gone, gtrouble = Fs.remove(gitdir .. "/link")
    if not gone then return undo(nil, gtrouble) end
  end
  -- A web page's program can make a link, but the page keeps none once it ends: git would call it deleted.
  if not linked or Wasm.here then config = config .. "\tsymlinks = false\n" end
  -- A file system that folds case finds the file by another spelling.
  local folded, _ = sys.lstat(gitdir .. "/CoNfIg")
  if folded ~= nil then config = config .. "\tignorecase = true\n" end
  wrote, wtrouble = Fs.write(file, config, FILE_MODE)
  if not wrote then return undo(nil, wtrouble!) end
  -- HEAD last: a directory without one is no repository yet.
  wrote, wtrouble = Fs.write(gitdir .. "/HEAD", "ref: " .. ref .. "\n", FILE_MODE)
  if not wrote then return undo(nil, wtrouble!) end
  local repo, otrouble = Late.open(top, { plain = true })
  if repo == nil then return undo(nil, otrouble) end
  return repo
end

--- Makes a copy of the repository at `url` (`https://host/owner/repo.git`)
--- at `path`, as `git clone` does: its branches as `refs/remotes/origin/*`,
--- `origin` in the config, and the branch its HEAD names, or
--- `opts.branch`, checked out. `path` must not exist, or be an empty
--- directory. A failure takes out what it made there, but not directories
--- above it. A repository with no commit yet gives an empty one that names
--- its `origin`. It runs nothing the
--- repository holds: no hook, no filter. A repository with a submodule, or
--- whose attributes ask for a filter, is refused once its files are to be
--- written, as [`Repo.fast_forward`] refuses it.
---
---     local repo = assert(Git.clone("https://github.com/owner/name.git", "name",
---       { depth = 1, timeout_ns = Clock.seconds(60) }))
---     print(repo.worktree)
-- TODO: a submodule is an empty directory once checkout_tree takes a gitlink of a new worktree, as git leaves it.
function Git.clone(url: string, path: string, opts: Git.CloneOptions): (Git.Repo) | (nil, Failure)
  local quoted = config_quoted(url)
  if quoted == nil then return refuse("a remote's URL holds a control character") end
  local branch = opts.branch
  if branch ~= nil and (branch == "" or not valid_ref("refs/heads/" .. branch)) then
    return refuse("not a branch name: " .. branch)
  end
  local top, trouble = absolute_new(path)
  if top == nil then return nil, trouble end
  local there, _ = sys.lstat(top)
  if there ~= nil then
    if there.kind ~= "dir" then return refuse(top .. " exists and is not a directory") end
    local inside, itrouble = Fs.list(top)
    if inside == nil then return nil, itrouble end
    if #inside > 0 then
      return refuse(top .. " exists and is not empty; remove it first if a clone stopped half way left it")
    end
  end
  local empty, etrouble = Git.init(top, branch)
  if empty == nil then return nil, etrouble end
  local function undo(_: nil, why: Failure): (nil, Failure)
    if there == nil then
      local _, _ = Fs.remove_tree(top)
    else
      local inside, _ = Fs.list(top)
      for _, name in ipairs(inside or {}) do
        local _, _ = Fs.remove_tree(top .. "/" .. name)
      end
    end
    return nil, why
  end
  local one = if branch ~= nil then "refs/heads/" .. branch else "HEAD" end
  local function fetched(refs: {string}): (Git.Fetched) | (nil, Failure)
    return empty:fetch(url, refs, {
      headers = opts.headers, timeout_ns = opts.timeout_ns, classical = opts.classical, carrier = opts.carrier,
      limits = opts.limits, remote = "origin", depth = opts.depth, script = opts.script, sent = opts.sent,
    })
  end
  local file = empty.gitdir .. "/config"
  --- Writes `origin` in the config, `which` the branches to fetch from it, and `short` as a branch that follows it.
  local function configured(which: string, short: string): (true) | (nil, Failure)
    return change_config(file, function(text: string): string
      return text .. '[remote "origin"]\n\turl = ' .. quoted .. "\n\tfetch = " ..
        config_quoted("+refs/heads/" .. which .. ":refs/remotes/origin/" .. which)! .. "\n" .. upstream(short)
    end)
  end
  local got, ftrouble = fetched(if opts.depth ~= nil then { one } else { one, "refs/heads/*" } end)
  if got == nil then
    -- A repository with no commit has no HEAD to bring, and no branch.
    if one ~= "HEAD" or ftrouble.errno ~= 0 or ftrouble.code ~= nil then
      return undo(nil, ftrouble)
    end
    local all, _ = fetched({ "refs/heads/*" })
    if all == nil or next(all.refs) ~= nil then return undo(nil, ftrouble) end
    local set, strouble = configured("*", "main")
    if not set then return undo(nil, strouble) end
    local repo, otrouble = Late.open(top, { plain = true })
    if repo == nil then return undo(nil, otrouble) end
    return repo
  end
  local ref = if branch ~= nil then "refs/heads/" .. branch else got.head end
  if ref == nil then
    return undo(refuse(url .. " says no branch of its HEAD: name the branch to check out"))
  end
  local short = ref:gsub("^refs/heads/", "")
  local brought = if opts.depth ~= nil then short else "*" end
  local set, strouble = configured(brought, short)
  if not set then return undo(nil, strouble) end
  -- Only where the clone has the branch: with a depth it is not brought beside another.
  if got.head ~= nil and (opts.depth == nil or got.head == ref) then
    local marked, mtrouble = Fs.write(empty.gitdir .. "/refs/remotes/origin/HEAD",
      "ref: refs/remotes/origin/" .. got.head:sub(#"refs/heads/" + 1) .. "\n", FILE_MODE)
    if not marked then return undo(nil, mtrouble) end
  end
  local wrote, wtrouble = Fs.write(empty.gitdir .. "/HEAD", "ref: " .. ref .. "\n", FILE_MODE)
  if not wrote then return undo(nil, wtrouble) end
  local repo, otrouble = Late.open(top, { plain = true })
  if repo == nil then return undo(nil, otrouble) end
  local moved, mvtrouble = repo:fast_forward(got.refs[one]!)
  if moved == nil then return undo(nil, mvtrouble) end
  return repo
end

--- The config `text` with `key` of `section` set to `quoted`: in place of
--- the last line that sets it, else in a section at the end. A text with a
--- line that ends in a backslash, which may go on in the next, is only
--- added to, and so is one whose last setting shares its section's line.
local function with_setting(text: string, section: string, key: string, quoted: string): string
  local lines: mut {string} = {}
  local within = false
  local at: integer? = nil
  for line in text:gmatch("[^\n]*\n") do
    lines[#lines + 1] = line
    local rest = line
    if line:find("^%s*%[") ~= nil then
      local named, after = line:match("^%s*%[%s*([%w.-]+)%s*%](.*)$")
      within = named ~= nil and named:lower() == section:lower()
      rest = after or ""
    end
    local set = rest:match("^%s*(%a[%w-]*)")
    if within and set ~= nil and set:lower() == key:lower() then
      at = if rest == line then #lines else nil end
    end
  end
  local setting = "\t" .. key .. " = " .. quoted .. "\n"
  if at ~= nil and lines[at] ~= nil and text:find("\\\r?\n") == nil then
    lines[at] = setting
    return table.concat(lines)
  end
  return text .. "[" .. section .. "]\n" .. setting
end

--- Sets `name` (`user.email`) to `value` in the config file at `path`,
--- which is made where it is missing, as `git config` does: a file that an
--- `[include]` below the setting names may still say otherwise. An open [`Git.Repo`] keeps the config it
--- was opened with.
function Git.set_config(path: string, name: string, value: string): (true) | (nil, Failure)
  local section, key = name:match("^(%a[%w-]*)%.(%a[%w-]*)$")
  local quoted = config_quoted(value)
  if section == nil or key == nil then
    return refuse("not a name with a section and a key: " .. name)
  end
  if quoted == nil then
    return refuse("a value with a control character does not fit in a config file")
  end
  return change_config(path, function(text: string): string
    return with_setting(text, section!, key!, quoted!)
  end)
end

--- What the config `files` name on the file system that git obeys, with
--- what each includes: for a caller that keeps others from writing it.
--- Every `includeIf` is followed, whether its condition holds now or not,
--- since a branch switched to later may make it hold. `files` are read as
--- git reads them, one that is not there passed over; where nil, they are
--- the system's (GIT_CONFIG_SYSTEM, else /etc/gitconfig and Homebrew's) and
--- the user's own. What GIT_CONFIG_COUNT or a command line sets is not read.
--- A line git would refuse is passed over, and what the rest names is
--- given all the same. Refused are a file past 1 MiB and a path under the
--- home of an account that is not found (`~name/`).
---
---     local paths = assert(Git.config_paths({ ".git/config" }))
---     for _, dir in ipairs(paths.hooks) do print("hooks are run from " .. dir) end
function Git.config_paths(files?: {string}): (Git.ConfigPaths) | (nil, Failure)
  local asked: mut {string} = {}
  for _, list in ipairs(if files ~= nil then { files } else { system_config_files(), user_config_files() } end) do
    for _, file in ipairs(list) do
      asked[#asked + 1] = file
    end
  end
  local config: Config = {}
  local named: IncludeNames = { files = {}, seen = {} }
  local included: IncludeCount = { files = 0 }
  for _, file in ipairs(asked) do
    if named.seen[file] ~= 0 then
      if named.seen[file] == nil then named.files[#named.files + 1] = file end
      named.seen[file] = 0
      local text, why = config_text(file)
      if text == nil then return nil, why end
      if text ~= false then
        local ok, trouble = parse_config(text, config, { file = file, depth = 0, included = included, named = named })
        if not ok then return nil, trouble end
      end
    end
  end
  local hooks: mut {string} = {}
  for _, dir in ipairs(config["core.hookspath"] or {}) do
    local at = config_path(dir)
    if at:sub(1, 1) == "~" then
      return refuse("core.hooksPath under the home of an account that was not found: " .. dir)
    end
    if at ~= "" then hooks[#hooks + 1] = at end
  end
  return { files = named.files, hooks = hooks, worktrees = config["core.worktree"] or {} }
end

return Git
