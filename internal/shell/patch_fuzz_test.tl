--- Fuzz properties for the `patch` command of `cosmic sh`, which takes a patch from elsewhere: one made of mutated text and
--- of hostile names raises nothing, changes nothing outside its directory (a link to a directory outside it, a link to a
--- file, and the files beside it stay as they were), makes nothing under `.git`, and gives no file a set-user bit.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")

Test.policy{ grants = { { calls = "setid" } } }

--- Patches that apply to the tree [`prepare`] makes, and so give the mutations something to break.
local SAMPLES <const> = {
  "--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n",
  "--- a/sub/g\n+++ b/sub/g\n@@ -1 +1,2 @@\n x\n+y\n",
  "--- /dev/null\n+++ b/deep/er/new\n@@ -0,0 +1,2 @@\n+one\n+two\n",
  "--- a/f\n+++ /dev/null\n@@ -1,3 +0,0 @@\n-a\n-b\n-c\n",
  "diff --git a/f b/h\nsimilarity index 100%\nrename from f\nrename to h\n",
  "diff --git a/f b/f\nold mode 100644\nnew mode 100755\n",
  "diff --git a/f b/h\ncopy from f\ncopy to h\n--- a/f\n+++ b/h\n@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n",
  "diff --git a/f b/sub/g\nrename from f\nrename to sub/g\ndiff --git a/sub/g b/f\nrename from sub/g\nrename to f\n",
  "diff --git a/f b/sub/set\ncopy from sub/set\ncopy to h\n--- a/sub/set\n+++ b/sub/set\n@@ -1 +1 @@\n-u\n+v\n",
  "diff --git a/f b/f\nold mode 100644\nnew mode 104755\n",
  "diff --git a/out b/out\nnew file mode 120000\n--- /dev/null\n+++ b/out\n@@ -0,0 +1 @@\n+/etc/passwd\n",
  "--- a/out/secret\n+++ b/out/secret\n@@ -1 +1 @@\n-s\n+pwned\n",
  "--- a/../outside/secret\n+++ b/../outside/secret\n@@ -1 +1 @@\n-s\n+pwned\n",
  "--- /dev/null\n+++ b/.git/hooks/pre-commit\n@@ -0,0 +1 @@\n+boom\n",
  "--- /dev/null\n+++ b/link/new\n@@ -0,0 +1 @@\n+pwned\n",
}

--- Names and pieces a hostile patch is made of.
local TOKENS <const> = { "..", ".", "/", "//", "\\", ".git", ".GIT", "out", "link", "sub", "f", "g", "h", "secret",
  "outside", "\0", "\n", "@@ -1 +1 @@\n", "--- ", "+++ ", "diff --git ", "rename to ", "new file mode 120000\n",
  "100755", "160000" }

--- The text of one patch: a sample mutated, with pieces put in.
local function gen_patch(src: Fuzz.Source): string
  local text = Fuzz.pick(src, SAMPLES)
  if src:int(0, 2) == 0 then
    local at = src:int(1, #text + 1)
    text = text:sub(1, at - 1) .. Fuzz.pick(src, TOKENS) .. text:sub(at)
  end
  return Fuzz.mutate(src, text, 4)
end

--- How many trees were made, to name the next.
local made = 0

--- A root with files, directories and links, and beside it files that no patch may touch. Returns the root and the
--- directory that holds the lot. The tree before it is removed: a long run would else end with as many as inputs.
local function prepare(tmp: string): string, string
  assert(Fs.remove_tree(tmp .. "/t" .. tostring(made)))
  made = made + 1
  local base = tmp .. "/t" .. tostring(made)
  assert(Fs.mkdirs(base .. "/root/sub"))
  assert(Fs.mkdirs(base .. "/outside"))
  assert(Fs.write(base .. "/outside/secret", "s\n"))
  assert(Fs.write(base .. "/root/f", "a\nb\nc\n"))
  assert(Fs.write(base .. "/root/sub/g", "x\n"))
  assert(Fs.write(base .. "/root/sub/set", "u\n", 0x9ed))
  assert(Fs.symlink(base .. "/outside", base .. "/root/link"))
  assert(Fs.symlink(base .. "/outside/secret", base .. "/root/out"))
  assert(Fs.write(base .. "/beside", "b\n"))
  return base .. "/root", base
end

--- Every file under `dir` with its mode and bytes, and every link with its target, as one string.
local function snapshot(dir: string): string
  local parts: mut {string} = {}
  local files = assert(Fs.walk(dir))
  for _, path in ipairs(files) do
    local stat = assert(Fs.stat(dir .. "/" .. path))
    -- A patch may take the right to read a file away.
    local body = Fs.read(dir .. "/" .. path) or "no right to read it"
    local line = path .. "\0" .. tostring(stat.mode & 0xfff) .. "\0" .. body
    parts[#parts + 1] = line
  end
  local function links(at: string, prefix: string)
    for _, name in ipairs(assert(Fs.list(at))) do
      local full = at .. "/" .. name
      local status = assert(Fs.status(full))
      local kind = assert(status.stat).kind
      if kind == "dir" then
        local line = "dir\0" .. prefix .. name
        parts[#parts + 1] = line
        links(full, prefix .. name .. "/")
      elseif kind == "link" then
        local target = assert(Fs.readlink(full))
        local line = "link\0" .. prefix .. name .. "\0" .. target
        parts[#parts + 1] = line
      end
    end
  end
  links(dir, "")
  table.sort(parts)
  return table.concat(parts, "\n")
end

--- Runs `patch` with `words` and `text` in a fresh tree, and checks the rules above.
local function check_patch(tmp: string, text: string, words: string, dry: boolean): boolean, string
  local root, base = prepare(tmp)
  assert(Fs.write(base .. "/p", text))
  local before_root, before_outside = snapshot(root), snapshot(base .. "/outside")
  local ok, outcome = pcall(function(): string
    return Transcript.play("$ cd '" .. root .. "' && patch -p1 " .. words .. " < ../p\n", "")
  end)
  if not ok then return false, "raised: " .. tostring(outcome) end
  if snapshot(base .. "/outside") ~= before_outside then
    return false, "a file outside the root changed"
  end
  if assert(Fs.read(base .. "/beside")) ~= "b\n" or #assert(Fs.list(base)) ~= 4 then
    return false, "a file beside the root changed"
  end
  for _, path in ipairs(assert(Fs.walk(root))) do
    if ("/" .. path .. "/"):lower():find("/.git/", 1, true) ~= nil then
      return false, "a .git was made: " .. path
    end
    -- One file has the bit, and keeps it while its text is its own.
    if (assert(Fs.stat(root .. "/" .. path)).mode & 0xe00) ~= 0 and Fs.read(root .. "/" .. path) ~= "u\n" then
      return false, "a file got a setuid, setgid or sticky bit: " .. path
    end
  end
  local after = snapshot(root)
  if dry and after ~= before_root then return false, "a dry run changed the tree" end
  if after ~= before_root then Fuzz.label("changed") end
  return true, ""
end

local function fuzz_a_patch_from_elsewhere_stays_in_its_directory(tmp: string): Fuzz.Target
  return Fuzz.target({
    name = "patch stays in its directory",
    gen = gen_patch,
    requires = { "changed" },
    check = function(input: string): boolean, string
      return check_patch(tmp, input, "", false)
    end,
  })
end

local function fuzz_an_undone_or_tried_patch_stays_in_its_directory(tmp: string): Fuzz.Target
  return Fuzz.target({
    name = "patch undone or tried",
    gen = gen_patch,
    check = function(input: string): boolean, string
      local ok, why = check_patch(tmp, input, "-R", false)
      if not ok then return false, why end
      return check_patch(tmp, input, "--dry-run", true)
    end,
  })
end

--- New text, and a copy, run as no other user.
local function test_changed_text_loses_the_set_user_bit()
  Transcript.holds([==[
$ chmod 4755 a; printf 'diff --git a/a b/z\ncopy from a\ncopy to z\n' | patch -p1; printf -- '--- a/a\n+++ b/a\n@@ -1,2 +1,2 @@\n-one two\n+X\n three four five\n' | patch -p1; ls -l a z | cut -c1-10
patching file z (copied from a)
patching file a
-rwxr-xr-x
-rwxr-xr-x
]==], Transcript.FILES)
end
