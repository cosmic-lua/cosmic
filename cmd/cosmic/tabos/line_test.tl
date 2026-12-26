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
  -- As a terminal shows it.
  same(told("~/my dir $ ls -l"), "run ls -l")
  same(told("echo $HOME $ x"), "run echo $HOME $ x")
end

local function test_several_wait_at_the_prompt()
  same(told("cd sub\n\n# look\nls"), "put cd sub; ls")
  same(told("for f in *; do\n  wc $f\ndone"), "put for f in *; do wc $f; done")
  same(told("cat a \\\n  b |\n sort"), "put cat a b | sort")
  same(told("wc a # the words", "~/sub"), "put wc a # the words")
end

local function test_a_row_of_commands()
  local function row(tag: string, file?: string): string
    return table.concat(Line.row(tag, file), " | ")
  end
  same(row("cosmic check $file; cat $file | sort", "a.tl"), "cosmic check a.tl | cat a.tl | sort")
  same(row('wc -w "$file" ;; ls', "my %1 notes.md"), "wc -w 'my %1 notes.md' | ls")
  same(row("echo 'a;b' \"c;$files\"; ls", "a"), "echo 'a;b' \"c;$files\" | ls")
  same(row("wc $file", "-l"), "wc ./-l")
  same(row("don't; ls"), "don't | ls")
  -- With no file, or with what nobody would see.
  same(row("wc $file; ls"), "ls")
  same(row("ls      ; rm x    ; echo a" .. (" "):rep(9) .. "b"), "ls | rm x")
  same(row(""), "")
end

local function test_what_is_no_line_gives_none()
  same(told(" \n"), "none")
  same(told("# only a remark"), "none")
  same(told(("x"):rep(3000)), "none")
  -- What nobody sees does not run.
  same(told("ls\226\128\174 -l\226\128\139"), "run ls -l")
end
