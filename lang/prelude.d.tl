--- @kind language
-- Core language definitions, valid before the standard library loads, as the checker reads them.
--
-- `any`, `thread` and `userdata` are not declarations: `any` and `thread` are primitive types, and a `userdata`
-- record is declared by the `userdata` marker in its body.
do
  global record metatable<T>
    enum Mode
      "k" "v" "kv"
    end

    __call?: function(T, ...: any): any...
    __mode?: Mode
    __name?: string
    __tostring?: function(T): string
    __pairs?: function<K, V>(T): function(): (K, V)

    -- TODO: `__index` is `any`, although Lua accepts a function, a table or a value whose own metatable has an
    -- `__index`. Narrow it once the checker has a type for a value Lua can index, which no type expresses today.
    __index?: any
    __newindex?: any

    __gc?: function(T)
    __close?: function(T)

    __add?: function<A, B, C>(A, B): C
    __sub?: function<A, B, C>(A, B): C
    __mul?: function<A, B, C>(A, B): C
    __div?: function<A, B, C>(A, B): C
    __idiv?: function<A, B, C>(A, B): C
    __mod?: function<A, B, C>(A, B): C
    __pow?: function<A, B, C>(A, B): C
    __band?: function<A, B, C>(A, B): C
    __bor?: function<A, B, C>(A, B): C
    __bxor?: function<A, B, C>(A, B): C
    __shl?: function<A, B, C>(A, B): C
    __shr?: function<A, B, C>(A, B): C
    __concat?: function<A, B, C>(A, B): C

    __len?: function<A>(T): A
    __unm?: function<A>(T): A
    __bnot?: function<A>(T): A

    __eq?: function<A, B>(A, B): boolean
    __lt?: function<A, B>(A, B): boolean
    __le?: function<A, B>(A, B): boolean
  end
end
