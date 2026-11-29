"""Generate the bindings package from the node catalog. TODO(lang).

The skill's references/binding-layers.md specifies every rule below; follow
it mechanically. `catalog` is a wasdon_pack.Catalog (see model.py).

generate(catalog, out) writes, into `out` (it becomes `<project>/bindings/`):

  Layer 1 "raw" (the -sys layer), one file, generated:
    for node in catalog.externs:
        a function import with
          import module  "wasdon.v1"
          import name    node.name           (exact, never changed)
          local name     node.symbol         (escape keywords)
          parameters     node.wasm_params    (in order: receiver first)
          result         node.wasm_result    (None -> no result)

  Layer 2 "typed", generated from the same catalog:
    one nominal handle type per Udon type t in catalog.types with
    t.is_handle (wrapping one i32; never arithmetic on it),
    one member per node in catalog.by_owner[t.name], named from
    node.member_name (or node.property for getters/setters where your
    language has properties), parameters typed from each Port:
      passing "value"  -> the native scalar for port.type
                          (SystemBoolean -> bool, narrow ints -> 32-bit int)
      passing "handle" -> the handle type catalog.handle_type(port.type),
                          or your Object type when that is None
      passing "cell"   -> your Cell/array wrapper of port.type
      role "generic"   -> a SystemType handle
    and calling the raw function.

  The hand-written library/ folder (Layer 3) is copied over `out` after
  generate() returns, so library files may import the generated ones.

describe(node, catalog) returns the declaration (or call expression) a
user writes for this node, shown by `wasdon nodes search --lang <id>`.

probe(catalog, project) overwrites the project's entry source so that the
module calls every node in catalog.externs at least once through the raw
layer, with zero/default arguments, split over exported events named
Probe0, Probe1, ... (about 64 calls each), and keeps an empty `_start`.
The CLI builds it and checks every name appears in the assembly; nothing
is executed.

Keep generation linear in the number of nodes (33k externs): build lists of
strings and write each file once with wasdon_pack.write().
"""
from wasdon_pack import write, sanitize, escape, unique, snake_case, lower_camel  # noqa: F401

# TODO(lang): every reserved word of your language (identifiers that collide get a trailing "_").
KEYWORDS = set()


def generate(catalog, out):
    # TODO(lang): write the raw and typed layers into out (Step 4). Until then
    # this writes nothing, so Step 3's hand-written hello-world can be built;
    # the `bindings` conformance case fails until files are written.
    return


def describe(node, catalog):
    raise NotImplementedError("TODO(lang): return the declaration of one node")


def probe(catalog, project):
    raise NotImplementedError("TODO(lang): write a source that calls every node")
