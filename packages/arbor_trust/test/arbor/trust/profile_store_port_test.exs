defmodule Arbor.Trust.ProfileStorePortTest do
  use ExUnit.Case, async: false

  alias Arbor.Trust.{ProfileStore, Store}

  import Arbor.Trust.TestHelpers, only: [stop_trust_application: 0]

  @moduletag :fast
  @base [
    mode: :durable,
    backend: __MODULE__.Backend,
    backend_opts: [repo: __MODULE__.Repo],
    collection: "trust_profiles"
  ]

  defmodule Backend do
    @records {__MODULE__, :records}

    def reset, do: :persistent_term.put(@records, %{})
    def clear, do: :persistent_term.erase(@records)

    def get(key, _opts) do
      case Map.fetch(records(), key) do
        {:ok, value} -> {:ok, value}
        :error -> {:error, :not_found}
      end
    end

    def put(key, value, _opts) do
      :persistent_term.put(@records, Map.put(records(), key, value))
      :ok
    end

    def delete(key, _opts) do
      :persistent_term.put(@records, Map.delete(records(), key))
      :ok
    end

    def list(_opts), do: {:ok, Map.keys(records())}

    defp records, do: :persistent_term.get(@records, %{})
  end

  defmodule BufferProvider do
    @behaviour Arbor.Trust.Contracts.ProfileBuffer

    def child_spec(opts) do
      :persistent_term.put({__MODULE__, :options}, opts)

      %{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> :ok end, [name: Keyword.fetch!(opts, :name)]]}
      }
    end
  end

  defmodule MalformedBufferProvider do
    def child_spec(_opts), do: :not_a_child_spec
  end

  setup do
    original = Application.fetch_env(:arbor_trust, :profile_store)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:arbor_trust, :profile_store, value)
        :error -> Application.delete_env(:arbor_trust, :profile_store)
      end

      :persistent_term.erase({BufferProvider, :options})
      Backend.clear()
    end)

    :ok
  end

  test "standalone durable backend needs no Persistence buffer child" do
    Application.put_env(:arbor_trust, :profile_store, @base)

    assert {:ok, [{Store, store_opts}]} = ProfileStore.child_specs()

    assert store_opts == [
             persistence: :durable,
             durable_backend: Backend,
             durable_backend_opts: [repo: __MODULE__.Repo],
             durable_collection: "trust_profiles"
           ]
  end

  test "standalone full startup persists and reloads without a buffer child" do
    original_children = Application.fetch_env(:arbor_trust, :start_children)
    original_store = Application.fetch_env(:arbor_trust, :profile_store)
    _ = stop_trust_application()
    Arbor.Trust.PolicyHost.release_claim()
    Backend.reset()
    Application.put_env(:arbor_trust, :start_children, true)
    Application.put_env(:arbor_trust, :profile_store, @base)

    try do
      assert {:ok, _} = Application.ensure_all_started(:arbor_trust)
      assert is_pid(Process.whereis(Store))
      refute Process.whereis(:arbor_trust_profiles)

      agent_id = "agent_bufferless_#{System.unique_integer([:positive])}"
      assert {:ok, profile} = Arbor.Contracts.Trust.Profile.new(agent_id)
      assert :ok = Store.store_profile(profile)
      assert {:ok, ^profile} = Store.get_profile(agent_id)

      assert :ok = stop_trust_application()
      Arbor.Trust.PolicyHost.release_claim()
      assert {:ok, _} = Application.ensure_all_started(:arbor_trust)
      assert {:ok, ^profile} = Store.get_profile(agent_id)
      refute Process.whereis(:arbor_trust_profiles)
    after
      _ = stop_trust_application()
      Arbor.Trust.PolicyHost.release_claim()
      restore_env(:start_children, original_children)
      restore_env(:profile_store, original_store)
      {:ok, _} = Application.ensure_all_started(:arbor_trust)
    end
  end

  @tag :integration
  test "cold standalone peer persists without Persistence or optional PubSub BEAM paths" do
    # A different standard-layout build must not enter this peer's code path.
    # Compile a marker without loading it into the parent test VM.
    foreign_root =
      Path.join(
        System.tmp_dir!(),
        "arbor-trust-foreign-build-#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}"
      )

    foreign_ebin = Path.join(foreign_root, "_build/test/lib/foreign_build/ebin")

    on_exit(fn ->
      :code.del_path(String.to_charlist(foreign_ebin))
      File.rm_rf!(foreign_root)
    end)

    marker = Arbor.Trust.TestSupport.ForeignBuildMarker

    {:ok, ^marker, beam} =
      :compile.forms(
        [
          {:attribute, 1, :module, marker},
          {:attribute, 1, :export, [marker: 0]},
          {:function, 1, :marker, 0, [{:clause, 1, [], [], [{:atom, 1, :foreign_build}]}]}
        ],
        [:binary]
      )

    File.mkdir_p!(foreign_ebin)
    File.write!(Path.join(foreign_ebin, Atom.to_string(marker) <> ".beam"), beam)
    assert :code.add_patha(String.to_charlist(foreign_ebin))
    assert :code.is_loaded(marker) == false

    trust_ebin = :arbor_trust |> Application.app_dir("ebin") |> Path.expand()
    build_lib = trust_ebin |> Path.dirname() |> Path.dirname()

    ebins =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.map(&Path.expand/1)
      |> Enum.filter(fn path ->
        Path.basename(path) == "ebin" and Path.dirname(Path.dirname(path)) == build_lib
      end)
      |> Enum.reject(fn path ->
        app = path |> Path.dirname() |> Path.basename()
        String.starts_with?(app, "arbor_persistence") or app == "phoenix_pubsub"
      end)

    assert trust_ebin in ebins
    assert Enum.any?(ebins, &String.ends_with?(&1, "/arbor_trust/ebin"))
    elixir = System.find_executable("elixir") || flunk("pinned Elixir executable unavailable")
    probe = Path.expand("../../support/profile_store_without_persistence_probe.exs", __DIR__)
    args = Enum.flat_map(ebins, &["-pa", &1]) ++ [probe]

    {output, status} =
      System.cmd(elixir, args,
        stderr_to_stdout: true,
        env: [{"ERL_LIBS", ""}, {"ERL_AFLAGS", ""}, {"ERL_ZFLAGS", ""}]
      )

    assert status == 0, output
    assert output =~ "PERSISTENCE_BEAM_ABSENT_AND_DURABLE_RELOAD_OK"
    assert output =~ "OPTIONAL_PUBSUB_ABSENT_IN_FULL_AND_ACTIVATION_OK"
  end

  test "an explicit buffer provider receives the historical synchronous options before Store" do
    config = @base ++ [buffer_provider: BufferProvider, buffered_name: :trust_buffer_probe]
    Application.put_env(:arbor_trust, :profile_store, config)

    assert {:ok, [%{id: :trust_buffer_probe}, {Store, _store_opts}]} =
             ProfileStore.child_specs()

    assert :persistent_term.get({BufferProvider, :options}) == [
             name: :trust_buffer_probe,
             backend: Backend,
             backend_opts: [repo: __MODULE__.Repo],
             write_mode: :sync,
             collection: "trust_profiles"
           ]
  end

  test "old and half-configured buffer shapes fail instead of silently dropping the buffer" do
    for config <- [
          @base ++ [buffered_name: :trust_buffer_probe],
          @base ++ [buffer_provider: BufferProvider]
        ] do
      Application.put_env(:arbor_trust, :profile_store, config)
      assert {:error, :invalid_trust_profile_store} = ProfileStore.child_specs()
    end
  end

  test "an unavailable or malformed explicit provider fails closed" do
    for provider <- [__MODULE__.MissingBufferProvider, MalformedBufferProvider] do
      Application.put_env(
        :arbor_trust,
        :profile_store,
        @base ++ [buffer_provider: provider, buffered_name: :trust_buffer_probe]
      )

      assert {:error, :trust_profile_store_unavailable} = ProfileStore.child_specs()
    end
  end

  test "ProfileStore never hardcodes a Persistence buffer implementation" do
    path = Path.expand("../../../lib/arbor/trust/profile_store.ex", __DIR__)
    quoted = path |> File.read!() |> Code.string_to_quoted!()

    {_quoted, matches} =
      Macro.prewalk(quoted, [], fn
        {:__aliases__, _, [:Arbor, :Persistence, :BufferedStore]} = node, found ->
          {node, [node | found]}

        node, found ->
          {node, found}
      end)

    assert matches == []
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:arbor_trust, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:arbor_trust, key)
end
