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
--- - `clone <url> [dir]` copies a repository, and checks out its default branch or `--branch`. `--depth N` brings the
---   newest N commits only. It runs nothing the repository holds: no hook, no filter.
--- - `init [dir]` makes an empty one.
--- - `status` lists what changed. `diff [path...]` prints the changes since the last commit, staged or not, as `git diff
---   HEAD` does. `log` prints the commits, newest first.
--- - `add <path>...` stages files, and `.` all that changed here. `commit -m <message>` commits what is staged, and `-a`
---   first stages each tracked file that changed. It runs no hook and signs nothing, whatever the config says.
--- - `switch <branch>` goes to another branch, and `switch -c <branch>` makes one. It is refused while a tracked file has
---   changes.
--- - `fetch [origin [branch...]]` brings the remote's new commits, `pull` also merges them (`--rebase`: puts yours on
---   top), and `push [origin [branch]]` sends yours. A push never drops a commit of the remote: there is no `--force`.
--- - `pr` pushes the branch and opens a pull request for it, and prints its address. Its title and text are the last
---   commit's, or `--title` and `--body`.
--- - `config [--global] user.name <name>` and `user.email` say who commits.
---
--- GitHub takes a push, and shows a private repository, only with a token: `GITHUB_TOKEN` or `GH_TOKEN` in the
--- environment. It goes to github.com and api.github.com alone. A fine-grained token
--- (https://github.com/settings/personal-access-tokens/new) needs "Contents" and "Pull requests", read and write, on the
--- repositories you choose.
---
--- In a browser no page can speak git's protocol with github.com, so there the same commands use GitHub's API, and a
--- clone brings the newest commit alone unless `--depth` asks for more ([`cosmic.github_carrier`]). A program does all
--- this with [`cosmic.git`] and [`cosmic.github`].
---
--- Not here: tags, stash, a merge with conflicts to solve, submodules, and files a filter changes (Git LFS).
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "clone, commit, push and open a pull request, with no git installed",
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
        ["--branch"] = { value = "name", aliases = { "-b" }, about = "the branch to check out" },
      },
    },
    init = {
      usage = "[options] [dir]",
      about = "make an empty repository",
      spec = {
        ["--initial-branch"] = { value = "name", aliases = { "-b" }, about = "the name of its first branch",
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
        ["--oneline"] = { about = "one line for each" },
      },
    },
    add = { usage = "<path>...", about = "stage files" },
    commit = {
      usage = "[options]",
      about = "commit what is staged",
      spec = {
        ["-m"] = { value = "text", aliases = { "--message" }, about = "the message; given again, a further paragraph" },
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
      spec = { ["-u"] = { aliases = { "--set-upstream" }, about = "taken as git takes it: the remote is always origin" } },
    },
    pr = {
      usage = "[options]",
      about = "push the branch and open a pull request",
      spec = {
        ["--title"] = { value = "text", about = "its title: the last commit's first line where not given" },
        ["--body"] = { value = "text", about = "its description: the rest of that commit's message where not given" },
        ["--base"] = { value = "branch", about = "the branch to merge into: the remote's default where not given" },
        ["--draft"] = { about = "open it as a draft" },
      },
    },
    config = {
      usage = "[options] <user.name|user.email> <value>",
      about = "say who commits",
      spec = { ["--global"] = { about = "for every repository of yours" } },
    },
  },
}

return command
