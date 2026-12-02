defmodule Relations.Evidence do
  @moduledoc """
  Records and recalls the evidence returned by an agent tool call.

  Pass a running Relatex database owned by your application. The pair
  `{session_id, call_id}` identifies one immutable result within that database.
  Supply the tool's raw text output and choose which arguments and metadata to
  persist. For example, an application can redact credentials before recording
  or attach its own trace ID in `metadata`. Both maps accept JSON values and
  require string keys at every level. IDs and tool names are nonempty UTF-8
  strings. Output can be empty. Set `status: :error` to record a failed call.

      iex> alias Relations.Evidence
      iex> {:ok, db} = Relatex.start_link()
      iex> call = %Evidence{session_id: "run-17", call_id: "call-1", tool: "read", output: "42"}
      iex> Evidence.record(db, call) == {:ok, call}
      true
      iex> Evidence.fetch(db, "run-17", "call-1") == {:ok, call}
      true
      iex> Evidence.recall(db, "run-17", limit: 1) == {:ok, [call]}
      true
      iex> Relatex.stop(db)
      :ok

  A `RelationsSession` links to each `RelationsToolCall` through
  `RELATIONS_CALLED`. Each call links to its `RelationsObservation` through
  `RELATIONS_OBSERVED`. The session has an `id`.
  The call stores `session_id`, `call_id`, `tool` and `arguments_json`. The
  observation stores `status`, `output` and `metadata_json`. Applications can
  attach their own nodes and edges to this path. This recipe owns the named
  properties and the two relationships. Use a directory-backed database to
  recall evidence across restarts. A stored row with an invalid payload returns
  `{:error, :invalid_stored_evidence}`.
  """

  @enforce_keys [:session_id, :call_id, :tool, :output]
  defstruct @enforce_keys ++ [arguments: %{}, status: :ok, metadata: %{}]

  @type json_value :: nil | boolean() | number() | String.t() | [json_value()] | json_object()
  @type json_object :: %{optional(String.t()) => json_value()}
  @type t :: %__MODULE__{
          session_id: String.t(),
          call_id: String.t(),
          tool: String.t(),
          arguments: json_object(),
          status: :ok | :error,
          output: String.t(),
          metadata: json_object()
        }
  @type read_error :: {:invalid, atom()} | :invalid_stored_evidence | Relatex.Error.t()
  @type recall_option :: {:limit, 1..100} | {:after, String.t() | nil}

  @return_fields """
  RETURN s.id, c.call_id, c.tool, c.arguments_json, o.status, o.output, o.metadata_json
  """
  @record """
  MERGE (s:RelationsSession {id: $session_id})
  MERGE (c:RelationsToolCall {session_id: $session_id, call_id: $call_id})
  ON CREATE SET c.tool = $tool, c.arguments_json = $arguments
  MERGE (s)-[:RELATIONS_CALLED]->(c)
  MERGE (c)-[:RELATIONS_OBSERVED]->(o:RelationsObservation)
  ON CREATE SET o.status = $status, o.output = $output, o.metadata_json = $metadata
  #{@return_fields}
  """
  @match_path """
  MATCH (s:RelationsSession {id: $session_id})-[:RELATIONS_CALLED]->
        (c:RelationsToolCall {session_id: $session_id})-[:RELATIONS_OBSERVED]->(o:RelationsObservation)
  """
  @fetch "#{@match_path} WHERE c.call_id = $call_id #{@return_fields} LIMIT 2"
  @recall """
  #{@match_path}
  WHERE $after IS NULL OR c.call_id > $after
  #{@return_fields}
  ORDER BY c.call_id LIMIT $limit
  """

  @doc """
  Atomically records one result and returns the stored evidence. Pass the handle
  from a Relatex transaction callback to compose writes. A record conflict
  rolls that transaction back, including any preceding writes.

  Concurrent callers sharing the database owner can safely retry the same
  record. Reusing its session and call IDs with different content returns
  `{:error, :conflict}` and preserves the original. Invalid input returns
  `{:error, {:invalid, field}}`. Engine errors are returned as `Relatex.Error`.
  """
  @spec record(db :: Relations.db(), evidence :: t()) ::
          {:ok, t()} | {:error, :conflict | read_error()}
  def record(db, %__MODULE__{} = evidence) do
    with :ok <- check_fields(evidence),
         :ok <- validate(evidence) do
      Relations.Graph.run(db, &record_entry(&1, evidence))
    else
      {:error, reason} -> Relations.Graph.reject(db, reason)
    end
  end

  def record(db, _evidence), do: Relations.Graph.reject(db, {:invalid, :evidence})

  defp record_entry(tx, evidence) do
    with {:ok, result} <- Relatex.query(tx, @record, params(evidence)),
         {:ok, stored} <- decode_one(result.rows) do
      if stored === evidence, do: {:ok, stored}, else: {:error, :conflict}
    end
  end

  @doc """
  Looks up one call by session and call ID. Returns `:not_found` for a missing call.
  """
  @spec fetch(db :: Relations.db(), session_id :: String.t(), call_id :: String.t()) ::
          {:ok, t()} | :not_found | {:error, read_error()}
  def fetch(db, session_id, call_id) do
    with :ok <- check_id(session_id, :session_id),
         :ok <- check_id(call_id, :call_id),
         {:ok, result} <-
           Relatex.query(db, @fetch, %{"session_id" => session_id, "call_id" => call_id}) do
      if result.rows == [], do: :not_found, else: decode_one(result.rows)
    end
  end

  @doc """
  Returns a page of one session's evidence in ascending string order by call ID.

  The default `:limit` is 50 and the maximum is 100. To read the next page, pass
  its predecessor's last call ID as `:after` (exclusive). An unknown session or
  an exhausted page returns `{:ok, []}`. Each page reads the current graph.
  New calls that sort before a previously consumed cursor require a fresh scan.
  """
  @spec recall(db :: Relations.db(), session_id :: String.t(), opts :: [recall_option()]) ::
          {:ok, [t()]} | {:error, read_error()}
  def recall(db, session_id, opts \\ []) do
    with :ok <- check_id(session_id, :session_id),
         {:ok, page} <- page_params(opts),
         {:ok, result} <- Relatex.query(db, @recall, Map.put(page, "session_id", session_id)) do
      decode_rows(result.rows)
    end
  end

  defp params(evidence) do
    %{
      "session_id" => evidence.session_id,
      "call_id" => evidence.call_id,
      "tool" => evidence.tool,
      "arguments" => JSON.encode!(evidence.arguments),
      "status" => Atom.to_string(evidence.status),
      "output" => evidence.output,
      "metadata" => JSON.encode!(evidence.metadata)
    }
  end

  defp page_params(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, page} <- Keyword.validate(opts, after: nil, limit: 50) do
      cond do
        page[:limit] not in 1..100 -> {:error, {:invalid, :limit}}
        page[:after] != nil and not id?(page[:after]) -> {:error, {:invalid, :after}}
        true -> {:ok, %{"after" => page[:after], "limit" => page[:limit]}}
      end
    else
      _ -> {:error, {:invalid, :options}}
    end
  end

  defp decode_one([row]), do: decode(row)
  defp decode_one(_rows), do: {:error, :invalid_stored_evidence}

  defp decode_rows([]), do: {:ok, []}

  defp decode_rows([row | rows]) do
    with {:ok, evidence} <- decode(row),
         {:ok, rest} <- decode_rows(rows) do
      {:ok, [evidence | rest]}
    end
  end

  defp decode([session, call, tool, arguments, status, output, metadata])
       when is_binary(arguments) and is_binary(metadata) and status in ["ok", "error"] do
    with {:ok, args} <- JSON.decode(arguments),
         {:ok, meta} <- JSON.decode(metadata),
         evidence = %__MODULE__{
           session_id: session,
           call_id: call,
           tool: tool,
           arguments: args,
           status: if(status == "ok", do: :ok, else: :error),
           output: output,
           metadata: meta
         },
         :ok <- validate(evidence) do
      {:ok, evidence}
    else
      _ -> {:error, :invalid_stored_evidence}
    end
  end

  defp decode(_row), do: {:error, :invalid_stored_evidence}

  defp check_fields(evidence) do
    fields = Map.keys(__struct__())

    if map_size(evidence) == length(fields) and Enum.all?(fields, &Map.has_key?(evidence, &1)) do
      :ok
    else
      {:error, {:invalid, :evidence}}
    end
  end

  defp validate(evidence) do
    with :ok <- check_id(evidence.session_id, :session_id),
         :ok <- check_id(evidence.call_id, :call_id),
         :ok <- check_id(evidence.tool, :tool) do
      cond do
        not text?(evidence.output) -> {:error, {:invalid, :output}}
        evidence.status not in [:ok, :error] -> {:error, {:invalid, :status}}
        not json_object?(evidence.arguments) -> {:error, {:invalid, :arguments}}
        not json_object?(evidence.metadata) -> {:error, {:invalid, :metadata}}
        true -> :ok
      end
    end
  end

  defp check_id(value, field), do: if(id?(value), do: :ok, else: {:error, {:invalid, field}})
  defp id?(value), do: value != "" and text?(value)
  defp text?(value), do: is_binary(value) and String.valid?(value)

  defp json_object?(map) when is_non_struct_map(map) do
    Enum.all?(map, fn {key, value} -> text?(key) and json_value?(value) end)
  end

  defp json_object?(_other), do: false

  defp json_value?(value) when is_binary(value), do: text?(value)
  defp json_value?(value) when is_number(value) or value in [nil, true, false], do: true
  defp json_value?(value) when is_list(value), do: json_list?(value)
  defp json_value?(value), do: json_object?(value)

  defp json_list?([]), do: true
  defp json_list?([head | tail]), do: json_value?(head) and json_list?(tail)
  defp json_list?(_improper), do: false
end
