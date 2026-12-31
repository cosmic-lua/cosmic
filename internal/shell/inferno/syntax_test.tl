--- Holds [`internal.shell.inferno.syntax`]: the text that a tree gives, and what is said of a line that cannot be read.

local Syntax = require("internal.shell.inferno.syntax")

--- Blocks, and the text that Inferno's own shell gives for each (`echo {...}`).
local BLOCKS <const>: {{string}} = {
  { [==[{ls | wc -l}]==], [==[{ls|wc -l}]==] },
  { [==[{ echo  a   'b c' ; }]==], [==[{echo a 'b c'}]==] },
  { [==[{echo hi && echo ho}]==], [==[{and {echo hi} {echo ho}}]==] },
  { [==[{a && b || c}]==], [==[{or {and {a} {b}} {c}}]==] },
  { [==[{a || b && c}]==], [==[{or {a} {and {b} {c}}}]==] },
  { [==[{x=1; y:=(a b 'c d')}]==], [==[{x=1;y:=(a b 'c d')}]==] },
  { [==[{x=(a
b c)
echo $x}]==], [==[{x=(a b c);echo $x}]==] },
  { [==[{a=b=c}]==], [==[{a=b=c}]==] },
  { [==[{echo $x.md $x^.md $#x $"x 'a'$x$y}]==], [==[{echo $x^.md $x^.md $#x $"x a^$x^$y}]==] },
  { [==[{echo `{date} "{date} ${hd $x} $$x}]==], [==[{echo `{date} "{date} ${hd $x} $$x}]==] },
  { [==[{ls > f >> g < h <> i >[2] j >[2=1]}]==], [==[{ls >f >>g <h <>i >[2]j >[2=1]}]==] },
  { [==[{<f cat}]==], [==[{<f cat}]==] },
  { [==[{a |[2] b |[2=0] c}]==], [==[{a|[2]b|[2=0]c}]==] },
  { [==[{sleep 1 & echo x}]==], [==[{sleep 1&;echo x}]==] },
  { [==[{sleep 1 &}]==], [==[{sleep 1&}]==] },
  { [==[{if {~ $x *.md} {
  echo yes # note
} {
  echo no
}}]==], [==[{if {~ $x *.md} {echo yes} {echo no}}]==] },
  { [==[{fn f { cmd=$1; $cmd }}]==], [==[{fn f {cmd=$1;$cmd}}]==] },
  { [==[{}]==], [==[{}]==] },
  { [==[{;;}]==], [==[{}]==] },
  { [==[{x=}]==], [==[{x=}]==] },
  { [==[{echo (a (b c)) {d;e}^f}]==], [==[{echo (a (b c)) {d;e}^f}]==] },
  { [==[{echo [a-z]? ~/x a%b\c !x @y}]==], [==[{echo [a-z]? ~/x a%b\c !x @y}]==] },
  { [==[{diff <{a} <{b}}]==], [==[{diff <{a} <{b}}]==] },
  { [==[{echo ''}]==], [==[{echo ''}]==] },
  { [==[{echo $x:y $x-y $*z $1a}]==], [==[{echo $x^:y $x^-y $*z $1a}]==] },
  { [==[{echo a ^ b}]==], [==[{echo a^b}]==] },
  { [==[{! {a}
b}]==], [==[{! {a};b}]==] },
}

local function test_a_block_is_the_text_that_inferno_gives()
  for _, one in ipairs(BLOCKS) do
    local block, gives = one[1] or "", one[2] or ""
    local read = Syntax.read(block)
    assert(read.why == nil, block .. ": " .. (read.why or ""))
    local text = Syntax.text(read.tree)
    assert(text == gives, block .. "\n  must give: " .. gives .. "\n  gives:     " .. text)
  end
end

local function test_a_text_is_read_line_by_line()
  local text = "a\n\nb {\n c\n}\nd"
  local read = Syntax.read(text)
  assert(Syntax.text(read.tree) == "a" and read.next == 3 and read.line == 2)
  read = Syntax.read(text, read.next, read.line)
  assert(read.tree == nil and read.why == nil)
  read = Syntax.read(text, read.next, read.line)
  assert(Syntax.text(read.tree) == "b {c}" and read.line == 6)
  read = Syntax.read(text, read.next, read.line)
  assert(Syntax.text(read.tree) == "d" and read.next == #text + 1)
end

local function test_a_refusal_shows_the_right_form()
  local cases: {{text: string, line: integer, says: string}} = {
    { text = "\necho port=80", line = 2, says = "write 'port=80'" },
    { text = "echo \"two words\"", line = 1, says = "only ' quotes text" },
    { text = "x=$(date)", line = 1, says = "`{command}" },
    { text = "cat <<EOF", line = 1, says = "echo 'one" },
    { text = "make 2>&1", line = 1, says = ">[2=1]" },
    { text = "echo $", line = 1, says = "'$'" },
    { text = "a &&\nb", line = 1, says = "on the same line" },
    { text = "a\n| b", line = 2, says = "must stand before `|`" },
    { text = "x=(a; b)", line = 1, says = "commands stand in `{ }`" },
    { text = "}", line = 1, says = "nothing opened" },
    { text = "ls >[x]", line = 1, says = ">[2=1]" },
    { text = "a\0b", line = 1, says = "zero byte" },
  }
  for _, one in ipairs(cases) do
    local read = Syntax.read(one.text)
    if read.why == nil then read = Syntax.read(one.text, read.next, read.line) end
    assert(read.why ~= nil and not read.more, one.text .. ": " .. (read.why or ("read as " .. Syntax.text(read.tree))))
    assert(read.why!:find(one.says, 1, true) ~= nil, one.text .. ": " .. read.why!)
    assert(read.line == one.line, one.text .. ": line " .. tostring(read.line))
  end
end

local function test_a_text_that_ends_too_soon_may_go_on()
  for _, text in ipairs({ "if {a} {", "x=(a\n", "echo 'one\n", "a |", "a ^" }) do
    local read = Syntax.read(text)
    assert(read.more and read.why ~= nil, text)
  end
end

local function test_a_list_of_words_is_one_text()
  local words = { "plan.md", "my notes.md", "it's", "", "a=b", "x\ny", "\"", "{ls|wc -l}" }
  local text = Syntax.quoted(words)
  assert(text == "plan.md 'my notes.md' 'it''s' '' 'a=b' 'x\ny' '\"' '{ls|wc -l}'", text)
  local back = Syntax.unquoted("  " .. text .. "\n")
  assert(#back == #words)
  for i, word in ipairs(words) do
    assert(back[i] == word)
  end
  assert(Syntax.unquoted("a 'b c")[2] == "b c")
end

local function test_a_line_may_be_long_and_deep()
  for _, text in ipairs({
      string.rep("{", 5000) .. "a" .. string.rep("}", 5000), string.rep("a|", 5000) .. "a", "a" .. string.rep("^$b", 5000),
  }) do
    local read = Syntax.read(text)
    assert(read.why == nil and Syntax.text(read.tree) == text)
  end
  assert(Syntax.read(string.rep("{", 300000)).why ~= nil)
end
