defmodule Arbor.Scheduler.HostSpecTest do
  use ExUnit.Case, async: true

  alias Arbor.Scheduler.HostSpec

  @moduletag :fast
  @day ~D[2027-01-01]
  @routine [:routines, "morning_digest"]
  @args @routine ++ [:initial_args]
  @directories @routine ++ [:resource_directories]
  @effects @routine ++ [:effect_paths]

  # Explicit immutable fixture copied from the frozen proposal. No application
  # configuration or runtime provider is consulted or changed by these tests.
  @host_spec %{
    identity: %{
      name: "scheduler",
      legacy_signing_locator: "system_scheduler",
      authority_purpose: :scheduler,
      required_capabilities: [
        "arbor://orchestrator/execute/**",
        "arbor://security/identity/register",
        "arbor://security/grant/**",
        "arbor://security/revoke/**",
        "arbor://security/identity/deregister/**"
      ],
      trust_rule_prefix: "arbor://orchestrator/execute"
    },
    resources: %{
      scheme: "arbor",
      invocation: "arbor://orchestrator/execute",
      file_operations: %{read: "arbor://fs/read", write: "arbor://fs/write"}
    },
    run_identity: %{name_prefix: "scheduler-run", runtime_id_default: "ephemeral"},
    owned_run_id_prefix: "scheduler-owned",
    routines: %{
      "morning_digest" => %{
        graph_hash: "f4f85d816d26befcd5ab2140ed6bfcf443e19cb650d0fa91c9075918c8b6b605",
        action_resource: "arbor://action/reports/build_morning_digest",
        initial_args: %{
          "reports_directory" => "reports",
          "topics" => ["upstream-deps", "upstream-deps-summary"]
        },
        resource_directories: [
          {:read, ["reports", "upstream-deps"]},
          {:read, ["reports", "upstream-deps-summary"]},
          {:write, ["reports", "morning-digest"]}
        ],
        effect_paths: [
          {:read, ["reports", "upstream-deps"], {:utc_date, ".md"}},
          {:read, ["reports", "upstream-deps-summary"], {:utc_date, ".md"}},
          {:write, ["reports", "morning-digest"], {:utc_date, ".md"}},
          {:write, ["reports", "morning-digest"], {:hex_token, ".arbor-digest-", 32, ".tmp"}}
        ]
      }
    }
  }

  @schema_maps [
    {[], [:identity, :resources, :run_identity, :owned_run_id_prefix, :routines]},
    {[:identity],
     [
       :name,
       :legacy_signing_locator,
       :authority_purpose,
       :required_capabilities,
       :trust_rule_prefix
     ]},
    {[:resources], [:scheme, :invocation, :file_operations]},
    {[:resources, :file_operations], [:read, :write]},
    {[:run_identity], [:name_prefix, :runtime_id_default]},
    {@routine,
     [:graph_hash, :action_resource, :initial_args, :resource_directories, :effect_paths]}
  ]

  describe "validate/1 closed schema" do
    test "readiness requires the exact configured invocation capability" do
      required = @host_spec.resources.invocation <> "/**"
      capabilities = Enum.reject(@host_spec.identity.required_capabilities, &(&1 == required))
      spec = put_at(@host_spec, [:identity, :required_capabilities], capabilities)

      assert_invalid(spec, [:identity, :required_capabilities], :missing_invocation_capability)

      assert_invalid(
        put_at(@host_spec, [:identity, :required_capabilities], ["arbor://**"]),
        [:identity, :required_capabilities],
        :missing_invocation_capability
      )
    end

    test "returns the exact frozen data and preserves all ordered lists" do
      assert {:ok, accepted} = HostSpec.validate(@host_spec)
      assert accepted === @host_spec

      assert accepted.identity.required_capabilities == [
               "arbor://orchestrator/execute/**",
               "arbor://security/identity/register",
               "arbor://security/grant/**",
               "arbor://security/revoke/**",
               "arbor://security/identity/deregister/**"
             ]

      assert Map.keys(accepted.routines) == ["morning_digest"]

      assert accepted.routines["morning_digest"].resource_directories ==
               value_at(@host_spec, @directories)
    end

    test "identifies every missing key at its exact nested path" do
      for {container, keys} <- @schema_maps, key <- keys do
        spec = update_at(@host_spec, container, &Map.delete(&1, key))
        assert_invalid(spec, container ++ [key], :missing_key)
      end
    end

    test "rejects extra keys at every closed schema level" do
      for {container, _keys} <- @schema_maps do
        spec = update_at(@host_spec, container, &Map.put(&1, :unexpected, true))
        assert_invalid(spec, container ++ [:unexpected], :unexpected_key)
      end

      assert_invalid(Map.put(@host_spec, "identity", %{}), ["identity"], :unexpected_key)
    end

    test "rejects a wrong literal type for every required field" do
      fields = [
        [:identity],
        [:resources],
        [:run_identity],
        [:owned_run_id_prefix],
        [:routines],
        [:identity, :name],
        [:identity, :legacy_signing_locator],
        [:identity, :required_capabilities],
        [:identity, :trust_rule_prefix],
        [:resources, :scheme],
        [:resources, :invocation],
        [:resources, :file_operations],
        [:resources, :file_operations, :read],
        [:resources, :file_operations, :write],
        [:run_identity, :name_prefix],
        [:run_identity, :runtime_id_default],
        @routine ++ [:graph_hash],
        @routine ++ [:action_resource],
        @args,
        @directories,
        @effects
      ]

      for path <- fields do
        assert_invalid(put_at(@host_spec, path, 123), path, :invalid_type)
      end

      path = [:identity, :authority_purpose]
      assert_invalid(put_at(@host_spec, path, "scheduler"), path, :invalid_type)

      for value <- [nil, [], "host", %URI{}] do
        assert_invalid(value, [], :invalid_type)
      end
    end

    test "does not select or silently allowlist kernel authority purposes" do
      for purpose <- [:scheduler, :independent_fixture, :scheduler_owner, nil, true, false] do
        spec = put_at(@host_spec, [:identity, :authority_purpose], purpose)
        assert {:ok, ^spec} = HostSpec.validate(spec)
      end
    end

    test "rejects empty, malformed UTF-8, NUL and overlong structural strings" do
      for path <- [
            [:identity, :name],
            [:identity, :legacy_signing_locator],
            [:run_identity, :name_prefix],
            [:run_identity, :runtime_id_default],
            [:owned_run_id_prefix]
          ] do
        assert_invalid(put_at(@host_spec, path, ""), path, :empty)
        assert_invalid(put_at(@host_spec, path, <<0xFF>>), path, :invalid_utf8)
        assert_invalid(put_at(@host_spec, path, "a\0b"), path, :nul_byte)
        assert_invalid(put_at(@host_spec, path, String.duplicate("a", 257)), path, :too_long)
        spec = put_at(@host_spec, path, String.duplicate("a", 256))
        assert {:ok, ^spec} = HostSpec.validate(spec)
      end

      assert_invalid(
        put_at(@host_spec, [:resources, :scheme], String.duplicate("a", 33)),
        [:resources, :scheme],
        :too_long
      )
    end

    test "bounds routine IDs and count without a hidden product catalogue" do
      definition = value_at(@host_spec, @routine)
      routines = Map.new(1..32, &{"fixture_#{&1}", definition})
      spec = put_at(@host_spec, [:routines], routines)
      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert_invalid(
        put_at(spec, [:routines], Map.put(routines, "extra", definition)),
        [:routines],
        :too_many_items
      )

      assert_invalid(put_at(@host_spec, [:routines], %{}), [:routines], :empty)

      for {id, reason} <- [
            {"", :empty},
            {String.duplicate("a", 129), :too_long},
            {:id, :invalid_type}
          ] do
        assert_invalid(
          put_at(@host_spec, [:routines], %{id => definition}),
          [:routines, :key],
          reason
        )
      end

      path = @routine ++ [:graph_hash]

      for hash <- [
            "",
            String.duplicate("0", 63),
            String.duplicate("0", 65),
            String.duplicate("g", 64),
            String.duplicate("A", 64)
          ] do
        assert_invalid(put_at(@host_spec, path, hash), path, :invalid_hash)
      end
    end
  end

  describe "URI consistency" do
    test "validates every URI using the shared parser" do
      paths = [
        [:identity, :trust_rule_prefix],
        [:resources, :invocation],
        [:resources, :file_operations, :read],
        [:resources, :file_operations, :write],
        @routine ++ [:action_resource]
      ]

      for path <- paths, invalid <- ["https://outside.example/path", "arbor://fs/../write"] do
        assert_invalid(put_at(@host_spec, path, invalid), path, :invalid_uri)
      end

      path = [:identity, :required_capabilities]

      assert_invalid(
        put_at(@host_spec, path, ["https://outside.example/path"]),
        path ++ [0],
        :invalid_uri
      )

      assert_invalid(
        put_at(@host_spec, path, ["arbor://fs/read/../secret"]),
        path ++ [0],
        :invalid_uri
      )

      assert_invalid(
        put_at(@host_spec, path, [String.duplicate("x", 2_049)]),
        path ++ [0],
        :too_long
      )
    end

    test "binds every URI to the declared scheme and trust to the exact invocation string" do
      assert_invalid(
        put_at(@host_spec, [:resources, :scheme], "other"),
        [:resources, :invocation],
        :scheme_mismatch
      )

      for prefix <- ["arbor://orchestrator/other", "arbor://orchestrator/execute/"] do
        assert_invalid(
          put_at(@host_spec, [:identity, :trust_rule_prefix], prefix),
          [:identity, :trust_rule_prefix],
          :uri_mismatch
        )
      end

      spec =
        @host_spec
        |> put_at([:resources, :invocation], "arbor://fixture/execute")
        |> put_at([:identity, :trust_rule_prefix], "arbor://fixture/execute")
        |> put_at(
          [:identity, :required_capabilities],
          ["arbor://fixture/execute/**" | tl(@host_spec.identity.required_capabilities)]
        )

      assert {:ok, ^spec} = HostSpec.validate(spec)
    end

    test "permits capability patterns but requires concrete invocation/action/file prefixes" do
      for path <- [
            [:resources, :invocation],
            [:resources, :file_operations, :read],
            [:resources, :file_operations, :write],
            @routine ++ [:action_resource]
          ] do
        assert_invalid(
          put_at(@host_spec, path, "arbor://fixture/execute/**"),
          path,
          :wildcard_not_allowed
        )
      end

      path = [:identity, :required_capabilities]

      spec =
        put_at(@host_spec, path, [
          @host_spec.resources.invocation <> "/**",
          "arbor://**",
          "arbor://fixture/execute/*"
        ])

      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert_invalid(
        put_at(@host_spec, path, ["arbor://fixture/execute", "arbor://fixture/execute"]),
        path ++ [1],
        :duplicate
      )

      assert_invalid(put_at(@host_spec, path, []), path, :empty)

      assert_invalid(
        put_at(@host_spec, path, ["arbor://fixture/execute" | :tail]),
        path,
        :improper_list
      )

      capabilities = [
        @host_spec.resources.invocation <> "/**"
        | Enum.map(1..127, &"arbor://fixture/execute/#{&1}")
      ]

      spec = put_at(@host_spec, path, capabilities)
      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert_invalid(
        put_at(spec, path, capabilities ++ ["arbor://fixture/execute/extra"]),
        path,
        :too_many_items
      )
    end
  end

  describe "ordered directories and closed rules" do
    test "preserves caller order and uniqueness is the exact operation/directory pair" do
      directories = value_at(@host_spec, @directories)
      reversed = Enum.reverse(directories)
      spec = put_at(@host_spec, @directories, reversed)
      assert {:ok, ^spec} = HostSpec.validate(spec)
      assert value_at(spec, @directories) == reversed

      spec =
        put_at(@host_spec, @directories, directories ++ [{:write, ["reports", "upstream-deps"]}])

      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert_invalid(
        put_at(@host_spec, @directories, directories ++ [hd(directories)]),
        @directories ++ [3],
        :duplicate
      )

      assert_invalid(put_at(@host_spec, @directories, []), @directories, :empty)

      assert_invalid(
        put_at(@host_spec, @directories, [hd(directories) | :tail]),
        @directories,
        :improper_list
      )

      bounded = directories ++ Enum.map(1..61, &{:read, ["fixture", "#{&1}"]})
      spec = put_at(@host_spec, @directories, bounded)
      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert_invalid(
        put_at(spec, @directories, bounded ++ [{:read, ["extra"]}]),
        @directories,
        :too_many_items
      )
    end

    test "rejects wrong tuple shapes, operations and unsafe directory components" do
      for entry <- [[:read, ["reports"]], {:read}, {:read, ["reports"], :extra}, %{}] do
        assert_invalid(
          put_at(@host_spec, @directories, [entry]),
          @directories ++ [0],
          :invalid_resource_directory
        )
      end

      for operation <- [:enter, :execute, "read", nil] do
        assert_invalid(
          put_at(@host_spec, @directories, [{operation, ["reports"]}]),
          @directories ++ [0, 0],
          :invalid_operation
        )
      end

      for {segment, reason} <- [
            {"", :empty},
            {".", :invalid_component},
            {"..", :invalid_component},
            {"a/b", :invalid_component},
            {"/", :invalid_component},
            {"a\0b", :nul_byte},
            {<<0xFF>>, :invalid_utf8},
            {String.duplicate("a", 129), :too_long},
            {:reports, :invalid_type}
          ] do
        assert_invalid(
          put_at(@host_spec, @directories, [{:read, [segment]}]),
          @directories ++ [0, 1, 0],
          reason
        )
      end

      assert_invalid(
        put_at(@host_spec, @directories, [{:read, ["reports" | :tail]}]),
        @directories ++ [0, 1],
        :improper_list
      )

      assert_invalid(
        put_at(@host_spec, @directories, [{:read, []}]),
        @directories ++ [0, 1],
        :empty
      )
    end

    test "links every rule to a declared directory with the same operation" do
      for entry <- [
            {:write, ["reports", "upstream-deps"], {:utc_date, ".md"}},
            {:read, ["reports", "missing"], {:utc_date, ".md"}}
          ] do
        assert_invalid(
          put_at(@host_spec, @effects, [entry]),
          @effects ++ [0, 1],
          :undeclared_resource_directory
        )
      end

      assert_invalid(put_at(@host_spec, @effects, []), @effects, :empty)

      for entry <- [{:read, ["reports"]}, {:read, ["reports"], {:utc_date, ".md"}, :extra}, %{}] do
        assert_invalid(put_at(@host_spec, @effects, [entry]), @effects ++ [0], :invalid_rule)
      end

      rule = hd(value_at(@host_spec, @effects))
      assert_invalid(put_at(@host_spec, @effects, [rule | :tail]), @effects, :improper_list)
      spec = put_at(@host_spec, @effects, List.duplicate(rule, 128))
      assert {:ok, ^spec} = HostSpec.validate(spec)
      assert_invalid(put_at(spec, @effects, List.duplicate(rule, 129)), @effects, :too_many_items)
    end

    test "bounds directory depth while keeping literal component bytes unchanged" do
      segments = List.duplicate("level", 16)

      spec =
        @host_spec
        |> put_at(@directories, [{:read, segments}])
        |> put_at(@effects, [{:read, segments, {:utc_date, ".md"}}])

      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert HostSpec.matches_effect?(
               value_at(spec, @effects),
               :read,
               Enum.join(segments, "/") <> "/2027-01-01.md",
               @day
             )

      assert_invalid(
        put_at(spec, @directories, [{:read, segments ++ ["extra"]}]),
        @directories ++ [0, 1],
        :too_many_items
      )
    end

    test "admits only complete bounded literal filename pattern forms" do
      for pattern <- [
            {:utc_date},
            {:utc_date, ".md", :extra},
            {:regex, ".*"},
            {:hex_token, "prefix", 32},
            {:hex_token, "prefix", 32, ".tmp", :extra},
            fn -> raise "must not run" end
          ] do
        assert_invalid(with_pattern(pattern), @effects ++ [0, 2], :invalid_filename_rule)
      end

      for {pattern, path, reason} <- [
            {{:utc_date, ""}, [1], :empty},
            {{:utc_date, "."}, [1], :invalid_component},
            {{:utc_date, ".."}, [1], :invalid_component},
            {{:utc_date, "/.md"}, [1], :invalid_component},
            {{:utc_date, ".md\0"}, [1], :nul_byte},
            {{:utc_date, String.duplicate("x", 65)}, [1], :too_long},
            {{:hex_token, ".", 32, ".tmp"}, [1], :invalid_component},
            {{:hex_token, "..", 32, ".tmp"}, [1], :invalid_component},
            {{:hex_token, "a/b", 32, ".tmp"}, [1], :invalid_component},
            {{:hex_token, "a\0b", 32, ".tmp"}, [1], :nul_byte},
            {{:hex_token, String.duplicate("x", 129), 32, ".tmp"}, [1], :too_long},
            {{:hex_token, "prefix", 0, ".tmp"}, [2], :out_of_bounds},
            {{:hex_token, "prefix", -1, ".tmp"}, [2], :out_of_bounds},
            {{:hex_token, "prefix", 129, ".tmp"}, [2], :out_of_bounds},
            {{:hex_token, "prefix", 32.0, ".tmp"}, [2], :out_of_bounds},
            {{:hex_token, "prefix", 32, ".."}, [3], :invalid_component}
          ] do
        assert_invalid(with_pattern(pattern), @effects ++ [0, 2] ++ path, reason)
      end

      assert_invalid(
        with_pattern({:hex_token, String.duplicate("p", 128), 128, "s"}),
        @effects ++ [0, 2],
        :filename_too_long
      )

      spec = with_pattern({:hex_token, String.duplicate("p", 128), 126, "s"})
      assert {:ok, ^spec} = HostSpec.validate(spec)
    end
  end

  describe "strict bounded initial JSON arguments" do
    test "accepts only literal JSON containers and scalar values, including empty JSON values" do
      args = %{
        "strings" => ["", "é", "\0\n"],
        "numbers" => [-9_223_372_036_854_775_808, 9_223_372_036_854_775_807, 1.25, -1.25],
        "values" => [nil, true, false, %{}, []]
      }

      spec = put_at(@host_spec, @args, args)
      assert {:ok, ^spec} = HostSpec.validate(spec)
      spec = put_at(@host_spec, @args, %{})
      assert {:ok, ^spec} = HostSpec.validate(spec)
    end

    test "rejects non-JSON terms without invoking their protocols or executable values" do
      for value <- [
            :not_json,
            {:tuple, "value"},
            fn -> raise "must never execute" end,
            self(),
            make_ref(),
            ~D[2027-01-01],
            <<1::size(1)>>,
            9_223_372_036_854_775_808,
            -9_223_372_036_854_775_809
          ] do
        assert_invalid(
          put_at(@host_spec, @args, %{"bad" => value}),
          @args ++ ["bad"],
          :invalid_json_literal
        )
      end

      assert_invalid(
        put_at(@host_spec, @args, %{atom_key: "value"}),
        @args ++ [:key],
        :invalid_json_literal
      )

      assert_invalid(
        put_at(@host_spec, @args, %{"bad" => [1 | :tail]}),
        @args ++ ["bad"],
        :improper_list
      )

      assert_invalid(put_at(@host_spec, @args, []), @args, :invalid_type)
      assert_invalid(put_at(@host_spec, @args, %URI{}), @args, :invalid_type)
    end

    test "bounds strings, keys, map/array entries and depth" do
      args = %{"value" => String.duplicate("x", 4_096)}
      spec = put_at(@host_spec, @args, args)
      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert_invalid(
        put_at(@host_spec, @args, %{"value" => String.duplicate("x", 4_097)}),
        @args ++ ["value"],
        :too_long
      )

      assert_invalid(
        put_at(@host_spec, @args, %{String.duplicate("x", 4_097) => 0}),
        @args ++ [:key],
        :too_long
      )

      assert_invalid(
        put_at(@host_spec, @args, %{"bad" => <<0xFF>>}),
        @args ++ ["bad"],
        :invalid_utf8
      )

      assert_invalid(put_at(@host_spec, @args, %{<<0xFF>> => 0}), @args ++ [:key], :invalid_utf8)

      assert_invalid(
        put_at(@host_spec, @args, %{"many" => List.duplicate(nil, 257)}),
        @args ++ ["many"],
        :too_many_items
      )

      map = Map.new(1..257, &{"key_#{&1}", nil})
      assert_invalid(put_at(@host_spec, @args, map), @args, :too_many_items)

      allowed = Enum.reduce(1..15, 0, fn _index, value -> [value] end)
      spec = put_at(@host_spec, @args, %{"nested" => allowed})
      assert {:ok, ^spec} = HostSpec.validate(spec)

      assert {:error, {:invalid_scheduler_host_spec, path, :json_depth_exceeded}} =
               HostSpec.validate(put_at(@host_spec, @args, %{"nested" => [allowed]}))

      assert Enum.take(path, length(@args) + 1) == @args ++ ["nested"]
    end

    test "bounds total node count and the conservative encoding budget independently" do
      nodes = List.duplicate(List.duplicate(nil, 256), 16)

      assert {:error, {:invalid_scheduler_host_spec, _path, :json_node_limit}} =
               HostSpec.validate(put_at(@host_spec, @args, %{"nodes" => nodes}))

      large = List.duplicate(String.duplicate("x", 4_096), 3)

      assert_invalid(
        put_at(@host_spec, @args, %{"large" => large}),
        @args ++ ["large", 2],
        :json_byte_limit
      )
    end
  end

  describe "matches_effect?/4 complete filename and exact depth" do
    test "matches the frozen product's three day files and full lowercase 32-hex scratch name" do
      rules = value_at(@host_spec, @effects)
      assert HostSpec.matches_effect?(rules, :read, "reports/upstream-deps/2027-01-01.md", @day)

      assert HostSpec.matches_effect?(
               rules,
               :read,
               "reports/upstream-deps-summary/2027-01-01.md",
               @day
             )

      assert HostSpec.matches_effect?(rules, :write, "reports/morning-digest/2027-01-01.md", @day)

      assert HostSpec.matches_effect?(
               rules,
               :write,
               "reports/morning-digest/.arbor-digest-" <>
                 String.duplicate("0123456789abcdef", 2) <> ".tmp",
               @day
             )
    end

    test "rejects neighboring directories, wrong operations and partial/prefixed dates" do
      rules = value_at(@host_spec, @effects)

      for {operation, path} <- [
            {:write, "reports/upstream-deps/2027-01-01.md"},
            {:read, "reports/morning-digest/2027-01-01.md"},
            {:read, "reports/upstream-deps-neighbor/2027-01-01.md"},
            {:read, "reports/upstream-deps/2027-01-01.md.bak"},
            {:read, "reports/upstream-deps/prefix2027-01-01.md"},
            {:read, "reports/upstream-deps/2027-01-01-prefix.md"},
            {:read, "reports/upstream-deps/2027-1-1.md"},
            {:read, "reports/upstream-deps/2027-01-02.md"},
            {:read, "reports/upstream-deps/2026-12-31.md"},
            {:read, "reports/upstream-deps/2027-01-01.MD"},
            {:read, "reports/upstream-deps/2027-01-01.md\n"},
            {:read, "reports/upstream-deps/2027-01-01"},
            {:read, "reports/upstream-deps/.md"}
          ] do
        refute HostSpec.matches_effect?(rules, operation, path, @day)
      end
    end

    test "requires exact raw relative depth without normalization or traversal" do
      rules = value_at(@host_spec, @effects)

      for path <- [
            "/reports/upstream-deps/2027-01-01.md",
            "./reports/upstream-deps/2027-01-01.md",
            "reports//upstream-deps/2027-01-01.md",
            "reports/upstream-deps//2027-01-01.md",
            "reports/upstream-deps/./2027-01-01.md",
            "reports/neighbor/../upstream-deps/2027-01-01.md",
            "reports/upstream-deps/../upstream-deps/2027-01-01.md",
            "reports/upstream-deps/nested/2027-01-01.md",
            "reports/upstream-deps/2027-01-01.md/extra",
            "reports/upstream-deps/2027-01-01.md/",
            "reports/upstream-deps/%322027-01-01.md",
            "reports\\upstream-deps\\2027-01-01.md",
            "reports/upstream-deps/2027-01-01.md\0"
          ] do
        refute HostSpec.matches_effect?(rules, :read, path, @day)
      end
    end

    test "requires the entire exact lowercase-ASCII token, prefix and suffix" do
      rules = value_at(@host_spec, @effects)
      token = String.duplicate("a", 32)

      for filename <- [
            ".arbor-digest-" <> String.duplicate("a", 31) <> ".tmp",
            ".arbor-digest-" <> String.duplicate("a", 33) <> ".tmp",
            ".arbor-digest-" <> String.upcase(token) <> ".tmp",
            ".arbor-digest-" <> String.duplicate("a", 31) <> "g.tmp",
            ".arbor-digest-" <> String.duplicate("a", 31) <> "é.tmp",
            "prefix.arbor-digest-" <> token <> ".tmp",
            ".arbor-digest-" <> token <> ".tmp.bak",
            ".arbor-digest-" <> token <> ".TMP",
            ".arbor-digest-" <> token <> ".tmp\n",
            ".arbor-digest-" <> token,
            ".arbor-digest-.tmp",
            ".arbor-digest-" <> token <> "/.tmp"
          ] do
        refute HostSpec.matches_effect?(
                 rules,
                 :write,
                 "reports/morning-digest/" <> filename,
                 @day
               )
      end
    end

    test "treats prefix/suffix metacharacters as literal bytes" do
      rules = [{:write, ["out"], {:hex_token, "part[", 2, "].tmp"}}]
      assert HostSpec.matches_effect?(rules, :write, "out/part[af].tmp", @day)
      refute HostSpec.matches_effect?(rules, :write, "out/partaf.tmp", @day)
      refute HostSpec.matches_effect?(rules, :write, "out/part[AF].tmp", @day)
    end

    test "rejects malformed rules/paths and avoids arbitrary date calendar callbacks" do
      rules = value_at(@host_spec, @effects)

      for bad_rules <- [
            nil,
            %{},
            [],
            [hd(rules) | :tail],
            rules ++ [{:read, ["reports"], {:module, __MODULE__}}],
            List.duplicate(hd(rules), 129)
          ] do
        refute HostSpec.matches_effect?(
                 bad_rules,
                 :read,
                 "reports/upstream-deps/2027-01-01.md",
                 @day
               )
      end

      for bad_day <- [
            nil,
            "2027-01-01",
            %{year: 2027, month: 1, day: 1},
            %Date{year: 2027, month: 2, day: 30, calendar: Calendar.ISO},
            %Date{year: 2027, month: 1, day: 1, calendar: __MODULE__},
            %Date{year: 20_000, month: 1, day: 1, calendar: Calendar.ISO}
          ] do
        refute HostSpec.matches_effect?(
                 rules,
                 :read,
                 "reports/upstream-deps/2027-01-01.md",
                 bad_day
               )
      end

      for bad_path <- [nil, [:reports], <<0xFF>>, String.duplicate("x", 4_097)] do
        refute HostSpec.matches_effect?(rules, :read, bad_path, @day)
      end

      refute HostSpec.matches_effect?(rules, :enter, "reports/upstream-deps/2027-01-01.md", @day)
      refute HostSpec.matches_effect?(rules, "read", "reports/upstream-deps/2027-01-01.md", @day)
    end
  end

  defp with_pattern(pattern) do
    put_at(@host_spec, @effects, [{:write, ["reports", "morning-digest"], pattern}])
  end

  defp assert_invalid(spec, path, reason) do
    assert {:error, {:invalid_scheduler_host_spec, ^path, ^reason}} = HostSpec.validate(spec)
  end

  defp value_at(value, []), do: value
  defp value_at(value, [key | rest]), do: value_at(Map.fetch!(value, key), rest)

  defp put_at(value, path, replacement), do: update_at(value, path, fn _old -> replacement end)

  defp update_at(value, [], function), do: function.(value)

  defp update_at(value, [key | rest], function),
    do: Map.put(value, key, update_at(Map.fetch!(value, key), rest, function))
end
