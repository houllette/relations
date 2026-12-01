defmodule RelationsTest do
  use ExUnit.Case, async: true

  test "the Relatex dependency can write and traverse a relationship" do
    db = start_supervised!({Relatex, database: ":memory:"})

    assert {:ok, _} =
             Relatex.query(
               db,
               """
               CREATE (:App {name: $app})-[:USES]->(:Library {name: $library})
               """,
               %{"app" => "Relations", "library" => "Relatex"}
             )

    assert {:ok, %{columns: ["library"], rows: [["Relatex"]]}} =
             Relatex.query(
               db,
               """
               MATCH (:App {name: $app})-[:USES]->(l:Library)
               RETURN l.name AS library
               """,
               %{"app" => "Relations"}
             )
  end
end
