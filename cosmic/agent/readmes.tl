--- The files `README` of the conversations with agents ([`Service.readme`]): that of [`cosmic.agent.srv`], and that of an
--- agent service ([`cosmic.agent.service`]). The two have most of their files in common, and so most of their text.

local record Readmes
  --- The README of [`cosmic.agent.srv`].
  CONVERSATIONS: string
  --- The README of an agent service.
  SERVICE: string
end

--- The files that mean the same in both.
local FILES <const> = [[
    ID/cons      takes a text for the agent, and gives the answer as it comes, then the end. The text is whole when
                 the writer closes the file or reads from it. The read fails if the answer did. A program that
                 only reads gets the answer to %s
    ID/files/    the images of the conversation. Takes a file with any name. A text with the Markdown image link
                 `![](files/shot.png)` gives the agent that image, so write the file first. The agent gets what the
                 file has when its turn comes to the text, so give each image a new name. An image that a tool gives
                 the agent is here too, and `log` has such a link to it
    ID/log       all that happened, a JSON object on each line. It only grows, and ends as any file does
    ID/event     a read waits until `log` has grown to N bytes, and gives {"file":"log","size":N} on a line. It ends if
                 the conversation is deleted%s
    event        a read waits for the next change of a conversation, and gives {"id":ID,"op":"new"} on a line. An `op` is
                 `new`, `del`, `closed` after `archive`, and `open` once a text has brought it back%s
    confirm      the calls that wait for a yes, of all conversations: a JSON object {talk, id, name, input} on each
                 line, where `talk` is the conversation. A read then waits for the next call. Takes `allow ID CALL` and
                 `deny ID CALL WORDS`. The first answer counts. After a write, a read gives the calls that still wait
                 again
]]

--- The file for a text that has a name.
local AS <const> = [[
    ID/as/NAME   a `cons` for the one called NAME, which is any name. The log has the name as `by`. A later read gives
                 the answer to the last text of that name, so writers that share a conversation do not get each
                 other's answers. Nothing checks the name
]]

--- What follows the files.
local REST <const> = [[

`rm -r ID` ends the answer, and deletes the conversation with its log. It cannot be undone. What the agent itself keeps
elsewhere stays.

A read of `event` or `confirm` waits, so a `grep -r` over them does not end. A conversation goes on when nobody reads. It
has one answer at a time, and more texts wait for their turn%s.

# The lines of ID/ctl

A read gives the id, then a line `NAME VALUE` for each setting%s. A write takes such lines too, without the id. A setting counts from the next answer that begins, also for a text that waits.

    model NAME      %s
    effort NAME     how much the agent thinks, in its own words for that
    tools WORDS     `own` is the tools that the agent brings, and `none` is no tools. `machine` is those of the
                    %s. An agent can take fewer of these words
    dir PATH        the folder where the agent works, on its own computer

A write takes these commands too, which have no words:

    stop            ends the answer. The texts that wait get none
    clear           ends the answer as `stop` does, and the agent forgets the conversation. The log keeps it
    archive         takes the conversation out of the listing. The next text brings it back

# The lines of ID/log

Each has `line` (from 1), `turn` (the number of the text that it is about, from 1), `at` (the time) and `kind`:

    ask {text, by}                   a text for the agent, once its turn comes. `by` is there if the writer gave a
                                     name. A text that `stop` took away is here too, with an `end` right after it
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
    end {why}                        the answer is over. `why` is there only if it failed or was stopped
%s
# Examples

Start a conversation, and ask. Open `clone` once, to read the id and to write the settings:

    { read id; echo %s >&0; } <> clone
    echo 'What is in this folder?' > $id/cons
    cat $id/cons

Follow a conversation without polling: open `event`, read `log` to its end, and read on from there after each line of
`event`.
]]

--- What `ID/event` and `event` of [`cosmic.agent.srv`] tell besides.
local MORE <const> = [[. It tells of other files too: {"file":"status"} once that says
                 something new, and {"file":"files/NAME"} after a write of that file]]
local STATE <const> = [[, or `state` when the state is
                 another one. That line has `state` as `status` has it]]

--- Who can answer in [`cosmic.agent.srv`].
local MODELS <const> = [[

# The model

    opus, gpt-6-luna          a model with an API, by its name
    openrouter/VENDOR/NAME    a model of OpenRouter, in the same way
    claude/opus               the model `opus` of Claude Code, with the key or the sign-in that it has on its computer
    echo                      the agent service `echo`

A conversation can change to another model of the same agent, or from one model with an API to another.

A model with an API has the tools of `own`, of `machine`, of both or none. `own` is those of the computer of this service,
which work in `dir`. With both, the names of those of `machine` begin with `machine_`. Claude Code has those of `own` if nobody
set `tools`, and asks by `confirm` before a call if its settings say so. The answer of a model with an API ends if
this service ends, and so does that of a Claude Code that this service runs. An agent service works on. The calls of `machine` work in the folder of the program that has `ID/loop`. They fail while there
is none. If this service can start none, a model with an API has those of `own` from the next text on, and is told so.

A text that comes while a model with an API works does not wait for the whole answer, unless it links an image or stands
behind one that does. The model gets it after the call that runs, and the calls after that one are left out. The answer to
the text before it ends there, and what the agent says from then on is the answer to the new text, with the settings of
the answer before it. A text that the model never got is in `log` and not in `body`.
]]

Readmes.CONVERSATIONS = [[
Conversations with agents: start one, send it texts, and read what it answers and does.

# Files

    index        a JSON object on each line for a conversation: `id`, `model`, `dir`, `state`, and `why` if the last
                 answer failed or was stopped. After the first text, `began` is its time, and `text` its first 200
                 characters
    ID/          its time is when the last text came, or when the conversation began
    clone        the `ctl` of a new conversation: each open takes an id, which the first line has. It is in the listing
                 at once. If no agent got a text from it, it is gone when this service starts again
    archive/     the conversations that `archive` took out of the listing and of `index`. `ID/` has their files too
    ID/ctl       the settings and the commands
    ID/status    a JSON object. `state` is `idle`, `works`, or `waits` while a call waits for a yes. `turn` is the
                 number of the last text in the log, and is not there if an agent service answers. `waiting` is how
                 many texts wait for their turn. `loop` is there while a program has `ID/loop`, and `why` if the
                 last answer failed or was `stopped`
    ID/loop      for the program that runs the tools of `machine`, such as the window that shows the conversation. One
                 program has it at a time. If none has it when the agent needs them, this service starts one if it can.
                 `cosmic docs cosmic.agent.loop` describes the messages
    ID/body      the transcript, as Markdown. The time stands before each text for the agent and before each answer
]] .. AS .. FILES:format("the last text that came by `cons`. After a new start of this service, only the last\n" ..
    "                 text of all still has its answer there, or in `ID/as/NAME`", MORE, STATE) .. REST:format(", or go to a model that works: see below", " that has a value",
      "who answers, such as `opus` or `claude/opus`: see below. Set it before the first text", "program that has `ID/loop`",
      "\nAn `end` that this service writes itself, because the agent has the conversation no more, has no `line` and no `turn`.\n" ..
        MODELS,
      "model claude/opus")

Readmes.SERVICE = [[
An agent that answers texts: each conversation with it is a folder.

# Files

    index        a JSON object on each line for a conversation: `id`, `model`, `dir`, `state`, and `why` if the last
                 answer failed or was stopped. After the first text, `began` is its time, and `text` its first 200
                 characters
    clone        the `ctl` of a new conversation: each open takes an id, which the first line has. The conversation is
                 in the listing at once. If nobody uses it, it is gone when the service starts again
    archive/     the conversations that `archive` took out of the listing and of `index`. `ID/` has their files too
    ID/ctl       the settings and the commands
    ID/status    a JSON object. `state` is `idle`, `works`, or `waits` while a call waits for a yes. `turn` is the
                 number of the last text in the log. `waiting` is how many texts wait for their turn
]] .. AS .. [[
    ID/mcp       for the program that gives the agent the tools of a machine, once the setting `tools` has `machine`.
                 That program opens it to read and to write before it writes the text, and is an MCP server: a JSON
                 object on each line, the requests in what it reads, and its answers in what it writes. A read waits.
                 A second program that opens the file takes its place, and the first one then reads the end. Without
                 such a program, a call fails, and says why
]] .. FILES:format("the last text that came by `cons` since the service started", "", "") .. REST:format("", ", with no VALUE if it has none",
  "the model that answers, in the agent's own words. The agent chooses if it is empty", "program that has `ID/mcp` open", "", "effort high")

return Readmes
