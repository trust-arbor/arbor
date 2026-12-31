defmodule Arbor.Common.SafePathNativeReaderReproducibilityTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @package_root Path.expand("../../..", __DIR__)

  test "native compiler source keys match Mix in internal and external build directories" do
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    build_paths = [
      Path.join(System.tmp_dir!(), "support-source-key-#{token}"),
      Path.join([@package_root, "_build", "source-key-#{token}"])
    ]

    code = ~S"""
    Mix.start()

    Mix.Project.in_project(:arbor_support, File.cwd!(), fn _ ->
      compiler = Mix.Tasks.Compile.ArborSafePathReader
      {:ok, []} = compiler.run([])
      files = Mix.Utils.extract_files(Mix.Project.config()[:elixirc_paths], [:ex])
      callback_key = Path.relative_to(compiler.generated_source(), File.cwd!())
      IO.puts("source_key_matches=#{callback_key in files}")
      IO.puts("generated_source_exists=#{File.regular?(compiler.generated_source())}")
    end)
    """

    elixir = System.find_executable("elixir") || flunk("Elixir executable not found")

    for build_path <- build_paths do
      on_exit(fn -> File.rm_rf!(build_path) end)

      {output, status} =
        System.cmd(elixir, ["-e", code],
          cd: @package_root,
          env: [{"MIX_BUILD_PATH", build_path}, {"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      assert status == 0, output
      assert output =~ "generated_source_exists=true", output
      assert output =~ "source_key_matches=true", output
    end
  end

  if :os.type() == {:unix, :darwin} do
    test "native reader compiler embeds identical bytes across fresh compiles" do
      token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      build_path = Path.join(System.tmp_dir!(), "arbor-support-native-repro-" <> token)
      on_exit(fn -> File.rm_rf!(build_path) end)

      code = """
      Mix.start()

      Mix.Project.in_project(:arbor_support, File.cwd!(), fn _ ->
        compiler = Mix.Tasks.Compile.ArborSafePathReader
        {:ok, []} = compiler.run([])
        first_native = File.read!(compiler.native_target())
        first_source = File.read!(compiler.generated_source())
        File.rm!(compiler.native_target())
        File.rm!(compiler.generated_source())
        {:ok, []} = compiler.run([])
        IO.puts("native_equal=\#{first_native == File.read!(compiler.native_target())}")
        IO.puts("source_equal=\#{first_source == File.read!(compiler.generated_source())}")
      end)
      """

      elixir = System.find_executable("elixir") || flunk("Elixir executable not found")

      {output, status} =
        System.cmd(elixir, ["-e", code],
          cd: @package_root,
          env: [{"MIX_BUILD_PATH", build_path}, {"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      assert status == 0, output
      assert output =~ "native_equal=true", output
      assert output =~ "source_equal=true", output
    end
  end
end
