defmodule Scry.Graph.Conn do
  @moduledoc """
  The graph `Scry.Graph.Executor.run/3` reads from -- a reference
  structure, not a real backing adapter (`impl_spec.md` §6 names Neo4j/
  `scry_engine_bolt_sips` as the eventual day-one product for this
  kind, but that's a real, separate future increment; this package's
  own README/CHANGELOG have the full "why no `scry_engine_*` package
  this round" reasoning, the same one `scry_document`'s own `Conn`
  already gives).

  Two parts, since nothing in this ecosystem has an adjacency concept
  today (confirmed before writing this, not assumed -- every real
  engine and the shared test fixtures hard-assume a flat `%{source =>
  rows}` shape with no notion of edges at all):

    * `nodes` -- the exact `%{[String.t(), ...] => [row]}` shape every
      other engine's own `conn` already has (`Scry.Engine.InMemory.
      Conn`, e.g.) for ordinary top-level `SELECT` resolution. No new
      storage primitive. **Every row must have a string `"id"` field**
      -- the one new requirement, needed so a `VIA` traversal has a
      stable way to look a target node back up regardless of which
      `source` it lives under (the same `"id"` convention `Scry.Test.
      Core.Seed`'s own fixtures already follow).
    * `edges` -- `%{{id, edge_name} => [id, ...]}`, outgoing adjacency,
      keyed by the *source* node's own id and the edge's own name. The
      one genuinely new piece. `Scry.Graph.Executor` builds a `%{id =>
      {source, row}}` index by scanning `nodes` once per `run/3` call,
      and inverts `edges` on demand for `BACKWARD` traversal --
      reference-engine scale, not optimized for large graphs (stated
      explicitly, the same "not a production adapter" framing `Scry.
      Document.Conn` already carries).
  """

  @typedoc "Keyed by source path (e.g. `[\"Person\"]`); every row must have a string \"id\" field."
  @type nodes :: %{optional([String.t()]) => [Scry.Core.EngineBehaviour.row()]}

  @typedoc "Outgoing adjacency: `{from_id, edge_name}` -> every reachable `to_id` one hop away."
  @type edges :: %{optional({String.t(), String.t()}) => [String.t()]}

  @type t :: %__MODULE__{nodes: nodes(), edges: edges()}

  defstruct nodes: %{}, edges: %{}

  @doc "Builds a `Conn` from plain `nodes`/`edges` maps -- both empty by default."
  @spec new(nodes(), edges()) :: t()
  def new(nodes \\ %{}, edges \\ %{}) when is_map(nodes) and is_map(edges) do
    %__MODULE__{nodes: nodes, edges: edges}
  end
end
