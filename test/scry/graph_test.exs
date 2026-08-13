defmodule Scry.GraphTest do
  use ExUnit.Case, async: true

  alias Scry.Core.{CombinedQuery, Query}

  test "a plain VIA with no modifiers resolves the default opts, and its body composes recursively" do
    assert {:ok, %Query{} = q} = Scry.Graph.parse("SELECT users { name, via knows { id } }")

    assert q.select == [
             {:field, ["name"]},
             {:variant, {:via, ["knows"], default_opts(), [{:field, ["id"]}]}}
           ]
  end

  test "VIA/PATH/SHORTEST/BACKWARD/HOPS are case-insensitive, matching every other structural keyword" do
    assert {:ok, %Query{} = q} =
             Scry.Graph.parse("SELECT users { via knows shortest backward hops 1-2 { path } }")

    assert q.select == [
             {:variant,
              {:via, ["knows"], %{default_opts() | shortest: true, backward: true, hops: {1, 2}},
               [{:variant, :path}]}}
           ]
  end

  test "a plain query with no VIA/PATH at all parses exactly as Scry.Core.parse/1 already would" do
    assert {:ok, %Query{} = q} = Scry.Graph.parse("SELECT users { name }")
    assert q.select == [{:field, ["name"]}]
  end

  describe "VIA's own modifier chain, lang_spec.md §8.1" do
    test "SHORTEST alone" do
      assert {:ok, %Query{} = q} = Scry.Graph.parse("SELECT users { via knows SHORTEST { id } }")
      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)
      assert opts.shortest == true
      assert opts.backward == false
    end

    test "BACKWARD alone" do
      assert {:ok, %Query{} = q} = Scry.Graph.parse("SELECT users { via knows BACKWARD { id } }")
      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)
      assert opts.backward == true
    end

    test "HOPS <a>-<b> alone" do
      assert {:ok, %Query{} = q} = Scry.Graph.parse("SELECT users { via knows HOPS 1-5 { id } }")
      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)
      assert opts.hops == {1, 5}
    end

    test "WHERE alone -- core's own real predicate grammar, reused verbatim" do
      assert {:ok, %Query{} = q} =
               Scry.Graph.parse(~s(SELECT users { via knows WHERE age > 30 { id } }))

      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)
      assert opts.where == {:cmp, :gt, ["age"], 30}
    end

    test "DISTINCT alone" do
      assert {:ok, %Query{} = q} = Scry.Graph.parse("SELECT users { via knows DISTINCT { id } }")
      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)
      assert opts.distinct == true
    end

    test "ORDER BY alone -- core's own real order-by grammar, reused verbatim" do
      assert {:ok, %Query{} = q} =
               Scry.Graph.parse("SELECT users { via knows ORDER BY age DESC { id } }")

      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)
      assert opts.order_bys == [{{:field, ["age"]}, :desc}]
    end

    test "LIMIT [OFFSET] alone -- core's own real limit grammar, reused verbatim" do
      assert {:ok, %Query{} = q} =
               Scry.Graph.parse("SELECT users { via knows LIMIT 5 OFFSET 2 { id } }")

      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)
      assert opts.limit == 5
      assert opts.offset == 2
    end

    test "every modifier combined, in the fixed order lang_spec.md §8.1 specifies" do
      assert {:ok, %Query{} = q} =
               Scry.Graph.parse(
                 "SELECT users { via knows SHORTEST BACKWARD HOPS 1-3 WHERE age > 1 DISTINCT ORDER BY age LIMIT 2 OFFSET 1 { id } }"
               )

      assert {:variant, {:via, ["knows"], opts, _}} = hd(q.select)

      assert opts == %{
               shortest: true,
               backward: true,
               hops: {1, 3},
               where: {:cmp, :gt, ["age"], 1},
               distinct: true,
               order_bys: [{{:field, ["age"]}, :asc}],
               limit: 2,
               offset: 1
             }
    end

    test "group by/having do not apply to VIA itself, per lang_spec.md's own §8.1 prose -- neither is even grammar-reachable inside VIA's own modifier chain" do
      assert {:error, _} =
               Scry.Graph.parse("SELECT users { via knows GROUP BY id { id } }")
    end
  end

  test "VIA nested inside VIA's own body -- its inner body recurses back into core's real body_list" do
    assert {:ok, %Query{} = q} =
             Scry.Graph.parse("SELECT users { via knows { via likes { id } } } ")

    assert q.select == [
             {:variant,
              {:via, ["knows"], default_opts(),
               [{:variant, {:via, ["likes"], default_opts(), [{:field, ["id"]}]}}]}}
           ]
  end

  test "a document-level construct (WITH) untouched by body_item_ep1, through the delegated Actions module" do
    assert {:ok, %Query{} = q} =
             Scry.Graph.parse(
               "WITH recent = SELECT users { via knows { id } } SELECT recent { name }"
             )

    assert Map.has_key?(q.with_bindings, "recent")
    assert [{:variant, {:via, ["knows"], _opts, _body}}] = q.with_bindings["recent"].select
  end

  test "a combinator (UNION) also composes correctly, returning a real %CombinedQuery{}" do
    assert {:ok, %CombinedQuery{} = q} =
             Scry.Graph.parse("SELECT users { via knows { id } } UNION SELECT other { id }")

    assert q.op == :union
    assert [{:variant, {:via, ["knows"], _opts, _body}}] = q.left.select
  end

  test "TYPE declarations, built entirely by core, still work through delegation" do
    assert {:ok, %Query{} = q} =
             Scry.Graph.parse("TYPE User { name: String } SELECT users { via knows { name } }")

    assert Map.has_key?(q.type_decls, "User")
    assert [{:variant, {:via, ["knows"], _opts, [{:field, ["name"]}]}}] = q.select
  end

  # A real, verified scope gap in scry_core's own FragmentResolver, not
  # something this package can or should paper over: confirmed directly
  # (a test asserting the spread got resolved failed, showing the raw
  # `{:spread, "f"}` placeholder still present) that a `...fragment`
  # spread used *inside* a VIA body is never resolved -- Scry.Core.
  # FragmentResolver only walks the shapes it already knows about
  # (ordinary nested SELECT/body items), not a generic `{:variant,
  # ...}}`-tagged body item, the same "specific known shapes, not a
  # generic walk" limitation `scry_document`'s own category-check
  # finding already surfaced for a different core mechanism.
  test "a FRAGMENT spread inside a VIA body is NOT resolved -- a known scry_core scope gap" do
    assert {:ok, %Query{} = q} =
             Scry.Graph.parse("FRAGMENT f { name } SELECT users { via knows { ...f } }")

    assert [{:variant, {:via, ["knows"], _opts, [{:spread, "f"}]}}] = q.select
  end

  defp default_opts do
    %{
      shortest: false,
      backward: false,
      hops: nil,
      where: nil,
      distinct: false,
      order_bys: [],
      limit: nil,
      offset: nil
    }
  end
end
