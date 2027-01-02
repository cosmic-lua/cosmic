--- The file `README` of the conversations with agents ([`Service.readme`]).

local record Readmes
  --- The README of [`cosmic.agent.srv`].
  CONVERSATIONS: string
end

Readmes.CONVERSATIONS = [[
Conversations with agents: start one, send it texts, and read what it answers and does.

# Files

    index        a JSON object on each line for a conversation: `id`, `model`, `dir`, `state`, and `why` if the last
                 answer failed or was stopped. After the first text, `began` is its time, and `text` its first 200
                 characters
    ID/          its time is when the last text came, or when the conversation began
    clone        the `ctl` of a new conversation: each open takes an id, which the first line has. It is in the listing
                 at once. If nobody used it, it is gone when this service starts again
    archive/     the conversations that `archive` took out of the listing and of `index`. `ID/` has their files too
    ID/ctl       the settings and the commands
    ID/status    a JSON object. `state` is `idle`, `works`, `waits` while a call waits for a yes, or `paused`. `turn` is the
                 number of the last text in the log. `waiting` is how many texts wait for their turn. `loop` is
                 there while a program has `ID/loop`, and `why` if the last answer failed or was `stopped`
    ID/loop      for the program that runs the tools of `machine`, such as the window that shows the conversation. One
                 program has it at a time. If none has it when the agent needs them, this service starts one if it can.
                 `cosmic docs cosmic.agent.loop` describes the messages
    ID/body      the transcript, as Markdown. The time stands before each text for the agent and before each answer
    ID/as/NAME   a `cons` for the one called NAME, which is any name. The log has the name as `by`. A later read gives
                 the answer to the last text of that name, so writers that share a conversation do not get each
                 other's answers. Nothing checks the name
    ID/cons      takes a text for the agent, and gives the answer as it comes, then the end. The text is whole when
                 the writer closes the file or reads from it. The read fails if the answer did. A program that
                 only reads gets the answer to the last text that came by `cons`. After a new start of this service,
                 only the last text of all still has its answer there, or in `ID/as/NAME`
    ID/later     as `cons`, for a text that always waits for the end of the answer that runs. A text of `cons` goes before
                 it. A read gives the answer to the last text of both files
    ID/files/    the images of the conversation. Takes a file with any name. A text with the Markdown image link
                 `![](files/shot.png)` gives the agent that image, so write the file first. The agent gets what the
                 file has when its turn comes to the text, so give each image a new name. An image that a tool gives
                 the agent is here too, and `log` has such a link to it
    ID/log       all that happened, a JSON object on each line. It only grows, and ends as any file does. Its
                 time is that of the last line
    ID/event     a read waits until `log` has grown to N bytes, and gives {"file":"log","size":N} on a line. It ends if
                 the conversation is deleted. It tells of other files too: {"file":"status"} once that says
                 something new, and {"file":"files/NAME"} after a write of that file
    event        a read waits for the next change of a conversation, and gives {"id":ID,"op":"new"} on a line. An `op` is
                 `new`, `del`, `closed` after `archive`, `open` once a text has brought it back, or `state` when the
                 state is another one. That line has `state` as `status` has it
    confirm      the calls that wait for a yes, of all conversations: a JSON object {talk, id, name, input} on each
                 line, where `talk` is the conversation. A read then waits for the next call. Takes `allow ID CALL` and
                 `deny ID CALL WORDS`. The first answer counts. After a write, a read gives the calls that still wait
                 again

`rm -r ID` ends the answer, and deletes the conversation with its log. It cannot be undone. What the agent itself keeps
elsewhere stays.

A read of `event` or `confirm` waits, so a `grep -r` over them does not end. A conversation goes on when nobody reads. It
has one answer at a time, and more texts wait for their turn, or go to a model that works: see below.

More programs can serve the same conversations. While one gives an answer, the others show its `log`, and a text or a command
that they get fails: "in use by another run". Their `cons` has the words so far, and then fails. Their `event` tells of what
the other program did only after a program has opened another file here.

# The lines of ID/ctl

A read gives the id, then a line `NAME VALUE` for each setting that has a value. A write takes such lines too, without the
id. A setting counts from the next answer that begins, also for a text that waits.

    model NAME      who answers, such as `opus` or `claude/opus`: see below. Set it before the first text
    effort NAME     how much the agent thinks, in its own words for that
    tools WORDS     `own` is the tools that the agent brings, and `none` is no tools. `machine` is those of the
                    program that has `ID/loop`. An agent can take fewer of these words
    dir PATH        the folder where the agent works, on its own computer
    auto on|off     whether a judge, which is a model too, decides in the person's place what the agent may do. Only for a
                    model with an API, if this service has a judge. It counts at once
    budget LIMITS   the most that each answer may use: `tokens=N`, `cost=USD`, `turns=N` or `time=N`, with `s`, `m` or `h`,
                    and commas between them. An answer that goes on after `resume` begins to count again. Only for a
                    model with an API

A write takes these commands too, which have no words:

    stop            ends the answer that runs. The next text that waits then gets its answer
    clear           ends the answer as `stop` does, and the agent forgets the conversation. The log keeps it. The texts
                    that wait then begin it anew
    resume          has the agent go on with an answer that is paused, or that the end of this service cut off. Only for a
                    model with an API, and not if a text waited behind the one that was cut off
    archive         takes the conversation out of the listing. The next text brings it back

# The lines of ID/log

Each has `line` (from 1), `turn` (the number of the text that it is about, from 1), `at` (the time) and `kind`:

    ask {text, by}                   a text for the agent, once its turn comes. `by` is there if the writer gave a
                                     name
    reply {text}                     a piece of the answer
    call {id, name, input}           the agent uses a tool
    question {id, name, input}       the call `id` waits for `allow` or `deny`
    decision {id, allowed}           someone wrote `allow` or `deny` for it
    result {id, text, is_error}      what the tool gave
    usage {model, input, output, cache_read, cache_write, cost_usd, context, held}
                                     what the answer used of one model, in tokens and in dollars at the list price,
                                     and how many tokens the model can hold. `held` is how many the conversation has
                                     after the last request. What is not known is left out. An
                                     answer that used more models has a line for each. One that ended early can
                                     have none
    pause                            the answer goes on once someone writes `resume`, also after a new start of this service.
                                     The texts that wait stay. A new text ends the answer that is paused
    resume                           the answer goes on. Its `end` comes later, also if an `end` is before this line
    end {why}                        the answer is over. `why` is there only if it failed or was stopped

# The model

    opus, gpt-6-luna          a model with an API, by its name
    openrouter/VENDOR/NAME    a model of OpenRouter, in the same way
    claude/opus               the model `opus` of Claude Code, with the key or the sign-in that it has on its computer

A conversation can change to another model of the same agent, or from one model with an API to another.

A model with an API has the tools of `own`, of `machine`, of both or none. `own` is those of the computer of this service,
which work in `dir`. With both, the names of those of `machine` begin with `machine_`. Claude Code has those of `own` if nobody
set `tools`, and asks by `confirm` before a call if its settings say so. An answer ends if this service ends. The calls
of `machine` work in the folder of the program that has `ID/loop`. They fail while there is none. If this service can
start none, a model with an API has those of `own` from the next text on, and is told so.

A text that comes by `cons` while a model with an API works does not wait for the whole answer, unless it links an image or stands
behind one that does. The model gets it after the call that runs, and the calls after that one are left out. The answer to
the text before it ends there, and what the agent says from then on is the answer to the new text, with the settings of
the answer before it. A text that the model never got is in `log` and not in `body`.

# Examples

Start a conversation, and ask. Open `clone` once, to read the id and to write the settings:

    { read id; echo model claude/opus >&0; } <> clone
    echo 'What is in this folder?' > $id/cons
    cat $id/cons

Follow a conversation without polling: open `event`, read `log` to its end, and read on from there after each line of
`event`.
]]

return Readmes
