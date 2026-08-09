# scry_graph

The `graph` kind for [Scry](https://github.com/joetjen/scry)
(lang_spec.md §8.1) — a `scry_<kind>` package (impl_spec.md §2), the
first real, shipped package to fill `body_item_ep1`'s EP1(b)
block-opening shape for real (previously only fixture-tested in
`scry_core`'s own `GrammarComposeTest`'s `@graph_like_fragment`,
standing in for exactly this package). `PATH` additionally fills an
EP1(d) "value pseudo-field" shape, meaningful only inside a `VIA` body.

## Scope and two real findings from building this

**No traversal execution semantics are specified anywhere in either
spec** — the same category of gap `DEEP` had. `lang_spec.md` §8.1
gives only syntax (`VIA <edge> [SHORTEST] [BACKWARD] [HOPS <a>-<b>]
[WHERE <predicate>] [DISTINCT] [ORDER BY ...] [LIMIT ... [OFFSET
...]] { <body> }`) and one non-traversing example; no data model
(node/edge/adjacency) is defined anywhere — `lang_spec.md` explicitly
punts "edge" to "backend-only knowledge." Decided directly with this
repo's own maintainer, not inferred: `PATH` projects as the ordered
list of full node rows for that specific traversal, start through end
inclusive.

**No existing engine can represent a graph at all** — the same problem
`scry_document` already found for hierarchical documents. So this
package reuses the exact `%{[String.t(), ...] => [row]}` shape every
engine's own `conn` already has for ordinary top-level `SELECT`
resolution (`Scry.Graph.Conn`'s own `nodes`), and adds only what's
genuinely new: an id-keyed adjacency index (`edges`). `Scry.Graph.
Executor` operates on `Scry.Graph.Conn.t()` directly rather than
dispatching through `Scry.Core.EngineBehaviour`, since no existing
callback receives the whole graph `VIA` needs.

**More than one `VIA` in the same body projects under `"via"` (single
occurrence) or `"via_1"`/`"via_2"`/... (order of appearance, two or
more)** — confirmed necessary, not hypothetical: `lang_spec.md`'s own
§8.1 worked example uses the *same* edge name (`knows`) twice in one
body with different modifiers, so the edge name itself can't be the
output key without silently overwriting one occurrence.

**Deliberately out of scope this round**: `VIA`/`PATH` combined with
`GROUP BY` (an aggregated row no longer corresponds to one specific
node) and `%Scry.Core.CombinedQuery{}` (`UNION`/etc.) both return a
clear `{:error, {:unsupported, ...}}`. A real backing adapter (Neo4j/
`scry_engine_bolt_sips`, per `impl_spec.md` §6) is a separate, future
increment — no real product motivates one yet.

Source: <https://github.com/joetjen/scry_graph>. Specs live in the
separate [`scry`](https://github.com/joetjen/scry) repository; the
composition machinery this composes against lives in
[`scry_core`](https://github.com/joetjen/scry_core).

## Usage

```elixir
alias Scry.Graph.{Conn, Executor}

conn =
  Conn.new(
    %{
      ["Person"] => [
        %{"id" => "alice", "name" => "Alice", "age" => 30},
        %{"id" => "bob", "name" => "Bob", "age" => 35},
        %{"id" => "carol", "name" => "Carol", "age" => 40}
      ]
    },
    %{
      {"alice", "knows"} => ["bob"],
      {"bob", "knows"} => ["carol"]
    }
  )

{:ok, query} =
  Scry.Graph.parse(~s"""
  SELECT Person WHERE name = "Alice" {
      VIA knows SHORTEST HOPS 1-5 WHERE name = "Bob" { PATH },
      VIA knows HOPS 1-3 WHERE age > 30 ORDER BY age DESC LIMIT 5 { name, age }
  }
  """)

{:ok, cursor} = Executor.run(query, conn)
Scry.Core.Cursor.to_list(cursor)
# [%{"via_1" => [%{"path" => [%{"name" => "Alice", ...}, %{"name" => "Bob", ...}]}],
#    "via_2" => [%{"name" => "Carol", "age" => 40}, %{"name" => "Bob", "age" => 35}]}]
```

Every node **must have a string `"id"` field** — `VIA` needs a stable
way to look a target node back up regardless of which `source` it
lives under; `edges` is keyed by that same id. `HOPS` defaults to
`{1, 1}` (exactly one hop) when omitted, matching Cypher's own default
— the graph kind's own namesake reference language (lang_spec.md §11).
Cycles are handled by excluding a node already visited within the
*same* path — a real cycle in the graph terminates the traversal
instead of looping forever, without needing `HOPS` to bound it (though
`HOPS` still bounds *how far* a traversal explores either way). Without
`SHORTEST`, multiple distinct paths reaching the same node all survive
as separate rows (each with its own `PATH`, if selected) — add
`DISTINCT` if you want them collapsed once projected.

A query with no `VIA`/`PATH` at all parses (and executes) exactly the
way `Scry.Core.parse/1`/`Scry.Core.Executor.run/4` already handle it —
the merged grammar still runs every one of core's own rules unchanged;
only `body_item_ep1` is new. `Scry.Graph.Executor.run/3` returns a lazy
`Scry.Core.Cursor.t()`, the same widened contract every other kind's
own executor already has.

## Installation

```elixir
def deps do
  [
    {:scry_graph, "~> 0.1.0"}
  ]
end
```

## Documentation

Documentation is generated with [ExDoc](https://github.com/elixir-lang/ex_doc):

- Released versions are published to [HexDocs](https://hexdocs.pm) once the
  package ships, at <https://hexdocs.pm/scry_graph>.
- Latest `main` is built and deployed automatically by
  [`.github/workflows/docs.yml`](.github/workflows/docs.yml) to
  [GitHub Pages](https://joetjen.github.io/scry_graph/) on every push to `main`.
