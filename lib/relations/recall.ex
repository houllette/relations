defmodule Relations.Recall do
  @moduledoc """
  Retrieves current decisions and cited passages within one authorized graph.

  Install the schema once per store. Supply a vector dimension to enable
  hybrid search. Use the same embedding model for all passages and questions
  in that store. The host chooses the database and owns authorization.
  Exact, full-text and vector searches all run through Relatex. Reads spanning
  multiple statements share a transaction snapshot.

  A hit contains the current decision, its cited excerpts, the matched passage
  (nil for exact subject lookup), per-method ranks and raw scores, and the
  ordered decision IDs from the supported revision to its current successor.
  Search combines qualifying candidates by reciprocal rank with constant 60.
  When several paths reach the same decision, the highest-ranked passage wins.
  """
  alias Relations.{Decision, Graph, Passage}

  @schema [
    "CREATE CONSTRAINT relations_passage_key IF NOT EXISTS FOR (p:RelationsPassage) REQUIRE p.key IS UNIQUE",
    "CREATE CONSTRAINT relations_decision_id IF NOT EXISTS FOR (d:RelationsDecision) REQUIRE d.id IS UNIQUE",
    "CREATE CONSTRAINT relations_recall_config IF NOT EXISTS FOR (s:RelationsRecallConfig) REQUIRE s.id IS UNIQUE",
    "CREATE FULLTEXT INDEX relations_passage_text IF NOT EXISTS FOR (p:RelationsPassage) ON EACH [p.text]"
  ]
  @defaults [
    limit: 5,
    candidates: 12,
    max_hops: 8,
    excerpt_chars: 800,
    vector: nil,
    min_vector_score: 0.8,
    min_text_score: 0.0
  ]
  @subject """
  MATCH (d:RelationsDecision {subject: $subject})
  WHERE d.successor IS NULL RETURN d.id ORDER BY d.id LIMIT $limit
  """
  @lexical """
  MATCH (p:RelationsPassage)
  SEARCH p IN (FULLTEXT INDEX relations_passage_text FOR $query LIMIT $k) SCORE AS score
  RETURN p.key, score ORDER BY score DESC, p.key
  """
  @semantic """
  MATCH (p:RelationsPassage)
  SEARCH p IN (VECTOR INDEX relations_passage_vector FOR $vector LIMIT $k) SCORE AS score
  RETURN p.key, score ORDER BY score DESC, p.key
  """
  @type hit :: %{
          decision: Decision.t(),
          citations: [Passage.t()],
          match: Passage.t() | nil,
          ranks: map(),
          scores: map(),
          path: [String.t()]
        }

  @doc """
  Installs constraints and the text index idempotently. Set `:dimensions` to
  1–4096 to also install a cosine vector index. A lexical store can later gain
  its first vector index. An incompatible dimension returns a conflict.
  """
  @spec install(db :: Relations.db(), opts :: keyword()) :: :ok | {:error, Relations.error()}
  def install(db, opts \\ []) do
    with {:ok, config} <- Graph.options(opts, dimensions: nil),
         dims = config[:dimensions],
         true <- is_nil(dims) or dims in 1..4096 do
      Graph.run(db, &install_schema(&1, dims))
    else
      false -> {:error, {:invalid, :dimensions}}
      error -> error
    end
  end

  defp install_schema(tx, dims) do
    query = """
    MERGE (s:RelationsRecallConfig {id: 'schema'}) ON CREATE SET s.dimensions = 0
    RETURN s.dimensions
    """

    with :ok <- statements(tx, @schema),
         {:ok, [current]} <- Graph.one(tx, query, %{}) do
      install_vector(tx, current, dims)
    end
  end

  defp install_vector(_tx, _current, nil), do: :ok

  defp install_vector(tx, current, dims) when current in [0, dims] do
    statements(tx, [
      "CREATE VECTOR INDEX relations_passage_vector IF NOT EXISTS FOR (p:RelationsPassage) ON (p.embedding) " <>
        "OPTIONS {indexConfig: {`vector.dimensions`: #{dims}, `vector.similarity_function`: 'cosine'}}",
      "MATCH (s:RelationsRecallConfig {id: 'schema'}) SET s.dimensions = #{dims}"
    ])
  end

  defp install_vector(_tx, _current, _dims), do: {:error, :conflict}

  defp statements(_tx, []), do: :ok

  defp statements(tx, [query | rest]) do
    with {:ok, _} <- Graph.rows(tx, query), do: statements(tx, rest)
  end

  @doc "Looks up current decisions for an exact subject. Options are `:limit` and `:excerpt_chars`."
  @spec subject(db :: Relations.db(), subject :: String.t(), opts :: keyword()) ::
          {:ok, [hit()]} | {:error, Relations.error()}
  def subject(db, subject, opts \\ []) do
    with {:ok, opts} <- Graph.options(opts, limit: 5, excerpt_chars: 800),
         true <- Graph.id?(subject) and bounds?(opts) do
      Graph.run(db, &subject_hits(&1, subject, opts))
    else
      false -> {:error, {:invalid, :subject_query}}
      error -> error
    end
  end

  defp subject_hits(tx, subject, opts) do
    with {:ok, _dimensions} <- Graph.dimensions(tx),
         {:ok, rows} <- Graph.rows(tx, @subject, %{"subject" => subject, "limit" => opts[:limit]}) do
      rows
      |> Enum.with_index(1)
      |> traverse(fn {[id], rank} ->
        hit(tx, %{ranks: %{subject: rank}, scores: %{}}, nil, [id], opts)
      end)
    end
  end

  @doc """
  Searches passage text and optionally a query `:vector`. Options are `:limit`
  (1–50 decisions), `:candidates` (1–100 passages per index and starting
  decisions per passage), `:max_hops` (0–32 successors), and `:excerpt_chars`
  (1–8000 graphemes per excerpt). Raw native score cutoffs `:min_text_score`
  and `:min_vector_score` apply before rank fusion. A path exceeding the hop
  budget is omitted. Resolve a full excerpt with `Relations.Passage.fetch/2`.
  """
  @spec search(db :: Relations.db(), query :: String.t(), opts :: keyword()) ::
          {:ok, [hit()]} | {:error, Relations.error()}
  def search(db, query, opts \\ []) do
    with {:ok, opts} <- Graph.options(opts, @defaults),
         true <- Graph.id?(query) and search_bounds?(opts) do
      Graph.run(db, &search_graph(&1, query, opts))
    else
      false -> {:error, {:invalid, :search}}
      error -> error
    end
  end

  defp bounds?(opts), do: opts[:limit] in 1..50 and opts[:excerpt_chars] in 1..8000

  defp search_bounds?(opts) do
    bounds?(opts) and opts[:candidates] in 1..100 and opts[:max_hops] in 0..32 and
      is_number(opts[:min_text_score]) and opts[:min_text_score] >= 0 and
      is_number(opts[:min_vector_score]) and opts[:min_vector_score] >= 0 and
      opts[:min_vector_score] <= 1
  end

  defp search_graph(tx, query, opts) do
    params = %{"query" => query, "k" => opts[:candidates], "vector" => opts[:vector]}

    with :ok <- Graph.check_vector(tx, opts[:vector]),
         {:ok, lexical} <- Graph.rows(tx, @lexical, params),
         {:ok, vector} <- semantic(tx, params) do
      ranked =
        %{}
        |> rank(lexical, :lexical, opts[:min_text_score])
        |> rank(vector, :vector, opts[:min_vector_score])
        |> Enum.sort_by(fn {key, match} -> {-match.fused, key} end)

      expand(tx, ranked, opts, [])
    end
  end

  defp semantic(_tx, %{"vector" => nil}), do: {:ok, []}
  defp semantic(tx, params), do: Graph.rows(tx, @semantic, params)

  defp rank(all, rows, method, minimum) do
    rows
    |> Enum.filter(fn [_, score] -> score >= minimum end)
    |> Enum.with_index(1)
    |> Enum.reduce(all, fn {[key, score], place}, acc ->
      prev = Map.get(acc, key, %{fused: 0.0, ranks: %{}, scores: %{}})

      Map.put(acc, key, %{
        fused: prev.fused + 1 / (60 + place),
        ranks: Map.put(prev.ranks, method, place),
        scores: Map.put(prev.scores, method, score)
      })
    end)
  end

  defp expand(_tx, [], _opts, hits), do: {:ok, hits}

  defp expand(tx, [{key, match} | rest], opts, hits) do
    ref = Passage.from_key(key)

    with {:ok, paths} <- current_paths(tx, key, opts),
         selected = new_paths(paths, hits, opts[:limit]),
         {:ok, found} <- traverse(selected, &hit(tx, match, ref, &1, opts)) do
      hits = hits ++ found
      if length(hits) == opts[:limit], do: {:ok, hits}, else: expand(tx, rest, opts, hits)
    end
  end

  defp new_paths(paths, hits, limit) do
    known = MapSet.new(hits, & &1.decision.id)

    paths
    |> Enum.uniq_by(&List.last/1)
    |> Enum.reject(&MapSet.member?(known, List.last(&1)))
    |> Enum.take(limit - length(hits))
  end

  defp current_paths(tx, key, opts) do
    # The engine requires a literal traversal bound. search/3 has restricted
    # max_hops to an integer in 0..32 before this query is constructed.
    query = """
    MATCH (p:RelationsPassage {key: $key})<-[:RELATIONS_SUPPORTED_BY]-(start:RelationsDecision)
    WITH start ORDER BY start.id LIMIT $width
    MATCH path=(start)<-[:RELATIONS_SUPERSEDES*0..#{opts[:max_hops]}]-(current:RelationsDecision)
    WHERE current.successor IS NULL
    RETURN [node IN nodes(path) | node.id] AS trail ORDER BY start.id
    """

    with {:ok, rows} <- Graph.rows(tx, query, %{"key" => key, "width" => opts[:candidates]}) do
      {:ok, Enum.map(rows, fn [ids] -> ids end)}
    end
  end

  defp hit(tx, match, ref, path, opts) do
    with {:ok, decision} <- Decision.fetch(tx, List.last(path)),
         {:ok, citations} <- traverse(decision.sources, &excerpt(tx, &1, opts)),
         {:ok, passage} <- excerpt(tx, ref, opts) do
      {:ok,
       %{
         decision: decision,
         path: path,
         match: passage,
         citations: citations,
         ranks: match.ranks,
         scores: match.scores
       }}
    end
  end

  defp excerpt(_tx, nil, _opts), do: {:ok, nil}

  defp excerpt(tx, ref, opts) do
    with {:ok, passage} <- Passage.fetch(tx, ref),
         do: {:ok, %{passage | text: String.slice(passage.text, 0, opts[:excerpt_chars])}}
  end

  defp traverse([], _fun), do: {:ok, []}

  defp traverse([item | rest], fun) do
    with {:ok, value} <- fun.(item), {:ok, tail} <- traverse(rest, fun), do: {:ok, [value | tail]}
  end
end
