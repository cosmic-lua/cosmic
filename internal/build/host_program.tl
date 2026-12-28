--- Finds the extra files a host program needs to start: the loader and shared libraries named by a dynamic program,
--- and the interpreter named by a script's `#!` line. A module that grants a host program ([`cosmic.test`]'s `host`)
--- receives these files alongside it ([`host_program.complete`]). Each extra file is treated like any other granted
--- host file: the worker sees it at its own path, and the test key includes its contents. A test that starts
--- `/bin/cat` therefore grants `/bin/cat` and does not need the profile "system", whose key includes every package on
--- the host.
---
--- Files a program opens after it starts are not found here: libraries loaded by name (`dlopen`, such as a name
--- service, a locale or an iconv table), configuration files, or other programs it starts. A test whose program needs
--- those files grants them too, or declares "system".
---
--- Shared libraries come from the loader's own list (`<loader> --list <program>`, which both glibc and musl accept
--- and `ldd` runs). The process that keys the tests runs this command unsandboxed, not a worker, just as the test it
--- keys would start the granted file. If a loader returns no list, the program gets only its loader and the test
--- fails to start it. A program that is not a 64-bit little-endian ELF file names nothing.
---
--- Only an absolute path to a file is included: a `#!` line naming a directory or a relative path adds nothing. For
--- an `env` interpreter, the program is found on the PATH of a sandboxed worker that declares PATH
--- ([`internal.build.test_sandbox`]'s `path`).
---
--- No harness digest includes this module ([`internal.build.test_key`]'s `harness_own`), and none needs to: this
--- module only decides which host files a module receives, and the key includes each of those files by its path and
--- contents.

local Child = require("cosmic.child")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local run, find, stat = Child.run, Proc.find, sys.stat

local record host_program
end

--- The maximum number of bytes read from a `#!` line, matching what the kernel reads.
local SHEBANG_MAX <const> = 256

--- The maximum number of bytes read from a file's start for its ELF header and program headers, and the maximum
--- length of a loader's name.
local HEAD_MAX <const> = 65536
local NAME_MAX <const> = 4096

--- Reads up to `count` bytes from `path` starting at `offset` (fewer at end of file). Returns nil if the file cannot
--- be read.
local function bytes_at(path: string, count: integer, offset: integer): string?
  local fd, _ = sys.open(path, sys.O_RDONLY)
  if fd == nil then return nil end
  local data, _ = sys.pread(fd, count, offset)
  local _, _ = sys.close(fd)
  return data
end

--- Returns the loader named by a dynamic ELF file's PT_INTERP segment, using `head` for the file's first bytes and
--- `path` for the rest. Returns nil for a static binary, a file that is not a 64-bit little-endian ELF, or a file
--- whose headers describe data the file does not hold.
local function loader_of(head: string, path: string): string?
  if #head < 64 or head:sub(1, 4) ~= "\127ELF" or head:byte(5) ~= 2 or head:byte(6) ~= 1 then
    return nil
  end
  local phoff = string.unpack("<i8", head, 33)
  local phentsize, phnum = string.unpack("<I2I2", head, 55)
  if phoff < 64 or phoff > #head or phentsize < 56 then return nil end
  for i = 0, phnum - 1 do
    local at = phoff + i * phentsize + 1
    if at + 56 - 1 > #head then return nil end
    local kind = string.unpack("<I4", head, at)
    if kind == 3 then
      local offset = string.unpack("<i8", head, at + 8)
      local filesz = string.unpack("<i8", head, at + 32)
      if offset < 0 or filesz < 2 or filesz > NAME_MAX then return nil end
      local name = bytes_at(path, filesz, offset)
      if name == nil or #name ~= filesz then return nil end
      -- The segment ends with a NUL byte that is not part of the name.
      return name:sub(1, filesz - 1)
    end
  end
  return nil
end

--- Returns the resolved paths of the files that `loader --list path` says `path` loads, or an empty list if the
--- loader gives no list.
local function libraries(loader: string, path: string): {string}
  local out: mut {string} = {}
  local result, _ = run({ loader, "--list", path },
    { stdout = "capture", stderr = "capture", env = {}, timeout_ns = 10 * 1000000000 })
  if result == nil or not result.ok then return out end
  for line in (result.stdout or ""):gmatch("[^\n]+") do
    local named = line:match("=>%s+(/%S+)") or line:match("^%s*(/%S+)%s+%(")
    if named ~= nil then out[#out + 1] = named end
  end
  return out
end

--- Returns the paths that the file at `path` needs to start, excluding `path` itself: a script's interpreter (and the
--- program an `env` interpreter runs, found on `search`), or a dynamic program's loader and libraries.
local function named_by(path: string, search: string): {string}
  local out: mut {string} = {}
  local st, _ = stat(path)
  -- A file no one may run starts nothing.
  if st == nil or st.kind ~= "file" or (st.mode & 0x49) == 0 then return out end
  local head = bytes_at(path, HEAD_MAX, 0)
  if head == nil then return out end
  local line = head:sub(1, SHEBANG_MAX):match("^#![ \t]*([^\n]*)")
  if line ~= nil then
    local words: mut {string} = {}
    for word in line:gmatch("%S+") do
      words[#words + 1] = word
    end
    local interpreter = words[1]
    if interpreter ~= nil then
      out[#out + 1] = interpreter
      if interpreter:match("/env$") ~= nil then
        local index = 2
        local word = words[index]
        while word ~= nil and (word:sub(1, 1) == "-" or word:match("^[%w_]+=") ~= nil) do
          index = index + 1
          word = words[index]
        end
        if word ~= nil then
          local found, _ = find(word, search)
          if found ~= nil then out[#out + 1] = found end
        end
      end
    end
    return out
  end
  local loader = loader_of(head, path)
  if loader ~= nil then
    out[#out + 1] = loader
    for _, library in ipairs(libraries(loader, path)) do
      out[#out + 1] = library
    end
  end
  return out
end

--- Cache of dependencies found for each path during this process, because a run asks about the same few programs for
--- many modules.
local memo: mut {string:{string}} = {}

--- Returns `host` (the host paths a module grants) followed by the files each program among them needs to start, and
--- what those files need in turn (a script's interpreter is a program too), each once in the order found. `search` is
--- the PATH used to find an `env` interpreter's program.
function host_program.complete(host: {string}, search: string): mut {string}
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for _, path in ipairs(host) do
    if seen[path] ~= true then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  local next_path = 1
  while next_path <= #out do
    local path = assert(out[next_path], "a path within the list's length is there")
    next_path = next_path + 1
    local needs = memo[search .. "\0" .. path]
    if needs == nil then
      needs = named_by(path, search)
      memo[search .. "\0" .. path] = needs
    end
    for _, need in ipairs(needs) do
      local there, _ = stat(need)
      -- Only a file by an absolute path: nothing here gives a directory.
      if need:sub(1, 1) == "/" and there ~= nil and there.kind == "file" and seen[need] ~= true then
        seen[need] = true
        out[#out + 1] = need
      end
    end
  end
  return out
end

return host_program
