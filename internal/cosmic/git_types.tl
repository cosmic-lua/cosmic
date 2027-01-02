--- The records of [`cosmic.git`], which re-exports each of them under the same name. They are declared here so that its
--- parts share them, in a record named [`Git`] too, as an error message names a type by it.

local type Failure = require("cosmic.failure")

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
    --- Sorted worktree files not in the index and not excluded by an ignore rule (`.gitignore`, `info/exclude`,
    --- `core.excludesFile`), named as `git status -uall` names them. A nested repository is named once, as `dir/`.
    untracked: {string}
    --- Tracked files whose changes this module cannot determine. A file's attributes may request a conversion that
    --- git runs on the way in but this module does not: a clean filter such as LFS, ident, a working-tree encoding,
    --- or a line-ending conversion of a file with a carriage return. A file is also listed here if it is larger than
    --- 256 MiB and the index does not record another size. These files are omitted from `unstaged`, and `add` refuses
    --- them.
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
    --- Maximum duration of the call. Once it passes, `add` fails with kind "timeout". `add` checks the limit before
    --- each path and each attributes rule, so reading and storing one file may finish late. In that case `add` still
    --- fails, with nothing staged.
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
    --- Commits that the store holds, and the remote may hold too. Where the store's history is cut, only the remote
    --- can tell which commits came after one of these and which are older than the cut.
    haves: {string}
    --- Whether the store holds a commit with all it reaches, so its history is not wanted.
    has_history: function(oid: string): boolean
    --- Whether the store holds an object, so it is not wanted again.
    has: function(oid: string): boolean
    --- Takes each object once, by its kind and bytes. It hashes the bytes itself instead of trusting a name, and
    --- packs each object at once so a carrier can pass them as they arrive.
    take: function(kind: Kind, data: string)
  end

  --- What a [`Carrier`] brought beside the objects it handed to [`Wanted.take`].
  record Carried
    --- With a `depth`, or where the store's history was cut before: the commits the history is now cut at.
    cut: {string}
    --- With a `depth`: the commits it was cut at, whose parents came now.
    uncut: {string}
  end

  --- Carries objects and refs to and from a remote in place of smart HTTP. This gives another way into the same
  --- repository, such as a host's own API ([`cosmic.github_carrier`]). Cosmic checks the objects it brings the same
  --- way it checks a pack from a git server.
  interface Carrier
    --- Returns the remote's refs.
    refs: function(Carrier): (RemoteRefs) | (nil, Failure)
    --- Brings the objects `wanted` asks for.
    bring: function(Carrier, wanted: Wanted): (Carried) | (nil, Failure)
    --- Returns whether the remote holds the commit `oid`, with all that it reaches. [`Repo.push`] asks this for each
    --- commit that no ref of the remote is known to reach, so that it sends only what the remote lacks.
    holds: function(Carrier, oid: string): (boolean) | (nil, Failure)
    --- Reads the objects listed in `oids` from `repo` and puts them on the remote. It then sets `update.ref` from
    --- `update.old` to `update.new`, only if the remote ref can still make that move. `oids` lists each commit after
    --- its parents, and each tree and blob after the first commit that contains it.
    send: function(Carrier, repo: Repo, oids: {string}, update: Update): (true) | (nil, Failure)
  end

  record PushOptions
    --- Sent with each request, as `Authorization`.
    headers?: {string:string}
    --- How long each of the two requests may take.
    timeout_ns: integer
    --- Reaches the remote in place of smart HTTP, with one update per push. When set, `headers`, `classical` and
    --- `timeout_ns` are left to the carrier.
    carrier?: Carrier
    --- True to allow a server that offers no hybrid ML-KEM key exchange, as [`Http.Options.classical`] does. False by
    --- default.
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
    --- Reaches the remote in place of smart HTTP. When set, `headers`, `classical` and `timeout_ns` are left to the
    --- carrier.
    carrier?: Carrier
    --- True to allow a server that offers no hybrid ML-KEM key exchange, as [`Http.Options.classical`] does. False by
    --- default.
    classical?: boolean
    --- The remote whose tracking refs a fetched branch sets: `origin` sets
    --- `refs/remotes/origin/main` for `refs/heads/main`. None are set where nil.
    remote?: string
    --- Bounds lower than the defaults for the pack the remote sends (see [`PackLimits`]). The 1 GiB limit on reading
    --- the reply still applies. As the reply arrives, it goes to an unnamed file in the store's pack directory. When
    --- kept, it is held once as one string.
    limits?: PackLimits
    --- Cuts the fetched history at this many commits from each ref, as `git fetch --depth` does. The store becomes
    --- shallow, and its `shallow` file lists the cut commits. On a shallow store, a larger depth deepens the history.
    --- Must be at least 1; nil fetches all history.
    depth?: integer
    --- Which tags the fetch also sets at `refs/tags/<name>`. `"follow"` brings each tag the remote has on a fetched
    --- object, as `git fetch` does by default. `"all"` brings every tag on the remote, as `--tags` does. `"none"`
    --- brings no tags, as `--no-tags` does. When nil, it defaults to `"follow"` with `remote` and `"none"` without
    --- it. A tag the store already has at another object stays there, and [`Fetched.held`] lists it.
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

  --- Lower pack bounds for [`Repo.index_pack`] when a caller expects less. A nil field keeps the default, and a value
  --- above the default is capped at the default.
  record PackLimits
    --- The most objects the pack may hold: 2097152 by default.
    objects?: integer
    --- The most bytes its entries may expand to: 2 GiB by default.
    inflated?: integer
    --- The most bytes of objects it may make, whole or from deltas: 8 GiB by default.
    resolved?: integer
    --- The most bytes of bases one delta chain may hold at once: 1 GiB by default.
    live?: integer
    --- The most bytes of entries kept inflated between the check pass and the resolve pass: 64 MiB by default. Each
    --- entry past this limit is inflated again, which costs time instead of memory.
    kept?: integer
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

    --- Returns the object `oid` names, or nil and a Failure.
    read: function(Repo, oid: string): (Object) | (nil, Failure)
    --- Returns true if the store holds `oid`.
    has: function(Repo, oid: string): boolean
    --- Returns the parsed commit `oid` names.
    commit_info: function(Repo, oid: string): (Commit) | (nil, Failure)
    --- Returns true if the history ends at the commit `oid`, as recorded in a shallow clone. Its parents are not
    --- followed, and [`pack`] includes all of its tree.
    cut: function(Repo, oid: string): boolean
    --- Returns the entries of the tree `oid` names, in the tree's order.
    tree: function(Repo, oid: string): ({TreeEntry}) | (nil, Failure)
    --- Returns the oid that `spec` names. `spec` may be `HEAD`, a branch or tag (`main`, `refs/heads/main`), or 4 to
    --- 40 hex digits, each followed by any number of `^`, `^N`, `~` and `~N`.
    rev: function(Repo, spec: string): (string) | (nil, Failure)
    --- Returns HEAD's commit, or false before the first commit.
    head: function(Repo): (string | false) | (nil, Failure)
    --- Returns the ref HEAD names, such as `refs/heads/main`, or false when detached.
    head_ref: function(Repo): (string | false) | (nil, Failure)
    --- Returns commits newest first by committer time, as `git log` lists them.
    log: function(Repo, opts?: LogOptions): ({Commit}) | (nil, Failure)
    --- Returns the oid of a best common ancestor of the commits `a` and `b` (each parsed as `rev` does), like
    --- `git merge-base a b`. Returns false when they share none. If several are equally good (criss-cross merges),
    --- returns the newest by committer time. A shallow clone's cut-off commits have no parents here, as in `log`.
    merge_base: function(Repo, a: string, b: string): (string | false) | (nil, Failure)
    --- Returns true if the repository is a shallow clone, as `git rev-parse --is-shallow-repository` reports.
    shallow: function(Repo): boolean
    --- Returns every file under the tree of the commit `rev` names, keyed by path from the top. Each [`TreeEntry`]
    --- has the full path (`a/b.txt`) as `name` and the `mode` of a blob (`100644`, `100755`), link (`120000`) or
    --- submodule (`160000`). Subtrees are entered, not listed.
    files: function(Repo, rev: string): ({string:TreeEntry}) | (nil, Failure)
    --- Returns what `git status -uall` reports.
    status: function(Repo): (Status) | (nil, Failure)
    --- Returns the sorted untracked paths ignored by the worktree's own `.gitignore` files, as
    --- `git ls-files --others --ignored --exclude-per-directory=.gitignore --directory` lists them. Files appear by
    --- their path from the top. Ignored directories appear whole as `dir/` and are not entered. It does not read
    --- `info/exclude`, `core.excludesFile` or global rules, and does not enter nested repositories. It reads
    --- `core.ignorecase` only from the repository's own config files, so a user's global setting changes nothing.
    ignored: function(Repo): ({string}) | (nil, Failure)
    --- Returns a unified diff of the worktree against HEAD, as `git diff HEAD` writes it. When `paths` is given, it
    --- includes only those paths and any changed paths under a given directory. Otherwise it includes all changes.
    --- Each entry has `diff --git`, any `new file mode`, `deleted file mode`, or `old mode` and `new mode` lines,
    --- `index` with abbreviated oids, and the hunks. An empty new or deleted file has no hunks. A link is diffed as
    --- the text of its target, a submodule as a `Subproject commit` line, and a binary file as
    --- `Binary files a/p and b/p differ`. A type change is a deletion followed by an addition. A name with a control
    --- byte, quote or backslash is wrapped in double quotes and C-escaped. When `core.quotePath` is true (the
    --- default), a byte past ASCII is quoted the same way. Untracked files are omitted.
    diff: function(Repo, paths?: {string}): (string) | (nil, Failure)
    --- Stages files as `git add` does. Each path, from the top of the worktree, is a file or symbolic link to record,
    --- or a missing path to record as deleted. You can pass any path `status` lists, except a nested repository. This
    --- includes a file's path where a directory or a link to one now stands. Any other directory is refused. A file
    --- larger than 256 MiB, or one that an attributes file larger than 1 MiB may apply to, is also refused. A failure
    --- leaves the index unchanged.
    add: function(Repo, paths: {string}, opts?: AddOptions): (true) | (nil, Failure)
    --- Writes the index as a tree and returns its oid.
    write_tree: function(Repo): (string) | (nil, Failure)
    --- Commits the index on top of HEAD, moves HEAD's branch (or a
    --- detached HEAD) to the new commit, and writes its reflogs.
    --- Returns the new commit's oid. Refused while git is in the middle of a
    --- merge, a cherry-pick or a revert, which git's own commit ends. No
    --- hook runs and nothing is signed.
    commit: function(Repo, opts: CommitOptions): (string) | (nil, Failure)
    --- Returns the value of the ref `name` (loose or packed): an oid, `ref: <name>` for a symbolic ref
    --- (`refs/remotes/origin/HEAD`), or false when it does not exist. Symbolic refs are not followed.
    ref_value: function(Repo, name: string): (string | false) | (nil, Failure)
    --- Returns the push URL of the remote `name` (`origin`): its last `pushurl`, else its first `url`, or nil when
    --- the config has neither. Rewrites the URL as git does: for a `url`, replaces the longest
    --- `url.<base>.pushInsteadOf` prefix with `<base>`, or else the longest `url.<base>.insteadOf`. A `pushurl` uses
    --- `insteadOf` alone.
    remote_url: function(Repo, name: string): string?
    --- Returns the fetch URL of the remote `name`: its first `url`, rewritten by the longest `url.<base>.insteadOf`
    --- prefix, or nil when the config has none.
    fetch_url: function(Repo, name: string): string?
    --- Returns a version 2 pack and its object count for the objects reached by `tips` (each parsed as `rev` reads
    --- it) and not by `haves`. Each entry in `haves` must be a commit or tag in the store. Objects that a commit in
    --- `haves` holds at the same path are omitted. The pack may still include objects that `haves` reach at another
    --- path, and it includes every object they do not reach. Objects already in a store pack are copied as stored and
    --- checked, including deltas whose base is in the new pack. All other objects are written whole.
    pack: function(Repo, tips: {string}, haves: {string}): (string, integer) | (nil, Failure)
    --- Pushes `updates` to the repository at `url` (`https://host/owner/repo.git`) over smart HTTP, as `git push`
    --- does. Reads the remote's refs, refuses any update whose `old` does not match the remote, sends the missing
    --- commits, and returns true when the remote sets every ref. Skips updates the remote already has, so retrying a
    --- push succeeds. Applies multiple updates all or none, and refuses them if the remote lacks `atomic`. Refuses a
    --- `url` containing credentials; pass them in `opts.headers`, which errors never include. Does not delete refs,
    --- push tags, follow redirects, or push to a shallow remote.
    push: function(Repo, url: string, updates: {Update}, opts: PushOptions): (true) | (nil, Failure)
    --- Fetches `refs` and their missing objects from `url` over smart HTTP (protocol version 0, no side band), as
    --- `git fetch` does. Each entry in `refs` is a full ref name, `HEAD`, a pattern `refs/heads/*` (every remote ref
    --- under `refs/heads/`), or a full commit hash; an empty list fetches `HEAD`. Refuses a ref the remote lacks, a
    --- hash the remote neither advertises nor serves (`allow-reachable-sha1-in-want`), and a `url` with credentials
    --- (as `push` does). Checks the reply, then stores the checked pack and its index under `objects/pack` as
    --- `git index-pack` does. Once stored, a pack stays because another process may have stored the same one. With
    --- `opts.remote`, updates each fetched branch's tracking ref as a forced refspec does. `opts.depth` limits
    --- history depth, `opts.tags` fetches tags, and `opts.prune` drops tracking refs for gone branches. A shallow
    --- store reports itself as shallow to the remote, and shallow commits from a shallow remote become shallow in the
    --- store too. Before moving any ref, checks that every object reachable from each tip is in the store, as
    --- `git fetch` does: objects reached by existing store refs are assumed complete, and the rest are verified (all
    --- of them if the store has no refs). If any object is missing, the pack is not kept and the remote is asked once
    --- more for everything not reached by existing refs. A failure while updating tracking refs or tags leaves
    --- earlier updates in place. A tag whose object the remote does not send (without `include-tag`) is not followed.
    --- If the store lacks any object reached by a followed tag, no tags on previously stored objects are set;
    --- `tags = "all"` asks for each.
    fetch: function(Repo, url: string, refs: {string}, opts: FetchOptions): (Fetched) | (nil, Failure)
    --- Stores `pack` (version 2 or 3, after checking its trailing checksum) with a version 2 index, and returns the
    --- number of objects. Resolves every delta and hashes every object against its bytes. Refuses the pack with
    --- nothing stored if it exceeds any lower bound in `limits`, or has:
    --- - a delta whose base is not in the pack (a thin pack, which git also refuses)
    --- - a commit, tree, or tag referencing an object held by neither the pack nor the store (except a submodule
    ---   commit or a shallow commit's parents)
    --- - a duplicate object
    --- - more than 2097152 objects
    --- - a delta chain deeper than 4095
    --- - entries that expand to more than 2 GiB
    --- - objects that total more than 8 GiB
    --- - one chain's bases holding more than 1 GiB at once
    index_pack: function(Repo, pack: string, limits?: PackLimits): (integer) | (nil, Failure)
    --- Moves HEAD's branch (or a detached HEAD) forward to the commit `rev` names, as `git merge --ff-only` does, and
    --- updates the index and worktree to match its tree. Returns the new commit's oid, or HEAD's oid if already
    --- there. Fails with nothing changed if HEAD's commit is not an ancestor of `rev`, a tracked file has staged or
    --- unstaged changes, an untracked file is in the way, a submodule changes, or another program holds the index or
    --- branch lock. Writes each worktree file beneath the worktree with [`Fs.Dir`], never through a link. Holds the
    --- index and branch locks from before the first change to the last, committing the index before the branch, as
    --- git does.
    fast_forward: function(Repo, rev: string, who?: Person): (string) | (nil, Failure)
    --- Creates the branch `name` (`refs/heads/name`) at HEAD's commit and moves HEAD to it, as `git switch -c name`
    --- does. Leaves the index and worktree unchanged, and writes both reflogs. Fails if the branch already exists or
    --- HEAD has no commit yet. The reflogs use `who`, defaulting to the committer `commit` uses.
    branch: function(Repo, name: string, who?: Person): (true) | (nil, Failure)
    --- Moves HEAD to the branch `name` and updates the index and worktree to its commit's files, as `git switch name`
    --- does. If `name` does not exist but `refs/remotes/origin/name` does, creates the branch there and sets
    --- `origin`'s branch as its upstream when the config names none. Fails under the same conditions as
    --- [`fast_forward`] (including any change to a tracked file, which git would carry over when possible), or if
    --- another worktree has the branch checked out.
    switch: function(Repo, name: string, who?: Person): (true) | (nil, Failure)
    --- Merges the commit `rev` names into HEAD's, as `git merge` does, and updates the index and worktree to the
    --- result. Returns HEAD's commit oid and the action taken: `up to date` (HEAD already has `rev`), `fast-forward`
    --- (as [`fast_forward`]), or `merge`. A merge commit has both commits as parents and the message `Merge <rev>`.
    --- Files are merged path by path: changes on one side are kept, files changed on both sides are merged with
    --- [`Diff.merge`], and additions, deletions, and mode changes are applied. When one side renames a file (same
    --- blob, or at least half its lines at a new path), the other side's change applies at the new path. Sets
    --- `ORIG_HEAD` to HEAD's previous commit, as git does. Uses `who` as the committer, defaulting to the committer
    --- `commit` uses. Holds the index and branch locks to the end, as [`fast_forward`] does. Fails with nothing
    --- changed if:
    --- - a tracked file has staged or unstaged changes
    --- - an untracked file is in the way
    --- - a submodule changes
    --- - another program holds the index or branch lock
    --- - the sides conflict (unmergeable text, a binary file, a link, or a deletion against a change); the error
    ---   lists the conflicting paths
    merge: function(Repo, rev: string, who?: Person): (string, string) | (nil, Failure)
    --- Replays commits in HEAD that the commit `onto` names lacks on top of `onto`, as `git rebase` does, keeping
    --- each commit's author and message. Moves HEAD's branch to the last commit and returns HEAD's commit and
    --- `up to date`, `fast-forward`, or `rebase`. Drops any commit whose change is already in `onto`, but keeps
    --- commits that were already empty. Follows renames as `merge` does, timestamps each commit when replayed, sets
    --- `ORIG_HEAD` to HEAD's previous commit, and writes reflogs with `rebase (finish): <branch> onto <commit>`.
    --- Fails with nothing changed under the same conditions as `merge`, when a replayed commit conflicts (the error
    --- names the commit and lists its paths), or when HEAD's commits include a merge.
    rebase: function(Repo, onto: string, who?: Person): (string, string) | (nil, Failure)
    --- Returns the repository's linked worktrees, ordered by name, as `git worktree list` lists them without the main
    --- worktree.
    worktrees: function(Repo): ({Worktree}) | (nil, Failure)
    --- Adds a linked worktree at `path`, detached at the commit `rev` names, as `git worktree add --detach path rev`
    --- does, and returns it open. Writes its metadata (`HEAD`, `commondir`, `gitdir`, and the index) under
    --- `worktrees/<name>` in the common directory, points `path/.git` to it, and writes the commit's files as
    --- [`fast_forward`] does. `path` must not exist or must be an empty directory, and fails if a worktree already
    --- uses it (prune it first). Removes any files it created on failure.
    worktree_add: function(Repo, path: string, rev: string): (Repo) | (nil, Failure)
    --- Removes the linked worktree at `path` and its files, as `git worktree remove` does. Fails if `path` is not a
    --- worktree of the repository, if the worktree is locked, or (unless `opts.force` is set) if it has untracked
    --- files or changes to tracked files.
    worktree_remove: function(Repo, path: string, opts?: RemoveOptions): (true) | (nil, Failure)
    --- Removes the files of each linked worktree whose directory is gone, as `git worktree prune` does, leaving
    --- locked worktrees intact. Returns the names of the pruned worktrees.
    worktree_prune: function(Repo): ({string}) | (nil, Failure)
  end

  --- A linked worktree, as [`Repo.worktrees`] lists it.
  record Worktree
    --- The worktree's directory name under `worktrees` in the common directory.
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

return Git
