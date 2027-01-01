defmodule Arbor.Scheduler.Host.ApplicationLifecycleTest do
  @moduledoc """
  Actual OTP Core/Host lifecycle in fresh VMs using explicit standalone peers.

  The real .app specifications and normal Host dependencies are retained. The
  cases include actual OTP permanent/temporary abnormal-Core-exit controls in a
  passive fixture and full Scheduler Core over explicit lower-package test peers.
  Production RuntimeHost/full-product profiles and release boot remain separate.

  Separate owned-release qualification plan (not executed by this suite):

  1. Assemble a dedicated production release with actual product Host/Core and
     normal dependencies, Core :load in its .rel, full Core startup, the exact
     reviewed product host_spec, private fixture storage/SQL and installer-owned
     boot inputs. Preserve the normal authority owners and distribution gate.
  2. Launch that release's foreground start command as an owned OS child with
     private HOME/data/config and an external deadline. Capture its OS PID,
     exit status and private logs; no daemon wrapper may replace the monitored VM.
  3. Through that owned release's authenticated control path, require exactly
     one {:arbor_scheduler, :permanent} controller record, successful public
     Arbor.Scheduler.validate_running/0, and separate actual Core/Host roots.
     Stop/start only Host and prove the same live Core owner is reused.
  4. From the same owned release control path, evaluate
     Process.exit(Process.whereis(Arbor.Scheduler.ApplicationSupervisor), :kill).
     Require the original VM to exit abnormally within the external deadline;
     retain the application-controller reason naming permanent Scheduler Core.
     A successful RPC return or a restarted Core process alone is insufficient.
  5. Repeat using a separately assembled temporary-mode control release: the VM
     must stay alive after that same abnormal Core exit. Do not retype a running
     Core or substitute/prune its application specification for this control.

  The owned release's installer/storage/control-path fixture and full-profile
  release runner are prerequisites not supplied by these standalone peer tests.
  No production permanence or release-boot credit is claimed here.
  """

  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 60_000
  @repo_root Path.expand("../../../../../..", __DIR__)

  for restart_type <- [:temporary, :transient] do
    test "Host starts real Core as #{restart_type}; Host stop and retry preserve its instance" do
      run_peer!("start_stop_retry_#{unquote(restart_type)}")
    end
  end

  test "preexisting Core survives incompatible restart type and profile admission" do
    run_peer!("preexisting_mismatch")
  end

  test "failed Host startup rolls back new Core applications and preserves existing peers" do
    run_peer!("rollback_new_core")
  end

  test "failed Host startup preserves preexisting Core and retry reuses it" do
    run_peer!("preserve_preexisting_core")
  end

  test "missing or invalid explicit restart type refuses Host without starting Core" do
    run_peer!("invalid_restart_type")
  end

  test "permanent Core abnormal exit terminates its owned VM through application_controller" do
    run_peer!("permanent_core_abnormal_exit", :permanent_core_shutdown)
  end

  test "temporary Core abnormal exit leaves its VM and Host alive with Core unavailable" do
    run_peer!("temporary_core_abnormal_exit")
  end

  test "full Scheduler Core keeps its real topology dormant over explicit standalone lower peers" do
    run_peer!("full_core_topology")
  end

  defp run_peer!(scenario, expected_outcome \\ :success) do
    root =
      Path.join(
        System.tmp_dir!(),
        "scheduler-host-lifecycle-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    for directory <- ["home", "tmp", "data"] do
      File.mkdir!(Path.join(root, directory))
    end

    File.write!(Path.join(root, "empty.env"), "", [:exclusive])
    File.write!(Path.join(root, "inetrc"), "{lookup, [file]}.\n", [:exclusive])

    # Copy the explicit own-test data, never the umbrella or operator config.
    # The loaded Core BEAM retains its original compiled host_spec binding.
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

    host_ebin = :arbor_scheduler_host |> Application.app_dir("ebin") |> Path.expand()
    build_lib = host_ebin |> Path.dirname() |> Path.dirname()

    ebins =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.map(&Path.expand/1)
      |> Enum.filter(fn path ->
        Path.basename(path) == "ebin" and Path.dirname(Path.dirname(path)) == build_lib
      end)
      |> Enum.uniq()

    assert host_ebin in ebins

    elixir =
      :elixir
      |> :code.lib_dir()
      |> List.to_string()
      |> Path.join("../../bin/elixir")
      |> Path.expand()

    assert File.regular?(elixir), "loaded Elixir installation has no executable launcher"

    expression =
      "Arbor.Scheduler.Host.Test.LifecyclePeer.run(hd(System.argv()), Enum.at(System.argv(), 1))"

    args =
      ["--erl", "+S 2:2 +SDcpu 1 +SDio 1 -no_dot_erlang"] ++
        Enum.flat_map(ebins, &["-pa", &1]) ++ ["-e", expression, "--", scenario, root]

    {output, exit_status} =
      System.cmd(elixir, args,
        cd: root,
        env: private_environment(root, Path.dirname(elixir)),
        stderr_to_stdout: true
      )

    case expected_outcome do
      :success ->
        assert exit_status == 0, output
        assert output =~ "SCHEDULER_HOST_LIFECYCLE_OK=#{scenario}"

      :permanent_core_shutdown ->
        assert exit_status != 0 and exit_status != 124, output
        assert output =~ "SCHEDULER_HOST_LIFECYCLE_BEFORE_KILL=#{scenario}"

        assert output =~
                 ~r/Kernel pid terminated\s+\(application_controller\).*?\{application_terminated,\s*arbor_scheduler,\s*killed\}/s,
               output

        refute output =~ "SCHEDULER_HOST_LIFECYCLE_OK=#{scenario}"
    end
  end

  defp private_environment(root, elixir_bin) do
    # Remove inherited credentials, deployment flags, distribution/code-path
    # arguments and loader settings. Only the executable PATH is inherited.
    erlang_bin = :code.root_dir() |> List.to_string() |> Path.join("bin")

    overrides = [
      {"PATH", Enum.join([erlang_bin, elixir_bin, System.get_env("PATH", "")], ":")},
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
      {"LANG", "C.UTF-8"},
      {"LC_ALL", "C.UTF-8"},
      {"TZ", "UTC"}
    ]

    replaced = MapSet.new(overrides, &elem(&1, 0))

    cleared =
      for {key, _value} <- System.get_env(),
          not MapSet.member?(replaced, key),
          do: {key, nil}

    cleared ++ overrides
  end
end
