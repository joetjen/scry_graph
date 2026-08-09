defmodule Scry.Graph do
  @moduledoc """
  The `graph` kind for [Scry](https://github.com/joetjen/scry)
  (lang_spec.md §8.1) -- `VIA <edge> [SHORTEST] [BACKWARD] [HOPS
  <a>-<b>] [WHERE <predicate>] [DISTINCT] [ORDER BY ...] [LIMIT ...
  [OFFSET ...]] { <body> }` and `PATH` only. This package's own
  README/CHANGELOG have the full scope reasoning.

  `parse/1` mirrors `Scry.Core.parse/1`'s own shape and is the intended
  entry point for anything outside this package that only needs to
  parse. `Scry.Graph.Executor.run/3` is the intended entry point for
  anything that also needs to *execute* a parsed query -- `VIA`/`PATH`
  mean nothing to `Scry.Core.Executor` on its own, and, like `scry_
  document`'s own `DEEP`/`PARENT`/`SIBLINGS`/`ANCESTORS`, need access
  to the *whole* graph (nodes and edges), not just one already-resolved
  source's own rows -- see `Scry.Graph.Executor`'s own moduledoc for
  the full "why a graph executor can't be a pure AST-rewrite-then-
  delegate pass" reasoning.
  """

  alias Scry.Core.{CombinedQuery, Query}

  @doc """
  Parses `source` (Scry query text) into a `%Scry.Core.Query{}` (or a
  `%Scry.Core.CombinedQuery{}`, per `Scry.Core.parse/1`'s own combinator
  handling), using `Scry.Graph.Grammar.Compiled` -- checked-in,
  pre-generated from core merged with this package's own fragment (see
  `Scry.Graph.Grammar`'s own moduledoc). A `VIA { ... }` body item
  resolves into `{:variant, {:via, edge, opts, body_items}}` inside
  `query.select` (core's own `body_item` handler wraps every
  `body_item_ep1` contribution in `{:variant, ...}` automatically); a
  lone `PATH` resolves into `{:variant, :path}`. A query with neither
  behaves exactly as `Scry.Core.parse/1` already does, since every one
  of core's own rules is unchanged by this package's own composition.
  Neither construct is executed by `parse/1` itself -- see `Scry.
  Graph.Executor.run/3` for that.
  """
  @spec parse(String.t()) :: {:ok, Query.t() | CombinedQuery.t()} | {:error, term()}
  def parse(source) when is_binary(source) do
    Scry.Graph.Grammar.Compiled.run(source, nil)
  end
end
