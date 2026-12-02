defmodule Relations.Decision do
  @moduledoc """
  An immutable decision or finding with a stable ID, a subject and cited
  passages. A correction supplies a fresh ID and the current predecessor's ID.
  The predecessor must have the same subject and can have one successor. A
  subject may have several independent findings. The host assigns IDs within
  the authorized graph. Each decision cites 1–32 distinct passages.

  Writes join a supplied Relatex transaction or start one on the supplied
  owner. A missing passage, invalid predecessor or changed retry aborts the
  transaction. Reads return source references in canonical order.
  """
  alias Relations.{Graph, Passage}

  @enforce_keys [:id, :subject, :text, :sources]
  defstruct @enforce_keys ++ [supersedes: nil]

  @type t :: %__MODULE__{
          id: String.t(),
          subject: String.t(),
          text: String.t(),
          sources: [Passage.ref()],
          supersedes: String.t() | nil
        }
  @fetch """
  MATCH (d:RelationsDecision {id: $id})-[:RELATIONS_SUPPORTED_BY]->(p:RelationsPassage)
  RETURN d.subject, d.text, d.previous, p.key
  """
  @create """
  CREATE (d:RelationsDecision {id: $id, subject: $subject, text: $text, previous: $previous})
  WITH d UNWIND $sources AS key
  MATCH (p:RelationsPassage {key: key})
  CREATE (d)-[:RELATIONS_SUPPORTED_BY]->(p)
  RETURN count(p)
  """
  @correct """
  MATCH (old:RelationsDecision {id: $previous, subject: $subject}),
        (new:RelationsDecision {id: $id})
  WHERE old.successor IS NULL
  SET old.successor = $id
  CREATE (new)-[:RELATIONS_SUPERSEDES]->(old)
  RETURN new.id
  """

  @doc "Records a decision and all support links atomically. An identical retry succeeds."
  @spec record(db :: Relations.db(), decision :: t()) :: {:ok, t()} | {:error, Relations.error()}
  def record(db, decision) do
    Graph.run(db, fn tx ->
      with :ok <- validate(decision),
           {:ok, _dimensions} <- Graph.dimensions(tx) do
        put(tx, %{decision | sources: Enum.sort(decision.sources)})
      end
    end)
  end

  @doc "Fetches an exact decision revision, including its original supporting references."
  @spec fetch(db :: Relations.db(), id :: String.t()) ::
          {:ok, t()} | :not_found | {:error, Relations.error()}
  def fetch(db, id) do
    if Graph.id?(id) do
      with {:ok, rows} <- Graph.rows(db, @fetch, %{"id" => id}), do: decode(id, rows)
    else
      {:error, {:invalid, :id}}
    end
  end

  @doc "Lists direct dependents of a passage by decision ID, in ascending order (1–100 per page)."
  @spec dependents(db :: Relations.db(), source :: Passage.ref(), opts :: keyword()) ::
          {:ok, [String.t()]} | {:error, Relations.error()}
  def dependents(db, ref, opts \\ []) do
    with :ok <- Passage.validate_ref(ref),
         {:ok, page} <- Graph.options(opts, limit: 50, after: ""),
         true <-
           page[:limit] in 1..100 and is_binary(page[:after]) and String.valid?(page[:after]) do
      query = """
      MATCH (p:RelationsPassage {key: $key})<-[:RELATIONS_SUPPORTED_BY]-(d:RelationsDecision)
      WHERE d.id > $after RETURN d.id ORDER BY d.id LIMIT $limit
      """

      with {:ok, rows} <-
             Graph.rows(db, query, %{
               "key" => Passage.key(ref),
               "limit" => page[:limit],
               "after" => page[:after]
             }),
           do: {:ok, List.flatten(rows)}
    else
      false -> {:error, {:invalid, :page}}
      error -> error
    end
  end

  defp decode(_id, []), do: :not_found

  defp decode(id, [[subject, text, previous, _key] | _] = rows) do
    sources = Enum.map(rows, fn [_, _, _, key] -> Passage.from_key(key) end)

    {:ok,
     %__MODULE__{
       id: id,
       subject: subject,
       text: text,
       supersedes: previous,
       sources: Enum.sort(sources)
     }}
  end

  defp validate(
         %__MODULE__{id: id, subject: subject, text: text, supersedes: prior, sources: refs} =
           decision
       )
       when map_size(decision) == 6 and is_list(refs) and length(refs) in 1..32 do
    valid_prior = is_nil(prior) or (Graph.id?(prior) and prior != id)

    valid_sources =
      Enum.uniq(refs) == refs and Enum.all?(refs, &(Passage.validate_ref(&1) == :ok))

    if Enum.all?([id, subject, text], &Graph.id?/1) and valid_prior and valid_sources,
      do: :ok,
      else: {:error, {:invalid, :decision}}
  end

  defp validate(_), do: {:error, {:invalid, :decision}}

  defp put(tx, decision) do
    case fetch(tx, decision.id) do
      {:ok, ^decision} -> {:ok, decision}
      {:ok, _} -> {:error, :conflict}
      :not_found -> create(tx, decision)
      error -> error
    end
  end

  defp create(tx, d) do
    params = %{
      "id" => d.id,
      "subject" => d.subject,
      "text" => d.text,
      "previous" => d.supersedes,
      "sources" => Enum.map(d.sources, &Passage.key/1)
    }

    with {:ok, [count]} <- Graph.one(tx, @create, params),
         true <- count == length(d.sources),
         :ok <- supersede(tx, d.supersedes, params) do
      {:ok, d}
    else
      false -> {:error, :missing_source}
      error -> error
    end
  end

  defp supersede(_tx, nil, _params), do: :ok

  defp supersede(tx, _prev, params) do
    case Graph.one(tx, @correct, params) do
      {:ok, [_id]} -> :ok
      :not_found -> {:error, :conflict}
      error -> error
    end
  end
end
