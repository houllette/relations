defmodule Relations.StoresTest do
  use ExUnit.Case, async: true

  alias Relations.{Evidence, Stores}

  @manager __MODULE__.Workspaces
  @moduletag :tmp_dir

  test "concurrent opens of one workspace share its owner and use one capacity slot", %{
    tmp_dir: root
  } do
    start_manager!(@manager, root, 1)

    # Every caller is ready before any caller asks to open the store.
    parent = self()

    callers =
      for _ <- 1..24 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :open -> Stores.open(@manager, "team")
          end
        end)
      end

    Enum.each(callers, fn %{pid: pid} -> assert_receive {:ready, ^pid}, 5_000 end)
    Enum.each(callers, &send(&1.pid, :open))
    assert [{:ok, db}] = callers |> Task.await_many(5_000) |> Enum.uniq()
    assert {:error, :capacity} = Stores.open(@manager, "other")
    assert {:ok, ^db} = Stores.open(@manager, "team")
  end

  test "separate workspaces serve the same call ID independently", %{tmp_dir: root} do
    start_manager!(@manager, root, 2)
    {:ok, one} = Stores.open(@manager, "one")
    {:ok, two} = Stores.open(@manager, "two")
    refute one == two

    first = entry("first")
    second = entry("second")
    assert {:ok, ^first} = Evidence.record(one, first)

    :sys.suspend(one)

    try do
      assert {:ok, ^second} =
               Task.async(fn -> Evidence.record(two, second) end) |> Task.await(5_000)
    after
      :sys.resume(one)
    end

    assert {:ok, [^first]} = Evidence.recall(one, "run")
    assert {:ok, [^second]} = Evidence.recall(two, "run")
  end

  test "closing a workspace releases capacity and retains its evidence", %{tmp_dir: root} do
    start_manager!(@manager, root, 1)
    {:ok, first} = Stores.open(@manager, "one")
    value = entry("retained")
    assert {:ok, ^value} = Evidence.record(first, value)
    assert :ok = Stores.close(@manager, "one")
    refute Process.alive?(first)
    assert {:error, :not_found} = Stores.close(@manager, "one")
    assert {:ok, _} = Stores.open(@manager, "two")
    assert {:error, :capacity} = Stores.open(@manager, "one")
    assert :ok = Stores.close(@manager, "two")

    assert {:ok, reopened} = Stores.open(@manager, "one")
    refute first == reopened
    assert {:ok, ^value} = Evidence.fetch(reopened, "run", "call")
  end

  test "workspace keys keep arbitrary names inside the configured root", %{tmp_dir: tmp} do
    root = Path.join(tmp, "stores")
    start_manager!(@manager, root, 2)
    {:ok, odd} = Stores.open(@manager, "../other")
    {:ok, plain} = Stores.open(@manager, "other")
    refute odd == plain

    value = entry("only in the unusual workspace")
    assert {:ok, ^value} = Evidence.record(odd, value)
    assert :not_found = Evidence.fetch(plain, "run", "call")
    assert :ok = Stores.close(@manager, "../other")
    refute File.exists?(Path.join(tmp, "other"))
    assert {:ok, odd_again} = Stores.open(@manager, "../other")
    assert {:ok, ^value} = Evidence.fetch(odd_again, "run", "call")

    for invalid <- ["", <<255>>, String.duplicate("é", 64), nil] do
      assert {:error, :invalid_workspace} = Stores.open(@manager, invalid)
      assert {:error, :invalid_workspace} = Stores.close(@manager, invalid)
    end
  end

  test "a supervised owner reopens the durable store after an abnormal exit", %{tmp_dir: root} do
    start_manager!(@manager, root, 1)
    {:ok, db} = Stores.open(@manager, "project")
    value = entry("prior to exit")
    assert {:ok, ^value} = Evidence.record(db, value)

    # Observe the supervisor starting the replacement before asking Stores to open it.
    {:parent, supervisor} = Process.info(db, :parent)
    :erlang.trace(supervisor, true, [:procs])
    ref = Process.monitor(db)
    Process.exit(db, :kill)
    assert_receive {:DOWN, ^ref, :process, ^db, :killed}, 5_000
    assert_receive {:trace, ^supervisor, :spawn, replacement, _entrypoint}, 5_000

    # A process exists during its init. The first read waits for its database to reopen.
    assert {:ok, ^value} = Evidence.fetch(replacement, "run", "call")
    assert {:ok, ^replacement} = Stores.open(@manager, "project")
  end

  test "root and identity come from the manager, while database settings reach Relatex", %{
    tmp_dir: root
  } do
    opts = [name: @manager, root: root, max_open: 1]

    for invalid <- [[database: ":memory:"], [name: :custom_name], [:other], [a: 1, a: 2]] do
      assert {:error, {:invalid, :relatex_options}} =
               Stores.start_link(Keyword.put(opts, :relatex_options, invalid))
    end

    assert {:error, {:invalid, :max_open}} = Stores.start_link(Keyword.put(opts, :max_open, 0))

    start_supervised!({Stores, Keyword.put(opts, :relatex_options, statement_timeout: 50)})
    {:ok, db} = Stores.open(@manager, String.duplicate("a", 127))

    assert {:error,
            %Relatex.Error{
              code: "Neo.ClientError.Transaction.TransactionTimedOutClientConfiguration"
            }} =
             Relatex.query(db, "UNWIND range(1, 2000000000) AS x RETURN count(x)")

    assert {:ok, %{rows: [[1]]}} = Relatex.query(db, "RETURN 1")
  end

  test "a failed database open releases its capacity slot", %{tmp_dir: root} do
    start_manager!(@manager, root, 1)
    other = __MODULE__.CompetingManager
    start_manager!(other, root, 1)
    {:ok, first} = Stores.open(@manager, "locked")
    assert {:error, %Relatex.Error{}} = Stores.open(other, "locked")
    assert {:ok, _} = Stores.open(other, "independent")
    assert {:ok, ^first} = Stores.open(@manager, "locked")
  end

  test "named managers have independent stores and capacity", %{tmp_dir: tmp} do
    other = __MODULE__.OtherWorkspaces
    start_manager!(@manager, Path.join(tmp, "first"), 1)
    start_manager!(other, Path.join(tmp, "second"), 1)
    {:ok, left} = Stores.open(@manager, "shared")
    {:ok, right} = Stores.open(other, "shared")
    value = entry("left")
    assert {:ok, ^value} = Evidence.record(left, value)
    assert :not_found = Evidence.fetch(right, "run", "call")
    assert :ok = Stores.close(other, "shared")
    assert {:error, :capacity} = Stores.open(@manager, "other")
    assert {:ok, _} = Stores.open(other, "other")
  end

  defp start_manager!(name, root, max_open) do
    start_supervised!({Stores, name: name, root: root, max_open: max_open}, id: name)
  end

  defp entry(output) do
    %Evidence{session_id: "run", call_id: "call", tool: "read", output: output}
  end
end
