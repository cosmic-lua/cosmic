--- `cosmic git <command>`: clone a repository, change it, commit, push and open a pull request on GitHub, with no git
--- installed. The commands are git's, with the words git takes for the common case, and work on any git repository.
---
---     cosmic git clone https://github.com/owner/name
---     cd name
---     cosmic git switch -c fix-typo
---     cosmic git diff
---     cosmic git commit -a -m "Fix a typo"
---     cosmic git pr
---
--- - `clone <url> [dir]` copies a repository and checks out its default branch or `--branch`. `--depth N` brings only
---   the newest N commits. It runs nothing the repository holds: no hook, no filter.
--- - `init [dir]` makes an empty repository.
--- - `status` lists what changed. `diff [path...]` prints the changes since the last commit, staged or not, as
---   `git diff HEAD` does. `log` prints the commits, newest first.
--- - `add <path>...` stages files, and `.` stages all that changed here. `commit -m <message>` commits what is
---   staged, and `-a` first stages each tracked file that changed. It runs no hook and signs nothing, whatever the
---   config says.
--- - `switch <branch>` goes to another branch, and `switch -c <branch>` makes one. `switch` refuses to run while a
---   tracked file has changes.
--- - `fetch [origin [branch...]]` brings the remote's new commits, and `pull` also merges them (`--rebase` puts yours
---   on top). `push [origin [branch]]` sends yours. A push never drops a commit on the remote: there is no `--force`.
--- - `pr` pushes the branch, opens a pull request for it, and prints its address. Its title and text come from the
---   last commit, or from `--title` and `--body`.
--- - `config [--global] user.name <name>` and `user.email` say who commits.
---
--- GitHub takes a push, and shows a private repository, only with a token: `GITHUB_TOKEN` or `GH_TOKEN` in the
--- environment. The token goes only to github.com and api.github.com. A fine-grained token
--- (https://github.com/settings/personal-access-tokens/new) needs "Contents" and "Pull requests", read and write, on
--- the repositories you choose.
---
--- In a browser, no page can speak git's protocol with github.com, so these commands use GitHub's API instead
--- ([`cosmic.github_carrier`]). There, a clone brings only the newest commit unless `--depth` asks for more. A
--- program does all this with [`cosmic.git`] and [`cosmic.github`].
---
--- Not here: tags, stash, a merge with conflicts to solve, submodules, and files a filter changes (Git LFS).
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "clone, commit, push and open a pull request",
  usage = "<command> ...",
  examples = {
    { line = "clone https://github.com/owner/name", about = "copy a repository" },
    { line = "switch -c fix-typo", about = "start a branch" },
    { line = "commit -a -m 'Fix a typo'", about = "commit every changed file" },
    { line = "pr", about = "push the branch and open a pull request" },
  },
  subcommands = {
    clone = {
      usage = "[options] <url> [dir]",
      about = "copy a repository",
      spec = {
        ["--depth"] = { value = "n", about = "bring the newest n commits only", integer = { min = 1 } },
        ["--branch"] = { value = "name", aliases = { "-b" }, about = "check out this branch" },
      },
    },
    init = {
      usage = "[options] [dir]",
      about = "make an empty repository",
      spec = {
        ["--initial-branch"] = { value = "name", aliases = { "-b" }, about = "name its first branch",
          default = "main" },
      },
    },
    status = { usage = "", about = "list what changed" },
    diff = { usage = "[path...]", about = "print the changes since the last commit" },
    log = {
      usage = "[options]",
      about = "print the commits, newest first",
      spec = {
        ["-n"] = { value = "n", about = "how many", integer = { min = 1 }, default = "20" },
        ["--oneline"] = { about = "print one line per commit" },
      },
    },
    add = { usage = "<path>...", about = "stage files" },
    commit = {
      usage = "[options]",
      about = "commit what is staged",
      spec = {
        ["-m"] = { value = "text", aliases = { "--message" }, about = "set the commit message; repeat for another paragraph" },
        ["-a"] = { aliases = { "--all" }, about = "stage each tracked file that changed first" },
      },
    },
    switch = {
      usage = "[options] <branch>",
      about = "go to another branch",
      spec = { ["-c"] = { aliases = { "--create" }, about = "make the branch here" } },
    },
    fetch = {
      usage = "[options] [origin [branch...]]",
      about = "bring the remote's new commits",
      spec = { ["--depth"] = { value = "n", about = "bring the newest n commits only", integer = { min = 1 } } },
    },
    pull = {
      usage = "[options] [origin [branch]]",
      about = "fetch, and merge what came",
      spec = {
        ["--rebase"] = { about = "put your commits on top of what came" },
        ["--depth"] = { value = "n", about = "bring the newest n commits only", integer = { min = 1 } },
      },
    },
    push = {
      usage = "[options] [origin [branch]]",
      about = "send your commits",
      spec = { ["-u"] = { aliases = { "--set-upstream" }, about = "accept as git does: the remote is always origin" } },
    },
    pr = {
      usage = "[options]",
      about = "push the branch and open a pull request",
      spec = {
        ["--title"] = { value = "text", about = "set the title (default: the last commit's first line)" },
        ["--body"] = { value = "text", about = "set the description (default: the rest of that commit's message)" },
        ["--base"] = { value = "branch", about = "set the branch to merge into (default: the remote's default)" },
        ["--draft"] = { about = "open it as a draft" },
      },
    },
    config = {
      usage = "[options] <user.name|user.email> <value>",
      about = "set who commits",
      spec = { ["--global"] = { about = "set for all your repositories" } },
    },
  },
}

return command
