defmodule Arbor.RepoGuards.BoundaryCachedImplicitDependencyTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 180_000
  @root Path.expand("../../../../..", __DIR__)

  test "normal cached builds retain implicit local boundaries and still reject forbidden calls" do
    root =
      Path.join(System.tmp_dir!(), "arbor-boundary-cache-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    valid = Path.join(root, "valid")
    fixture!(valid)

    assert_mix!(valid, ["deps.get"], 0)
    assert_mix!(valid, ["compile", "--warnings-as-errors"], 0)
    # Each command is a fresh VM and uses an ordinary cached compile, not --force.
    assert_mix!(valid, ["compile", "--warnings-as-errors"], 0)
    assert_mix!(valid, ["compile", "--warnings-as-errors"], 0)

    consumer = Path.join(valid, "apps/boundary_consumer/lib/consumer.ex")
    File.write!(consumer, File.read!(consumer) <> "\n# incremental source edit\n")
    assert_mix!(valid, ["compile", "--warnings-as-errors"], 0)

    violate!(valid)
    assert_forbidden!(valid)
    # No source edit: the existing compiler-reference evidence must survive.
    assert_forbidden!(valid)

    cold_invalid = Path.join(root, "cold-invalid")
    fixture!(cold_invalid)
    violate!(cold_invalid)
    assert_mix!(cold_invalid, ["deps.get"], 0)
    assert_forbidden!(cold_invalid)
  end

  defp fixture!(root) do
    write!(root, "mix.exs", """
    defmodule CacheFixture.MixProject do
      use Mix.Project
      def project, do: [apps_path: "apps", version: "0.1.0", deps: []]
    end
    """)

    File.cp!(Path.join(@root, ".tool-versions"), Path.join(root, ".tool-versions"))
    File.mkdir_p!(Path.join(root, "bin"))
    File.cp!(Path.join(@root, "bin/mix"), Path.join(root, "bin/mix"))
    File.chmod!(Path.join(root, "bin/mix"), 0o755)

    write!(root, "apps/plain_provider/mix.exs", """
    defmodule PlainProvider.MixProject do
      use Mix.Project
      def project do
        [app: :plain_provider, version: "0.1.0", build_path: "../../_build",
         deps_path: "../../deps", lockfile: "../../mix.lock", deps: []]
      end
      def application, do: [extra_applications: [:logger]]
    end
    """)

    # The provider deliberately has no Boundary declarations or compiler.
    write!(root, "apps/plain_provider/lib/provider.ex", """
    defmodule Fixture.Contracts.Provider do
      @callback read() :: term()
    end
    """)

    write!(root, "apps/boundary_consumer/mix.exs", """
    defmodule BoundaryConsumer.MixProject do
      use Mix.Project
      def project do
        [app: :boundary_consumer, version: "0.1.0", build_path: "../../_build",
         deps_path: "../../deps", lockfile: "../../mix.lock",
         compilers: [:boundary] ++ Mix.compilers(),
         boundary: [default: [type: :strict, check: [aliases: true]]],
         deps: [{:boundary, path: #{inspect(Path.join(@root, "vendor/boundary"))}, runtime: false},
                {:plain_provider, in_umbrella: true}]]
      end
      def application, do: [extra_applications: [:logger]]
    end
    """)

    write!(root, "apps/boundary_consumer/lib/consumer.ex", """
    defmodule Fixture.Consumer do
      use Boundary, top_level?: true, deps: [Fixture.Contracts.Provider], exports: []
      @behaviour Fixture.Contracts.Provider
      @impl true
      def read, do: :ok
    end
    """)

    write!(root, "apps/boundary_consumer/lib/restricted.ex", """
    defmodule Fixture.Restricted do
      use Boundary, top_level?: true, deps: [], exports: []
      def value, do: :hidden
    end
    """)
  end

  defp violate!(root) do
    consumer = Path.join(root, "apps/boundary_consumer/lib/consumer.ex")

    source =
      String.replace(
        File.read!(consumer),
        "def read, do: :ok",
        "def read, do: Fixture.Restricted.value()"
      )

    File.write!(consumer, source)
  end

  defp assert_forbidden!(root) do
    output = assert_mix!(root, ["compile", "--warnings-as-errors"], 1)
    assert output =~ "forbidden reference to Fixture.Restricted"
  end

  defp assert_mix!(root, args, expected) do
    # Child projects have private build/deps paths and receive no Arbor settings
    # or provider credentials from the invoking test process.
    allowed = ~w(PATH HOME USER LOGNAME LANG LC_ALL TZ)
    removed = for {key, _} <- System.get_env(), key not in allowed, do: {key, nil}

    # A literal shell executes this fixed script file, with no -c string.
    # It resolves the script after cd, including when Mix runs from an app.
    {output, status} =
      System.cmd("/bin/sh", ["bin/mix" | args],
        cd: root,
        env:
          removed ++
            [
              {"PATH", "/usr/bin:/bin"},
              {"MIX_ENV", "dev"},
              {"ERL_FLAGS", "+S 2:2"},
              {"ARBOR_MIX_CONTAINED", "1"},
              {"ARBOR_ERLANG_ROOT", List.to_string(:code.root_dir())},
              {"ARBOR_ELIXIR_ROOT", Path.expand("../..", List.to_string(:code.lib_dir(:elixir)))},
              {"MIX_BUILD_PATH", Path.join(root, "_build")},
              {"MIX_DEPS_PATH", Path.join(root, "deps")}
            ],
        stderr_to_stdout: true
      )

    assert status == expected, "mix #{Enum.join(args, " ")} returned #{status}:\n#{output}"
    output
  end

  defp write!(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end
end
