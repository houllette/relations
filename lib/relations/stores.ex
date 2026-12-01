defmodule Relations.Stores do
  @moduledoc """
  Manages a bounded set of local, directory-backed Relatex owners by workspace.

  Add a manager to your application's supervision tree. Supply a local name
  atom, a dedicated storage root and an optional maximum number of open stores
  (default 32). Each manager needs its own name and root. The application
  chooses which workspace a caller may access.

      children = [
        {Relations.Stores,
         name: MyApp.Workspaces, root: "/var/lib/my_app/graphs", max_open: 16}
      ]

      # After your supervisor starts:
      {:ok, db} = Relations.Stores.open(MyApp.Workspaces, "support")
      {:ok, entries} = Relations.Evidence.recall(db, "session-17")

  The returned PID is an ordinary Relatex owner. Queries and transactions go
  directly to it. A local registry identifies each workspace, and a dynamic
  supervisor serializes opens until each native database finishes opening.
  Work through an acquired PID proceeds independently of these opens.
  After an owner exits abnormally, reacquire its replacement with `open/2`.
  If repeated crashes exceed the OTP supervisor's restart intensity, its
  set of owners stops. Reopen the required workspaces on demand after the
  supervision tree recovers. Their graphs remain on disk.

  Workspace keys are case-sensitive UTF-8 binaries of 1 through 127 bytes.
  Their bytes are encoded as a single lowercase hexadecimal directory name.
  This layout distinguishes keys on case-insensitive filesystems and keeps
  path separators inside a key from affecting the directory hierarchy. Store
  the root in a location controlled by the application.

  `:relatex_options` forwards owner options to the installed Relatex version.
  For example, `relatex_options: [statement_timeout: 2_000]` sets the engine
  deadline for each workspace. The manager supplies `:name` and `:database`.

  Capacity counts open stores. Each store and its working set use memory on
  this host. The application chooses when it is safe to close a workspace.
  """

  use Supervisor

  @type option ::
          {:name, atom()}
          | {:root, Path.t()}
          | {:max_open, pos_integer()}
          | {:relatex_options, keyword()}

  @doc """
  Starts a supervised store manager. The supplied `:name` registers the local
  Registry and identifies the manager in `open/2` and `close/2`. The returned
  PID belongs to the top-level supervisor, which your application can stop
  with `Supervisor.stop/1`.
  """
  @spec start_link(opts :: [option()]) :: Supervisor.on_start()
  def start_link(opts) do
    with {:ok, config} <- config(opts),
         :ok <- File.mkdir_p(config.root) do
      Supervisor.start_link(__MODULE__, config)
    end
  end

  @doc false
  def child_spec(opts) do
    Supervisor.child_spec(super(opts), id: {__MODULE__, Keyword.fetch!(opts, :name)})
  end

  @impl true
  def init(config) do
    children = [
      {Registry,
       keys: :unique,
       name: config.name,
       meta: [store_config: {config.root, config.relatex_options}]},
      {DynamicSupervisor,
       name: via(config.name, :owners), strategy: :one_for_one, max_children: config.max_open}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Opens a workspace or returns its current owner. Concurrent opens of one key
  share an owner. Opening a new key at the cap returns `{:error, :capacity}`
  and keeps the existing stores open.

  Invalid keys return `{:error, :invalid_workspace}`. During a concurrent
  close or owner restart, the owner may disappear before use. An open racing
  with recovery can return `{:error, :restarting}` or temporarily encounter
  the capacity limit. Reacquire after recovery. Graph open errors from
  Relatex are returned to the caller.
  """
  @spec open(manager :: atom(), workspace :: String.t()) :: {:ok, pid()} | {:error, term()}
  def open(manager, workspace) do
    with :ok <- validate_key(workspace) do
      {:ok, {root, options}} = Registry.meta(manager, :store_config)

      options =
        [
          database: Path.join(root, Base.encode16(workspace, case: :lower)),
          name: via(manager, {:workspace, workspace})
        ] ++ options

      spec =
        Supervisor.child_spec({Relatex, options},
          start: {__MODULE__, :start_owner, [options]},
          modules: [Relatex],
          shutdown: :infinity
        )

      # The supervisor serializes starts and waits for the native database to
      # open. A name can become visible in Registry while init is still running.
      case DynamicSupervisor.start_child(via(manager, :owners), spec) do
        :ignore -> lookup(manager, workspace, :restarting)
        {:error, :max_children} -> lookup(manager, workspace, :capacity)
        result -> result
      end
    end
  end

  @doc """
  Stops an active owner and releases its slot while preserving the graph.
  Returns `{:error, :not_found}` for an inactive workspace.

  Coordinate shutdown with the users of the PID before calling. A PID is
  valid for its owner's lifetime. Calls racing with shutdown may exit, and a
  concurrent open may immediately start a new owner. Shutdown waits for the
  owner to terminate. Closing a store never deletes its directory.
  """
  @spec close(manager :: atom(), workspace :: String.t()) ::
          :ok | {:error, :not_found | :invalid_workspace}
  def close(manager, workspace) do
    with :ok <- validate_key(workspace),
         {:ok, db} <- lookup(manager, workspace, :not_found) do
      DynamicSupervisor.terminate_child(via(manager, :owners), db)
    end
  end

  # A caller can reopen a just-crashed store before the supervisor consumes
  # the old child's exit. Returning :ignore discards that duplicate child
  # spec on either an initial start or a supervisor restart.
  @doc false
  @spec start_owner(options :: keyword()) :: GenServer.on_start()
  def start_owner(options) do
    case Relatex.start_link(options) do
      {:error, {:already_started, _pid}} -> :ignore
      result -> result
    end
  rescue
    error in ArgumentError -> {:error, {:invalid_relatex_options, Exception.message(error)}}
  end

  defp lookup(manager, workspace, missing) do
    case Registry.lookup(manager, {:workspace, workspace}) do
      [{pid, _value}] -> if Process.alive?(pid), do: {:ok, pid}, else: {:error, missing}
      [] -> {:error, missing}
    end
  end

  defp via(manager, key), do: {:via, Registry, {manager, key}}

  defp validate_key(key) when is_binary(key) and byte_size(key) in 1..127 do
    if String.valid?(key), do: :ok, else: {:error, :invalid_workspace}
  end

  defp validate_key(_key), do: {:error, :invalid_workspace}

  defp config(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <- Keyword.validate(opts, [:name, :root, max_open: 32, relatex_options: []]) do
      config = Map.new(opts)
      name = config[:name]
      root = config[:root]

      cond do
        not is_atom(name) or name in [nil, true, false, :undefined] ->
          {:error, {:invalid, :name}}

        not valid_root?(root) ->
          {:error, {:invalid, :root}}

        not is_integer(config.max_open) or config.max_open < 1 ->
          {:error, {:invalid, :max_open}}

        not valid_owner_options?(config.relatex_options) ->
          {:error, {:invalid, :relatex_options}}

        true ->
          {:ok, %{config | root: Path.expand(root)}}
      end
    else
      _ -> {:error, {:invalid, :options}}
    end
  end

  defp valid_root?(root) when is_binary(root) and root != "",
    do: String.valid?(root) and not String.contains?(root, <<0>>)

  defp valid_root?(_root), do: false

  defp valid_owner_options?(options) do
    Keyword.keyword?(options) and not Keyword.has_key?(options, :name) and
      not Keyword.has_key?(options, :database) and
      Enum.uniq_by(options, &elem(&1, 0)) == options
  end
end
