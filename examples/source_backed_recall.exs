# Run from the checkout with: mix run examples/source_backed_recall.exs
alias Relations.{Decision, Evidence, Passage, Recall}

{:ok, graph} = Relatex.start_link()

try do
  :ok = Recall.install(graph, dimensions: 2)
  old_ref = {"worker-guide", "rev-1", "lines 12–13"}
  memo_ref = {"review", "message-8", "body"}
  call_ref = {"review", "call-9", "output"}

  {:ok, _} =
    Passage.put(graph, old_ref, {:text, "Exponential backoff uses profile amber."},
      vector: [1.0, 0.0]
    )

  {:ok, _} =
    Decision.record(graph, %Decision{
      id: "queue-v1",
      subject: "queue worker",
      text: "Use amber.",
      sources: [old_ref]
    })

  # One callback commits the correction, both citations, and a tool observation.
  {:ok, :revised, _bookmark} =
    Relatex.transaction(graph, fn tx ->
      call = %Evidence{
        session_id: "checks",
        call_id: "9",
        tool: "read",
        output: "The release manifest selects profile quartz."
      }

      {:ok, ^call} = Evidence.record(tx, call)
      {:ok, _} = Passage.put(tx, call_ref, {:evidence, "checks", "9"})
      {:ok, _} = Passage.put(tx, memo_ref, {:uri, "urn:review:message-8", "Approved quartz."})

      {:ok, _} =
        Decision.record(tx, %Decision{
          id: "queue-v2",
          subject: "queue worker",
          text: "Use quartz.",
          supersedes: "queue-v1",
          sources: [memo_ref, call_ref]
        })

      :revised
    end)

  {:ok, [hit]} = Recall.search(graph, "backoff", vector: [1.0, 0.0], min_vector_score: 0.95)
  ["queue-v1", "queue-v2"] = hit.path
  "Use quartz." = hit.decision.text
  ^old_ref = hit.match.ref
  "Exponential backoff uses profile amber." = hit.match.text
  {:ok, ["queue-v1"]} = Decision.dependents(graph, old_ref)
  {:ok, []} = Recall.search(graph, "penguins", vector: [-1.0, 0.0], min_vector_score: 0.95)

  IO.puts("Matched #{inspect(hit.match.ref)} in #{hd(hit.path)} — #{hit.match.text}")
  IO.puts("#{Enum.join(hit.path, " -> ")}: #{hit.decision.text}")
  for source <- hit.citations, do: IO.puts("  #{inspect(source.ref)}  #{source.text}")
after
  Relatex.stop(graph)
end
