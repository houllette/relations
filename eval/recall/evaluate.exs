defmodule RecallEvaluation do
  alias Relations.{Decision, Passage, Recall}

  @model "all-minilm"
  @text_scores [0.0, 2.0, 4.0, 6.0, 8.0]
  @vector_scores [0.55, 0.65, 0.75, 0.85, 0.95]
  @kinds ["direct", "paraphrase", "retired"]

  def run(dir) do
    File.mkdir_p!(dir)
    if File.ls!(dir) != [], do: raise(ArgumentError, "choose an empty results directory: #{dir}")
    {:ok, _} = Application.ensure_all_started(:inets)
    bytes = File.read!(Path.join(__DIR__, "corpus.json"))
    fixture = JSON.decode!(bytes)
    topics = fixture["topics"]
    cases = cases(fixture)
    dev = Enum.filter(cases, &(&1.split == "dev"))
    test = Enum.filter(cases, &(&1.split == "test"))
    true = MapSet.disjoint?(MapSet.new(dev, & &1.family), MapSet.new(test, & &1.family))
    true = length(cases) == length(Enum.uniq_by(cases, & &1.query))

    revisions =
      topics |> Enum.with_index() |> Map.new(fn {t, i} -> {t["id"], revisions(t, i)} end)

    ordered = Enum.map(topics, &Map.fetch!(revisions, &1["id"]))
    versions = ordered |> List.flatten() |> Map.new(&{&1.id, &1})
    heads = MapSet.new(ordered, &List.last(&1).id)
    texts = for history <- ordered, d <- history, {_ref, text} <- d.passages, do: text
    {:ok, {{_, 200, _}, _, tags}} = :httpc.request(~c"http://127.0.0.1:11434/api/tags")

    model =
      tags
      |> IO.iodata_to_binary()
      |> JSON.decode!()
      |> Map.fetch!("models")
      |> Enum.find(&(&1["name"] == @model <> ":latest"))

    vectors = embed_all(Enum.uniq(texts ++ Enum.map(cases, & &1.query)))
    persist(dir, "vectors", %{model: model["digest"], vectors: vectors})

    db = seed(dir, "graph", ordered, vectors)
    lexical = Enum.map(@text_scores, &%{mode: "lexical", text: &1, vector: nil})
    hybrid = for t <- @text_scores, v <- @vector_scores, do: %{mode: "hybrid", text: t, vector: v}

    grid =
      for config <- lexical ++ hybrid do
        rows = evaluate(db, dev, vectors, config, versions, heads)
        %{config: config, metrics: score(rows)}
      end

    [lex, hyb] =
      for mode <- ["lexical", "hybrid"] do
        grid |> Enum.filter(&(&1.config.mode == mode)) |> Enum.max_by(&dev_order/1)
      end

    candidate = if lex.metrics.utility >= hyb.metrics.utility, do: "lexical", else: "hybrid"

    policies = %{
      off: %{mode: "off", text: 0, vector: nil},
      lexical: lex.config,
      hybrid: hyb.config
    }

    persist(dir, "selection", %{
      candidate: candidate,
      policies: policies,
      dev_grid: grid,
      fixture_sha256: digest(bytes),
      embedding_model: model["name"],
      embedding_digest: model["digest"]
    })

    IO.puts("Locked development selection: #{candidate}, #{inspect(policies)}")

    arms =
      Map.merge(policies, %{
        lexical_default: %{mode: "lexical", text: 0.0, vector: nil},
        hybrid_default: %{mode: "hybrid", text: 0.0, vector: 0.8}
      })

    rows =
      Map.new(arms, fn {name, config} ->
        {name, evaluate(db, test, vectors, config, versions, heads)}
      end)

    :ok = Relatex.stop(db)
    db2 = seed(dir, "reverse", Enum.reverse(ordered), vectors)

    stability =
      for {name, config} <- Map.take(policies, [:lexical, :hybrid]), into: %{} do
        second = evaluate(db2, test, vectors, config, versions, heads)

        changed =
          for {a, b} <- Enum.zip(Map.fetch!(rows, name), second), a.hits != b.hits, do: a.id

        {name, changed}
      end

    :ok = Relatex.stop(db2)
    summary = Map.new(rows, fn {name, arm} -> {name, score(arm)} end)
    persist(dir, "retrieval", %{summary: summary, arms: rows, changed_after_rebuild: stability})
    persist(dir, "cases", %{dev: dev, test: test})
    IO.inspect(summary, label: "Held-out retrieval")
    repository_check(dir, policies)
  end

  # A transfer check with real source spans and the policies already selected above.
  defp repository_check(dir, policies) do
    fixture = Path.join(__DIR__, "repository.json") |> File.read!() |> JSON.decode!()

    histories =
      Enum.map(fixture["topics"], fn t ->
        earlier = if t["prior"], do: [repository_revision(t, t["prior"], "old", nil)], else: []

        prior =
          case earlier do
            [] -> nil
            [old] -> old.id
          end

        earlier ++ [repository_revision(t, fixture["revision"], "current", prior)]
      end)

    positive =
      for topic <- fixture["topics"],
          do: %{id: topic["id"], query: topic["query"], expected: topic["id"] <> "/current"}

    negative =
      for {query, i} <- Enum.with_index(fixture["negatives"]),
          do: %{id: "repo-negative-#{i}", query: query, expected: nil}

    cases = positive ++ negative
    texts = for history <- histories, rev <- history, do: rev.text
    vectors = embed_all(Enum.uniq(texts ++ Enum.map(cases, & &1.query)))
    db = seed(dir, "repository", histories, vectors)
    versions = Map.new(List.flatten(histories), &{&1.id, &1})
    heads = MapSet.new(histories, &List.last(&1).id)

    arms =
      Map.new(policies, fn {arm, config} ->
        {arm, evaluate(db, cases, vectors, config, versions, heads)}
      end)

    :ok = Relatex.stop(db)

    persist(dir, "repository", %{
      arms: arms,
      summary: Map.new(arms, fn {arm, rows} -> {arm, score(rows)} end)
    })
  end

  defp repository_revision(t, rev, tag, prior) do
    root = Path.expand("../..", __DIR__)
    {sha, 0} = System.cmd("git", ["rev-parse", rev <> "^{commit}"], cd: root)
    sha = String.trim(sha)
    {source, 0} = System.cmd("git", ["show", sha <> ":" <> t["file"]], cd: root)
    [first, last] = t["lines"]
    lines = source |> String.split("\n") |> Enum.slice(first - 1, last - first + 1)
    true = length(lines) == last - first + 1
    text = lines |> Enum.join("\n") |> String.trim()
    ref = {t["file"], sha, "lines #{first}-#{last}"}

    %{
      id: t["id"] <> "/" <> tag,
      subject: t["id"],
      prior: prior,
      text: text,
      passages: [{ref, text}]
    }
  end

  defp cases(fixture) do
    pos =
      for {topic, index} <- Enum.with_index(fixture["topics"]),
          {query, j} <- Enum.with_index(topic["queries"]) do
        %{
          id: topic["id"] <> "-" <> Enum.at(@kinds, j),
          family: topic["family"],
          split: topic["split"],
          kind: Enum.at(@kinds, j),
          query: query,
          expected: topic["id"] <> "/current",
          value: topic["value"],
          receipt: receipt(topic["id"]),
          live: j == rem(index, 3)
        }
      end

    negatives =
      for {n, i} <- Enum.with_index(fixture["negatives"]) do
        %{
          id: "negative-#{i}",
          family: n["family"],
          split: n["split"],
          kind: n["kind"],
          query: n["text"],
          expected: nil,
          value: nil,
          receipt: nil
        }
      end

    test = Enum.filter(negatives, &(&1.split == "test"))
    near = test |> Enum.filter(&(&1.kind == "near")) |> Enum.uniq_by(& &1.family)

    other =
      for kind <- ["ambiguous", "unrelated"],
          c <- Enum.take(Enum.filter(test, &(&1.kind == kind)), 4),
          do: c

    selected = MapSet.new(near ++ other, & &1.id)
    pos ++ Enum.map(negatives, &Map.put(&1, :live, MapSet.member?(selected, &1.id)))
  end

  defp revisions(t, i) do
    id = t["id"]
    label = t["subject"]
    old = revision(id, "old", nil, "#{t["alias"]}: #{label} previously used #{t["previous"]}.")

    middle =
      if rem(i, 2) == 0 do
        [
          revision(
            id,
            "interim",
            old.id,
            "Interim review of #{label}; retain #{t["previous"]} pending approval."
          )
        ]
      else
        []
      end

    current =
      revision(
        id,
        "current",
        List.last([old | middle]).id,
        "#{label}. #{t["description"]} Approved value: #{t["value"]}. Approval receipt #{receipt(id)}."
      )

    signoff =
      {{id <> "/approvals", "current", "signoff"},
       "Reviewed #{label}: #{t["value"]} (#{receipt(id)})."}

    [old | middle] ++ [%{current | passages: current.passages ++ [signoff]}]
  end

  defp revision(id, tag, prior, text),
    do: %{
      id: id <> "/" <> tag,
      subject: id,
      prior: prior,
      text: text,
      passages: [{{id <> "/manual", tag, "body"}, text}]
    }

  defp receipt(id), do: "R-" <> String.slice(digest("evaluation approval " <> id), 0, 8)
  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp persist(dir, name, item),
    do: File.write!(Path.join(dir, name <> ".json"), JSON.encode!(item))

  defp embed_all(texts) do
    texts
    |> Enum.chunk_every(16)
    |> Enum.flat_map(fn batch ->
      request =
        {~c"http://127.0.0.1:11434/api/embed", [], ~c"application/json",
         JSON.encode!(%{model: @model, input: batch})}

      {:ok, {{_, 200, _}, _, response}} =
        :httpc.request(:post, request, [timeout: 90_000], body_format: :binary)

      vectors = JSON.decode!(response)["embeddings"]
      true = length(batch) == length(vectors) and Enum.all?(vectors, &(length(&1) == 384))
      Enum.zip(batch, vectors)
    end)
    |> Map.new()
  end

  defp seed(dir, name, histories, vectors) do
    path = Path.join(dir, name)
    {:ok, db} = Relatex.start_link(database: path)
    :ok = Recall.install(db, dimensions: 384)

    for history <- histories, d <- history do
      {:ok, _, _} =
        Relatex.transaction(db, fn tx ->
          refs =
            Enum.map(d.passages, fn {ref, text} ->
              {:ok, _} = Passage.put(tx, ref, {:text, text}, vector: Map.fetch!(vectors, text))
              ref
            end)

          {:ok, _} =
            Decision.record(tx, %Decision{
              id: d.id,
              subject: d.subject,
              text: d.text,
              sources: refs,
              supersedes: d.prior
            })
        end)
    end

    :ok = Relatex.stop(db)
    {:ok, reader} = Relatex.start_link(database: path, read_only: true)
    reader
  end

  defp evaluate(db, cases, vectors, config, versions, heads) do
    Enum.map(cases, fn c ->
      opts = [limit: 3, candidates: 12, min_text_score: config.text]

      hits =
        case config.mode do
          "off" ->
            []

          "lexical" ->
            search(db, c.query, opts)

          "hybrid" ->
            search(
              db,
              c.query,
              opts ++ [vector: Map.fetch!(vectors, c.query), min_vector_score: config.vector]
            )
        end

      evidence = Enum.map(hits, &verify(&1, versions, heads))
      Map.merge(c, %{hits: Enum.map(hits, & &1.decision.id), evidence: evidence})
    end)
  end

  defp search(db, q, opts) do
    {:ok, hits} = Recall.search(db, q, opts)
    hits
  end

  defp verify(hit, versions, heads) do
    current = Map.fetch!(versions, hit.decision.id)
    first = Map.fetch!(versions, hd(hit.path))
    expected = Enum.sort(current.passages)
    actual = Enum.sort(Enum.map(hit.citations, &{&1.ref, &1.text}))
    chain = Enum.chunk_every(hit.path, 2, 1, :discard)

    valid =
      MapSet.member?(heads, current.id) and current.text == hit.decision.text and
        actual == expected and List.last(hit.path) == current.id and
        Enum.all?(chain, fn [a, b] -> Map.fetch!(versions, b).prior == a end) and
        {hit.match.ref, hit.match.text} in first.passages

    %{
      id: current.id,
      path: hit.path,
      match: Tuple.to_list(hit.match.ref),
      citations: Enum.map(hit.citations, &Tuple.to_list(&1.ref)),
      ranks: hit.ranks,
      scores: hit.scores,
      valid: valid
    }
  end

  defp score(rows) do
    {pos, neg} = Enum.split_with(rows, & &1.expected)
    ranks = Enum.map(pos, fn c -> Enum.find_index(c.hits, &(&1 == c.expected)) end)
    correct = Enum.count(ranks, &(&1 == 0))
    missed = Enum.count(pos, &(&1.hits == []))
    wrong = length(pos) - correct - missed
    inject = Enum.count(neg, &(&1.hits != []))

    %{
      positive: length(pos),
      correct: correct,
      wrong: wrong,
      missed: missed,
      top3: Enum.count(ranks, &is_integer/1),
      mrr3: Enum.sum(for r <- ranks, is_integer(r), do: 1 / (r + 1)) / length(pos),
      negative: length(neg),
      unwanted: inject,
      invalid: Enum.sum(for c <- rows, do: Enum.count(c.evidence, &(!&1.valid))),
      utility: (correct - 2 * wrong) / length(pos) - 2 * inject / length(neg)
    }
  end

  defp dev_order(%{metrics: m, config: c}),
    do: {m.utility, -m.unwanted, m.correct, c.text, c.vector || 0}
end

[dir] = System.argv()
RecallEvaluation.run(Path.expand(dir))
