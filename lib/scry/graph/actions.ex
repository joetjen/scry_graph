defmodule Scry.Graph.Actions do
  @moduledoc """
  Turns the *merged* (core + this package's own fragment) parse tree
  into a `%Scry.Core.Query{}`, the exact same target `Scry.Core.Actions`
  produces alone -- this module owns exactly the rules `priv/grammar.
  aether` adds (`body_item_ep1`/`via_item`/`path_item`/`shortest_clause`/
  `backward_clause`/`hops_clause`, lang_spec.md §8.1's `VIA`/`PATH`) and
  delegates every other rule/token straight through to `Scry.Core.
  Actions`'s own functions, the same delegation-not-composition shape
  `scry_time_series`/`scry_document`'s own identical modules already
  established (see either one's own moduledoc for the full "why
  delegation, and why naive delegation is subtly wrong" reasoning --
  identical here, not re-derived).

  `body_item`'s own handler, in `Scry.Core.Actions`, already wraps
  whatever this module's `body_item_ep1` handler returns as `{:variant,
  value}` -- confirmed by reading it directly, the same finding
  `scry_document`'s own identical comment already established. A
  resolved query's own `select` list therefore contains `{:variant,
  {:via, edge, opts, body_items}}` (and a bare `{:variant, :path}` for
  a lone `PATH`) alongside whatever other body-item shapes core already
  produces -- `Scry.Graph.Executor` is what actually interprets these;
  `Scry.Core.Executor`/`Scry.Core.QueryOps` have no notion of them.
  """

  @behaviour Ichor.Actions

  alias Ichor.Capture

  @impl true
  def handle_token(name, text, ctx) do
    Scry.Core.Actions.handle_token(name, text, ctx)
  rescue
    e in FunctionClauseError ->
      if delegate_had_no_clause?(e, :handle_token) do
        {:ok, text, ctx}
      else
        reraise e, __STACKTRACE__
      end
  end

  # `body_item_ep1 := via_item | path_item` -- a bare single-capture
  # alternation, the same dispatch-by-sub-capture shape
  # `scry_time_series`'s own `last_bound` already establishes.
  @impl true
  def handle_rule(:body_item_ep1, %{via_item: cap}, ctx), do: cap.eval.(ctx)
  def handle_rule(:body_item_ep1, %{path_item: cap}, ctx), do: cap.eval.(ctx)

  # lang_spec.md §8.1: `VIA <edge> [SHORTEST] [BACKWARD] [HOPS <a>-<b>]
  # [WHERE <predicate>] [DISTINCT] [ORDER BY ...] [LIMIT ... [OFFSET
  # ...]] { <body> }`. `where_clause`/`distinct_clause`/`order_by_clause`/
  # `limit_clause` are core's own real productions/handlers, reused
  # verbatim -- their own evaluated shapes are exactly what core's own
  # `select` handler already destructures (`where_clause` -> a
  # predicate or `:absent`; `distinct_clause` -> present/`:absent`,
  # value irrelevant; `order_by_clause` -> a list of order items or
  # `:absent`; `limit_clause` -> `{limit, offset}` or `:absent`).
  def handle_rule(:via_item, captures, ctx) do
    with {:ok, edge, ctx} <- captures.edge.eval.(ctx),
         {:ok, shortest, ctx} <- maybe_eval(captures, :shortest_clause, ctx),
         {:ok, backward, ctx} <- maybe_eval(captures, :backward_clause, ctx),
         {:ok, hops, ctx} <- maybe_eval(captures, :hops_clause, ctx),
         {:ok, where_pred, ctx} <- maybe_eval(captures, :where_clause, ctx),
         {:ok, distinct, ctx} <- maybe_eval(captures, :distinct_clause, ctx),
         {:ok, order_bys, ctx} <- maybe_eval(captures, :order_by_clause, ctx),
         {:ok, limit_and_offset, ctx} <- maybe_eval(captures, :limit_clause, ctx),
         {:ok, body, ctx} <- captures.inner.eval.(ctx) do
      {limit, offset} = if limit_and_offset == :absent, do: {nil, nil}, else: limit_and_offset

      opts = %{
        shortest: shortest != :absent,
        backward: backward != :absent,
        hops: absent_to(nil, hops),
        where: absent_to(nil, where_pred),
        distinct: distinct != :absent,
        order_bys: absent_to([], order_bys),
        limit: limit,
        offset: offset
      }

      {:ok, {:via, edge, opts, body}, ctx}
    end
  end

  def handle_rule(:hops_clause, %{from: from_cap, to: to_cap}, ctx) do
    with {:ok, from, ctx} <- from_cap.eval.(ctx),
         {:ok, to, ctx} <- to_cap.eval.(ctx) do
      {:ok, {from, to}, ctx}
    end
  end

  # Bare, no arguments -- unlike `LAST`, `PATH` never carries a
  # payload; `Scry.Graph.Executor` is what gives it real meaning
  # (the ordered list of node rows for whichever `VIA` body it's
  # found inside), the same bare-atom convention `DEEP` established.
  def handle_rule(:path_item, _captures, ctx), do: {:ok, :path, ctx}

  def handle_rule(rule, captures, ctx) do
    Scry.Core.Actions.handle_rule(rule, captures, ctx)
  rescue
    e in FunctionClauseError ->
      if delegate_had_no_clause?(e, :handle_rule) do
        default_handle_rule(rule, captures, ctx)
      else
        reraise e, __STACKTRACE__
      end
  end

  # Core's own `Scry.Core.Actions.handle_rule/3` is `defp`-adjacent in
  # spirit but exposed as a plain public function -- `maybe_eval/3`
  # itself (the small "optional capture, or :absent" helper `select`'s
  # own handler relies on) is genuinely `defp` there, so it isn't
  # reusable directly. A three-line port, the same shape
  # `default_handle_rule/3`/`build_node/3` below already are per-package.
  defp maybe_eval(captures, key, ctx) do
    case Map.fetch(captures, key) do
      {:ok, cap} -> cap.eval.(ctx)
      :error -> {:ok, :absent, ctx}
    end
  end

  defp absent_to(default, :absent), do: default
  defp absent_to(_default, value), do: value

  defp delegate_had_no_clause?(%FunctionClauseError{} = e, expected_function) do
    e.module == Scry.Core.Actions and e.function == expected_function and e.arity == 3
  end

  # `default_handle_rule/3`/`build_node/3`: a direct port of
  # `Ichor.Actions`'s own identically-named private functions
  # (`ichor_runtime`, `lib/ichor/actions.ex`) -- see this module's own
  # moduledoc, and `scry_time_series`/`scry_document`'s own identical
  # functions, for why a port, not a call, is necessary here.
  defp default_handle_rule(rule_name, captures, ctx) when map_size(captures) == 1 do
    case Map.to_list(captures) do
      [{_name, %Capture{} = cap}] -> cap.eval.(ctx)
      [{_name, list}] when is_list(list) -> build_node(rule_name, captures, ctx)
    end
  end

  defp default_handle_rule(rule_name, captures, ctx), do: build_node(rule_name, captures, ctx)

  defp build_node(rule_name, captures, ctx) do
    with {:ok, resolved, ctx} <- Ichor.Actions.eval_all(captures, ctx) do
      {:ok, %Ichor.Node{rule: rule_name, captures: resolved, span: nil}, ctx}
    end
  end
end
