defmodule Relations.EvidenceTest do
  use ExUnit.Case, async: true

  alias Relations.Evidence

  doctest Evidence

  setup context do
    database = if dir = context[:tmp_dir], do: Path.join(dir, "graph"), else: ":memory:"
    {:ok, database: database, db: start_supervised!({Relatex, database: database})}
  end

  @tag :tmp_dir
  test "fetch and recall recover the original tool result after the database reopens", %{
    db: db,
    database: database
  } do
    evidence = %Evidence{
      session_id: "run 'one'",
      call_id: "call-雪",
      tool: "read",
      arguments: %{"path" => "résumé.txt", "options" => %{"lines" => [1, 2], "color" => false}},
      status: :error,
      output: "file missing\n\"résumé.txt\"",
      metadata: %{"trace" => [%{"score" => 3.5, "parent" => nil}]}
    }

    assert {:ok, ^evidence} = Evidence.record(db, evidence)
    assert :ok = stop_supervised(Relatex)
    reopened = start_supervised!({Relatex, database: database})

    assert {:ok, ^evidence} = Evidence.fetch(reopened, evidence.session_id, evidence.call_id)
    assert {:ok, [^evidence]} = Evidence.recall(reopened, evidence.session_id)
    assert {:ok, ^evidence} = Evidence.record(reopened, evidence)
  end

  test "identical call IDs belong to separate sessions", %{db: db} do
    first = call("one", "123")
    second = %{first | session_id: "two", output: "different result"}
    assert {:ok, ^first} = Evidence.record(db, first)
    assert {:ok, ^second} = Evidence.record(db, second)

    assert {:ok, ^first} = Evidence.fetch(db, "one", "123")
    assert {:ok, [^second]} = Evidence.recall(db, "two")
    assert :not_found = Evidence.fetch(db, "missing", "123")
    assert :not_found = Evidence.fetch(db, "one", "missing")
    assert {:ok, []} = Evidence.recall(db, "missing")
  end

  test "an extra graph edge cannot expose another session's tool call", %{db: db} do
    first = call("first", "private")
    second = call("second", "own")
    assert {:ok, ^first} = Evidence.record(db, first)
    assert {:ok, ^second} = Evidence.record(db, second)

    assert {:ok, %{rows: [["private"]]}} =
             Relatex.query(db, """
             MATCH (s:RelationsSession {id: 'second'}),
                   (c:RelationsToolCall {session_id: 'first', call_id: 'private'})
             CREATE (s)-[:RELATIONS_CALLED]->(c)
             RETURN c.call_id
             """)

    assert :not_found = Evidence.fetch(db, "second", "private")
    assert {:ok, [^second]} = Evidence.recall(db, "second")
    assert {:ok, ^first} = Evidence.fetch(db, "first", "private")
  end

  test "competing writers retain one result and retries agree with the winner", %{db: db} do
    first = call("run", "shared")
    second = %{first | output: "competing result"}

    results =
      [first, second]
      |> List.duplicate(8)
      |> List.flatten()
      |> Task.async_stream(fn entry -> {entry, Evidence.record(db, entry)} end,
        max_concurrency: 8
      )
      |> Enum.to_list()

    assert {:ok, [winner]} = Evidence.recall(db, "run")
    assert winner in [first, second]

    Enum.each(results, fn {:ok, {entry, result}} ->
      assert result == if(entry == winner, do: {:ok, winner}, else: {:error, :conflict})
    end)
  end

  test "any conflicting field leaves the first record intact", %{db: db} do
    original = %{call("run", "one") | arguments: %{"n" => 1}, metadata: %{"m" => 2}}
    assert {:ok, ^original} = Evidence.record(db, original)

    for {key, value} <- [
          tool: "write",
          status: :error,
          output: "",
          arguments: %{"n" => 1.0},
          metadata: %{"m" => 42}
        ] do
      assert {:error, :conflict} = Evidence.record(db, Map.replace!(original, key, value))
    end

    assert {:ok, [^original]} = Evidence.recall(db, "run")
  end

  test "returns the engine error and rolls back all new graph nodes on a failed record", %{db: db} do
    assert {:ok, _} =
             Relatex.query(db, """
             CREATE CONSTRAINT distinct_tools FOR (c:RelationsToolCall) REQUIRE c.tool IS UNIQUE
             """)

    first = call("first", "one")
    assert {:ok, ^first} = Evidence.record(db, first)

    assert {:error, %Relatex.Error{code: "Neo.ClientError.Schema.ConstraintValidationFailed"}} =
             Evidence.record(db, call("second", "two"))

    assert {:ok, %{rows: [[3]]}} = Relatex.query(db, "MATCH (n) RETURN count(n)")

    assert {:ok, ^first} = Evidence.fetch(db, "first", "one")
  end

  test "reports a malformed stored payload both on reads and on a retry", %{db: db} do
    entry = call("run", "one")
    assert {:ok, ^entry} = Evidence.record(db, entry)

    assert {:ok, _} =
             Relatex.query(db, "MATCH (o:RelationsObservation) SET o.metadata_json = $payload", %{
               "payload" => "["
             })

    assert {:error, :invalid_stored_evidence} = Evidence.fetch(db, "run", "one")
    assert {:error, :invalid_stored_evidence} = Evidence.recall(db, "run")
    assert {:error, :invalid_stored_evidence} = Evidence.record(db, entry)
  end

  test "pages use ascending call IDs, an exclusive cursor and a default limit of 50", %{db: db} do
    entries = Enum.map(100..150, &call("run", "call-#{&1}"))

    Enum.each(Enum.reverse(entries), fn entry ->
      assert {:ok, ^entry} = Evidence.record(db, entry)
    end)

    assert {:ok, first} = Evidence.recall(db, "run")
    assert first == Enum.take(entries, 50)
    last = List.last(entries)
    assert {:ok, [^last]} = Evidence.recall(db, "run", after: List.last(first).call_id, limit: 1)
    assert {:ok, []} = Evidence.recall(db, "run", after: last.call_id)
    assert {:ok, ^entries} = Evidence.recall(db, "run", limit: 100)
  end

  test "rejects missing or extra struct fields before the first write", %{db: db} do
    entry = call("run", "one")
    without_meta = Map.delete(entry, :metadata)

    for malformed <- [without_meta, Map.put(entry, :extra, 1), Map.put(without_meta, :extra, 1)] do
      assert {:error, {:invalid, :evidence}} = Evidence.record(db, malformed)
    end

    assert :not_found = Evidence.fetch(db, "run", "one")
  end

  test "rejects malformed identifiers, UTF-8 and embedded JSON without writing a record", %{
    db: db
  } do
    original = call("run", "one")

    for {field, invalid} <- [
          session_id: "",
          call_id: nil,
          tool: "",
          output: <<255>>,
          status: :pending,
          arguments: %{"x" => [%{key: "not a string key"}]},
          arguments: %{"x" => [1 | 2]},
          metadata: %{"value" => :unexpected},
          metadata: %{"value" => <<255>>},
          metadata: ~D[2020-01-01]
        ] do
      assert {:error, {:invalid, ^field}} =
               Evidence.record(db, Map.replace!(original, field, invalid))
    end

    assert {:error, {:invalid, :evidence}} = Evidence.record(db, %{})
    assert {:error, {:invalid, :session_id}} = Evidence.fetch(db, "", "one")
    assert {:error, {:invalid, :call_id}} = Evidence.fetch(db, "run", <<255>>)
    assert {:error, {:invalid, :session_id}} = Evidence.recall(db, nil)
    assert {:ok, []} = Evidence.recall(db, "run")
  end

  test "rejects invalid limits, cursors, and malformed option lists", %{db: db} do
    for {options, field} <- [
          {[limit: 0], :limit},
          {[limit: 101], :limit},
          {[limit: 1.5], :limit},
          {[after: 3], :after},
          {[unknown: 1], :options},
          {[limit: 1, limit: 2], :options},
          {[:limit], :options}
        ] do
      assert {:error, {:invalid, ^field}} = Evidence.recall(db, "run", options)
    end
  end

  defp call(session_id, call_id) do
    %Evidence{session_id: session_id, call_id: call_id, tool: "read", output: "result"}
  end
end
