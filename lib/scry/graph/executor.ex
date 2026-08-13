defmodule Scry.Graph.Executor do
  @moduledoc """
  Runs a parsed graph query against a `Scry.Graph.Conn.t()` --
  interprets `VIA`/`PATH` (lang_spec.md §8.1), neither of which `Scry.
  Core.Executor`/`Scry.Core.QueryOps` has any notion of.

  **Why this can't be a pure AST-rewrite-then-delegate pass the way
  `Scry.TimeSeries.Executor` is**, the same reasoning `Scry.Document.
  Executor`'s own moduledoc already establishes for a different kind:
  `VIA` needs the *whole* graph (every node, the full edge index), not
  just the rows behind one already-resolved source -- no existing
  `Scry.Core.EngineBehaviour` callback receives that. So this module
  takes `Scry.Graph.Conn.t()` directly.

  **Concretely:**

    * The top-level query is ordinary -- `source`/`WHERE`/`ORDER BY`/
      `LIMIT`/plain fields delegate entirely to `Scry.Core.QueryOps.
      run_flat/3`, exactly like any other engine. No graph-specific
      logic runs until a `VIA`/`PATH` body item, or a nested `%Scry.
      Core.Query{}` (Scry's own `JOIN` equivalent), is actually found.
    * A nested `%Scry.Core.Query{}` body item is the one shape `run_flat/3`
      genuinely cannot resolve at all (confirmed via a real
      `FunctionClauseError`, not assumed; `Scry.Core.QueryOps.
      resolve_correlated_nested/5`'s own moduledoc has the full story),
      found via the identical gap already fixed in `scry_document`'s own,
      structurally identical executor. Fixed via `resolve_correlated_nested/5`,
      called with a `fetch_fn` that recurses back into this module's own
      `run/3` (so a nested `SELECT` may itself contain another nested
      `SELECT`, or this package's own `VIA`/`PATH`, fully recursively).
      Correlation always resolves against the *original, top-level*
      query's own source name, even when this recurses into a `VIA`'s
      own inner body -- correlating to anything else from inside a
      `VIA`'s own nested body is a real, stated scope limit (lang_spec.md/
      impl_spec.md define no correlation semantics for that position at
      all), not silently wrong.
    * `VIA <edge> [modifiers] { body }`: reads the current row's own
      `"id"` field (required on every node -- `Scry.Graph.Conn`'s own
      moduledoc has the full reasoning), enumerates every *simple*
      path (no revisiting a node within the same path -- cycle
      avoidance) reachable via `edge`-named adjacency at every depth in
      `hops` (default `{1, 1}` when `HOPS` is omitted, matching
      Cypher's own default-one-hop convention -- the graph kind's own
      namesake reference language, lang_spec.md §11), `BACKWARD`
      switching to incoming edges. `SHORTEST` keeps only the minimum-
      depth path(s) per reached node. `WHERE`/`ORDER BY` are evaluated
      against each *candidate end node's own raw row* (before `body`'s
      own projection -- the same "sort/filter on raw data, project
      afterward" order `Scry.Core.QueryOps` itself already uses, since
      `ORDER BY` may reference a field `body` never selects), reusing
      the exact synthetic-marker-through-`run_flat` technique `Scry.
      Document.Executor` already established. `DISTINCT`/`LIMIT`/
      `OFFSET` apply afterward, to the *final projected* rows (`Scry.
      Core.QueryOps`'s own confirmed `WHERE -> ORDER -> project ->
      DISTINCT -> LIMIT/OFFSET` pipeline order, traced directly from
      its source, not assumed) -- a plain `Enum.uniq/1` plus drop/take,
      not a second `run_flat` round-trip (a marker-tagged row is always
      unique by construction, so `DISTINCT` could never fire correctly
      against it).
    * `PATH`: the ordered list of full node rows for *that specific
      traversal*, start through end inclusive -- confirmed with the
      project owner as the intended shape (every other value in this
      language is already a row/field, not a synthetic id). Outside
      any enclosing `VIA` body, `PATH` is `{:error, {:unsupported,
      :path_outside_via}}` rather than silently resolving to nothing.
    * **More than one `VIA` in the same body projects under `"via"` if
      it's the only one, or `"via_1"`/`"via_2"`/... (order of
      appearance) if there's more than one** -- confirmed necessary,
      not a hypothetical: lang_spec.md's own §8.1 worked example uses
      the *same* edge name (`knows`) twice in one body with different
      modifiers, so the edge name itself can't be the output key
      without silently overwriting one occurrence. Each value is a
      list of projected rows (0 or more matches) -- `VIA` is
      inherently one-to-many, unlike `scry_document`'s own singular
      `PARENT`.
    * A `VIA`/`PATH` combined with `GROUP BY` is `{:error, {:unsupported,
      :via_with_group_by}}` -- an aggregated row no longer corresponds
      to one specific node, the same scope limit `scry_document`
      already states for its own pseudo-fields. `%Scry.Core.
      CombinedQuery{}` is `{:error, {:unsupported, :combined_query}}`
      this round, not the focal capability.
    * A key holding more than one node with the same `"id"` is not
      guarded against -- `build_id_index/1` lets a later row silently
      win, a reference-engine-scale simplification stated here rather
      than silently relied upon.
  """

  alias Scry.Core.{Cursor, Query, QueryOps}
  alias Scry.Graph.Conn

  @row_marker_field "__scry_graph_row__"
  @path_marker_field "__scry_graph_path__"

  @doc """
  Runs `query` against `conn`, returning a lazy `Scry.Core.Cursor.t()`
  -- the same widened contract `Scry.Core.Executor.run/3,4`/`Scry.
  TimeSeries.Executor.run/5`/`Scry.Document.Executor.run/3` already
  have.
  """
  @spec run(Query.t() | Scry.Core.CombinedQuery.t(), Conn.t(), map()) ::
          {:ok, Cursor.t()} | {:error, term()}
  def run(query, conn, params \\ %{})

  def run(%Scry.Core.CombinedQuery{}, %Conn{}, _params) do
    {:error, {:unsupported, :combined_query}}
  end

  def run(%Query{} = query, %Conn{nodes: nodes, edges: edges} = conn, params) do
    with {:ok, rows} <- fetch_source(nodes, query.source) do
      if special_items?(query.select) do
        run_with_special_items(query, rows, nodes, edges, conn, params)
      else
        # Neither VIA/PATH nor a nested SELECT anywhere in this query's
        # own top-level select -- nothing graph-specific to do.
        # Delegating wholesale, unmodified query included, is the
        # correctness-critical path here: GROUP BY/aggregation only
        # works correctly when `run_flat/3` sees every row belonging
        # to a group *at once* -- the marker-per-row technique
        # `run_with_special_items/6` needs is only ever safe for a
        # non-grouped, row-for-row correspondence (confirmed by a
        # real, caught-by-test regression: an ordinary `GROUP BY` with
        # no special items at all silently miscounted under the marker
        # path, since it necessarily processes one row at a time and
        # never lets `run_flat/3` see the whole group).
        with {:ok, enumerable} <- QueryOps.run_flat(rows, query, params) do
          {:ok, Cursor.new(enumerable)}
        end
      end
    end
  end

  defp run_with_special_items(query, rows, nodes, edges, conn, params) do
    with :ok <- validate_no_grouping(query),
         {:ok, ordered_rows} <- order_and_limit(rows, query, params) do
      id_index = build_id_index(nodes)
      own_name = List.last(query.source)

      case project_all(ordered_rows, query.select, id_index, edges, conn, own_name, params) do
        {:ok, projected} -> {:ok, Cursor.new(projected)}
        {:error, _reason} = error -> error
      end
    end
  end

  defp validate_no_grouping(%Query{group_bys: []}), do: :ok
  defp validate_no_grouping(_query), do: {:error, {:unsupported, :via_with_group_by}}

  # A bare nested `%Scry.Core.Query{}` body item needs the identical
  # per-row marker path `VIA`/`PATH` do -- `run_flat/3` cannot resolve
  # one at all (`Scry.Core.QueryOps.resolve_correlated_nested/5`'s own
  # moduledoc has the full "confirmed via a real FunctionClauseError"
  # story; found via the identical gap already fixed in `scry_document`'s
  # own, structurally identical executor).
  defp special_items?(body_items) do
    Enum.any?(body_items, fn
      {:variant, {:via, _edge, _opts, _body}} -> true
      {:variant, :path} -> true
      %Query{} -> true
      _other -> false
    end)
  end

  defp fetch_source(nodes, source) do
    case Map.fetch(nodes, source) do
      {:ok, rows} -> {:ok, rows}
      :error -> {:error, {:query_error, {:no_such_source, source}}}
    end
  end

  defp build_id_index(nodes) do
    for {source, rows} <- nodes, row <- rows, into: %{} do
      {Map.fetch!(row, "id"), {source, row}}
    end
  end

  # Threads a unique, synthetic per-row index through `run_flat/3` (not
  # the row itself -- two distinct rows can be structurally identical)
  # so the post-filter/order/limit survivor list can be mapped back to
  # its own original row. Mirrors `Scry.Document.Executor`'s own
  # identical technique.
  defp order_and_limit(rows, query, params) do
    indexed = Enum.with_index(rows)
    lookup = Map.new(indexed, fn {row, idx} -> {idx, row} end)
    tagged_rows = Enum.map(indexed, fn {row, idx} -> Map.put(row, @row_marker_field, idx) end)

    marker_query = %{query | select: [{:field, [@row_marker_field]}]}

    with {:ok, marker_rows} <- QueryOps.run_flat(tagged_rows, marker_query, params) do
      ordered =
        marker_rows
        |> Enum.to_list()
        |> Enum.map(fn %{@row_marker_field => idx} -> Map.fetch!(lookup, idx) end)

      {:ok, ordered}
    end
  end

  defp project_all(rows, select, id_index, edges, conn, own_name, params) do
    rows
    |> Enum.map(fn row ->
      project_body(row, select, id_index, edges, nil, conn, own_name, params)
    end)
    |> Enum.split_with(&match?({:error, _}, &1))
    |> case do
      {[], oks} -> {:ok, Enum.map(oks, fn {:ok, row} -> row end)}
      {[first_error | _], _rows} -> first_error
    end
  end

  # Projects one row against `body` -- plain fields delegate to `Scry.
  # Core.QueryOps.run_flat/3` (this package contributes no ordinary
  # body-item evaluation of its own), a nested `%Scry.Core.Query{}`
  # body item resolves via `Scry.Core.QueryOps.resolve_correlated_nested/5`
  # (that function's own moduledoc has the full "why `run_flat/3` alone
  # can't do this" story), `VIA` items resolve recursively through this
  # same function, one hop relative to `row`, and a bare `PATH` resolves
  # against `path_rows` (the enclosing `VIA`'s own accumulated path, or
  # an error if there is none). `own_name` is always the *original,
  # top-level* query's own source name, unchanged as this recurses into
  # a `VIA`'s own inner body -- correlating a nested `SELECT` inside a
  # `VIA` body to anything other than the top-level source is a real,
  # stated scope limit (lang_spec.md/impl_spec.md define no correlation
  # semantics for that position at all), the same limit `scry_document`'s
  # own identical fix already states for `PARENT`/`SIBLINGS`/`ANCESTORS`.
  defp project_body(row, body, id_index, edges, path_rows, conn, own_name, params) do
    {ordinary, has_path?, via_items} = partition_body(body)
    {nested_items, flat_select} = Enum.split_with(ordinary, &is_struct(&1, Query))

    with {:ok, base} <- project_ordinary(row, flat_select, params),
         {:ok, with_nested} <- add_nested_results(base, nested_items, row, conn, own_name, params),
         {:ok, with_path} <- add_path(with_nested, has_path?, path_rows) do
      add_via_results(with_path, via_items, row, id_index, edges, conn, own_name, params)
    end
  end

  defp partition_body(body_items) do
    Enum.reduce(body_items, {[], false, []}, fn
      {:variant, :path}, {ord, _has_path, vias} ->
        {ord, true, vias}

      {:variant, {:via, edge, opts, inner}}, {ord, has_path, vias} ->
        {ord, has_path, vias ++ [{edge, opts, inner}]}

      item, {ord, has_path, vias} ->
        {ord ++ [item], has_path, vias}
    end)
  end

  defp add_nested_results(base, [], _row, _conn, _own_name, _params), do: {:ok, base}

  defp add_nested_results(base, nested_items, row, conn, own_name, params) do
    Enum.reduce_while(nested_items, {:ok, base}, fn nested, {:ok, acc} ->
      fetch_fn = fn q, p ->
        with {:ok, cursor} <- run(q, conn, p) do
          {:ok, Cursor.to_list(cursor)}
        end
      end

      case QueryOps.resolve_correlated_nested(nested, row, own_name, params, fetch_fn) do
        {:ok, rows} -> {:cont, {:ok, Map.put(acc, List.last(nested.source), rows)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp add_path(base, false, _path_rows), do: {:ok, base}
  defp add_path(_base, true, nil), do: {:error, {:unsupported, :path_outside_via}}
  defp add_path(base, true, path_rows), do: {:ok, Map.put(base, "path", path_rows)}

  defp add_via_results(base, [], _row, _id_index, _edges, _conn, _own_name, _params),
    do: {:ok, base}

  defp add_via_results(base, [{edge, opts, inner}], row, id_index, edges, conn, own_name, params) do
    with {:ok, results} <-
           resolve_via(row, edge, opts, inner, id_index, edges, conn, own_name, params) do
      {:ok, Map.put(base, "via", results)}
    end
  end

  defp add_via_results(base, via_items, row, id_index, edges, conn, own_name, params) do
    via_items
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, base}, fn {{edge, opts, inner}, idx}, {:ok, acc} ->
      case resolve_via(row, edge, opts, inner, id_index, edges, conn, own_name, params) do
        {:ok, results} -> {:cont, {:ok, Map.put(acc, "via_#{idx}", results)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp project_ordinary(_row, [], _params), do: {:ok, %{}}

  defp project_ordinary(row, select, params) do
    flat_query = %Query{
      source: nil,
      wheres: [],
      group_bys: [],
      group_mode: :plain,
      havings: [],
      distinct: false,
      order_bys: [],
      limit: nil,
      offset: nil,
      required: false,
      select: select,
      variant: %{},
      with_bindings: %{},
      type_decls: %{}
    }

    case QueryOps.run_flat([row], flat_query, params) do
      {:ok, enumerable} ->
        case Enum.to_list(enumerable) do
          [projected] -> {:ok, projected}
          [] -> {:ok, %{}}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp resolve_via(row, edge, opts, inner_body, id_index, edges, conn, own_name, params) do
    with {:ok, start_id} <- fetch_id(row) do
      # `edge` comes from the grammar's own `edge:path` capture, so
      # it's always a `[String.t(), ...]` (`path`'s own evaluated
      # shape, same as `source`) even for the common single-segment
      # case (`VIA knows` -> `["knows"]`) -- `Scry.Graph.Conn`'s own
      # adjacency keys are plain strings, joined the same way a dotted
      # field path would be, so an ordinary one-segment edge name
      # normalizes to itself unchanged.
      edge_name = Enum.join(edge, ".")
      {from, to} = opts.hops || {1, 1}
      adjacency = if opts.backward, do: incoming_adjacency(edges), else: edges
      all_paths = enumerate_paths(adjacency, edge_name, start_id, from, to)
      candidate_paths = if opts.shortest, do: keep_shortest(all_paths), else: all_paths

      with {:ok, ordered_paths} <- filter_and_order_paths(candidate_paths, opts, id_index, params) do
        projected =
          Enum.map(ordered_paths, fn path_ids ->
            path_rows = Enum.map(path_ids, fn id -> elem(Map.fetch!(id_index, id), 1) end)

            project_body(
              List.last(path_rows),
              inner_body,
              id_index,
              edges,
              path_rows,
              conn,
              own_name,
              params
            )
          end)

        case Enum.split_with(projected, &match?({:error, _}, &1)) do
          {[], oks} ->
            rows = Enum.map(oks, fn {:ok, r} -> r end)
            rows = if opts.distinct, do: Enum.uniq(rows), else: rows
            rows = rows |> maybe_drop(opts.offset) |> maybe_take(opts.limit)
            {:ok, rows}

          {[first_error | _], _rows} ->
            first_error
        end
      end
    end
  end

  defp fetch_id(row) do
    case Map.fetch(row, "id") do
      {:ok, id} -> {:ok, id}
      :error -> {:error, {:unsupported, :node_missing_id}}
    end
  end

  # Every simple path (no revisiting a node within the same path) of
  # depth in [min_hops, max_hops], as an ordered list of ids starting
  # with `start_id`. Reference-engine-scale: a real recursive DFS, not
  # optimized for large/dense graphs (`Scry.Graph.Conn`'s own
  # moduledoc states this explicitly).
  defp enumerate_paths(adjacency, edge, start_id, min_hops, max_hops) do
    collect_paths(adjacency, edge, [start_id], 0, min_hops, max_hops, [])
  end

  defp collect_paths(adjacency, edge, path, depth, min_hops, max_hops, acc) do
    acc = if depth >= min_hops, do: [Enum.reverse(path) | acc], else: acc

    if depth >= max_hops do
      acc
    else
      current = hd(path)
      neighbors = Map.get(adjacency, {current, edge}, [])

      Enum.reduce(neighbors, acc, fn neighbor, acc2 ->
        if neighbor in path do
          acc2
        else
          collect_paths(adjacency, edge, [neighbor | path], depth + 1, min_hops, max_hops, acc2)
        end
      end)
    end
  end

  # Groups by end-node id, keeping only the path(s) of minimum length
  # per end node -- `collect_paths/7` doesn't guarantee non-decreasing
  # depth order, so this is a real post-filter by length, not just
  # "whichever was found first".
  defp keep_shortest(paths) do
    paths
    |> Enum.group_by(&List.last/1)
    |> Enum.flat_map(fn {_end_id, group} ->
      min_len = group |> Enum.map(&length/1) |> Enum.min()
      Enum.filter(group, &(length(&1) == min_len))
    end)
  end

  defp incoming_adjacency(edges) do
    Enum.reduce(edges, %{}, fn {{from_id, edge}, to_ids}, acc ->
      Enum.reduce(to_ids, acc, fn to_id, acc2 ->
        Map.update(acc2, {to_id, edge}, [from_id], &[from_id | &1])
      end)
    end)
  end

  # `WHERE`/`ORDER BY` only -- evaluated against each candidate path's
  # own raw end-node row, via the same synthetic-marker technique
  # `order_and_limit/3` above uses. `DISTINCT`/`LIMIT`/`OFFSET` are
  # deliberately not folded in here -- see this module's own moduledoc
  # for why they apply post-projection instead.
  defp filter_and_order_paths(paths, opts, id_index, params) do
    indexed = Enum.with_index(paths)
    lookup = Map.new(indexed, fn {path, idx} -> {idx, path} end)

    tagged_rows =
      Enum.map(indexed, fn {path, idx} ->
        end_id = List.last(path)
        {_source, end_row} = Map.fetch!(id_index, end_id)
        Map.put(end_row, @path_marker_field, idx)
      end)

    query = %Query{
      source: nil,
      wheres: if(opts.where, do: [opts.where], else: []),
      group_bys: [],
      group_mode: :plain,
      havings: [],
      distinct: false,
      order_bys: opts.order_bys,
      limit: nil,
      offset: nil,
      required: false,
      select: [{:field, [@path_marker_field]}],
      variant: %{},
      with_bindings: %{},
      type_decls: %{}
    }

    with {:ok, enumerable} <- QueryOps.run_flat(tagged_rows, query, params) do
      ordered =
        enumerable
        |> Enum.to_list()
        |> Enum.map(fn %{@path_marker_field => idx} -> Map.fetch!(lookup, idx) end)

      {:ok, ordered}
    end
  end

  defp maybe_drop(rows, nil), do: rows
  defp maybe_drop(rows, n), do: Enum.drop(rows, n)

  defp maybe_take(rows, nil), do: rows
  defp maybe_take(rows, n), do: Enum.take(rows, n)
end
