defmodule Arbor.Security.ProductCompositionSecurityRegressionTest do
  @moduledoc """
  Pins the Security modules that the product's configuration selects.

  Capabilities also runs without them, and says nothing. Without
  `signal_transport`, revocations made on another node never arrive. Without
  `runtime_host`, Security starts with no check of the boot profile. Without
  `skill_import_security_module`, no imported skill is screened by the host.
  """
  use ExUnit.Case, async: true

  @moduletag :fast
  @config Path.expand("../../../../../config", __DIR__)

  setup do
    tmp =
      Path.join(System.tmp_dir!(), "product_composition_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  for env <- [:dev, :prod] do
    test "security regression: #{env} selects the product's Security modules", %{tmp: tmp} do
      assert selected(unquote(env), tmp) == %{
               runtime_host: Arbor.Security.Host.Runtime,
               signal_transport: Arbor.Security.Adapters.SignalsTransport,
               skill_import_security_module: Arbor.Security.Host.SkillSecurity
             }
    end
  end

  # Evaluates the whole configuration in a fresh BEAM, away from this machine's
  # own settings. runtime.exs configures a library only if its code is there,
  # so the code path comes along.
  defp selected(env, tmp) do
    result = Path.join(tmp, "result.etf")

    expression = """
    base = Config.Reader.read!(#{inspect(Path.join(@config, "config.exs"))}, env: #{inspect(env)}, target: :host)
    runtime = Config.Reader.read!(#{inspect(Path.join(@config, "runtime.exs"))}, env: #{inspect(env)})
    config = Config.Reader.merge(base, runtime)

    selected =
      config[:arbor_capabilities]
      |> Keyword.take([:runtime_host, :signal_transport])
      |> Map.new()
      |> Map.put(
        :skill_import_security_module,
        config[:arbor_kernel][:common][:skill_import_security_module]
      )

    File.write!(#{inspect(result)}, :erlang.term_to_binary(selected))
    """

    environment =
      System.get_env()
      |> Map.new(fn {name, value} -> {name, if(name in ["PATH", "HOME"], do: value)} end)
      |> Map.merge(%{
        "ARBOR_HOME" => tmp,
        "ARBOR_ENV_PATH" => Path.join(tmp, "absent.env"),
        "ARBOR_DATA_DIR" => Path.join(tmp, "data"),
        "SECRET_KEY_BASE" => String.duplicate("configuration-test-only-", 4)
      })

    code = Path.dirname(:code.which(Arbor.Security))

    {output, status} =
      System.cmd("elixir", ["-pa", code, "-e", expression],
        cd: tmp,
        env: environment,
        stderr_to_stdout: true
      )

    assert status == 0, output
    result |> File.read!() |> :erlang.binary_to_term()
  end
end
