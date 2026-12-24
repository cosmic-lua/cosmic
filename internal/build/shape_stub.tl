--- The [`cosmic.shape`] that the build's tests of a module resolving `record_of` read in place of the library: the names the
--- code the build writes for a record refers to, and no more.
local record ShapeStub
end

--- The text of the stub, by the name of the module it stands for.
function ShapeStub.standard(): mut {string: string}
  return {
    ["cosmic.shape"] = [[
local record Shape
  enum Mode
    "plain"
    "strict"
    "lenient"
  end
  record Node
    kind: string
    optional: boolean
    of?: Node
    fields?: {string: Node}
    strict?: boolean
    values?: {string | number | boolean}
  end
  record Miss
    code: string
    message: string
    steps: {string | integer}
  end
  record Spec<T>
    check: function(value: any): (true, T) | (false, Miss)
  end
  record Typed<T is Some>
    spec: Spec<T>
    name: string
    make: function(mode: Shape.Mode): Spec<T>
    node: Node
    into: function(self: Typed<T>, value: any): (T) | (nil, string)
  end
  record Build
    object: function(value: any, names: {string}, mode: Shape.Mode): (true, {any: any}) | (false, Miss)
    optional: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<A?>
    list: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<{A}>
    map: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<{string: A}>
    get: function(t: {any: any}, name: string): any
    under: function(miss: Miss, step: string | integer): Miss
    not_one_of: function(value: any, ...: string): Miss
    arm: function(value: any, names: {string}): (true, integer) | (false, Miss)
  end
  build: Build
  integer: Spec<integer>
  record_of: function<T is Some>(name: string, make?: function(mode: Mode): Spec<T>, node?: Node): Typed<T>
end
Shape.build, Shape.integer, Shape.record_of = error()
return Shape
]],
  }
end

return ShapeStub
