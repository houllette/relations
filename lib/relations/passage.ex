defmodule Relations.Passage do
  @moduledoc """
  Stores an immutable, citable passage in an application-authorized graph.
  A reference is a triple of source ID, immutable revision and locator (such
  as a line range, message body or timestamp). The host chooses their meaning.
  A passage contains text, an immutable URI and retained excerpt, or a direct
  link to a tool observation already recorded in the same graph. Evidence
  output is indexed as text. The host controls redaction and URI resolution.

  Install the recipe with `Relations.Recall.install/2` before recording.
  Pass a Relatex owner or transaction handle. A failed write aborts its
  transaction. Equal retries return the passage. Changing the payload or
  vector at an existing reference returns `{:error, :conflict}`.
  """
  alias Relations.{Evidence, Graph}

  @type ref :: {String.t(), String.t(), String.t()}
  @type content ::
          {:text, String.t()}
          | {:uri, String.t(), String.t()}
          | {:evidence, String.t(), String.t()}
  @type t :: %{
          ref: ref(),
          text: String.t(),
          uri: String.t() | nil,
          evidence: {String.t(), String.t()} | nil
        }

  @fields "p.text, p.uri, p.session_id, p.call_id"
  @fetch "MATCH (p:RelationsPassage {key: $key}) RETURN #{@fields}"
  @put """
  MERGE (p:RelationsPassage {key: $key})
  ON CREATE SET p.text = $text, p.uri = $uri, p.session_id = $session, p.call_id = $call,
                p.embedding = $vector
  RETURN #{@fields}, p.embedding
  """
  @link """
  MATCH (p:RelationsPassage {key: $key}),
        (:RelationsSession {id: $session})-[:RELATIONS_CALLED]->
        (c:RelationsToolCall {session_id: $session, call_id: $call})-[:RELATIONS_OBSERVED]->
        (o:RelationsObservation)
  MERGE (p)-[:RELATIONS_CITES]->(o)
  RETURN p.key
  """

  @doc "Records a passage, optionally with a nonzero vector in this store's embedding space."
  @spec put(db :: Relations.db(), ref :: ref(), content :: content(), opts :: keyword()) ::
          {:ok, t()} | {:error, Relations.error()}
  def put(db, ref, content, opts \\ []) do
    Graph.run(db, fn tx ->
      with :ok <- validate_ref(ref),
           {:ok, options} <- Graph.options(opts, vector: nil),
           :ok <- Graph.check_vector(tx, options[:vector]),
           {:ok, values} <- materialize(tx, content) do
        store(tx, ref, values, options[:vector])
      end
    end)
  end

  @doc "Resolves the original revision and locator, or returns `:not_found`."
  @spec fetch(db :: Relations.db(), ref :: ref()) ::
          {:ok, t()} | :not_found | {:error, Relations.error()}
  def fetch(db, ref) do
    with :ok <- validate_ref(ref),
         {:ok, row} <- Graph.one(db, @fetch, %{"key" => key(ref)}) do
      {:ok, passage(ref, row)}
    end
  end

  @doc false
  @spec validate_ref(ref :: term()) :: :ok | {:error, {:invalid, :ref}}
  def validate_ref({source, revision, locator}) do
    if Enum.all?([source, revision, locator], &Graph.id?/1),
      do: :ok,
      else: {:error, {:invalid, :ref}}
  end

  def validate_ref(_), do: {:error, {:invalid, :ref}}

  @doc false
  @spec key(ref :: ref()) :: String.t()
  def key(ref), do: ref |> Tuple.to_list() |> JSON.encode!()

  @doc false
  @spec from_key(key :: String.t()) :: ref()
  def from_key(key), do: key |> JSON.decode!() |> List.to_tuple()

  defp materialize(_tx, {:text, text}) when is_binary(text), do: content(text, nil)

  defp materialize(_tx, {:uri, uri, text}) when is_binary(text) do
    if Graph.id?(uri), do: content(text, uri), else: {:error, {:invalid, :uri}}
  end

  defp materialize(tx, {:evidence, session, call}) do
    case Evidence.fetch(tx, session, call) do
      {:ok, evidence} -> {:ok, [evidence.output, nil, session, call]}
      :not_found -> {:error, :missing_evidence}
      error -> error
    end
  end

  defp materialize(_tx, _), do: {:error, {:invalid, :content}}

  defp content(text, uri) do
    if String.valid?(text), do: {:ok, [text, uri, nil, nil]}, else: {:error, {:invalid, :content}}
  end

  defp store(tx, ref, [text, uri, session, call] = values, vector) do
    params = %{
      "key" => key(ref),
      "text" => text,
      "uri" => uri,
      "session" => session,
      "call" => call,
      "vector" => vector
    }

    expected = values ++ [vector]

    with {:ok, stored} <- Graph.one(tx, @put, params),
         true <- stored == expected,
         :ok <- link(tx, session, params) do
      {:ok, passage(ref, values)}
    else
      false -> {:error, :conflict}
      error -> error
    end
  end

  defp link(_tx, nil, _params), do: :ok

  defp link(tx, _session, params) do
    case Graph.one(tx, @link, params) do
      {:ok, [_key]} -> :ok
      :not_found -> {:error, :missing_evidence}
      error -> error
    end
  end

  defp passage(ref, [text, uri, session, call]) do
    %{ref: ref, text: text, uri: uri, evidence: if(session, do: {session, call})}
  end
end
