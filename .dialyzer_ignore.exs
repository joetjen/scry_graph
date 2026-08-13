[
  # `Scry.Graph.Executor`'s own recursive body-item walk (`partition_body`
  # -> `project_body` -> `add_via_results` -> `resolve_via` ->
  # `project_ordinary`/`filter_and_order_paths`) threads a `VIA` body's
  # own inner items through `Scry.Core.Query.body_item()`'s intentionally
  # opaque `{:variant, term()}` slot -- core's own type system has no
  # visibility into what a kind-specific pseudo-field's payload actually
  # looks like (that's the whole point of the extension point), so a
  # value pulled back out of it (`edge`/`opts`/`inner` in `resolve_via`,
  # `select` in `project_ordinary`) is `term()`/unconstrained as far as
  # dialyzer's success typing can prove, even though it is, in fact,
  # always a well-formed `[Scry.Core.Query.body_item()]` at runtime
  # (`Scry.Graph.Actions`' own `via_item` handler builds it that way, and
  # every one of `test/scry/graph_test.exs`'/`test/scry/graph/
  # executor_test.exs`'s real, end-to-end parses/executions -- including
  # the nested-`VIA`-inside-`VIA` case -- confirms it, not just assumed).
  #
  # Confirmed pre-existing and unrelated to this branch's own `body_list`
  # regeneration work: reproduces identically against `develop` with no
  # local edits at all, once `MIX_ENV=test mix dialyzer` forces a fresh
  # (non-stale) PLT rebuild against the currently pinned `scry_core` path
  # dependency -- `scry_core`'s own recent type-tightening (compile-time
  # `TYPE` checking, the `body_item()`/`expr()` shapes it touches) is
  # what surfaces this, not `body_list`. The identical class of warning
  # (`Scry.Core.QueryOps.run_flat/3` "will not succeed" against a
  # `%Scry.Core.Query{}` built from an opaque `:variant` payload) already
  # exists, unfixed, in `scry_document`'s own `Scry.Document.Executor`
  # for the exact same structural reason -- a known, ecosystem-wide gap
  # in how far core's own types can see into a kind's own pseudo-field
  # payloads, not a bug specific to this module's logic.
  #
  # The remaining warnings below (`no_return` on `filter_and_order_paths/
  # 3` and the anonymous function inside `resolve_via/6`, `unused_fun` on
  # `maybe_drop/2`/`maybe_take/2`) are cascades of the same root cause:
  # once dialyzer can't prove the `run_flat/3` call site succeeds,
  # everything downstream of it looks unreachable to success typing, even
  # though it plainly runs (same test evidence as above).
  #
  # Generated with `mix dialyzer --format ignore_file_strict` (dialyxir's
  # own recommended, most-granular generator) against this exact set of
  # warnings, then annotated with the justification above -- not hand-
  # typed guesses at dialyzer's own internal line/description matching.
  {"lib/scry/graph/executor.ex",
   "The pattern can never match the type {:error, {:unsupported, :node_missing_id}}."},
  {"lib/scry/graph/executor.ex", "The function call run_flat will not succeed."},
  {"lib/scry/graph/executor.ex", "The created anonymous function has no local return."},
  {"lib/scry/graph/executor.ex", "Function filter_and_order_paths/3 has no local return."},
  {"lib/scry/graph/executor.ex", "Function maybe_drop/2 will never be called."},
  {"lib/scry/graph/executor.ex", "Function maybe_take/2 will never be called."}
]
