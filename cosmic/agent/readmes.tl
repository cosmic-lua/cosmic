--- The files `README` of the conversations with agents ([`Service.readme`]): that of [`cosmic.agent.files`], and that of an
--- agent service ([`cosmic.agent.service`]). The two have most of their files in common, and so most of their text.

local record Readmes
  --- The one of [`cosmic.agent.files`].
  CONVERSATIONS: string
  --- The one of an agent service.
  SERVICE: string
end

--- The files that mean the same in both.
local FILES <const> = [[
    ID/cons      takes a text for the agent, and gives the answer as it comes, then the end. The text is whole when
                 the writer closes the file or reads from it. The read fails if the answer did. Who only reads has
                 the answer to the last text
    ID/files/    the images of the conversation. Takes a file with any name. A text with the Markdown image link
                 `![](files/shot.png)` gives the agent that image. The agent gets what the file has when its turn
                 comes to the text, so give each image a new name
    ID/log       all that happened, a JSON object on each line. It only grows, and ends as any file does
    ID/event     a read waits until `log` has grown to N bytes, and gives {"file":"log","size":N} on a line. It ends if
                 the conversation is deleted
    confirm      the calls that wait for a yes, of all conversations: a JSON object {talk, id, name, input} on each
                 line, where `talk` is the conversation. A read then waits for the next call. Takes `allow ID CALL` and
                 `deny ID CALL WORDS`. The first answer counts
]]

--- What follows the files.
local REST <const> = [[

A read of `event` or `confirm` waits, so a `grep -r` over them does not end. A conversation goes on when nobody reads. It
has one answer at a time, and more texts wait for their turn.

# The lines of ID/ctl

A read gives `id ID`, then a line `NAME VALUE` for each setting. A write takes the same lines. A setting counts from the
next text on.

    model NAME      %s
    effort NAME     how much the agent thinks, in its own words for that
    tools WORDS     `own` is the tools that the agent brings, `machine` those of the machine that has the
                    conversation, and `none` is neither. An agent can take fewer of these words
    dir PATH        the folder where the agent works, on its own computer

A write takes these commands too, which have no words:

    stop            ends the answer. The texts that wait get none
    clear           does this too, and the agent forgets the conversation. The log keeps it
    archive         takes the conversation out of the listing. The next text brings it back
    delete          ends the answer, and removes the conversation with its log. It cannot be undone

# The lines of ID/log

Each has `line` (from 1), `turn` (the number of the text that it is about, from 1), `at` (the time) and `kind`:

    ask {text, from}                 a text for the agent, once its turn comes
    reply {text}                     a piece of the answer
    call {id, name, input}           the agent uses a tool
    question {id, name, input}       the call `id` waits for `allow` or `deny`
    decision {id, allowed}           someone wrote `allow` or `deny` for it
    result {id, text, is_error}      what the tool gave
    usage {model, input, output, cache_read, cache_write, cost_usd, context}
                                     what the answer used of one model, in tokens and in dollars at the list price,
                                     and how many tokens the model can hold. What is not known is left out
    end {why}                        the answer is over. `why` is there only if it failed or was stopped

# Examples

Start a conversation, and ask. Open `new/ctl` once, to read the id and to write the settings:

    { read _ id; echo %s >&0; } <> new/ctl
    echo 'What is in this folder?' > $id/cons
    cat $id/cons

Follow a conversation without polling: open `event`, read `log` to its end, and read on from there after each line of
`event`.
]]

Readmes.CONVERSATIONS = [[
Conversations with agents: start one, send it texts, and read what it answers and does.

# Files

    index        a JSON object on each line for a conversation: `id`, `model`, `dir`, `state` and `why`
    new/ctl      the `ctl` of a new conversation: each open takes an id, which the first line has. It is in the listing
                 from the first setting, file or text on, and is kept from the first text on
    archive/     the conversations that `archive` took out of the listing and of `index`. `ID/` has their files too
    ID/ctl       the settings and the commands
    ID/status    a JSON object. `state` is `idle`, `busy`, or `asking` while a call waits for a yes. `waiting` is how
                 many texts wait for their turn. `why` is there if the last answer failed or was `stopped`
    ID/body      the transcript, as Markdown. The time stands before each text for the agent and before each answer
]] .. FILES .. REST:format(
  "who answers. `claude/opus` is the model `opus` of the service `claude`, and `echo` is the\n" ..
    "                    service `echo`. Set it before the first text. Another model of the same service can take its\n" ..
    "                    place later", "model claude/opus")

Readmes.SERVICE = [[
An agent that answers texts: each conversation with it is a folder.

# Files

    new/ctl      the `ctl` of a new conversation: each open takes an id, which the first line has. The conversation is
                 kept from the first setting, file or text on
    archive/     the conversations that `archive` took out of the listing. `ID/` has their files too
    ID/ctl       the settings and the commands
    ID/status    a JSON object. `state` is `idle`, `busy`, or `asking` while a call waits for a yes. `turn` is the
                 number of the last text in the log. `waiting` is how many texts wait for their turn
    ID/as/NAME   a `cons` for the one called NAME, which is any name. The log has the name as `from`. Writers that
                 share a conversation do not get each other's answers so. Nothing checks the name
    ID/mcp       for the program that gives the agent the tools of a machine, once the setting `tools` has `machine`.
                 That program opens it to read and to write before it writes the text, and is an MCP server: a JSON
                 object on each line, the requests in what it reads, and its answers in what it writes. A second
                 program that opens it takes its place. Without such a program, a call fails, and says why
]] .. FILES .. REST:format("the model that answers, in the agent's own words. The agent chooses if it is empty", "effort high")

return Readmes
