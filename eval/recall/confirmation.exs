defmodule RecallConfirmation do
  alias Relations.{Decision, Passage, Recall}

  def fixture do
    Path.join(__DIR__, "confirmation.json") |> File.read!() |> JSON.decode!()
  end

  def catalog(fixture) do
    names = Enum.map(fixture["entities"], &Map.take(&1, ["name", "alias"]))
    %{names: names, attributes: fixture["attributes"]}
  end

  # The host's closed vocabulary is independent of the question labels and values.
  def lookup(db, question, catalog, qualified?) do
    {:ok, hits} = Recall.search(db, question, min_text_score: 0.0, candidates: 12, limit: 3)

    if qualified? do
      with [name] <- entity_names(catalog.names, question),
           [attribute] <- attributes(catalog.attributes, question) do
        Enum.find(hits, &(&1.decision.subject == subject(name, attribute)))
      else
        _ -> nil
      end
    else
      List.first(hits)
    end
  end

  defp entity_names(names, question) do
    for entity <- names,
        mentions?(question, [entity["name"], entity["alias"]]),
        do: entity["name"]
  end

  defp attributes(vocabulary, question) do
    for {attribute, terms} <- vocabulary, mentions?(question, terms), do: attribute
  end

  defp mentions?(question, terms) do
    query = " " <> normalize(question) <> " "
    Enum.any?(terms, &String.contains?(query, " " <> normalize(&1) <> " "))
  end

  defp normalize(text),
    do: text |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, " ") |> String.trim()

  defp subject(name, attribute), do: name <> "/" <> attribute

  def run(dir) do
    File.mkdir_p!(dir)
    if File.ls!(dir) != [], do: raise(ArgumentError, "choose an empty output directory")
    fixture = fixture()
    questions = fixture["questions"]
    true = Enum.uniq_by(questions, &Enum.at(&1, 1)) == questions
    named = catalog(fixture)
    path = Path.join(dir, "graph")
    {:ok, writer} = Relatex.start_link(database: path)

    try do
      :ok = Recall.install(writer)

      for entity <- fixture["entities"],
          record <- entity["records"],
          do: seed(writer, entity, record)
    after
      Relatex.stop(writer)
    end

    {:ok, db} = Relatex.start_link(database: path, read_only: true)

    try do
      rows =
        for [kind, question, expected] <- questions, policy <- ["first", "qualified"] do
          hit = lookup(db, question, named, policy == "qualified")
          id = if hit, do: hit.decision.id
          if hit, do: verify!(hit, fixture["entities"])

          %{
            kind: kind,
            question: question,
            policy: policy,
            expected: if(expected, do: expected <> "/2"),
            id: id,
            match: if(hit, do: Tuple.to_list(hit.match.ref))
          }
        end

      File.write!(Path.join(dir, "selections.json"), JSON.encode!(rows))

      rows
      |> Enum.group_by(&{&1.policy, &1.kind})
      |> Enum.sort()
      |> Enum.each(fn {label, group} ->
        IO.inspect({label, Enum.count(group, &(&1.id == &1.expected)), length(group)})
      end)
    after
      Relatex.stop(db)
    end
  end

  defp seed(db, entity, [key, attr, old, value, receipt]) do
    name = entity["name"]
    old_text = "The #{entity["alias"]} is now called #{name}. The former #{attr} was #{old}."
    text = "#{name} has a standard #{attr} of #{value}. Approval #{receipt}."

    for {rev, excerpt, previous} <- [{"1", old_text, nil}, {"2", text, key <> "/1"}] do
      ref = {key, rev, "policy"}
      {:ok, _} = Passage.put(db, ref, {:text, excerpt})

      {:ok, _} =
        Decision.record(db, %Decision{
          id: key <> "/" <> rev,
          subject: subject(name, attr),
          text: excerpt,
          sources: [ref],
          supersedes: previous
        })
    end
  end

  defp verify!(hit, entities) do
    [key, "2"] = String.split(hit.decision.id, "/")
    {^key, matched_rev, "policy"} = hit.match.ref
    [%{ref: {^key, "2", "policy"}, text: current}] = hit.citations

    [{entity, [^key, attr, old, value, receipt]}] =
      for entity <- entities, [^key | _] = row <- entity["records"], do: {entity, row}

    name = entity["name"]
    expected = "#{name} has a standard #{attr} of #{value}. Approval #{receipt}."
    ^expected = current
    ^expected = hit.decision.text
    true = hit.decision.subject == subject(name, attr)
    [{^key, "2", "policy"}] = hit.decision.sources

    case matched_rev do
      "1" ->
        true =
          hit.match.text ==
            "The #{entity["alias"]} is now called #{name}. The former #{attr} was #{old}."

        true = hit.path == [key <> "/1", key <> "/2"]

      "2" ->
        ^current = hit.match.text
        true = hit.path == [key <> "/2"]
    end
  end
end

[output_dir] = System.argv()
RecallConfirmation.run(Path.expand(output_dir))
