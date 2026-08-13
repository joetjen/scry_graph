defmodule Scry.Graph.ExecutorTest do
  @moduledoc """
  Real traversal coverage for `VIA`/`PATH` -- `Scry.Graph.parse/1`
  alone only proves these constructs parse into the right AST; this
  file proves `Scry.Graph.Executor.run/3` actually interprets them
  correctly against a real (if hand-built) graph, including the
  `lang_spec.md` §8.1 worked example run for real, not just traced by
  hand.
  """

  use ExUnit.Case, async: true

  alias Scry.Core.Cursor
  alias Scry.Graph.Conn
  alias Scry.Graph.Executor

  defp run!(conn, source) do
    {:ok, query} = Scry.Graph.parse(source)
    {:ok, cursor} = Executor.run(query, conn)
    Cursor.to_list(cursor)
  end

  # alice --knows--> bob --knows--> carol
  #   \--knows--> dave --knows--> carol
  # carol --knows--> alice (a cycle, back to the start)
  defp fixture_conn do
    Conn.new(
      %{
        ["Person"] => [
          %{"id" => "alice", "name" => "Alice", "age" => 30},
          %{"id" => "bob", "name" => "Bob", "age" => 35},
          %{"id" => "carol", "name" => "Carol", "age" => 40},
          %{"id" => "dave", "name" => "Dave", "age" => 28}
        ]
      },
      %{
        {"alice", "knows"} => ["bob", "dave"],
        {"bob", "knows"} => ["carol"],
        {"dave", "knows"} => ["carol"],
        {"carol", "knows"} => ["alice"]
      }
    )
  end

  describe "the top level is ordinary -- source/WHERE/ORDER BY/LIMIT delegated to Scry.Core.QueryOps" do
    test "matches only the literal source, ordinary WHERE/plain fields work with no VIA at all" do
      names =
        fixture_conn() |> run!("SELECT Person WHERE age > 32 { name }") |> Enum.map(& &1["name"])

      assert Enum.sort(names) == ["Bob", "Carol"]
    end

    test "an unknown source is a clear error, not a crash" do
      {:ok, query} = Scry.Graph.parse("SELECT Nonexistent { name }")

      assert {:error, {:query_error, {:no_such_source, ["Nonexistent"]}}} =
               Executor.run(query, fixture_conn())
    end
  end

  describe "VIA -- default one hop, forward" do
    test "reaches every direct neighbor via the named edge" do
      [alice_row] =
        run!(fixture_conn(), ~s(SELECT Person WHERE name = "Alice" { via knows { name } }))

      names = alice_row["via"] |> Enum.map(& &1["name"]) |> Enum.sort()
      assert names == ["Bob", "Dave"]
    end

    test "an edge name with no outgoing matches at all resolves to an empty list, not an error" do
      [dave_row] =
        run!(fixture_conn(), ~s(SELECT Person WHERE name = "Dave" { via likes { name } }))

      assert dave_row["via"] == []
    end
  end

  describe "HOPS <a>-<b> -- bounded-depth traversal" do
    test "HOPS 2-2 reaches only two-hop neighbors, not one-hop ones" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows HOPS 2-2 { name } })
        )

      names = alice_row["via"] |> Enum.map(& &1["name"])
      # carol is reachable at depth 2 via both bob and dave -- two
      # distinct paths, both surfaced (no DISTINCT/SHORTEST here).
      assert names == ["Carol", "Carol"]
    end

    test "HOPS 1-2 reaches both one- and two-hop neighbors" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows HOPS 1-2 { name } })
        )

      names = alice_row["via"] |> Enum.map(& &1["name"]) |> Enum.sort()
      assert names == ["Bob", "Carol", "Carol", "Dave"]
    end

    test "cycle avoidance -- a path never revisits a node already in it, so HOPS doesn't loop forever" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows HOPS 1-10 { name } })
        )

      # alice -> bob/dave -> carol -> alice (cycle) -- alice itself is
      # never re-included as a *reached* node, since revisiting it
      # within the same path is excluded; the traversal terminates.
      refute "Alice" in Enum.map(alice_row["via"], & &1["name"])
    end
  end

  describe "SHORTEST -- keeps only the minimum-depth path(s) per reached node" do
    test "a node reachable by both a 1-hop and a longer path keeps only the 1-hop one" do
      conn =
        Conn.new(
          %{["Person"] => [%{"id" => "a", "name" => "A"}, %{"id" => "b", "name" => "B"}]},
          %{{"a", "knows"} => ["b"], {"b", "knows"} => ["a"]}
        )

      [a_row] =
        run!(conn, ~s(SELECT Person WHERE name = "A" { via knows SHORTEST HOPS 1-4 { name } }))

      # "b" is reachable at hop 1 directly, and at hop 3 via a->b->a->b
      # -- SHORTEST keeps only the hop-1 path.
      assert a_row["via"] == [%{"name" => "B"}]
    end

    test "without SHORTEST, multiple distinct paths to the same node all survive" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows HOPS 2-2 { name } })
        )

      assert alice_row["via"] == [%{"name" => "Carol"}, %{"name" => "Carol"}]
    end
  end

  describe "BACKWARD -- reverses the edge direction" do
    test "follows incoming edges instead of outgoing ones" do
      [carol_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Carol" { via knows BACKWARD { name } })
        )

      names = carol_row["via"] |> Enum.map(& &1["name"]) |> Enum.sort()
      assert names == ["Bob", "Dave"]
    end

    test "forward and backward disagree in general -- confirms direction genuinely flips" do
      [carol_row] =
        run!(fixture_conn(), ~s(SELECT Person WHERE name = "Carol" { via knows { name } }))

      # Carol's own *outgoing* "knows" only reaches Alice, not Bob/Dave.
      assert carol_row["via"] == [%{"name" => "Alice"}]
    end
  end

  describe "WHERE inside VIA -- filters candidate end nodes" do
    test "only candidates satisfying the predicate survive" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows WHERE name = "Bob" { name } })
        )

      assert alice_row["via"] == [%{"name" => "Bob"}]
    end
  end

  describe "DISTINCT/ORDER BY/LIMIT/OFFSET on traversal results" do
    test "DISTINCT collapses two paths that project identically" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows HOPS 2-2 DISTINCT { name } })
        )

      assert alice_row["via"] == [%{"name" => "Carol"}]
    end

    test "ORDER BY sorts by a raw end-node field, even one not selected in the body" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows ORDER BY age DESC { name } })
        )

      assert alice_row["via"] == [%{"name" => "Bob"}, %{"name" => "Dave"}]
    end

    test "LIMIT/OFFSET apply after DISTINCT, to the final projected result" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows ORDER BY age DESC LIMIT 1 { name } })
        )

      assert alice_row["via"] == [%{"name" => "Bob"}]
    end
  end

  describe "PATH -- ordered list of full node rows, start through end inclusive" do
    test "a one-hop PATH has exactly two rows: the start and the end" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows WHERE name = "Bob" { PATH } })
        )

      [match] = alice_row["via"]

      assert Enum.map(match["path"], & &1["name"]) == ["Alice", "Bob"]
    end

    test "a two-hop PATH has three rows -- and SHORTEST keeps BOTH equally-short paths to Carol" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows SHORTEST HOPS 2-2 WHERE name = "Carol" { PATH } })
        )

      # Carol is reachable at depth 2 via both Bob and Dave -- both are
      # genuinely shortest (tied length), so SHORTEST ("minimum-depth
      # path(s)", plural) keeps both rather than picking one arbitrarily.
      assert [match1, match2] = alice_row["via"]

      for match <- [match1, match2] do
        assert length(match["path"]) == 3
        assert hd(match["path"])["name"] == "Alice"
        assert List.last(match["path"])["name"] == "Carol"
      end

      middle_names = Enum.map([match1, match2], fn m -> Enum.at(m["path"], 1)["name"] end)
      assert Enum.sort(middle_names) == ["Bob", "Dave"]
    end

    test "PATH outside any enclosing VIA is a clear error" do
      {:ok, query} = Scry.Graph.parse("SELECT Person { PATH }")
      assert {:error, {:unsupported, :path_outside_via}} = Executor.run(query, fixture_conn())
    end
  end

  describe "VIA nested inside VIA -- each traversal's own PATH is self-contained" do
    test "a nested VIA starts its own fresh path from the outer traversal's reached node" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows WHERE name = "Bob" { name, via knows { PATH } } })
        )

      [bob_match] = alice_row["via"]
      assert bob_match["name"] == "Bob"
      [carol_match] = bob_match["via"]
      # Bob's own nested VIA path is [Bob, Carol] -- it does NOT also
      # include Alice (the outer traversal's own starting point).
      assert Enum.map(carol_match["path"], & &1["name"]) == ["Bob", "Carol"]
    end
  end

  describe "more than one VIA in the same body -- \"via\"/\"via_1\"/\"via_2\" keying" do
    test "a single VIA projects under the bare \"via\" key" do
      [alice_row] =
        run!(fixture_conn(), ~s(SELECT Person WHERE name = "Alice" { via knows { name } }))

      assert Map.has_key?(alice_row, "via")
      refute Map.has_key?(alice_row, "via_1")
    end

    test "two VIA occurrences, even with the same edge name, project under via_1/via_2" do
      [alice_row] =
        run!(
          fixture_conn(),
          ~s(SELECT Person WHERE name = "Alice" { via knows WHERE name = "Bob" { name }, via knows WHERE name = "Dave" { name } })
        )

      assert alice_row["via_1"] == [%{"name" => "Bob"}]
      assert alice_row["via_2"] == [%{"name" => "Dave"}]
      refute Map.has_key?(alice_row, "via")
    end
  end

  describe "a nested SELECT (relational correlation), a real gap found building scry_docgraph" do
    setup do
      %{
        conn:
          Conn.new(
            Map.put(fixture_conn().nodes, ["posts"], [
              %{"id" => "p1", "author_id" => "alice", "title" => "Post One"},
              %{"id" => "p2", "author_id" => "bob", "title" => "Post Two"}
            ]),
            fixture_conn().edges
          )
      }
    end

    test "resolves correctly with no VIA/PATH in the same body at all", %{conn: conn} do
      rows =
        run!(
          conn,
          "SELECT Person ORDER BY id { name, SELECT posts WHERE author_id = Person.id { title } }"
        )

      assert rows == [
               %{"name" => "Alice", "posts" => [%{"title" => "Post One"}]},
               %{"name" => "Bob", "posts" => [%{"title" => "Post Two"}]},
               %{"name" => "Carol", "posts" => []},
               %{"name" => "Dave", "posts" => []}
             ]
    end

    test "composes correctly alongside VIA, in the same body", %{conn: conn} do
      rows =
        run!(
          conn,
          "SELECT Person WHERE name = \"Alice\" { name, via knows { name }, SELECT posts WHERE author_id = Person.id { title } }"
        )

      assert [%{"name" => "Alice", "posts" => [%{"title" => "Post One"}], "via" => via}] = rows
      assert Enum.map(via, & &1["name"]) |> Enum.sort() == ["Bob", "Dave"]
    end

    test "a nested SELECT combined with GROUP BY is declined explicitly, not silently miscounted",
         %{
           conn: conn
         } do
      {:ok, query} =
        Scry.Graph.parse(
          "SELECT Person GROUP BY name { name, SELECT posts WHERE author_id = Person.id { title } }"
        )

      assert {:error, {:unsupported, :via_with_group_by}} = Executor.run(query, conn)
    end
  end

  describe "scope limits, stated as clear errors rather than undefined behavior" do
    test "a VIA/PATH alongside GROUP BY is declined explicitly" do
      {:ok, query} =
        Scry.Graph.parse("SELECT Person GROUP BY name { name, via knows { name } }")

      assert {:error, {:unsupported, :via_with_group_by}} = Executor.run(query, fixture_conn())
    end

    test "an ordinary GROUP BY with no VIA/PATH at all still works fine" do
      conn =
        Conn.new(%{
          ["Person"] => [
            %{"id" => "a", "name" => "eng", "level" => 1},
            %{"id" => "b", "name" => "eng", "level" => 2}
          ]
        })

      assert [%{"name" => "eng", "count" => 2}] =
               run!(conn, "SELECT Person GROUP BY name { name, count: count(name) }")
    end

    test "a CombinedQuery (UNION/etc.) is declined explicitly this round" do
      {:ok, query} = Scry.Graph.parse("SELECT Person { name } UNION SELECT Person { name }")
      assert {:error, {:unsupported, :combined_query}} = Executor.run(query, fixture_conn())
    end
  end

  describe "the lang_spec.md §8.1 worked example, run for real" do
    test "two sibling VIA blocks, SHORTEST/HOPS/WHERE/ORDER BY/LIMIT/PATH, exactly as the spec's own query reads" do
      query_text = ~s"""
      SELECT Person WHERE name = "Alice" {
          VIA knows SHORTEST HOPS 1-5 WHERE name = "Bob" { PATH },
          VIA knows HOPS 1-3 WHERE age > 30 ORDER BY age DESC LIMIT 5 { name, age }
      }
      """

      assert [row] = run!(fixture_conn(), query_text)

      assert [%{"path" => path}] = row["via_1"]
      assert Enum.map(path, & &1["name"]) == ["Alice", "Bob"]

      assert row["via_2"] == [
               %{"name" => "Carol", "age" => 40},
               %{"name" => "Carol", "age" => 40},
               %{"name" => "Bob", "age" => 35}
             ]
    end
  end
end
