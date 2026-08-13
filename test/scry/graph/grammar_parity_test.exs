defmodule Scry.Graph.GrammarParityTest do
  @moduledoc """
  A permanent regression guard for the equivalence between `Grammar.VM`
  (interpreted) and `Scry.Graph.Grammar.Compiled` (native codegen) for
  the *merged* core+graph grammar specifically -- composition, not just
  a single grammar file, is the part `impl_spec.md` itself flags as
  most likely to surface a real divergence. See `scry_core`'s own
  identical test for the single-grammar case, and `scry_time_series`'/
  `scry_document`'s own identical tests for the one/two-extension-point
  cases.
  """

  use ExUnit.Case, async: true

  alias Scry.Graph.Grammar.Compiled

  setup_all do
    {:ok, analyzed} = Scry.Graph.Grammar.compile()
    %{grammar: analyzed}
  end

  @queries [
    {"plain VIA, no modifiers", "SELECT users { via knows { id } }"},
    {"VIA + SHORTEST", "SELECT users { via knows SHORTEST { id } }"},
    {"VIA + BACKWARD", "SELECT users { via knows BACKWARD { id } }"},
    {"VIA + HOPS", "SELECT users { via knows HOPS 1-5 { id } }"},
    {"VIA + WHERE", "SELECT users { via knows WHERE age > 30 { id } }"},
    {"VIA + DISTINCT + ORDER BY + LIMIT OFFSET",
     "SELECT users { via knows DISTINCT ORDER BY age DESC LIMIT 5 OFFSET 1 { id } }"},
    {"every modifier combined",
     "SELECT users { via knows SHORTEST BACKWARD HOPS 1-3 WHERE age > 1 DISTINCT ORDER BY age LIMIT 2 OFFSET 1 { id } }"},
    {"a plain query with no VIA/PATH at all", "SELECT users { name }"},
    {"PATH alone inside VIA", "SELECT users { via knows { path } }"},
    {"VIA nested inside VIA", "SELECT users { via knows { via likes { id } } }"},
    {"the lang_spec.md §8.1 worked example",
     ~s"""
     SELECT Person WHERE name = "Alice" {
         VIA knows SHORTEST HOPS 1-5 WHERE name = "Bob" { PATH },
         VIA knows HOPS 1-3 WHERE age > 30 ORDER BY age DESC LIMIT 5 { name, age }
     }
     """},
    {"block comment (via a commented-out WITH decl) before a VIA query",
     ";with x = SELECT y { z }\nSELECT users { via knows { id } }"},
    {"newline-only body_list separator (no comma) inside a VIA body -- scry_core's new right-recursive body_list/body_list_tail shape",
     ~s"""
     SELECT users {
       via knows {
         id
         name
       }
     }
     """},
    {"newline-only body_list separator inside a VIA nested inside a VIA -- the exact EP1(b) composition core's own GrammarComposeTest uses as its worked example",
     ~s"""
     SELECT users {
       via knows {
         via likes {
           id
           name
         }
       }
     }
     """}
  ]

  for {label, query} <- @queries do
    test "#{label}: Grammar.VM and Scry.Graph.Grammar.Compiled agree", %{grammar: grammar} do
      vm_result = Grammar.VM.run(grammar, unquote(query), Scry.Graph.Actions, nil)
      compiled_result = Compiled.run(unquote(query), nil)

      assert vm_result == compiled_result
    end
  end
end
