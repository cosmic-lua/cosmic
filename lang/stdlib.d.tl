--- @kind language
-- The Lua standard library's declarations as the checker reads them. This file is the trust boundary of the type
-- layer: the types the checker takes without proof. Auditing or changing a declaration is an edit to this file.
--
-- Functions that can return nil in Lua declare an optional return (`string.find`, `tonumber`, `math.tointeger`).
-- Functions that modify a collection take it as `mut`. Functions that the fork types by a special case in its checker
-- (`assert`, `math.abs`) use overloads, and `math.max` and `math.min` use a `Numeric` type parameter. The `coroutine`
-- library matches Lua's, except for values that `resume` can pass in.
do
  -- A coroutine. Nothing says which coroutine a `coroutine.yield` feeds, so values yielded from a coroutine have type
  -- `any`. `resume` sends no arguments in, though Lua allows it: a `function()` may be a function with an optional
  -- parameter of any type that `resume` would fill. A coroutine body reads its inputs from surrounding locals, which
  -- have their own types.
  global record Coroutine
    userdata
  end

  local enum FileStringMode
    "a" "l" "L" "*a" "*l" "*L"
  end

  local enum FileNumberMode
    "n" "*n"
  end

  local enum FileMode
    "a" "l" "L" "*a" "*l" "*L" "n" "*n"
  end

  global record coroutine
    close: function(co: Coroutine): (true) | (false, any)
    -- A coroutine body returns nothing, one value, or any number of `any` values.
    create: function(f: function()): Coroutine
    create: function<R>(f: function(): R): Coroutine
    create: function(f: function(): any...): Coroutine
    isyieldable: function(co?: Coroutine): boolean
    resume: function(co: Coroutine): (true, any...) | (false, any)
    running: function(): (Coroutine, boolean)

    enum Status
      "suspended"
      "running"
      "normal"
      "dead"
    end

    status: function(co: Coroutine): Status
    wrap: function(f: function()): function(): any...
    wrap: function<R>(f: function(): R): function(): any...
    wrap: function(f: function(): any...): function(): any...
    yield: function(...: any)
  end

  global record debug
    -- The opaque value of a function's upvalue or a userdata's user value. No language type names a userdata, so
    -- `debug` functions that take or return one use this type.
    record Userdata
      userdata
    end

    record GetInfoTable
      name: string
      namewhat: string
      source: string
      short_src: string
      linedefined: integer
      lastlinedefined: integer
      what: string
      currentline: integer
      istailcall: boolean
      nups: integer
      nparams: integer
      isvararg: boolean
      func: any
      activelines: {integer:boolean}
      ftransfer: integer
      ntransfer: integer
    end

    enum HookEvent
      "call" "tail call" "return" "line" "count"
    end

    -- The line is nil for an event other than "line", and in code with no line information.
    type HookFunction = function(HookEvent, integer?)

    type AnyFunction = function(...: any):any...

    debug: function()
    gethook: function(thread?: Coroutine): HookFunction?, integer

    getinfo: function(thread: Coroutine, f: AnyFunction, what?: string): GetInfoTable
    getinfo: function(thread: Coroutine, level: integer, what?: string): GetInfoTable?
    getinfo: function(f: AnyFunction, what?: string): GetInfoTable
    getinfo: function(level: integer, what?: string): GetInfoTable?

    getlocal: function(thread: Coroutine, f: AnyFunction, index: integer): string?
    getlocal: function(thread: Coroutine, level: integer, index: integer): string?, any
    getlocal: function(f: AnyFunction, index: integer): string?
    getlocal: function(level: integer, index: integer): string?, any

    getmetatable: function<T>(value: T): metatable<T>?
    getregistry: function(): any
    getupvalue: function(f: AnyFunction, up: integer): string?, any
    getuservalue: function(u: Userdata, n?: integer): any, boolean

    sethook: function(thread: Coroutine, hook: HookFunction, mask: string, count?: integer)
    sethook: function(hook: HookFunction, mask: string, count?: integer)

    setlocal: function(thread: Coroutine, level: integer, index: integer, value: any): string?
    setlocal: function(level: integer, index: integer, value: any): string?

    setmetatable: function<T>(value: T, mt: metatable<T>): T
    setupvalue: function(f: AnyFunction, up: integer, value: any): string?
    setuservalue: function(udata: Userdata, value: any, n: integer): Userdata

    traceback: function(thread: Coroutine, message?: string, level?: integer): string
    traceback: function(message?: string, level?: integer): string
    traceback: function(message: any): any

    upvalueid: function(f: AnyFunction, n: integer): Userdata?
    upvaluejoin: function(f1: AnyFunction, n1: integer, f2: AnyFunction, n2: integer)
  end

  global record io
    enum OpenMode
       "r"   "w"   "a"   "r+"   "w+"   "a+"
       "rb"  "wb"  "ab"  "r+b"  "w+b"  "a+b"
      "*r"  "*w"  "*a"  "*r+"  "*w+"  "*a+"
      "*rb" "*wb" "*ab" "*r+b" "*w+b" "*a+b"
    end

    enum FileType
      "file"
      "closed file"
    end

    close: function(file?: FILE)
    input: function(file?: FILE | string): FILE
    flush: function()

    lines: function(filename?: string): (function(): (string?))
    lines: function(filename?: string, ...: FileNumberMode): (function(): (number...))
    lines: function(filename?: string, ...: (integer | FileStringMode)): (function(): (string...))
    lines: function(filename?: string, ...: (integer | FileMode)): (function(): ((string | number)...))
    lines: function(filename?: string, ...: (integer | string)): (function(): (string...))

    open: function(filename: string, mode?: OpenMode): FILE?, string?, integer?
    output: function(file?: FILE | string): FILE
    popen: function(prog: string, mode?: OpenMode): FILE?, string?, integer?

    read: function(): string?
    read: function(...: FileNumberMode): number...
    read: function(...: (integer | FileStringMode)): string...
    read: function(...: (integer | FileMode)): ((string | number)...)
    read: function(...: (integer | string)): (string...)

    stderr: FILE
    stdin: FILE
    stdout: FILE
    tmpfile: function(): FILE?, string?, integer?
    type: function(obj: any): FileType?
    write: function(...: (string | number)): FILE?, string?, integer?
  end

  global record FILE
    userdata

    enum SeekWhence
      "set" "cur" "end"
    end

    enum SetVBufMode
      "no" "full" "line"
    end

    close: function(file: FILE): boolean?, string?, integer?
    flush: function(file: FILE): boolean?, string?, integer?

    lines: function(file: FILE): (function(): (string?))
    lines: function(file: FILE, ...: FileNumberMode): (function(): (number...))
    lines: function(file: FILE, ...: (integer | FileStringMode)): (function(): (string...))
    lines: function(file: FILE, ...: (integer | FileMode)): (function(): ((string | number)...))
    lines: function(file: FILE, ...: (integer | string)): (function(): (string...))

    read: function(file: FILE): string?
    read: function(file: FILE, ...: FileNumberMode): number...
    read: function(file: FILE, ...: (integer | FileStringMode)): string...
    read: function(file: FILE, ...: (integer | FileMode)): ((string | number)...)
    read: function(file: FILE, ...: (integer | string)): (string...)

    seek: function(file: FILE, whence?: SeekWhence, offset?: integer): integer?, string?, integer?
    setvbuf: function(file: FILE, mode: SetVBufMode, size?: integer): boolean?, string?, integer?

    write: function(file: FILE, ...: (string | number)): FILE?, string?, integer?

    __close: function(file: FILE)
  end

  global record math
    abs: function(x: integer): integer
    abs: function(x: number): number
    acos: function(x: number): number
    asin: function(x: number): number
    atan: function(y: number, x?: number): number
    --- Returns the smallest integer greater than or equal to `x`. Unlike Lua's, this function raises if no integer
    --- equals the result, such as for `1e300`, an infinity or NaN.
    ceil: function(x: number): integer
    cos: function(x: number): number
    deg: function(x: number): number
    exp: function(x: number): number
    --- Returns the largest integer less than or equal to `x`. Unlike Lua's, this function raises if no integer equals
    --- the result, such as for `1e300`, an infinity or NaN.
    floor: function(x: number): integer

    fmod: function(x: integer, y: integer): integer
    fmod: function(x: number, y: number): number

    frexp: function(x: number): number, integer
    huge: number
    ldexp: function(m: number, e: integer): number
    log: function(x: number, base?: number): number

    max: function<N is Numeric>(x: N, ...: N): N

    maxinteger: integer

    min: function<N is Numeric>(x: N, ...: N): N

    mininteger: integer

    -- An integer is its own integral part; a float's is a float (`math.modf(3.7)` is `3.0, 0.7`).
    modf: function(x: integer): integer, number
    modf: function(x: number): number, number
    pi: number
    rad: function(x: number): number

    random: function(m: integer, n?: integer): integer
    random: function(): number

    randomseed: function(x?: integer, y?: integer): integer, integer
    sin: function(x: number): number
    sqrt: function(x: number): number
    tan: function(x: number): number
    tointeger: function(x: any): integer?
    -- The kind of number `x` is, or nil if `x` is not a number.
    enum NumberType
      "integer" "float"
    end

    type: function(x: any): NumberType?
    ult: function(m: integer, n: integer): boolean
  end

  global record os
    record DateTable
      year: integer
      month: integer
      day: integer
      hour: integer
      min: integer
      sec: integer
      wday: integer
      yday: integer
      isdst: boolean
    end

    enum DateMode
      "!*t" "*t"
    end

    clock: function(): number

    date: function(format: DateMode, time?: integer): DateTable
    date: function(format?: string, time?: integer): string

    difftime: function(t2: integer, t1: integer): number
    -- All three values every time: the status is `true` or nil, then "exit" or "signal", then the code.
    execute: function(command: string): boolean?, string, integer
    exit: function(code?: (integer | boolean), close?: boolean)
    getenv: function(varname: string): string?
    remove: function(filename: string): boolean?, string?, integer?
    rename: function(oldname: string, newname: string): boolean?, string?, integer?
    setlocale: function(locale: string, category?: string): string?
    time: function(t?: DateTable): integer
    tmpname: function(): string
  end

  global record package
    config: string
    loaded: mut {string:any}
    preload: {string : function(modname?: string, extra?: any): (any) }
    --- Each searcher takes a module name and returns its loader and the loader's extra value. If it does not know the
    --- module, it returns a reason message (the standard searchers and the store's) or nothing.
    mut searchers: { (function(string): (((function(modname?: string, extra?: any): (any)) | string)?, any)) }

    -- The runtime removes `path`, `cpath`, `loadlib` and `searchpath` (core/surface.c). Modules come only from the
    -- database, so none of those fields are declared. A program outside the tree may not read `package`
    -- ([`lang.project_refusals`]), because `package.searchers[n]("cosmic.net")` would return the raw table of a C
    -- binding that unchecked calls could then reach. The tree check `package_readers` limits `package` reads in the
    -- tree to the files allowed to read it.
  end

  global record string
    byte: function(s: string, i?: integer): integer?
    byte: function(s: string, i: integer, j?: integer): integer...

    char: function(...: integer): string
    dump: function(f: function(...: any): (any...), strip?: boolean): string
    -- The checker types the captures of `find`, `match` and `gmatch`, and the arguments of a `gsub` callback, from a
    -- literal pattern (lang/check/init.tl, [`Calls.refine`]). A position capture `()` is an integer. These
    -- declarations hold for a non-literal pattern, where every capture is a string.
    find: function(s: string, pattern: string, init?: integer, plain?: boolean): integer?, integer?, string...
    format: function(formatstring: string, ...: any): string
    gmatch: function(s: string, pattern: string, init?: integer): (function(): string...)

    gsub: function(s: string, pattern: string, repl: string, n?: integer): string, integer
    gsub: function(s: string, pattern: string, repl: {string:string|integer|number}, n?: integer): string, integer
    gsub: function(s: string, pattern: string, repl: {integer:string|integer|number}, n?: integer): string, integer
    gsub: function(s: string, pattern: string, repl: function(): ((string | number)?), n?: integer): string, integer
    gsub: function(s: string, pattern: string, repl: function(string): ((string | number)?), n?: integer): string, integer
    gsub: function(s: string, pattern: string, repl: function(string, string?): ((string | number)?), n?: integer): string, integer
    gsub: function(s: string, pattern: string, repl: function(string, string?, string?): ((string | number)?), n?: integer): string, integer

    len: function(s: string): integer
    lower: function(s: string): string
    match: function(s: string, pattern: string, init?: integer): string...
    pack: function(fmt: string, ...: any): string
    packsize: function(fmt: string): integer
    rep: function(s: string, n: integer, sep?: string): string
    reverse: function(s: string): string
    sub: function(s: string, i: integer, j?: integer): string
    unpack: function(fmt: string, s: string, pos?: integer): any...
    upper: function(s: string): string
  end

  global record table
    type SortFunction = function<A>(A, A): boolean

    record PackTable<A>
      is {A}

      n: integer
    end

    concat: function(list: {(string | number)}, sep?: string, i?: integer, j?: integer): string

    insert: function<A>(list: mut {A}, pos: integer, value: A)
    insert: function<A>(list: mut {A}, value: A)

    move: function<A>(a1: mut {A}, f: integer, e: integer, t: integer): mut {A}
    move: function<A>(a1: {A}, f: integer, e: integer, t: integer, a2: mut {A}): mut {A}

    pack: function<T>(...: T): PackTable<T>
    pack: function(...: any): PackTable<any>

    remove: function<A>(list: mut {A}, pos?: integer): A?
    sort: function<A is Ordered>(list: mut {A}, comp?: function(A, A): boolean)
    sort: function<A>(list: mut {A}, comp: function(A, A): boolean)

    --- The checker types the result as `A...` when the range is shown to be inside the array. A key outside the array
    --- reads nil.
    unpack: function<A>(list: {A}, i?: integer, j?: integer): A?...
  end

  global record utf8
    char: function(...: integer): string
    charpattern: string
    codepoint: function(s: string, i?: integer, j?: integer, lax?: boolean): integer...
    codes: function(s: string, lax?: boolean): ((function(s: string, i?: integer): (integer, integer) | (nil)), string, integer)
    len: function(s: string, i?: integer, j?: integer, lax?: boolean): integer?, integer?
    offset: function(s: string, n: integer, i?: integer): integer?
  end

  local record StandardLibrary
    enum CollectGarbageCommand
      "collect"
      "count"
      "stop"
      "restart"
    end

    -- Lua 5.5's "param" option reads (and with a value, sets) one of the collector's parameters, and returns its
    -- value before the call. Lua 5.4's "setpause" and "setstepmul" are gone, and a mode takes no parameters.
    enum CollectGarbageParamOption
      "param"
    end

    enum CollectGarbageParam
      "minormul"
      "majorminor"
      "minormajor"
      "pause"
      "stepmul"
      "stepsize"
    end

    enum CollectGarbageStep
      "step"
    end

    enum CollectGarbageMode
      "incremental"
      "generational"
    end

    enum CollectGarbageIsRunning
      "isrunning"
    end

    type LoadFunction = function(): string?

    enum LoadMode
      "b" "t" "bt"
    end

    type XpcallMsghFunction = function(any): any...

    -- What `type` returns: the name of a value's basic type, so a comparison with another name (`type(x) == "int"`) is
    -- refused (`enum_member`). An integer and a float are both "number": `math.type` tells them apart.
    enum Type
      "nil" "boolean" "number" "string" "table" "function" "thread" "userdata"
    end

    arg: {string}
    -- assert's declared argument strips the nil, so
    -- `local db = assert(open(p))` yields A rather than handing
    -- `A | nil` straight back.
    assert: function<A>(v: A?): A
    assert: function<A, B>(v: A?, message: B, ...: any): (A, B, any...)
    -- What `v!` calls: returns `v` if it is not nil (including `false`), or raises `message` (passing a Failure
    -- through as-is) if `v` is nil.
    must: function<A>(v: A?): A
    must: function<A, B>(v: A?, message: B, ...: any): (A, B, any...)

    collectgarbage: function(opt?: CollectGarbageCommand): number
    collectgarbage: function(opt: CollectGarbageStep, arg?: integer): boolean
    collectgarbage: function(opt: CollectGarbageMode): string
    collectgarbage: function(opt: CollectGarbageParamOption, param: CollectGarbageParam, value?: integer): integer
    collectgarbage: function(opt: CollectGarbageIsRunning): boolean
    collectgarbage: function(opt: string, arg?: number): (boolean | number | string)

    dofile: function(filename?: string): any...

    error: function(message?: any, level?: integer): never
    getmetatable: function<T>(object: T): metatable<T>?
    -- An iterator called directly gives nil at the end, which `for` reads as the end and never as a value.
    ipairs: function<A>(t: {A}): ((function({A}, integer): (integer, A) | (nil)), {A}, integer)

    -- A chunk given no environment is loaded as text and runs with a fresh table of its own. That table holds the
    -- base functions that reach nothing else and share no state with the host (excluding `collectgarbage` and
    -- `warn`), plus copies of `coroutine`, `math`, `string`, `table` and `utf8` without `string.dump`, `math.random`
    -- and `math.randomseed`. A chunk that assigns into a library changes only its copy, and `getmetatable("x")`
    -- returns a copy of the string metatable. A method call on a string, `("x"):rep(2)`, goes through the real
    -- metatable to the host's own library, which the chunk cannot change. Thus `("x").dump` reaches the host's
    -- `string.dump`, which is harmless because the chunk can only load text. `print` writes to the host's standard
    -- output. The chunk has none of `require`, `package`, `_G` or `_ENV`, so it cannot load a module the build does
    -- not see, and its `load` takes only text. A program that needs more passes an environment, which supplies all of
    -- the chunk's globals.
    --
    -- No chunk is bytecode: `load` takes only text, whatever environment it is given, and raises on mode 'b' (or
    -- "bt") by name. Lua does not verify bytecode, so a crafted chunk would break the VM's memory safety by reading
    -- and writing memory it has no reference to and reaching anything the process can. A binary chunk given mode "t"
    -- or no mode fails to load with Lua's error ("attempt to load a binary chunk"). Load the source text instead.
    -- `loadfile` and `dofile` are removed, so a file's bytes reach a chunk only through this `load`, as text.
    --
    -- The chunk's environment is a `mut {string: any}` because the chunk assigns the globals it defines into that
    -- table, so a table with one value type would be unsound. [`cosmic.env`]'s [`Env.chunk`] builds an environment
    -- from a table of the values the chunk reads.
    load: function(chunk: (string | LoadFunction), chunkname?: string, mode?: LoadMode, env?: mut {string:any}): ((function(...: any): any...)?, string?)
    load: function(chunk: (string | LoadFunction), chunkname?: string, mode?: string, env?: mut {string:any}): ((function(...: any): any...)?, string?)

    loadfile: function(filename?: string, mode?: LoadMode, env?: mut {string:any}): ((function(...: any): any...)?, string?)
    loadfile: function(filename?: string, mode?: string, env?: mut {string:any}): ((function(...: any): any...)?, string?)

    next: function<K is Key, V>(t: {K:V}, index?: K): (K?, V?)

    pairs: function<K is Key, V>(t: {K:V}): ((function(t: {K:V}, index?: K): (K, V) | (nil)), {K:V}, K?)
    -- One overload for each count of arguments passed (0 to 6 for `pcall`, 0 to 3 for `xpcall`) and values returned
    -- (0 to 3, or any number of one type, `R...`). `pcall` returns `(true, R...) | (false, any)`. For `xpcall`, the
    -- failure branch is `(false, H | string)`: what the message handler returns, or the string Lua gives when the
    -- handler itself raises.
    pcall: function(f: (function())): (true) | (false, any)
    pcall: function<R1>(f: (function(): R1)): (true, R1) | (false, any)
    pcall: function<R1, R2>(f: (function(): (R1, R2))): (true, R1, R2) | (false, any)
    pcall: function<R1, R2, R3>(f: (function(): (R1, R2, R3))): (true, R1, R2, R3) | (false, any)
    pcall: function<A1>(f: (function(A1)), arg1: A1): (true) | (false, any)
    pcall: function<A1, R1>(f: (function(A1): R1), arg1: A1): (true, R1) | (false, any)
    pcall: function<A1, R1, R2>(f: (function(A1): (R1, R2)), arg1: A1): (true, R1, R2) | (false, any)
    pcall: function<A1, R1, R2, R3>(f: (function(A1): (R1, R2, R3)), arg1: A1): (true, R1, R2, R3) | (false, any)
    pcall: function<A1, A2>(f: (function(A1, A2)), arg1: A1, arg2: A2): (true) | (false, any)
    pcall: function<A1, A2, R1>(f: (function(A1, A2): R1), arg1: A1, arg2: A2): (true, R1) | (false, any)
    pcall: function<A1, A2, R1, R2>(f: (function(A1, A2): (R1, R2)), arg1: A1, arg2: A2): (true, R1, R2) | (false, any)
    pcall: function<A1, A2, R1, R2, R3>(f: (function(A1, A2): (R1, R2, R3)), arg1: A1, arg2: A2): (true, R1, R2, R3) | (false, any)
    pcall: function<A1, A2, A3>(f: (function(A1, A2, A3)), arg1: A1, arg2: A2, arg3: A3): (true) | (false, any)
    pcall: function<A1, A2, A3, R1>(f: (function(A1, A2, A3): R1), arg1: A1, arg2: A2, arg3: A3): (true, R1) | (false, any)
    pcall: function<A1, A2, A3, R1, R2>(f: (function(A1, A2, A3): (R1, R2)), arg1: A1, arg2: A2, arg3: A3): (true, R1, R2) | (false, any)
    pcall: function<A1, A2, A3, R1, R2, R3>(f: (function(A1, A2, A3): (R1, R2, R3)), arg1: A1, arg2: A2, arg3: A3): (true, R1, R2, R3) | (false, any)
    pcall: function<A1, A2, A3, A4>(f: (function(A1, A2, A3, A4)), arg1: A1, arg2: A2, arg3: A3, arg4: A4): (true) | (false, any)
    pcall: function<A1, A2, A3, A4, R1>(f: (function(A1, A2, A3, A4): R1), arg1: A1, arg2: A2, arg3: A3, arg4: A4): (true, R1) | (false, any)
    pcall: function<A1, A2, A3, A4, R1, R2>(f: (function(A1, A2, A3, A4): (R1, R2)), arg1: A1, arg2: A2, arg3: A3, arg4: A4): (true, R1, R2) | (false, any)
    pcall: function<A1, A2, A3, A4, R1, R2, R3>(f: (function(A1, A2, A3, A4): (R1, R2, R3)), arg1: A1, arg2: A2, arg3: A3, arg4: A4): (true, R1, R2, R3) | (false, any)
    pcall: function<A1, A2, A3, A4, A5>(f: (function(A1, A2, A3, A4, A5)), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5): (true) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, R1>(f: (function(A1, A2, A3, A4, A5): R1), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5): (true, R1) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, R1, R2>(f: (function(A1, A2, A3, A4, A5): (R1, R2)), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5): (true, R1, R2) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, R1, R2, R3>(f: (function(A1, A2, A3, A4, A5): (R1, R2, R3)), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5): (true, R1, R2, R3) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, A6>(f: (function(A1, A2, A3, A4, A5, A6)), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5, arg6: A6): (true) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, A6, R1>(f: (function(A1, A2, A3, A4, A5, A6): R1), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5, arg6: A6): (true, R1) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, A6, R1, R2>(f: (function(A1, A2, A3, A4, A5, A6): (R1, R2)), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5, arg6: A6): (true, R1, R2) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, A6, R1, R2, R3>(f: (function(A1, A2, A3, A4, A5, A6): (R1, R2, R3)), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5, arg6: A6): (true, R1, R2, R3) | (false, any)
    pcall: function<R>(f: (function(): R...)): (true, R...) | (false, any)
    pcall: function<A1, R>(f: (function(A1): R...), arg1: A1): (true, R...) | (false, any)
    pcall: function<A1, A2, R>(f: (function(A1, A2): R...), arg1: A1, arg2: A2): (true, R...) | (false, any)
    pcall: function<A1, A2, A3, R>(f: (function(A1, A2, A3): R...), arg1: A1, arg2: A2, arg3: A3): (true, R...) | (false, any)
    pcall: function<A1, A2, A3, A4, R>(f: (function(A1, A2, A3, A4): R...), arg1: A1, arg2: A2, arg3: A3, arg4: A4): (true, R...) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, R>(f: (function(A1, A2, A3, A4, A5): R...), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5): (true, R...) | (false, any)
    pcall: function<A1, A2, A3, A4, A5, A6, R>(f: (function(A1, A2, A3, A4, A5, A6): R...), arg1: A1, arg2: A2, arg3: A3, arg4: A4, arg5: A5, arg6: A6): (true, R...) | (false, any)
    --- Writes its arguments to standard output, separated by tabs and followed by a newline. Each argument uses
    --- `tostring`, except a table with no `__tostring` or `__name` (a record, a list, a map, or an instance of a
    --- class with no `__tostring`, formatted by its fields). That table is formatted as JSON with
    --- [`Json.encode_any`]'s `"fractured"` layout if JSON can represent it in at most 1 MiB. Otherwise, it is
    --- formatted by its address, as `tostring` gives it.
    print: function(...: any)
    rawequal: function(v1: any, v2: any): boolean

    rawget: function<K is Key, V>(t: {K:V}, index: K): V?
    rawget: function(t: any, index: any): any

    rawlen: function(v: {any:any}): integer

    -- TODO: a record whose fields all share a type reads as that map, so `rawset(r, "undeclared", v)` still writes a key it does not declare; refuse it once a record no longer reads as a map (closed records).
    rawset: function<K is Key, V>(t: mut {K:V}, index: K, value: V): mut {K:V}

    require: function(modname: string): any

    select: function<T>(n: integer, ...: T): T...
    select: function(n: integer, ...: any): any...
    select: function(n: string, ...: any): integer

    setmetatable: function<T>(t: T, mt: metatable<T>): T

    tonumber: function(e: any): number?
    tonumber: function(e: any, base: integer): integer?

    tostring: function(v: any): string
    type: function(v: any): Type
    warn: function(msg: string, ...: string)
    xpcall: function<H>(f: (function()), msgh: (function(any): H)): (true) | (false, H | string)
    xpcall: function<R1, H>(f: (function(): R1), msgh: (function(any): H)): (true, R1) | (false, H | string)
    xpcall: function<R1, R2, H>(f: (function(): (R1, R2)), msgh: (function(any): H)): (true, R1, R2) | (false, H | string)
    xpcall: function<R1, R2, R3, H>(f: (function(): (R1, R2, R3)), msgh: (function(any): H)): (true, R1, R2, R3) | (false, H | string)
    xpcall: function<A1, H>(f: (function(A1)), msgh: (function(any): H), arg1: A1): (true) | (false, H | string)
    xpcall: function<A1, R1, H>(f: (function(A1): R1), msgh: (function(any): H), arg1: A1): (true, R1) | (false, H | string)
    xpcall: function<A1, R1, R2, H>(f: (function(A1): (R1, R2)), msgh: (function(any): H), arg1: A1): (true, R1, R2) | (false, H | string)
    xpcall: function<A1, R1, R2, R3, H>(f: (function(A1): (R1, R2, R3)), msgh: (function(any): H), arg1: A1): (true, R1, R2, R3) | (false, H | string)
    xpcall: function<A1, A2, H>(f: (function(A1, A2)), msgh: (function(any): H), arg1: A1, arg2: A2): (true) | (false, H | string)
    xpcall: function<A1, A2, R1, H>(f: (function(A1, A2): R1), msgh: (function(any): H), arg1: A1, arg2: A2): (true, R1) | (false, H | string)
    xpcall: function<A1, A2, R1, R2, H>(f: (function(A1, A2): (R1, R2)), msgh: (function(any): H), arg1: A1, arg2: A2): (true, R1, R2) | (false, H | string)
    xpcall: function<A1, A2, R1, R2, R3, H>(f: (function(A1, A2): (R1, R2, R3)), msgh: (function(any): H), arg1: A1, arg2: A2): (true, R1, R2, R3) | (false, H | string)
    xpcall: function<A1, A2, A3, H>(f: (function(A1, A2, A3)), msgh: (function(any): H), arg1: A1, arg2: A2, arg3: A3): (true) | (false, H | string)
    xpcall: function<A1, A2, A3, R1, H>(f: (function(A1, A2, A3): R1), msgh: (function(any): H), arg1: A1, arg2: A2, arg3: A3): (true, R1) | (false, H | string)
    xpcall: function<A1, A2, A3, R1, R2, H>(f: (function(A1, A2, A3): (R1, R2)), msgh: (function(any): H), arg1: A1, arg2: A2, arg3: A3): (true, R1, R2) | (false, H | string)
    xpcall: function<A1, A2, A3, R1, R2, R3, H>(f: (function(A1, A2, A3): (R1, R2, R3)), msgh: (function(any): H), arg1: A1, arg2: A2, arg3: A3): (true, R1, R2, R3) | (false, H | string)
    xpcall: function<R, H>(f: (function(): R...), msgh: (function(any): H)): (true, R...) | (false, H | string)
    xpcall: function<A1, R, H>(f: (function(A1): R...), msgh: (function(any): H), arg1: A1): (true, R...) | (false, H | string)
    xpcall: function<A1, A2, R, H>(f: (function(A1, A2): R...), msgh: (function(any): H), arg1: A1, arg2: A2): (true, R...) | (false, H | string)
    xpcall: function<A1, A2, A3, R, H>(f: (function(A1, A2, A3): R...), msgh: (function(any): H), arg1: A1, arg2: A2, arg3: A3): (true, R...) | (false, H | string)
    _VERSION: string
  end

  global arg <const> = StandardLibrary.arg
  global assert <const> = StandardLibrary.assert
  global must <const> = StandardLibrary.must
  global collectgarbage <const> = StandardLibrary.collectgarbage
  global dofile <const> = StandardLibrary.dofile
  global error <const> = StandardLibrary.error
  global getmetatable <const> = StandardLibrary.getmetatable
  global load <const> = StandardLibrary.load
  global loadfile <const> = StandardLibrary.loadfile
  global next <const> = StandardLibrary.next
  global pairs <const> = StandardLibrary.pairs
  global pcall <const> = StandardLibrary.pcall
  global print <const> = StandardLibrary.print
  global rawequal <const> = StandardLibrary.rawequal
  global rawget <const> = StandardLibrary.rawget
  global rawlen <const> = StandardLibrary.rawlen
  global rawset <const> = StandardLibrary.rawset
  global require <const> = StandardLibrary.require
  global select <const> = StandardLibrary.select
  global setmetatable <const> = StandardLibrary.setmetatable
  global tostring <const> = StandardLibrary.tostring
  global tonumber <const> = StandardLibrary.tonumber
  global ipairs <const> = StandardLibrary.ipairs
  global type <const> = StandardLibrary.type
  global xpcall <const> = StandardLibrary.xpcall
  global _VERSION <const> = StandardLibrary._VERSION
end
