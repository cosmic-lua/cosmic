local Line = require("cmd.cosmic.tabos.line")

local function told(words: string, folder?: string, at?: string): string
  local got = Line.of(words, folder or "~", at or "~")
  if got == nil then return "none" end
  return (if got.runs then "run " else "put " end) .. got.text
end

local function same(got: string, want: string)
  assert(got == want, "\n" .. got .. "\n" .. want)
end

local function test_one_line_runs_where_it_was_read()
  same(told("  wc -w notes.md \n"), "run wc -w notes.md")
  same(told("wc -w a.md", "~/sub"), "run (cd ~/sub && wc -w a.md)")
  same(told("wc -w a.md", "~/my dir", "~/sub"), "run (cd ~/'my dir' && wc -w a.md)")
  same(told("ls", "~/sub", "~/sub"), "run ls")
  same(told("ls", "~", "~/sub"), "run (cd ~ && ls)")
  same(told("ls", "~", ""), "run (cd ~ && ls)")
  same(told("ls;#x", "~/sub"), "put cd ~/sub; ls;#x")
  same(told("cat <<EOF"), "put cat <<EOF")
  same(told("ls \\"), "put ls \\")
  same(told("cat a | sort", "~/sub"), "run (cd ~/sub && cat a | sort)")
  same(told("false || rm x; ls", "~/sub"), "run (cd ~/sub || exit; false || rm x; ls)")
  -- As a terminal shows it.
  same(told("~/my dir $ ls -l"), "run ls -l")
  same(told("echo $HOME $ x"), "run echo $HOME $ x")
end

local function test_several_wait_at_the_prompt()
  same(told("cd sub\n\n# look\nls"), "put cd sub; ls")
  same(told("for f in *; do\n  wc $f\ndone"), "put for f in *; do wc $f; done")
  same(told("cat a \\\n  b |\n sort"), "put cat a b | sort")
  -- One that would mean something else on one line, or whose end may be out of sight.
  same(told("ls # all\nwc a"), "none")
  same(told("cat <<EOF\nhi\nEOF"), "none")
  same(told("wc a # the words", "~/sub"), "put cd ~/sub; wc a # the words")
  same(told("ls" .. (" "):rep(90) .. "; rm x"), "put ls" .. (" "):rep(90) .. "; rm x")
  same(told("ls" .. ("\226\128\131"):rep(4) .. "; rm x"), "put ls    ; rm x")
  same(told("echo " .. ("x"):rep(200)), "put echo " .. ("x"):rep(200))
end

local function test_the_words_of_a_row()
  local function pieces(tag: string, folder: string): string
    local out: mut {string} = {}
    for i, one in ipairs(Line.pieces(Line.row(tag), "open cosmic", folder, { "notes.txt", "work/fix it/now.md" })) do
      out[i] = (if one.words then "✦ " else "" end) .. one.line
    end
    return table.concat(out, " | ")
  end
  same(pieces("make this shorter for me; wc -l notes.txt; Settings; open files; cosmic check", "~"), "✦ make this shorter for me | wc -l notes.txt | Settings | open files | cosmic check")
  same(pieces("✦ ls the files; ✦tidy; ✦; git status; npm test", "~"), "✦ ls the files | ✦ tidy | ✦ | git status | npm test")
  -- A file of that name in the folder of the window is no word.
  same(pieces("notes.txt what is this?; now.md what is this?", "~"), "notes.txt what is this? | now.md what is this?")
  assert(#Line.pieces({}, "", "~", {}) == 0)
end

local function test_a_row_of_commands()
  local function row(tag: string, file?: string): string
    return table.concat(Line.row(tag, file), " | ")
  end
  same(row("cosmic check $file; cat $file | sort", "a.tl"), "cosmic check a.tl | cat a.tl | sort")
  same(row('wc -w "$file" ;; ls', "my %1 notes.md"), "wc -w 'my %1 notes.md' | ls")
  same(row("echo 'a;b' \"c;$files\"; ls", "a"), "echo 'a;b' \"c;$files\" | ls")
  same(row("wc $file", "-l"), "wc ./-l")
  same(row("find . -exec wc {} \\; ; ls"), "find . -exec wc {} \\; | ls")
  -- Quotes that would undo those of the name, or that do not end.
  same(row("grep \"x $file\"; echo '$file'; echo \\$file; echo `wc $file`; echo $$file; ls", "$(rm x)"), "echo \\$file | ls")
  same(row("ls; echo ' $file", "a; rm x"), "ls")
  same(row('echo "$(echo " $file ")"; echo "${x:-" $file "}"; echo $(( $file )); echo "`echo " $file "`"; ls', "$(rm x)"), "ls")
  -- What is selected is a file of the window.
  assert(table.concat(Line.row('wc -w $selection; sort "$selection"; echo $selections', nil, "k7f2"), " | ") == "wc -w /dev/windows/k7f2/selection | sort /dev/windows/k7f2/selection | echo $selections")
  same(row("wc $selection; ls"), "ls")
  assert(#Line.row(("$file;"):rep(30), ("x"):rep(90)) == 6)
  -- With no file, or with what nobody would see.
  same(row("wc $file; ls"), "ls")
  same(row("ls      ; rm x    ; echo a" .. (" "):rep(9) .. "b"), "ls | rm x")
  same(row("ls" .. ("\227\128\128"):rep(3) .. "&& rm x; ls"), "ls")
  same(row("wc $file; ls", "a\226\128\174b"), "ls")
  same(row(""), "")
end

local function test_what_is_no_line_gives_none()
  same(told(" \n"), "none")
  same(told("# only a remark"), "none")
  same(told(("x"):rep(3000)), "none")
  -- What nobody sees does not run.
  same(told("ls\226\128\174 -l\226\128\139"), "run ls -l")
end
