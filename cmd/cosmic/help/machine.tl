--- `cosmic machine`: runs programs for a client that asks by messages ([`cosmic.machine`]). It reads requests from
--- standard input and writes what happens to standard output, one JSON object per line, until its input ends. A user
--- interface starts it, in a web page or on this machine.
---
--- If you pass a file, it is the machine's disk: a volume ([`cosmic.volume`]), created if it does not exist. Programs
--- have it at `/machine`, their home and the directory they start in. Without a file, they have the files of the
--- directory where the machine was started. On a computer, only the machine opens the file, and gives its files to the programs: no
--- other program, and no second machine, can open it meanwhile.
---
--- The disk can also be that of a machine on another computer: `cosmic machine tcp://mack:5640 sh`. The programs run here, and have that
--- disk at `/machine`. The services in `/dev/machine` and `/srv` are those of the machine here. On the other computer, a program of the
--- machine there offers its disk on the tailnet: `mount /dev/machine/tailnet /net/tailnet; echo 'serve /dev/machine/disk 5640' > /net/tailnet/ctl`. The address is a `tcp://`, `ws://` or `wss://` URL, or
--- `unix:PATH` for a socket, such as one that ssh forwards. A file with such a name is `./unix:PATH`. An address that gives all files of a machine, as `--serve` does, works too.
---
--- - Both machines can run at the same time. Each sees what the other changes, and they keep each other out of a database as two programs do, but
---   the machine here cannot open a database that is in WAL mode.
--- - What was read once is kept here, in memory. A write goes to the other computer at once, and waits for it.
--- - If the connection ends, each call for a file fails until the other machine is there again. If the network only falls silent, calls wait. A file that was open to write then
---   has to be opened again.
--- - The machine here has no `dump`, and does not start if nobody answers at the address in 30 seconds.
--- - Who can connect to the disk can read and write all of it, also the programs that run there.
---
--- If words follow the file, they are the first program: `cosmic machine home.db windows.tl` runs `cosmic windows.tl`, and ends
--- with its status. The program has your terminal, or what else the standard input, output and error of the machine are
--- ([`Machine.console`]): `cosmic machine home.db sh` is a shell there, and `cosmic machine home.db serve.tl` can be a service of
--- systemd. Options come before the file, and `--` comes before a program that starts with one: `cosmic machine home.db -- -e 'print(1)'`.
---
--- If the first of these words has a `/`, does not end in `.tl` and names an executable file, it is the first program itself, such as one that `cosmic build` made:
--- `cosmic machine home.db /opt/notes serve`. A path that does not start with `/` begins in `/machine`.
---
--- The machine runs until the first program ends. It passes SIGTERM, SIGINT and SIGHUP to that program and its process group, and then
--- waits for it, however long that takes. Then the commands of its service `cmd` and what is left in that process group end. A program
--- in a process group of its own goes on, unless the program that started it ends it. If you start the machine from
--- a terminal, that terminal sends Ctrl-C to the program itself. The machine then passes on SIGTERM and SIGHUP, but no SIGINT, and only to the program, and
--- what the program left in the background goes on.
---
--- With `--screen`, the client is a screen for what programs draw by the service `draw`: `cosmic machine --screen home.db windows.tl`. Then standard output
--- has only what they draw, and standard input what the person does there ([`Machine.host`]). The first program reads nothing, and what it writes goes to
--- standard error. Once standard input ends, a program that draws has 5 seconds to store its state and end, and another one is killed
--- (status 137). A signal ends the programs, and then the machine.
---
--- The machine has services, and mounts none of them. A program mounts what it wants, for itself and those that it starts. Their sockets are in three places:
---
--- - `/srv` has those that programs of the machine serve with [`Service.run`]: `mount /srv/notes /n/notes`.
--- - `/dev/machine` has those that the machine itself gives: `mount /dev/machine/prog /prog`.
--- - `/dev/machine/host` has what is the computer's. On a computer, these are all its files, with its sockets. `/home/ann/plan.md` is also
---   `/dev/machine/host/home/ann/plan.md`, and what has no such name is not a file of this computer, such as the disk. In a page, these are the services of the
---   computer that it has (`--service`): `mount /dev/machine/host/notes /n/notes`.
---
--- On a computer, the sockets in `/srv` are those of the folder `/dev/machine/srv`. If the computer has files in `/srv`, they stay there, and come first: if
--- one has the name of a service, the service is only in `/dev/machine/srv`. A program that looks for a service at a
--- path of its own, such as `ps` at `/prog`, finds it after you mount it there. The machine itself gives these:
---
--- - `keys`: the keys of the machine ([`cosmic.factotum.srv`]), without the secrets. `mount /dev/machine/keys /mnt/factotum; cat /mnt/factotum/README`
---   tells how to use them. `cosmic agent` mounts them there itself.
--- - `disk`: the files of the disk alone, as a disk for another machine, if its file is on this computer. Not in a page or an app whose machine has no `--keys`.
--- - `dump`: the disk as it was at earlier times ([`cosmic.volume.srv`]), if there is a disk. A program makes a snapshot:
---   `mount /dev/machine/dump /n/dump; { echo >&0; cat; } <> /n/dump/new`. The machine makes none by itself. No snapshot has the files in `~/.cache`.
--- - `prog`: each program that runs ([`cosmic.proc.srv`]): `mount /dev/machine/prog /prog; cat /prog/1/status`.
--- - `cmd`: starts commands ([`cosmic.child.srv`]). Its usual place is `/cmd`.
--- - `draw`: draws on the screen of the client ([`cosmic.draw.srv`]), with `--screen` or without a first program. Its usual place is `/dev/draw`.
--- - `unix`: connects to the Unix sockets of this computer ([`cosmic.net.unix.srv`]), but not in a page or an app. Its usual place is `/net/unix`.
--- - `tailnet`: joins a tailnet and controls that ([`cosmic.tailscale.srv`]), but not in a page or an app whose machine has no `--keys`. The next paragraphs tell more.
--- - `net`: the network of the machine as files ([`cosmic.net.srv`]), its tailnet included, where it has `tailnet`. Programs need it only to dial by files.
---
--- A machine can be in a tailnet, as a node of its own ([`cosmic.tailnet.member`]). It needs no Tailscale on this computer, and does not use one that is there:
---
---     mount /dev/machine/tailnet /net/tailnet
---     echo 'up name=desk' > /net/tailnet/ctl
---     cat /net/tailnet/login                      where you approve the machine, if it has no auth key
---     cosmic fetch http://mack:8000/
---     echo 'serve notes 5640' > /net/tailnet/ctl  offers the service /srv/notes to the other machines
---
--- - All programs then reach the other machines by their names, with http, https and `mount tcp://mack:5640 /n/mack`. A program that cosmic did not make reaches them
---   if it uses the proxy in `https_proxy` and `http_proxy`. If this computer has a proxy for plain HTTP, the plain HTTP of all programs goes there and not to the tailnet.
--- - What is not in the tailnet goes by the network of this computer, or by the machine that `exit` chose.
--- - The next start joins again by itself. The keys of the node are beside the other keys of the machine, in `keys.db`. `logout` deletes them.
--- - The machines with no `--name` have the same keys, so one of them at a time is the node. The others join when it ends. Until then, `status` says so, and
---   their programs have only the network of this computer.
---   A machine with a name is a node of its own, and asks for that name.
--- - `serve` takes the name of a service in `/srv` or the path of a socket. With `/dev/machine/cmd`, the other machines can run programs as you.
---
--- A program has a service of this computer by its path: `mount ~ann/.local/state/cosmic/srv/notes.sock /n/notes`. In a machine with a
--- disk, `~` alone is the disk. A machine with no disk that starts in another one has the services of that one, but for `draw`. With `--serve` it
--- has its own, also its keys.
---
--- `cosmic machine --name lab services.tl` starts the machine `lab`. It owns the directory `~/.local/state/cosmic/machines/lab`, which is made
--- if it does not exist, and all words are the first program:
---
--- - `disk.db` is its disk.
--- - `keys.db` has its keys. They are not yours: a new machine has none.
--- - `srv` is the folder `/srv` of its programs, and `dev` has the sockets in `/dev/machine`. A machine with no name has temporary ones.
---
--- Other programs of this computer have the services of the machine there: `mount ~/.local/state/cosmic/machines/lab/srv/notes /n/notes`. You
--- can also link a socket of this computer into the folder:
--- `ln -s ~/.local/state/cosmic/srv/claude.sock ~/.local/state/cosmic/machines/lab/srv/claude`. Delete the directory to delete the machine.
---
--- The name is no boundary: the programs have your rights. They also have your variables, but for `XDG_CONFIG_HOME` and `XDG_STATE_HOME`. A
--- machine with a name that starts in a machine without a disk sends its requests through that one's proxy, which puts its keys in
--- too. In a machine with a disk, no other one with a disk can start, so none with a name. A program that is left in the background goes on
--- after the machine ends, and keeps the name of its service.
---
--- A client can give the machine a person's key for a host. Programs then send `key:HOST` in an authorization header,
--- and the machine puts the key there as the request leaves. The key is in no file and no variable.
---
--- On a computer, the programs of a machine with no `--name` can also use your own keys in the same way, and add one for a host that has none
--- ([`cosmic.factotum.srv`]). They are in `~/.config/cosmic/keys.db`, which you alone can read. The requests of all
--- programs go through the proxy that puts the keys in, but for those to this computer itself. If this computer has a proxy for plain HTTP, only the https requests do, and a host in `no_proxy`
--- gets no key.
---
--- `mount /dev/machine/keys /mnt/factotum; echo github.com > /mnt/factotum/signin; cat /mnt/factotum/signin` signs you in to GitHub: it shows a code to enter at
--- GitHub's page, and ends when you are signed in. Programs then send `key:api.github.com` in place of the token. A machine
--- that starts after that has it in `GITHUB_TOKEN`, if you set no other credential of GitHub.
---
--- With `--encrypted`, only the key opens the disk, and a new disk is created with that key. The key is 32 random
--- bytes that the client writes to standard input before the first request. An existing disk that is not encrypted is
--- refused.
---
--- With `--keys <file>` and a disk, the service `keys` has the keys in the database `file`, and not your own keys of this computer:
--- `cosmic machine --screen --keys keys.db home.db windows.tl`. An app uses this. Other programs of this computer do not get these keys.
---
--- The database is always encrypted then, because the programs may be able to read the file. Its key is 32 random bytes that the client
--- writes to standard input, after the key of the disk if the disk is encrypted. The machine does not start if the key does not open
--- the file.
---
--- No file of that service deletes a key. To delete one, the app starts `cosmic machine --encrypted --keys keys.db` while the machine
--- runs. It writes the key of the database, and then the line `{"id":"1","delete":"HOST"}` ([`cosmic.factotum.page`]).
---
--- `--serve <name>` also gives all files of the machine to your other programs, as the service with that name: its disk and all
--- files of this computer, by the paths that its programs have ([`cosmic.fs.srv`]). A service in `/dev/machine` or `/srv` is a folder with its files there, and not a
--- socket: with the machine at `/n/laptop`, `bind /n/laptop/dev/machine/prog /prog` has its programs. The name can also be the path, with a `/`, of a socket, such as `./laptop.sock`. It cannot be on the disk of a machine. Who
--- can connect to the socket can run programs as you, by the files of `cmd`.
--- [The guide](../../../doc/guides/file-service.md#serve-the-files-you-have) says how another computer has the files over ssh.
---
--- `--page <port>` gives the page of use.cosmic.as at `http://localhost:PORT`, until a signal arrives. It prints the address
--- where you sign in with a passkey. `cosmic docs page` describes it.
---
--- `--service <name>` gives the page the service `NAME` of this computer ([`Service.run`]), also with `--name`, at `/dev/machine/host/NAME`, and may be repeated.
--- The page has no other service. It can also be the path, with a `/`, of a socket that speaks 9P2000.L, such as `./notes.sock`. That
--- has the name of its file without `.sock`. `--service /cmd` gives the page the commands of this command, as `cmd`: the page can then run any program
--- with your rights. `--service /net/unix` gives it the Unix sockets of this computer, as `unix`: it can then connect to each one that you
--- can connect to. A service gets a name of the page's session as the name of its caller ([`Directory.At`]), and the page
--- cannot choose another.
---
--- `--keys <file>` without a disk runs no programs. It gives a web page the keys in the database `file` by messages ([`cosmic.factotum.page`]).
--- `keys.mjs` starts it, in a part of the page that no program of the page can read. With `--encrypted`, the key of the file is the first
--- 32 bytes of standard input.
--- @public

local Flags = require("cosmic.flags")

--- Returns the index of the first word after the file, for the first program. With `--name` there is no file. Returns nil if there is none.
local function own_words(argv: {string}, from: integer): integer?
  local slot = from
  local named = false
  while argv[slot] ~= nil and argv[slot]!:sub(1, 1) == "-" and argv[slot] ~= "--" do
    local word = argv[slot]!
    named = named or word == "--name" or word:sub(1, 7) == "--name="
    slot = slot + (if word == "--encrypted" or word == "--screen" or word:find("=", 1, true) ~= nil then 1 else 2 end)
  end
  if named then
    if argv[slot] == "--" then slot = slot + 1 end
    return if argv[slot] ~= nil then slot else nil end
  end
  if argv[slot] == "--" then return if argv[slot + 2] ~= nil then slot + 2 else nil end end
  local first = argv[slot + 1]
  if first == nil or (first:sub(1, 1) == "-" and first ~= "--") then return nil end
  return if first ~= "--" then slot + 1 elseif argv[slot + 2] ~= nil then slot + 2 else nil end
end

local command: Flags.Command = {
  about = "run programs for a client, by messages",
  usage = "[--encrypted] [--screen] [--serve <name>] [--page <port> [--site <url>] [--service <name>]...] [--keys <file>] [--name <name> | <file>] [<word>...]",
  examples = {
    { line = "", about = "serve one client over standard input and output" },
    { line = "home.db", about = "the same, with the files of the machine in home.db" },
    { line = "home.db sh", about = "a shell in the machine, in your terminal" },
    { line = "home.db serve.tl", about = "run serve.tl there, until it ends or a signal arrives" },
    { line = "--screen home.db windows.tl", about = "run windows.tl there, for a client that shows what it draws" },
    { line = "--screen --keys keys.db home.db windows.tl", about = "the same, with your keys in the encrypted keys.db" },
    { line = "tcp://mack:5640 sh", about = "a shell here, with the disk of the machine that serves it at that address" },
    { line = "--serve laptop home.db", about = "serve one client, and give your other programs all files of the machine, as the service laptop" },
    { line = "--name lab services.tl", about = "run services.tl in the machine lab, which has a disk, keys and services of its own" },
    { line = "--page 8100", about = "give the page of use.cosmic.as at http://localhost:8100" },
    { line = "--page 8100 --service notes", about = "the same, and the page has the service notes of this computer" },
  },
  rest = own_words,
  spec = {
    ["--encrypted"] = { about = "the disk is encrypted, or the file of --keys if there is no disk: its key is the first 32 bytes of standard input" },
    ["--screen"] = { about = "the client shows what programs draw: standard output and input are its screen, and not those of the first program" },
    ["--keys"] = { value = "file", about = "the encrypted database of your keys; without a disk, serve it to a web page and run no programs" },
    ["--name"] = { value = "name", about = "the machine with this name, with a disk, keys and services of its own; takes no file" },
    ["--page"] = { value = "port", integer = { min = 1, max = 65535 }, about = "give the page of use.cosmic.as at this port" },
    ["--site"] = { value = "url", default = "https://use.cosmic.as", about = "where the files of the page are, for --page" },
    ["--serve"] = { value = "name", about = "give all files of the machine to your other programs, as the service with this name or at the path of a socket" },
    ["--service"] = { value = "name", about = "a service for the page, by its name or the path of its socket; /cmd for commands, /net/unix for Unix sockets (repeatable)" },
  },
}

return command
