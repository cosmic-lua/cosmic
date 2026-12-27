# desktop

The page at https://use.cosmic.as: a desktop in a browser tab whose terminal runs cosmic. `cosmic desktop` serves it from
the cosmic's own file; here is what publishes it for a server of plain files, and what tests it.

- `../cmd/cosmic/static/desktop/` is the page, which a cosmic carries. Its `host.mjs` and its `worker_http.mjs` are links to those of `core/wasm`.
- `programs.sh` makes its program in `out/`, which is not kept here: cosmic, as `core.wasm` and its database in parts of 256 KB. The pages a start reads lie in the first parts,
  so the page starts with those and loads the rest behind the prompt; a program that reads a part before it has come
  fetches it. Any server of plain files will do: no part of a file is ever asked for.
- `/docs`, `/errors`, `/guides` and `/help` are pages to read, one for each name: `/docs/cosmic.csv`, `/errors/nil_not_allowed`,
  `/guides/sql`, `/help/test`. They are there at once, with no script and no desktop, and with `.md` after the address each is
  Markdown. [`cmd/cosmic/pages.tl`] makes them of the database that a cosmic carries: `cosmic desktop` as they are asked for,
  `programs.sh` as files. [`tests/pages.cjs`] tests them.
- `../cmd/cosmic/tabos/` is the tab's own node, its store and the sites of the tailnet: `cosmic desktop --node`, which the page starts.
  Its files lie in the browser's private storage, encrypted from the first visit. The key lies beside them, in
  the file `key`, or, once `cosmic desktop lock` has run, sealed by a passkey ([`lock.js`]) in the file `lock`. So a lock changes these two alone. A store
  from before this that no passkey locks is not opened: the page offers to start over.
- [`chat.js`] is the talk in the window of `open chat`: it runs `cosmic agent rpc` and gives it what you write. An app, [`apps/chat.tl`], has the whole window below the title, and yours takes its place as that of any window does. It follows `/dev/windows/ID/session` and hears what else happens there (`tells` in chat.js lists that). `New` opens another chat, `open chat` the last one again, and `/clear` has the agent begin anew in the same one.
  The box is the page's ([`message.js`]), and the app only places it: so what the person writes stays whatever the app does, and what they send there is what auto mode hears. [`tests/whose.cjs`] tests it.
  `ask` shows a question there with buttons or a form. It waits for nobody: what the person presses is their next message, and
  the question is kept in the window's folder until they say something. The list in its bar holds the models that
  `cosmic agent model` names. The one that is picked answers the next message, and new chats and the terminals' prompts from then on. [`tests/models.cjs`] tests it.
- [`prompt.js`] has a terminal's prompt take plain words for the agent beside commands, once there is a key. The shell says whose
  a line is ([`whose.tl`]) before it is entered, and the sign of the prompt shows it. Only what a person enters at the shell's own
  prompt may go to the agent: no line for a program, for a hidden question or for a text that goes on. With it
  goes the end of what the terminal showed since the last one.
- `read -s NAME` in the shell and [`cosmic.terminal`] in a program ask for a secret: while they have the stream `hidden:` open, the terminal has its field for a password,
  and what is typed there goes to the program alone, not to the text, the history or an agent. [`tests/secret.cjs`] tests this.
- [`agent.js`] is what `cosmic agent` may see and do at the desktop. The network is the boundary, for every program and whoever started it: `connect` in `kernel.js`
  has the person say yes to a host before the first connection there, and the page asks before an agent opens a site. `cosmic agent` alone has the hosts of its models
  unasked, and with the keys that the tab keeps: what an agent starts spends none. A redirect that a program meets is asked about too, once for each host that leads elsewhere,
  as the browser does not say where; but what `git` or a token asks of GitHub's API follows it unasked, a push too, as to a repository with a new name. No command is refused to an agent. Auto mode is on until `cosmic desktop hosts auto off`: the
  agent's own program, in whose memory no snippet writes, has a small model weigh each site and host by what the person wrote ([`agent_auto.tl`]), and the person is asked
  where that is not sure. Apps, pages and the programs that the person starts have no such judge, nor has a host that the person
  said no to. The page tells the model what the person wrote by a way of its own (`wrote` in `agent.js`), and nothing else that is said in a chat counts as that. In a stored desktop, its decisions in a chat have the button "Was this wrong?":
  a dialog, which no agent reads, moves or styles, shows all that would go to the owner of the store, sealed as `cosmic desktop feedback` is, and nothing goes before the person sends it. A yes of the person's is for every program: the secret `hosts` keeps
  it, `cosmic desktop hosts` shows and forgets them, and another network has none of them. A site that leads elsewhere by a redirect is followed
  only to a host with a yes; where a site's own scripts and links go is the site's. In the tab it is free: files, repositories,
  windows, terminals. What was in a file before it changed it stays in `.old/`, but for what git and the programs keep
  for themselves, and the chat has an Undo. A tailnet, a
  WireGuard relay and `cosmic tailscale serve on` ask the same way, as they bring a network in. A key is typed by the person alone. Nothing here looks for keys in
  what a window holds: an agent reads what is printed as it is, so a secret goes in where it is not shown.
  [`cmd/cosmic/tabos/desktop.tl`] offers all this as an MCP server, whose description tells a session where it runs, the calls, which are
  written there once, as types with their descriptions, and the lines that print what is there: the windows, the files, the keys. It holds none of that itself, so it is
  the same in every window and at each turn, and the provider reads a session from its cache.
- All use the desktop by the same calls (`open`, `draw`, `shell`, `agent`, … in [`agent.js`]): an agent as
  the MCP server `desktop`, a terminal as `desk CALL NAME=VALUE`, an app as `Ui.desk(call, args)`, and any program at the
  socket `/run/desktop.sock`. Each has an agent's rights there, and no more. [`events.js`] holds what happens,
  which `/dev/events` tells. A window that moved is told once it rests, with who moved it: the person, a program or the desktop's own
  layout. One that is put where it stands already is no event, so a program that lays out windows by one rule comes to rest.
- [`windows.js`] gives each window as files, `/dev/windows/ID/ctl` and `body`, with the same rights, and no call does what they do:
  `grep -l TODO /dev/windows/*/body`, `echo close > /dev/windows/k7f2/ctl`, `echo place 50% 0 50% 100% > /dev/windows/$WINDOWID/ctl`, where `$WINDOWID` is the
  terminal's own. Where something runs in a window, its row says what (`runs`), and `echo stop > …/ctl` ends it, as Ctrl-C does, or Stop
  in the title line of the window, which is there while an agent works or once a line has run for a second. `asks` stands there while the agent waits for an answer. What is written to the `body` of an editor or a
  drawing takes the place of its text, which `echo save > …/ctl` keeps, and `/dev/events` has a line for each thing that happens:
  `cosmic check > /dev/windows/k7f2/body`, `cat /dev/events | grep opened`
  (a file that is written from it is itself a thing that happens). A browser that cannot pause a program (JSPI) has none of them.
- A window with a talk in it has three more. `/dev/windows/ID/draft` has the notes that wait to be sent there ([`comment.js`]), and is only read. `/dev/windows/ID/session` gives a line of JSON for each message, as `cosmic agent show --json`
  prints it, then each as it comes ([`session.js`]); that of a closed chat ends. What is written to `in` is one message to the agent there:
  `git diff | cat - ask.txt > /dev/windows/k7f2/in`. It begins with what wrote it, "From a line in a terminal" or the program: a script or a pipe may hold an agent's words, so auto mode does not take it as the person's.
- `/dev/windows/ID/settings` has a line for each setting of a window, which [`cosmic/settings.tl`] writes, reads and checks. A window says what it has by
  `w.settings()`, and an app by [`cosmic/ui.tl`]'s `settings`: an editor has `wrap` and `numbers`, a chat has `model`. What a new window begins with
  is in `~/.config/cosmic/settings`, as `editor: wrap off`, `*.md: numbers on` or `NAME: size 20` for the app `NAME`; `agent: model haiku` there is what
  `cosmic agent model` keeps. What was set of an editor or an app stays with its window. [`tests/settings.cjs`] tests this.
- The desktop has one setting of its own there, `desktop: layout columns`, or `free`, where windows stand as they are put. One function says where each window stands,
  of whatever kind it is ([`cmd/cosmic/tabos/layout.tl`]), and [`layout.js`] puts it there, whenever one opens, closes, comes to the front or is dragged. It keeps no state but where each window is.
  [`tests/layout.cjs`] tests this.
- Each window has the setting `tag`: commands with a `;` between two, of which the page makes a row of buttons under the title. A button shows the
  whole command that it enters, with the name of the window's file for `$file` ([`cmd/cosmic/tabos/line.tl`]), and it runs in the folder of that file. An
  editor is saved first. The
  word `Settings` opens the file of the window's settings. `+` in the title bar has the person type the row of that window. A piece such as `open files` that names a window
  or an app opens it with no terminal. [`tests/tags.cjs`] tests this. A
  piece that the shell's prompt would take for words, or that begins with `✦`, has a star on its button and goes to the chat that the person wrote to last ([`tags.js`]). What is selected
  or lit goes with it, or else the window's name. On a phone the row is one line above the bar, which opens as a list with Run or Send in each row. [`tests/taglist.cjs`] tests this.
- A press beside the windows opens the menu of the desktop ([`menu.js`]), which stands below the list of windows on a phone. [`cmd/cosmic/tabos/menu.tl`] says what it holds: the commands of
  `desktop: tag`, the desktop's windows, and the person's apps. No window has to stay: with none, the desktop is bare but for a button that opens the menu, and is so again after a reload. Only the first start of a desktop, and one that leaves something out,
  as with `?plain`, open a terminal by themselves. [`tests/menu.cjs`] tests this.
- A program writes in the bars: a line to `/dev/windows/ID/bar` stands beside the title of that window, and one to `/dev/bar` in the desktop's own bar ([`bar.js`]), which is there only while
  it holds a text. There each window has a text of its own, by the `WINDOWID` of the program or the agent that wrote it, until the window closes or the page is loaded again. A program without a window, as `desktop.tl`, has one until it
  ends. [`tests/bar.cjs`] tests this with a clock.
- [`net.js`] gives the tailnet as files: `grep -l '"online":true' /net/peers/*/status` lists the machines that are there, to open `/net/peers/neo/tcp/8080` connects
  to that port of `neo`, and to open `/net/listen/8000` waits for the next machine that calls. The first goes the way of any other connection, with its question
  for an agent, and to listen asks once for each port, whoever does. `cosmic tailscale` alone joins and leaves. [`tests/net.cjs`] tests this beside a real tailnet.
- `desktop.tl` in the home directory is a program of the person's that runs for as long as the desktop is open ([`startup.js`]): it starts once the
  command line has loaded, and again when the file changes, and what it prints goes to the log. A version that the checker refuses does not run, and the one before goes on. It has the rights of any program there. `/dev/keys` ([`keys.js`])
  gives it the keys that it asks for, as events of the kind `key`. A start with `?plain`, or after two that failed, leaves it out. [`tests/startup.cjs`] tests this.
- `/dev/clipboard` ([`clipboard.js`]) is the clipboard of the person's computer: what is written there is copied, and a read gives what they copied last. The page asks
  only where the browser wants a press of theirs first; of several copies, the newest alone waits for it. Auto mode reviews an agent's read as it does a connection. [`tests/clipboard.cjs`] tests this.
- `open.tl` in the home directory has the person's rules of what a text opens, by [`cosmic/open.tl`]. The page runs it as any program, once and after each
  change, and hands what it prints to [`cmd/cosmic/tabos/meant.tl`], where those rules come before its own. One gives a file, a site, a line for the prompt, or words
  in the line for a message; the page runs and sends none of them unasked. [`tests/open.cjs`] tests this.
- A window keeps what is its own in `.local/share/windows/ID`: the sessions of its agent, and, once it is closed, what it showed. So a closed
  chat or terminal, or a text that was not saved, is still in `/dev/windows`, with `"open":false` in its `ctl`, until `rm -r /dev/windows/ID`
  removes it with that folder. An agent and an app close and remove windows as the person does, with no question. One whose change cannot be kept, such as an app's, stays open at `close`; `rm -r` drops it. Of a window that an agent opened for itself (`yours`), only what was not saved or sent is kept. `open ID` opens it again. A window that only shows a file leaves nothing.
- A page that an agent draws shows what is in it, and stands still: it runs no scripts, and neither does an HTML file. What moves, or answers
  a press, is an app. A link asks the person each time, unless its host has a yes. A site of the tailnet or the tunnel then opens in its window, and any other
  in a tab of the browser. What is not in
  the page, or does not fit, is told to the agent. It has the look of the desktop, whose variables every page of
  a file can use, and so has a page that uses them or has no style.
- An app is Teal alone: the file `apps/NAME.tl`, a program that says what its window shows by [`cosmic/ui.tl`]. [`views.js`]
  runs it and draws that, from a closed list of parts, so no markup, style, address or script of the app's comes to the page: its window needs no
  wall, and works in every browser. The program has an agent's rights, whoever wrote it: the person is asked for each host, and
  what was in a file before it changed it stays in `.old/`. A lock or `cosmic desktop download` starts it again. Apps open again with
  the desktop, unless the address has `?plain` or the last two starts did not last, and are there again at the start after.
  [`apps/tasks.tl`] here is one, and [`tests/apps.cjs`] tests all this.
- An app may draw on a canvas ([`Ui.surface`]). The page hands the canvas to the program's worker, where [`surface.js`] draws what the
  program says, from a closed list, so a frame waits for nothing that the page does. [`apps/plot.tl`] plots a CSV file with it, and
  [`tests/surface.cjs`] tests it.
  With WebGPU the app may give a shader as well, which [`shader.js`] draws in the same worker. It reaches the bytes of its app alone. The one
  thing that nothing keeps it from is to hold the graphics card, which all windows share, for one frame; it is not drawn again after that.
  [`apps/darkroom.tl`] changes the colors of a photo so, and [`tests/shader.cjs`] tests it.
- [`doc/guides/desktop-apps.md`] tells a person and an agent how to write and replace apps, and what else of the desktop they can change.
- `language.js` keeps one `cosmic lsp` for each project with a `.tl` file that a person types in, in any app's editor. It shows what a build would
  refuse, in place and in a list, and `hints.js` the names that fit and the help of a name. Both are read at the first key, so no start waits for them.
- The windows of files, of machines and of the log are such apps as well, [`apps/files.tl`], [`apps/machines.tl`] and [`apps/log.tl`], and so is what shows a picture, a text or Markdown, [`apps/view.tl`], and what edits one, [`apps/edit.tl`], one program for each file, which the page carries. A file [`apps/files.tl`] on the desktop takes its
  place, and `edit apps/files.tl` begins with the one that the page carries; without that file it is back. A changed app is run beside the
  program that the window has, and takes its place once it shows something. What is typed stays. One that does not work leaves the window as it
  was, which says why. The window of files and that of search run before they are opened, but not
  on a phone, so that its window shows at once: the person's own too. [`tests/files.cjs`] tests this.
  No app is special: what one may open (`opens` in [`app.js`]) is the same for each, whoever wrote it, and a site there is asked about by `reach` in
  [`agent.js`], as each connection of a program is. [`tests/same.cjs`] tests this. To make another
  window such an app, write it in `apps/`, link it in the page's `apps/`, and name it in `OWN` of [`app.js`].
- Cmd-F, or Ctrl-F, finds words in the window in front ([`find.js`]). It marks them by the browser's highlight API, so nothing in the window
  changes, and it finds what is out of sight. A page in a frame looks in itself, with the same code. With Shift it is the window of search,
  [`apps/search.tl`], over all windows and files: an app that reads the windows from the desktop's own server. [`tests/find.cjs`] tests both.
- Cmd-A, or Ctrl-A, selects the text of the window in front alone ([`frames.js`]). In a field it is the field's; at an empty prompt or message, or pressed again, it is what
  stands above. A page in a frame that has the focus selects its own. [`tests/all.cjs`] tests this.
- A time in a Markdown file, as RFC 3339 writes it with its zone, shows how long ago it was ([`times.js`]). A hover or a press shows it
  whole. [`tests/times.cjs`] tests this.
- No content policy stops every connection of a page: a `link` connects ahead, and so does Chromium before it goes to another
  address. So [`frame.html`] makes the page of a file or of an agent anew, from the elements and attributes that it knows to load nothing, under a
  policy that lets no script run. [`tests/wall.cjs`] holds the ways out; it needs Playwright's `chromium` channel, as its headless shell connects
  ahead for no page.
- A window that is drawn again does not flash: the page before stays below the new one, seen but `inert`, until [`frame.html`] tells
  that the new one is painted, for 2 seconds at most. A page of another site leaves at once. The canvas of an app whose program is another now
  stays in the same way. [`tests/smooth.cjs`] looks at the screen for it.
- `picture` gives the agent an image of a window, or of the whole desktop, with what the pen drew over it. The page copies itself into an SVG
  image and draws that ([`picture.js`]). The page of a file or of an agent makes its own picture in its frame.
  The site of a machine gives none. A page may be written with components, `<c-card title="…">…</c-card>`: a file
  `components/NAME.html` of the person's or an agent's, or one of those in [`cmd/cosmic/tabos/components.tl`].
- [`comment.js`] puts buttons beside words that the person selects in a window. Open is there where the words name something, and goes by the
  same rules as a click. Run enters one line in a terminal, in the folder of the file or of the line that printed it ([`cmd/cosmic/tabos/line.tl`]);
  several stand at the prompt, to be read first. Comment opens a line for a remark, with the words and where they are from: Add, or Ctrl and Enter, keeps it as a note, and Send,
  or Enter, sends it with all the notes that wait. This is the one place to write to an agent. A chat has no message field: at the foot of its window stands Comment, or Write where nothing is lit, and
  Send all where notes wait. Typing in a chat opens the line too, and it stands below the text there. On a phone it is at the foot of the screen in every window. The keyboard opens only in the
  press itself, so the line opens first and then learns what it is on. A message that is left stays in its chat, which then says Edit message. [`tests/compose.cjs`] (a phone) and
  [`tests/composewide.cjs`] test this. The notes stand below the talk too, and go with its next message; its title line says how many
  wait, and the words that they are on are marked. The one who gets them is the agent whose words or window it is, or else the one that the person wrote to last, and the line can
  name another. `LINE | comment WORDS` sends what a line prints, `tell WINDOW WORDS` sends words, and `send` the notes. A script's `tell` says that it is one, and none
  sends the notes, as they are the person's word. A page in a frame tells by itself what is selected in it, so there is no Run
  for it.
- One piece of the text in the window in front is lit, so that a remark has a place with nothing selected ([`light.js`]). A scroll moves the light: it is on the first line at the top, on the
  last at the end, and a third of the way down between them. In a text too short to scroll the wheel or a finger moves it by itself. A press has it jump there, in the size that it has, and
  a press on it takes less: the block, the line, which is a sentence in prose, the name or the word, and then the block again. The microphone and Comment take what is lit where nothing is selected;
  Open goes by the name under the press. On a phone their buttons stand at the foot of the window for whatever is lit, and else beside what was pressed. Run is not there for a line of prose. At the end of a terminal or a chat, where new text comes, nothing is lit until a scroll or a press, and a tap in a terminal is for the keyboard there.
  [`cmd/cosmic/tabos/pieces.tl`] says what the pieces are: a block is lines with none empty between them, 8 at most, a paragraph, an item of a list, a row of a table, or a command with its output.
  `open.tl` can name more, by a pattern each, take the place of these or take them away. In an editor nothing is lit: a press on what is selected there selects the next larger piece
  ([`sizes.js`]). A page in a frame has none of this. [`tests/light.cjs`], [`tests/lightphone.cjs`] and [`tests/sizes.cjs`] test it.
- [`marks.js`] is the pen: the button in a title bar, the one in the corner of the sky, or `open pen`. The person draws and types over a
  window or the whole desktop, and all of it is one SVG file, `marks.svg`. A mark on a window has its id as `data-window` and
  moves with it; one on its text has `data-scroll` too, and scrolls with it, but does not follow words that go to another line as the window
  changes its width. In a terminal it lies in the text that scrolls, where the browser moves both as one and Cmd-F finds a note too.
  [`cmd/cosmic/tabos/marks.tl`] reads and writes the file, and gives each mark a title in
  words, such as `a ring around "n4" in window 2 (a.tl), line 5`, so that a program or an agent with no eyes knows what is meant.
  While the pen is out, two fingers, or Ctrl and the wheel, show the desktop up to six times as large, and the pen draws finer.
  They may write the file too: the page draws a short list of shapes from it, and none of its markup. A new mark is added to the end of what
  is there; the eraser writes the file anew, with those shapes alone. [`tests/marks.cjs`] tests this.
- [`hear.js`] takes what the person says after a press on the microphone, and the words come into the line while they are said, to be
  read before they are sent. On an iPhone the browser's own recognition hears it, by Apple. A computer hears by itself where its browser lends pages a graphics chip
  ([`voice.js`]). Anything else has no microphone here.
- What a computer hears by is loaded only when the person presses "Load" in the chat, some 300 MB: Cohere Transcribe 2 Nano, from Hugging Face, and ONNX Runtime, which runs it.
  The program of that runtime is not in the page, so [`voice-worker.js`] runs it only if it has the sum that `voice.js` names, as with every file. It reads what was said last
  again each 0.3 s, as Earshot (github.com/rjwittams/earshot) does, so a word may still change after it is shown.
  [`tests/voice.cjs`] plays the worker, and [`tests/voice-chip.cjs`] measures the real one, by hand.
- `cosmic agent key github` signs in by the code of cosmic's GitHub App ([`cosmic.agent.github_sign_in`]). github.com lets no page read its
  answers, so the Worker of [`sign_in/relay.tl`] passes them on; it holds no secret and keeps nothing. The token lasts 8 hours, and the tab's own program makes the next one
  when one is needed. A program holds a word in place of it, which becomes the token on the way to api.github.com alone. [`tests/git.cjs`] tests this.
- "Sign in with OpenRouter" in a chat with no key opens that site beside the desktop, and asks for the code it shows. The key
  made of it goes to the store as a typed one does.
- Several agents work at once, each in a chat (`open agent`) with sessions of its own, as two programs
  cannot write one database. Six work at a time, and they write 40 messages
  to one another before the person must do something for them, as each costs money. So an app writes to an agent only after the
  person pressed a button in it, Enter in a field, or Send in a message, one `agent` or `tell` for each press, which [`views.js`] tells. The program of a chat ends a minute after its last turn, until the next.
- [`look.js`] lays the file `desktop.css` over the style. It is off while the page asks something, so that no style changes
  what a question looks like, and at the address with `?plain`.
- On a phone ([`phone.js`]) one window has the whole screen. Its title bar lies at the bottom, with a button that counts the windows. That
  button, or a tap on the bar, lists them, and a swipe along the bar goes to the next one. Under a terminal lies a row of buttons ([`taps.js`]):
  what the last hint offers and the lines entered last, or, after a tap on a file, a site or a line, what can be done with it, as [`cmd/cosmic/tabos/tap.tl`] says.
  Each button shows the whole line that it enters. [`tests/phone.cjs`] and [`tests/taps.cjs`] test this.
- [`cmd/cosmic/tabos/meant.tl`] alone says what a text names: a file or a folder that is there, `FILE:LINE:COLUMN`, a site, or an app.
  `open`, `edit`, the `open` of an agent, a tap on a phone, and a click with Cmd or Ctrl ([`taps.js`]) all ask it. A name is read first in
  the folder where the line ran that printed it, or in that of the file that shows it, then in the home directory. [`tests/meant.cjs`] tests this.
- The microphone in a phone's bar ([`speak.js`]) shows what is heard on a sheet, where the person corrects it. It goes to the agent when they
  press Send, and nowhere before. What is selected, or lit, as they press the microphone stands above it, and goes along as a quote with its file and line, to the agent of that terminal or chat, or to the chat that they wrote to last, which the sheet names. An installed page of an older iOS refuses the recognition,
  and the sheet then says so. [`tests/speak.cjs`] plays the recognition: no test has the real one.
- `cards.mjs` draws the previews that chat apps show for each address, from [`cmd/cosmic/tabos/story.tl`]; `site.tl` runs it, and draws none that is there.
- [`frames.js`] is what each window has, whatever it shows: its place, its id, and how it is moved and closed. [`shape.js`] keeps the windows as
  they stand, and those that were closed, and brings them back.
- [`store.js`] runs the worker of cosmic that has the store open. [`questions.js`] is
  what the person is asked about it, and about a tailnet that a link leads to, and how they report that auto mode was wrong.
- [`sites.js`] is the windows of sites, of files and of drawn pages, each in a frame.
- [`carry.js`] is `cosmic desktop download`, which the person alone may run: a cosmic for every system (`launcher.bin` holds its
  cores) with the desktop in it, as the file `desktop/state.sealed`. [`cmd/cosmic/tabos/carry.tl`] makes and opens it, and says
  what comes along. Files, windows and the keys of models do; the sign-in to GitHub, the keys of the
  tailnet's node, the cookies of its sites and the leave to read a site do not. The page that such a file serves names it in
  `data-carries`, and asks for its key where the browser has no desktop at that address.
- A file keeps its time and its inode number from one program to the next, so `git status` and a build read few of them twice. What a build left (its tool,
  its verdicts) goes to the next program as well: the person's to the person's, each agent's to its own. The person's is on the disk too, beside
  the store and sealed by a key that comes from the store's ([`built.js`]): the first program that builds after a reload reads it. An agent's is in the page's
  memory, so a reload drops it. A tool or a verdict that code of the person's own build changed stays with the rest: `cosmic cache clean` drops it.
- A browser keeps several desktops side by side ([`desks.js`]), each in a directory of its own, with its files, keys and lock, and one tab at a time has
  it. `/#ID` opens one, `/#new` makes another, and `/#open`, or an id that the browser does not have, brings one from the store. The plain address opens
  the only one, or has the person pick. `cosmic desktop list` lists them.
  A page from before this erases every desktop but the one it opens: do not take the site back to a version without `desks.js`. [`tests/desks.cjs`] tests this.
- `cosmic desktop store` keeps the desktop, sealed, at the server of [`store/`](store/README.md), for the person's other devices. [`cmd/cosmic/tabos/store.tl`]
  makes the keys, seals, sends and fetches; the page asks for the passkey, whose secret opens the key of the stored desktop, and carries the requests.
  A desktop has an id of 4 letters, the same on each device. Each passkey is called by that id, when and on what it was made; the locked page
  says which passkey it takes, and `cosmic desktop store` which one opens the stored desktop.
  What comes along is what `cosmic desktop download` takes. It saves once a minute at most, where files or keys changed, and when the page goes out of sight. At
  its start a stored desktop asks for a newer save, and takes it where nothing changed here; otherwise the person says which one goes on, and
  the files that the other one changed since the last common save go in a folder. [`tests/store.cjs`] tests it with the server itself.
- `cosmic desktop status` in the tab says which version runs, whether the site has a newer one, and how the lock, the networks and the store stand, and what runs in
  each window; `cosmic desktop update` loads the newer one, and asks first where that ends something. `doing` in `app.js` says what runs, for all of these;
  the shell of a terminal tells it of its jobs (`&`). A version is the folder that the site's page names, and `programs.sh` writes the commit in the program.
  [`cmd/cosmic/tabos/commands.tl`] reads both.
- The desktop measures itself. [`measure.js`] notes what happens and how long it takes: starts, programs, requests, windows, slow frames and keys,
  what jumps, errors by their place in the code. Every ten seconds [`cmd/cosmic/tabos/measure.tl`] keeps that in `measure.db`, a SQLite database of its own
  beside the files, whose size has a limit. `desk measure` shows where the time went, and `desk measure sql='SELECT …'` asks for anything else; agents and
  apps have the same call. It holds no line that was typed, no name of a host or a file, but for the person's own programs and apps, and no text of an error, and it stays in this browser:
  `cosmic desktop download` and `cosmic desktop store` leave it out. A program of the person's, a file `.tl`, tells of itself by [`cosmic.measure`], through the file `/dev/measure` that [`program.js`] takes for it. To measure one thing more, call `event` or `time` there with words of the code's own. [`tests/measure.cjs`] tests it.
- `bin/cosmic desktop/dev.tl` serves the desktop of this tree at http://localhost:8088 while a person edits it, after a boot with `-Dboot-cores=all`. A saved
  stylesheet takes the place of the old one, any other file of the page loads it again, and so does a module of Teal, which is compiled
  and put in the program once all that were saved compile: under two seconds from a save to a prompt. What does not compile is shown on the page. A box on the page
  keeps notes in `notes.jsonl` here. It needs no `programs.sh` and no Node.
  [`tests/dev.cjs`] tests it, by hand, as it edits the tree.
- `serve.mjs` serves the page at http://127.0.0.1:8090. `site.tl` lays out the site.
  [`_redirects`] beside the page says which file answers an address, for Cloudflare, `serve.mjs` and `cosmic desktop`. The workflow [`desktop.yml`] does both on main, and puts
  the site at use.cosmic.as where the tests pass ([`cloudflare/`](cloudflare/README.md)); no one publishes by hand.
  A mend elsewhere in cosmic goes up with the next of these, once a day, or when someone starts the workflow.
- [`sw.js`] keeps a whole version for a start with no network. To end it in every browser that has it, publish
  [`sw-off.js`] in place of `sw.js` at the root: each start with a network asks for it, and it drops what was kept.
- `tests/` drive the page with Playwright: `node desktop/tests/run.mjs`, after a boot with `-Dboot-cores=all` and `programs.sh`. The workflow
  runs them on each pull request that changes the desktop, and a train waits for them. A test that fails beside others runs once more alone.

A link can bring the key to join a tailnet with ([`invite.js`]):
`https://use.cosmic.as/#auth-key=KEY`, and for a control server of your own `&login-server=https://headscale.example.com`,
with `&control-key=mkey:…` where that server does not let a page read its key. The page names the server and asks first.
What follows the `#` reaches no server, and the page takes it out of the address bar at once; the browser's history may
still hold it, so make a key that serves once and ends soon. [`tests/exit.cjs`] tests the link and the exit node.
`https://use.cosmic.as/#invite=CODE`, which `cosmic desktop store invite NAME` makes, offers to store the desktop.
`https://use.cosmic.as/invite` opens the window that asks for one.
`https://use.cosmic.as/try/cosmic.csv.decode` opens that example of the docs in an editor, and nothing runs until the person
says so. Where the desktop is open in another tab, that one takes it.

`cosmic wireguard up home.conf --relay=wss://relay.example.com/` brings up a tunnel to a plain WireGuard peer, with a
tailnet or without one. A browser sends no UDP, so `cosmic wireguard relay` has to run on a machine that reaches the
peer (`--origin` names this page). The relay sees only what WireGuard encrypted. A host goes to the tailnet, then to the
tunnel where a peer's `AllowedIPs` holds its address, then to the exit node. The names and addresses of a tailnet that
the tab is on go to it alone, and those of the config's `DNS` domains to the tunnel alone. A tunnel that takes most
addresses is one for everything: while it is not up, nothing goes another way, until `cosmic wireguard down`. Not so are
the hosts of agents' models, what an agent's programs fetch from the public, which never reach the tunnel, and api.github.com with the
sign-in: those go by the browser. The config and the token lie with the node's keys, where no program reads them.
[`tests/wireguard.cjs`] tests it.

[`_redirects`]: ../cmd/cosmic/static/desktop/_redirects
[`agent.js`]: ../cmd/cosmic/static/desktop/agent.js
[`agent_auto.tl`]: ../cmd/cosmic/agent_auto.tl
[`app.js`]: ../cmd/cosmic/static/desktop/app.js
[`apps/chat.tl`]: apps/chat.tl
[`apps/darkroom.tl`]: apps/darkroom.tl
[`apps/edit.tl`]: apps/edit.tl
[`apps/files.tl`]: apps/files.tl
[`apps/log.tl`]: apps/log.tl
[`apps/machines.tl`]: apps/machines.tl
[`apps/plot.tl`]: apps/plot.tl
[`apps/search.tl`]: apps/search.tl
[`apps/tasks.tl`]: apps/tasks.tl
[`apps/view.tl`]: apps/view.tl
[`bar.js`]: ../cmd/cosmic/static/desktop/bar.js
[`built.js`]: ../cmd/cosmic/static/desktop/built.js
[`carry.js`]: ../cmd/cosmic/static/desktop/carry.js
[`chat.js`]: ../cmd/cosmic/static/desktop/chat.js
[`clipboard.js`]: ../cmd/cosmic/static/desktop/clipboard.js
[`cmd/cosmic/pages.tl`]: ../cmd/cosmic/pages.tl
[`cmd/cosmic/tabos/carry.tl`]: ../cmd/cosmic/tabos/carry.tl
[`cmd/cosmic/tabos/commands.tl`]: ../cmd/cosmic/tabos/commands.tl
[`cmd/cosmic/tabos/components.tl`]: ../cmd/cosmic/tabos/components.tl
[`cmd/cosmic/tabos/desktop.tl`]: ../cmd/cosmic/tabos/desktop.tl
[`cmd/cosmic/tabos/layout.tl`]: ../cmd/cosmic/tabos/layout.tl
[`cmd/cosmic/tabos/line.tl`]: ../cmd/cosmic/tabos/line.tl
[`cmd/cosmic/tabos/marks.tl`]: ../cmd/cosmic/tabos/marks.tl
[`cmd/cosmic/tabos/meant.tl`]: ../cmd/cosmic/tabos/meant.tl
[`cmd/cosmic/tabos/measure.tl`]: ../cmd/cosmic/tabos/measure.tl
[`cmd/cosmic/tabos/menu.tl`]: ../cmd/cosmic/tabos/menu.tl
[`cmd/cosmic/tabos/pieces.tl`]: ../cmd/cosmic/tabos/pieces.tl
[`cmd/cosmic/tabos/store.tl`]: ../cmd/cosmic/tabos/store.tl
[`cmd/cosmic/tabos/story.tl`]: ../cmd/cosmic/tabos/story.tl
[`cmd/cosmic/tabos/tap.tl`]: ../cmd/cosmic/tabos/tap.tl
[`comment.js`]: ../cmd/cosmic/static/desktop/comment.js
[`cosmic.agent.github_sign_in`]: ../cosmic/agent/github_sign_in.tl
[`cosmic.measure`]: ../cosmic/measure.tl
[`cosmic.terminal`]: ../cosmic/terminal.tl
[`cosmic/open.tl`]: ../cosmic/open.tl
[`cosmic/settings.tl`]: ../cosmic/settings.tl
[`cosmic/ui.tl`]: ../cosmic/ui.tl
[`desks.js`]: ../cmd/cosmic/static/desktop/desks.js
[`desktop.yml`]: ../.github/workflows/desktop.yml
[`doc/guides/desktop-apps.md`]: ../doc/guides/desktop-apps.md
[`events.js`]: ../cmd/cosmic/static/desktop/events.js
[`find.js`]: ../cmd/cosmic/static/desktop/find.js
[`frame.html`]: ../cmd/cosmic/static/desktop/frame.html
[`frames.js`]: ../cmd/cosmic/static/desktop/frames.js
[`hear.js`]: ../cmd/cosmic/static/desktop/hear.js
[`invite.js`]: ../cmd/cosmic/static/desktop/invite.js
[`keys.js`]: ../cmd/cosmic/static/desktop/keys.js
[`layout.js`]: ../cmd/cosmic/static/desktop/layout.js
[`light.js`]: ../cmd/cosmic/static/desktop/light.js
[`lock.js`]: ../cmd/cosmic/static/desktop/lock.js
[`look.js`]: ../cmd/cosmic/static/desktop/look.js
[`marks.js`]: ../cmd/cosmic/static/desktop/marks.js
[`measure.js`]: ../cmd/cosmic/static/desktop/measure.js
[`menu.js`]: ../cmd/cosmic/static/desktop/menu.js
[`message.js`]: ../cmd/cosmic/static/desktop/message.js
[`net.js`]: ../cmd/cosmic/static/desktop/net.js
[`phone.js`]: ../cmd/cosmic/static/desktop/phone.js
[`picture.js`]: ../cmd/cosmic/static/desktop/picture.js
[`program.js`]: ../cmd/cosmic/static/desktop/program.js
[`prompt.js`]: ../cmd/cosmic/static/desktop/prompt.js
[`questions.js`]: ../cmd/cosmic/static/desktop/questions.js
[`session.js`]: ../cmd/cosmic/static/desktop/session.js
[`shader.js`]: ../cmd/cosmic/static/desktop/shader.js
[`shape.js`]: ../cmd/cosmic/static/desktop/shape.js
[`sign_in/relay.tl`]: sign_in/relay.tl
[`sites.js`]: ../cmd/cosmic/static/desktop/sites.js
[`sizes.js`]: ../cmd/cosmic/static/desktop/sizes.js
[`speak.js`]: ../cmd/cosmic/static/desktop/speak.js
[`startup.js`]: ../cmd/cosmic/static/desktop/startup.js
[`store.js`]: ../cmd/cosmic/static/desktop/store.js
[`surface.js`]: ../cmd/cosmic/static/desktop/surface.js
[`sw-off.js`]: ../cmd/cosmic/static/desktop/sw-off.js
[`sw.js`]: ../cmd/cosmic/static/desktop/sw.js
[`tags.js`]: ../cmd/cosmic/static/desktop/tags.js
[`taps.js`]: ../cmd/cosmic/static/desktop/taps.js
[`tests/all.cjs`]: tests/all.cjs
[`tests/apps.cjs`]: tests/apps.cjs
[`tests/bar.cjs`]: tests/bar.cjs
[`tests/clipboard.cjs`]: tests/clipboard.cjs
[`tests/compose.cjs`]: tests/compose.cjs
[`tests/composewide.cjs`]: tests/composewide.cjs
[`tests/desks.cjs`]: tests/desks.cjs
[`tests/dev.cjs`]: tests/dev.cjs
[`tests/exit.cjs`]: tests/exit.cjs
[`tests/files.cjs`]: tests/files.cjs
[`tests/find.cjs`]: tests/find.cjs
[`tests/git.cjs`]: tests/git.cjs
[`tests/layout.cjs`]: tests/layout.cjs
[`tests/light.cjs`]: tests/light.cjs
[`tests/lightphone.cjs`]: tests/lightphone.cjs
[`tests/marks.cjs`]: tests/marks.cjs
[`tests/meant.cjs`]: tests/meant.cjs
[`tests/measure.cjs`]: tests/measure.cjs
[`tests/menu.cjs`]: tests/menu.cjs
[`tests/models.cjs`]: tests/models.cjs
[`tests/net.cjs`]: tests/net.cjs
[`tests/open.cjs`]: tests/open.cjs
[`tests/pages.cjs`]: tests/pages.cjs
[`tests/phone.cjs`]: tests/phone.cjs
[`tests/same.cjs`]: tests/same.cjs
[`tests/secret.cjs`]: tests/secret.cjs
[`tests/settings.cjs`]: tests/settings.cjs
[`tests/shader.cjs`]: tests/shader.cjs
[`tests/sizes.cjs`]: tests/sizes.cjs
[`tests/smooth.cjs`]: tests/smooth.cjs
[`tests/speak.cjs`]: tests/speak.cjs
[`tests/startup.cjs`]: tests/startup.cjs
[`tests/store.cjs`]: tests/store.cjs
[`tests/surface.cjs`]: tests/surface.cjs
[`tests/taglist.cjs`]: tests/taglist.cjs
[`tests/tags.cjs`]: tests/tags.cjs
[`tests/taps.cjs`]: tests/taps.cjs
[`tests/times.cjs`]: tests/times.cjs
[`tests/voice-chip.cjs`]: tests/voice-chip.cjs
[`tests/voice.cjs`]: tests/voice.cjs
[`tests/wall.cjs`]: tests/wall.cjs
[`tests/whose.cjs`]: tests/whose.cjs
[`tests/wireguard.cjs`]: tests/wireguard.cjs
[`times.js`]: ../cmd/cosmic/static/desktop/times.js
[`Ui.surface`]: ../cosmic/ui.tl
[`views.js`]: ../cmd/cosmic/static/desktop/views.js
[`voice-worker.js`]: ../cmd/cosmic/static/desktop/voice-worker.js
[`voice.js`]: ../cmd/cosmic/static/desktop/voice.js
[`whose.tl`]: ../internal/shell/whose.tl
[`windows.js`]: ../cmd/cosmic/static/desktop/windows.js
