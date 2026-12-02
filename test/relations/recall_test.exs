defmodule Relations.RecallTest do
  use ExUnit.Case, async: true

  alias Relations.{Decision, Evidence, Passage, Recall}

  @old {"runbook", "a1", "lines 2-3"}
  @new {"conversation", "message-8", "body"}
  @tool {"read", "session-7", "output"}
  @cold {"dishes", "v1", "p1"}

  setup context do
    path = if dir = context[:tmp_dir], do: Path.join(dir, "graph"), else: ":memory:"
    {:ok, db: start_supervised!({Relatex, database: path}), path: path}
  end

  @tag :tmp_dir
  test "adopts old evidence, follows an obsolete hit and resolves both sources after reopen", %{
    db: db,
    path: path
  } do
    call = %Evidence{session_id: "s", call_id: "c", tool: "read", output: "Signed off at review"}
    assert {:ok, ^call} = Evidence.record(db, call)
    assert :ok = Recall.install(db, dimensions: 2)
    assert :ok = Recall.install(db, dimensions: 2)
    assert {:ok, _} = Passage.put(db, @tool, {:evidence, "s", "c"})
    assert {:ok, _} = Passage.put(db, @old, {:text, "Exponential backoff"}, vector: [1.0, 0.0])
    assert {:ok, _} = Passage.put(db, @new, {:uri, "urn:message:8", "Pause for 73 seconds"})
    assert {:ok, _} = Passage.put(db, @cold, {:text, "Coffee cups"}, vector: [0.0, 1.0])
    old = decision("v1", [@old])
    new = %{decision("v2", [@new, @tool]) | supersedes: "v1"}
    assert {:ok, ^old} = Decision.record(db, old)
    assert {:ok, ^new} = Decision.record(db, new)
    assert {:ok, ^new} = Decision.record(db, new)
    assert :ok = stop_supervised(Relatex)
    db = start_supervised!({Relatex, database: path})

    assert {:ok, %{text: "Signed off at review", ref: @tool}} = Passage.fetch(db, @tool)

    assert {:ok, %{rows: [[1]]}} =
             Relatex.query(
               db,
               "MATCH (:RelationsPassage)-[:RELATIONS_CITES]->(:RelationsObservation) RETURN count(*)"
             )

    assert {:ok, ^old} = Decision.fetch(db, "v1")
    assert {:ok, ["v1"]} = Decision.dependents(db, @old)
    assert {:ok, [%{decision: ^new}]} = Recall.subject(db, "queue")
    assert {:ok, [hit]} = Recall.search(db, "backoff")
    assert hit.decision == new
    assert hit.path == ["v1", "v2"]
    assert hit.match.ref == @old
    assert hit.ranks == %{lexical: 1}
    assert Enum.map(hit.citations, & &1.ref) == [@new, @tool]

    assert {:ok, [hybrid]} =
             Recall.search(db, "backoff", vector: [1.0, 0.0], min_vector_score: 0.99)

    assert hybrid.ranks == %{lexical: 1, vector: 1}

    assert {:ok, [%{decision: ^new}]} =
             Recall.search(db, "delay", vector: [1.0, 0.0], min_vector_score: 0.99)

    assert {:ok, []} = Recall.search(db, "penguins", vector: [-1.0, 0.0], min_vector_score: 0.99)
    assert {:ok, []} = Recall.search(db, "backoff", max_hops: 0)
  end

  test "writes share a caller transaction and a conflict rolls back earlier steps", %{db: db} do
    assert :ok = Recall.install(db)
    assert {:ok, _} = Passage.put(db, @old, {:text, "original"})
    call = %Evidence{session_id: "run", call_id: "call", tool: "read", output: "42"}

    assert {:error, :conflict} =
             Relatex.transaction(db, fn tx ->
               {:ok, _} = Evidence.record(tx, call)
               {:ok, _} = Passage.put(tx, @tool, {:evidence, "run", "call"})
               {:ok, _} = Decision.record(tx, decision("v1", [@tool]))
               Passage.put(tx, @old, {:text, "changed"})
             end)

    assert :not_found = Evidence.fetch(db, "run", "call")
    assert :not_found = Decision.fetch(db, "v1")
    assert :not_found = Passage.fetch(db, @tool)
    assert {:ok, %{text: "original"}} = Passage.fetch(db, @old)
  end

  test "missing support and stale predecessors preserve the last decision", %{db: db} do
    assert :ok = Recall.install(db)
    assert {:error, :missing_evidence} = Passage.put(db, @tool, {:evidence, "oops", "call"})
    assert {:error, :missing_source} = Decision.record(db, decision("missing", [@old]))
    assert :not_found = Decision.fetch(db, "missing")
    assert {:ok, _} = Passage.put(db, @old, {:text, "old"})
    assert {:ok, first} = Decision.record(db, decision("v1", [@old]))
    assert {:ok, second} = Decision.record(db, %{first | id: "v2", supersedes: "v1"})
    assert {:error, :conflict} = Decision.record(db, %{second | id: "other"})
    assert {:error, :conflict} = Decision.record(db, %{first | text: "changed"})
    assert {:ok, [hit]} = Recall.subject(db, "queue")
    assert hit.decision == second
  end

  test "validates schema, vectors and bounds, and leaves existing embeddings searchable", %{
    db: db
  } do
    assert {:error, :schema_not_installed} = Passage.put(db, @old, {:text, "worker"})
    assert :ok = Recall.install(db)
    assert :ok = Recall.install(db, dimensions: 2)
    assert {:error, :conflict} = Recall.install(db, dimensions: 3)
    assert {:error, {:invalid, :dimensions}} = Recall.install(db, dimensions: 0)

    for bad <- [[0, 0], [1], [1 | 2], ["1", "2"]] do
      assert {:error, {:invalid, :vector}} = Passage.put(db, @old, {:text, "worker"}, vector: bad)
      assert {:error, {:invalid, :vector}} = Recall.search(db, "worker", vector: bad)
    end

    assert {:error, {:invalid, :ref}} = Passage.put(db, {"", "v", "l"}, {:text, "worker"})
    assert {:ok, _} = Passage.put(db, @old, {:text, "éclair worker"}, vector: [1, 0])
    assert {:ok, _} = Passage.put(db, @old, {:text, "éclair worker"}, vector: [1, 0])
    assert {:error, :conflict} = Passage.put(db, @old, {:text, "éclair worker"}, vector: [0, 1])
    assert {:ok, _} = Decision.record(db, decision("v1", [@old]))

    assert {:ok, [%{match: %{text: "écl"}, citations: [%{text: "écl"}]}]} =
             Recall.search(db, "worker", excerpt_chars: 3)

    assert {:ok, []} = Recall.search(db, "worker", min_text_score: 1.0e8)
    assert {:ok, []} = Recall.subject(db, "absent")

    for invalid <- [
          [limit: 0],
          [candidates: 0],
          [excerpt_chars: 0],
          [max_hops: 33],
          [min_vector_score: 1.1]
        ] do
      assert {:error, {:invalid, :search}} = Recall.search(db, "worker", invalid)
    end
  end

  test "deduplicates converging source matches and honors the return and traversal budgets", %{
    db: db
  } do
    :ok = Recall.install(db)
    {:ok, _} = Passage.put(db, @old, {:text, "Payout worker"})
    {:ok, _} = Passage.put(db, @new, {:text, "Payout review"})
    {:ok, _} = Decision.record(db, decision("d1", [@old]))
    {:ok, _} = Decision.record(db, %{decision("d2", [@new]) | supersedes: "d1"})
    {:ok, _} = Decision.record(db, decision("other", [@new]))

    assert {:ok, hits} = Recall.search(db, "payout")
    assert Enum.sort(Enum.map(hits, & &1.decision.id)) == ["d2", "other"]
    assert {:ok, [first]} = Recall.search(db, "payout", limit: 1)
    assert first == hd(hits)
    assert {:ok, []} = Recall.search(db, "worker", max_hops: 0)
    assert {:ok, [%{path: ["d1", "d2"]}]} = Recall.search(db, "worker", max_hops: 1)
    assert {:ok, ["d2"]} = Decision.dependents(db, @new, limit: 1)
    assert {:ok, ["other"]} = Decision.dependents(db, @new, after: "d2")
  end

  test "retired-name recall traverses two revisions and uses the cited head of the right subject",
       %{db: db} do
    :ok = Recall.install(db, dimensions: 2)
    first = {"dispatch", "1", "road"}
    second = {"dispatch", "2", "road"}
    current = {"shipping", "3", "road"}
    signoff = {"review", "3", "approved"}
    peer = {"shipping", "3", "rail"}

    for {ref, text} <- [
          {first, "Asphalt bell was the truck cutoff."},
          {second, "Interim road timetable."},
          {current, "Road freight leaves at 17:23."},
          {signoff, "Road timetable approved."},
          {peer, "Rail freight leaves at 15:41."}
        ] do
      assert {:ok, _} = Passage.put(db, ref, {:text, text})
    end

    initial = %Decision{id: "road-1", subject: "road", text: "16:00", sources: [first]}
    interim = %{initial | id: "road-2", supersedes: "road-1", text: "16:30", sources: [second]}

    head = %{
      interim
      | id: "road-3",
        supersedes: "road-2",
        text: "17:23",
        sources: [signoff, current]
    }

    rail = %Decision{id: "rail-1", subject: "rail", text: "15:41", sources: [peer]}
    for d <- [rail, initial, interim, head], do: assert({:ok, _} = Decision.record(db, d))

    assert {:ok, []} = Recall.search(db, "asphalt", max_hops: 1)
    assert {:ok, [hit]} = Recall.search(db, "asphalt", max_hops: 2)
    assert hit.path == ["road-1", "road-2", "road-3"]
    assert hit.decision == head
    assert hit.match.ref == first
    assert hit.match.text == "Asphalt bell was the truck cutoff."
    assert Enum.map(hit.citations, & &1.ref) == [signoff, current]

    assert Enum.map(hit.citations, & &1.text) == [
             "Road timetable approved.",
             "Road freight leaves at 17:23."
           ]
  end

  test "two authorized stores can reuse every identifier and recall their own passage", %{
    db: left
  } do
    right = start_supervised!(Supervisor.child_spec({Relatex, []}, id: :right))

    for {db, text} <- [{left, "Freight closes at noon."}, {right, "Freight closes at dusk."}] do
      assert :ok = Recall.install(db)
      assert {:ok, _} = Passage.put(db, @old, {:text, text})
      assert {:ok, _} = Decision.record(db, %{decision("v1", [@old]) | text: text})
    end

    assert {:ok, [left_hit]} = Recall.search(left, "freight")
    assert {:ok, [right_hit]} = Recall.search(right, "freight")
    assert left_hit.match.text == left_hit.decision.text
    assert right_hit.match.text == right_hit.decision.text
    assert [%{text: "Freight closes at noon."}] = left_hit.citations
    assert [%{text: "Freight closes at dusk."}] = right_hit.citations
  end

  test "separate connections competing to correct a decision leave one reproducible history", %{
    db: db
  } do
    assert :ok = Recall.install(db)
    {:ok, _} = Passage.put(db, @old, {:text, "throttle"})
    assert {:ok, old} = Decision.record(db, decision("v1", [@old]))
    {:ok, other} = Relatex.connect(db)
    parent = self()

    calls =
      for {owner, id} <- [{db, "left"}, {other, "right"}] do
        Task.async(fn ->
          Relatex.transaction(owner, fn tx ->
            {:ok, ^old} = Decision.fetch(tx, "v1")
            send(parent, {:ready, self()})
            receive do: (:go -> :ok)
            Decision.record(tx, %{old | id: id, supersedes: "v1"})
          end)
        end)
      end

    Enum.each(calls, fn %{pid: pid} -> assert_receive {:ready, ^pid}, 5000 end)
    Enum.each(calls, &send(&1.pid, :go))
    outcomes = Task.await_many(calls)
    assert [{:ok, {:ok, winner}, _}] = Enum.filter(outcomes, &match?({:ok, _, _}, &1))
    assert Enum.any?(outcomes, &match?({:error, _}, &1))
    assert {:ok, [hit]} = Recall.search(db, "throttle")
    assert hit.decision == winner
    assert {:ok, [^hit]} = Recall.search(db, "throttle", limit: 1)
    assert {:ok, [current]} = Recall.subject(db, "queue")
    assert current.decision == winner
    assert :ok = Relatex.stop(other)
  end

  defp decision(id, sources),
    do: %Decision{id: id, subject: "queue", text: "Decision " <> id, sources: sources}
end
