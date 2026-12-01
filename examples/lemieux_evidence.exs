# Start Ollama with a tool-capable model, then run `elixir examples/lemieux_evidence.exs`.
# Set RELATIONS_OLLAMA_MODEL to choose an installed tag. Lemieux is an example-only dependency.
Mix.install(
  [{:relations, path: Path.expand("..", __DIR__)}, {:lemieux, "== 1.2.2"}],
  config: [req_llm: [load_dotenv: false, warn_unverified_models: false]]
)

defmodule RelationsExample.Recall do
  @behaviour Lemieux.Tool.Configured
  defstruct [:db, :session_id]

  @impl true
  def name(_tool), do: "recall_evidence"

  @impl true
  def description(_tool), do: "Return the tool evidence from the earlier observation session."

  @impl true
  def schema(_tool), do: %{"type" => "object", "properties" => %{}}

  @impl true
  def read_only?(_tool), do: true

  # The host chooses the session this tool can read.
  @impl true
  def run(%{db: db, session_id: session_id}, %{}, _context) do
    with {:ok, records} <- Relations.Evidence.recall(db, session_id) do
      {:ok,
       JSON.encode!(Enum.map(records, &Map.take(&1, [:tool, :call_id, :arguments, :output])))}
    end
  end
end

defmodule RelationsExample do
  alias Relations.{Evidence, Stores}
  alias RelationsExample.Recall

  def run do
    root = Path.join(System.tmp_dir!(), "relations-evidence-" <> random_id())
    File.mkdir!(root)

    try do
      children = [
        {Lemieux.Supervisor, name: __MODULE__.Agents},
        {Stores, name: __MODULE__.Workspaces, root: Path.join(root, "graphs"), max_open: 2}
      ]

      {:ok, runtime} = Supervisor.start_link(children, strategy: :one_for_one)

      try do
        verify_recall!(root)
      after
        Supervisor.stop(runtime)
      end
    after
      File.rm_rf!(root)
    end
  end

  defp verify_recall!(root) do
    specimen = random_id()
    fixture = Path.join(root, "observation.txt")
    File.write!(fixture, "specimen=#{specimen}\n")

    first = ask(root, [Lemieux.Tools.Read], "Use read on observation.txt. Report the specimen.")
    read = tool_result!(first, "read")

    evidence = %Evidence{
      session_id: first.session_id,
      call_id: read["call_id"],
      tool: read["name"],
      arguments: read["arguments"],
      output: read["output"]
    }

    unless Path.expand(evidence.arguments["path"], root) == fixture and
             String.contains?(evidence.output, "specimen=" <> specimen) do
      raise "The first agent did not read the generated specimen"
    end

    {:ok, db} = Stores.open(__MODULE__.Workspaces, "lab")
    {:ok, ^evidence} = Evidence.record(db, evidence)
    {:ok, other_db} = Stores.open(__MODULE__.Workspaces, "other-lab")
    :not_found = Evidence.fetch(other_db, first.session_id, evidence.call_id)

    :ok = Stores.close(__MODULE__.Workspaces, "lab")
    File.rm!(fixture)
    {:ok, reopened} = Stores.open(__MODULE__.Workspaces, "lab")

    second =
      ask(
        root,
        [%Recall{db: reopened, session_id: first.session_id}],
        "Call recall_evidence. Report the exact specimen value from the returned observation."
      )

    [recalled] = JSON.decode!(tool_result!(second, "recall_evidence")["output"])

    expected = %{
      "call_id" => evidence.call_id,
      "tool" => evidence.tool,
      "arguments" => evidence.arguments,
      "output" => evidence.output
    }

    unless recalled == expected and second.session_id != first.session_id and
             String.contains?(second.text, specimen) do
      raise "The fresh agent did not recover the original specimen and tool provenance"
    end

    IO.puts("Recorded #{evidence.tool} call #{evidence.call_id} from #{first.session_id}")
    IO.puts("Fresh session #{second.session_id} recalled #{specimen} from the reopened graph")
  end

  defp ask(cwd, tools, prompt) do
    {:ok, store} = Lemieux.Store.Memory.new()

    try do
      {:ok, %{stop_reason: :stop, error: nil} = result} =
        Lemieux.run(prompt,
          supervisor: __MODULE__.Agents,
          provider: Lemieux.Providers.ReqLLM.new(),
          model: "ollama:" <> System.get_env("RELATIONS_OLLAMA_MODEL", "qwen3.8:27b"),
          cwd: cwd,
          tools: tools,
          store: store,
          max_turns: 3,
          max_requests: 3,
          timeout: 90_000,
          run_deadline_ms: 120_000
        )

      result
    after
      :ok = Lemieux.Store.Memory.close(store)
    end
  end

  defp tool_result!(run, name) do
    Enum.find_value(run.entries, fn
      %{type: :tool_result, payload: %{"name" => ^name, "error" => false} = payload} -> payload
      _entry -> nil
    end) || raise("Session #{run.session_id} did not complete #{name}")
  end

  defp random_id, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end

RelationsExample.run()
