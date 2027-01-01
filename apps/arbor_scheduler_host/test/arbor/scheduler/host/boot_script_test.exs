defmodule Arbor.Scheduler.Host.BootScriptTest do
  @moduledoc """
  Actual Core/Host boot instructions in owned, nondistributed Erlang VMs.

  The real application specifications and normal dependencies are retained.
  Explicit passive standalone Capabilities/Trust peers are the existing test
  fixture; these cases do not qualify a full product profile or Root M2 recipe.
  ApplicationLifecycleTest separately covers abnormal permanent-Core exit.
  """

  use ExUnit.Case, async: false

  use Boundary, top_level?: true, check: [in: false, out: false], exports: []

  alias Arbor.Scheduler.Host.Test.{BootObserver, LifecyclePeer}

  @moduletag :integration
  @moduletag timeout: 60_000
  @repo_root Path.expand("../../../../../..", __DIR__)
  @external_deadline_ms 45_000
  @max_output_bytes 1024 * 1024

  for restart_type <- [:permanent, :temporary] do
    test "actual boot loads Core then Host starts and reuses it as #{restart_type}" do
      run_boot!(unquote(restart_type))
    end
  end

  defp run_boot!(restart_type) do
    root = private_fixture!()
    config = fixture_config(root, restart_type)
    config_root = Path.join(root, "fixture")
    write_term!(config_root <> ".config", config)

    release_config =
      Mix.Project.config()
      |> Keyword.put(:app, nil)
      |> Keyword.put(:releases,
        scheduler_boot_fixture: [
          version: "0.1.0-fixture",
          include_erts: false,
          applications: [arbor_scheduler: :load, arbor_scheduler_host: :permanent],
          config_providers: []
        ]
      )

    release = Mix.Release.from_config!(:scheduler_boot_fixture, release_config, [])
    modes = Map.fetch!(release.boot_scripts, :start)
    assert Keyword.fetch!(modes, :arbor_scheduler) == :load
    assert Keyword.fetch!(modes, :arbor_scheduler_host) == :permanent
    assert Keyword.fetch!(modes, :arbor_signals) == :load

    assert :arbor_signals in Keyword.fetch!(
             release.applications[:arbor_kernel_runtime],
             :included_applications
           )

    assert BootObserver in Keyword.fetch!(release.applications[:arbor_scheduler_host], :modules)

    refute :arbor_scheduler in Keyword.fetch!(
             release.applications[:arbor_scheduler_host],
             :applications
           )

    app_files = application_files(release)
    original_app_bytes = Map.new(app_files, &{&1, File.read!(&1)})
    validated = Path.join(root, "validated")
    assert :ok = Mix.Release.make_boot_script(release, validated, modes)
    release_term = read_term!(validated <> ".rel")
    assert_release_modes(release_term)

    local = Path.join(root, "local")
    File.cp!(validated <> ".rel", local <> ".rel")

    ebins =
      release.applications
      |> Enum.map(fn {_, properties} ->
        properties |> Keyword.fetch!(:path) |> Path.join("ebin") |> String.to_charlist()
      end)
      |> Enum.uniq()

    result =
      :systools.make_script(
        String.to_charlist(local),
        [:local, :silent, :no_dot_erlang, {:path, ebins}]
      )

    write_term!(Path.join(root, "systools-result.term"), result)
    assert {:ok, _module, []} = result
    assert File.read!(local <> ".rel") == File.read!(validated <> ".rel")
    assert read_term!(local <> ".rel") == release_term

    {:script, identity, instructions} = read_term!(local <> ".script")
    assert_boot_instructions(instructions, release)
    instrumented = Path.join(root, "instrumented")
    File.cp!(local <> ".rel", instrumented <> ".rel")

    host_start = {:apply, {:application, :start_boot, [:arbor_scheduler_host, :permanent]}}

    observed =
      Enum.flat_map(instructions, fn
        ^host_start = instruction ->
          [
            {:apply, {BootObserver, :before_host, [root, restart_type]}},
            instruction,
            {:apply, {BootObserver, :after_host, [root, restart_type]}}
          ]

        instruction ->
          [instruction]
      end)

    assert Enum.reject(observed, &observer_instruction?/1) == instructions
    write_term!(instrumented <> ".script", {:script, identity, observed})
    assert :ok = :systools.script2boot(String.to_charlist(instrumented))
    assert read_term!(instrumented <> ".rel") == release_term
    assert Map.new(app_files, &{&1, File.read!(&1)}) == original_app_bytes

    {output, status} = run_erl(root, instrumented, config_root)
    assert status == 0, output
    assert output =~ "SCHEDULER_HOST_BOOT_BEFORE=#{restart_type}"
    assert output =~ "SCHEDULER_HOST_BOOT_SCRIPT_OK=#{restart_type}"
    before_host = read_json!(Path.join(root, "before-host.json"))
    after_host = read_json!(Path.join(root, "after-host.json"))
    assert before_host["core_loaded"] and not before_host["core_started"]
    assert before_host["own_named_resources_absent"]
    assert after_host["restart_type"] == Atom.to_string(restart_type)
    assert after_host["core_reused"] and after_host["host_restarted"]
    assert after_host["host_restart_type"] == "permanent"
    assert after_host["scope"] == "passive_standalone_peers_actual_apps"
    assert after_host["app_specifications_unchanged"] and not after_host["distribution"]
    assert Map.new(app_files, &{&1, File.read!(&1)}) == original_app_bytes
  end

  defp assert_release_modes({:release, _, _, apps}) do
    assert Enum.any?(apps, &(elem(&1, 0) == :arbor_scheduler and elem(&1, 2) == :load))

    assert Enum.any?(apps, &(elem(&1, 0) == :arbor_scheduler_host and elem(&1, 2) == :permanent))
  end

  defp assert_boot_instructions(instructions, release) do
    assert Enum.any?(instructions, fn
             {:apply, {:application, :load, [{:application, :arbor_scheduler, _}]}} -> true
             _ -> false
           end)

    starts =
      for {:apply, {:application, :start_boot, [app, type]}} <- instructions,
          do: {app, type}

    refute List.keymember?(starts, :arbor_scheduler, 0)
    assert Enum.count(starts, &(&1 == {:arbor_scheduler_host, :permanent})) == 1
    host_index = Enum.find_index(starts, &(elem(&1, 0) == :arbor_scheduler_host))

    for app <- Keyword.fetch!(release.applications[:arbor_scheduler_host], :applications) do
      assert index = Enum.find_index(starts, &(elem(&1, 0) == app))
      assert index < host_index
    end
  end

  defp observer_instruction?({:apply, {BootObserver, name, _}}),
    do: name in [:before_host, :after_host]

  defp observer_instruction?(_), do: false

  defp application_files(release) do
    Enum.map(release.applications, fn {app, properties} ->
      Path.join([Keyword.fetch!(properties, :path), "ebin", "#{app}.app"])
    end)
  end

  defp fixture_config(root, restart_type) do
    LifecyclePeer.boot_fixture_config(root)
    |> Keyword.update!(:arbor_scheduler_host, &Keyword.put(&1, :core_restart_type, restart_type))
    |> Keyword.update!(:arbor_capabilities, fn entries ->
      Keyword.put(entries, :master_key_path, Path.join(root, "data/master.key"))
    end)
  end

  defp private_fixture! do
    root =
      Path.join(
        System.tmp_dir!(),
        "scheduler-host-boot-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    for directory <- ["home", "tmp", "data"], do: File.mkdir!(Path.join(root, directory))
    File.write!(Path.join(root, "empty.env"), "", [:exclusive])
    File.write!(Path.join(root, "inetrc"), "{lookup, [file]}.\n", [:exclusive])

    File.cp!(
      Path.join(@repo_root, "packages/arbor_scheduler/config/test.exs"),
      Path.join(root, "core-test-config.exs")
    )

    for name <- ["boot_profile_manifest.json", "boot_profile_signature.json"] do
      File.cp!(
        Path.join(
          @repo_root,
          "packages/arbor_kernel/test/fixtures/extension_envelopes/v1/" <> name
        ),
        Path.join(root, name)
      )
    end

    root
  end

  defp run_erl(root, boot, config) do
    erlang_bin = :code.root_dir() |> List.to_string() |> Path.join("bin")
    erl = Path.join(erlang_bin, "erl")
    assert File.regular?(erl)

    args = [
      "+S",
      "2:2",
      "+SDcpu",
      "1",
      "+SDio",
      "1",
      "-boot",
      boot,
      "-config",
      config,
      "-noshell",
      "-noinput",
      "-no_dot_erlang"
    ]

    port =
      Port.open({:spawn_executable, String.to_charlist(erl)}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        {:args, Enum.map(args, &String.to_charlist/1)},
        {:cd, String.to_charlist(root)},
        {:env, private_environment(root, erlang_bin)}
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    try do
      write_term!(Path.join(root, "owned-child.term"), %{os_pid: os_pid, executable: erl})
      collect(port, os_pid, System.monotonic_time(:millisecond) + @external_deadline_ms, [], 0)
    catch
      kind, reason ->
        stop_owned_child(port, os_pid)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp collect(port, os_pid, deadline, chunks, bytes) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        if bytes + byte_size(chunk) > @max_output_bytes do
          stop_owned_child(port, os_pid)
          flunk("actual boot child exceeded the bounded output capture")
        end

        collect(port, os_pid, deadline, [chunk | chunks], bytes + byte_size(chunk))

      {^port, {:exit_status, status}} ->
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
    after
      remaining ->
        stop_owned_child(port, os_pid)
        output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        flunk("actual boot child exceeded its external deadline\n" <> output)
    end
  end

  defp stop_owned_child(port, os_pid) do
    case Port.info(port, :os_pid) do
      {:os_pid, ^os_pid} ->
        # Only the PID supplied by this still-owned port is eligible for cleanup.
        System.cmd("/bin/kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
        Port.close(port)

      nil ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp private_environment(root, erlang_bin) do
    overrides = [
      {"PATH", erlang_bin <> ":" <> System.get_env("PATH", "")},
      {"HOME", Path.join(root, "home")},
      {"TMPDIR", Path.join(root, "tmp")},
      {"ARBOR_HOME", Path.join(root, "home")},
      {"ARBOR_DATA_DIR", Path.join(root, "data")},
      {"ARBOR_ENV_PATH", Path.join(root, "empty.env")},
      {"ERL_FLAGS", ""},
      {"ERL_AFLAGS", ""},
      {"ERL_ZFLAGS", ""},
      {"ELIXIR_ERL_OPTIONS", ""},
      {"ERL_LIBS", ""},
      {"ERL_INETRC", Path.join(root, "inetrc")},
      {"ERL_CRASH_DUMP", Path.join(root, "erl_crash.dump")},
      {"LANG", "C.UTF-8"},
      {"LC_ALL", "C.UTF-8"},
      {"TZ", "UTC"}
    ]

    replaced = MapSet.new(overrides, &elem(&1, 0))
    cleared = for {key, _} <- System.get_env(), not MapSet.member?(replaced, key), do: {key, nil}

    Enum.map(cleared ++ overrides, fn {key, value} ->
      {String.to_charlist(key), if(is_nil(value), do: false, else: String.to_charlist(value))}
    end)
  end

  defp write_term!(path, term),
    do: File.write!(path, :io_lib.format(~c"~tp.~n", [term]), [:exclusive])

  defp read_term!(path) do
    {:ok, [term]} = :file.consult(String.to_charlist(path))
    term
  end

  defp read_json!(path), do: path |> File.read!() |> Jason.decode!()
end
