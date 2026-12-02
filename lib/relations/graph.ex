defmodule Relations.Graph do
  @moduledoc false

  # An owner can be any GenServer name. Relatex also accepts its opaque
  # callback handle, which must be used in its originating process.
  @spec run(db :: Relations.db(), fun :: (Relatex.Transaction.t() -> result)) ::
          result | {:error, term()}
        when result: var
  def run(db, fun) when is_pid(db) or is_atom(db) or is_tuple(db) do
    with {:ok, result, _bookmark} <- Relatex.transaction(db, &run(&1, fun)), do: result
  end

  def run(tx, fun) do
    case fun.(tx) do
      {:error, reason} -> Relatex.rollback(tx, reason)
      success -> success
    end
  end

  @spec reject(db :: Relations.db(), reason :: term()) :: {:error, term()}
  def reject(db, reason) when is_pid(db) or is_atom(db) or is_tuple(db), do: {:error, reason}
  def reject(tx, reason), do: Relatex.rollback(tx, reason)

  @spec rows(db :: Relations.db(), query :: String.t(), params :: map()) ::
          {:ok, [list()]} | {:error, Relatex.Error.t()}
  def rows(db, query, params \\ %{}) do
    with {:ok, result} <- Relatex.query(db, query, params), do: {:ok, result.rows}
  end

  @spec one(db :: Relations.db(), query :: String.t(), params :: map()) ::
          {:ok, list()} | :not_found | {:error, Relations.error()}
  def one(db, query, params) do
    case rows(db, query, params) do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> :not_found
      {:ok, _} -> {:error, :ambiguous_record}
      error -> error
    end
  end

  @spec id?(value :: term()) :: boolean()
  def id?(value), do: is_binary(value) and value != "" and String.valid?(value)

  @spec dimensions(db :: Relations.db()) :: {:ok, non_neg_integer()} | {:error, Relations.error()}
  def dimensions(db) do
    case one(db, "MATCH (s:RelationsRecallConfig {id: 'schema'}) RETURN s.dimensions", %{}) do
      {:ok, [dimensions]} -> {:ok, dimensions}
      :not_found -> {:error, :schema_not_installed}
      error -> error
    end
  end

  @spec check_vector(db :: Relations.db(), vector :: term()) :: :ok | {:error, Relations.error()}
  def check_vector(db, vector) do
    with {:ok, dims} <- dimensions(db), do: validate_vector(vector, dims)
  end

  defp validate_vector(nil, _dims), do: :ok

  defp validate_vector(vector, dims)
       when is_list(vector) and length(vector) == dims and dims > 0 do
    if Enum.all?(vector, &is_number/1) and Enum.any?(vector, &(&1 != 0)),
      do: :ok,
      else: {:error, {:invalid, :vector}}
  end

  defp validate_vector(_vector, _dims), do: {:error, {:invalid, :vector}}

  @spec options(opts :: term(), defaults :: keyword()) ::
          {:ok, keyword()} | {:error, {:invalid, :options}}
  def options(opts, defaults) do
    if Keyword.keyword?(opts) do
      case Keyword.validate(opts, defaults) do
        {:ok, values} -> {:ok, values}
        {:error, _} -> {:error, {:invalid, :options}}
      end
    else
      {:error, {:invalid, :options}}
    end
  end
end
