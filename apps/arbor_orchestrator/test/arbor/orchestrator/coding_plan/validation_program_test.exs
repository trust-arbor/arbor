defmodule Arbor.Orchestrator.CodingPlan.ValidationProgramTest do
  use ExUnit.Case, async: true

  alias Arbor.Orchestrator.CodingPlan.{Profiles, ValidationProgram}

  @moduletag :fast

  @executable_ids ~w[contract_change cross_app default security_regression]
  @unsupported_ids ~w[database_migration docs_only frontend_visual]

  describe "build/2" do
    test "builds exact deterministic JSON-clean descriptors for every executable profile" do
      cases = [
        {"default", 900_000,
         %{
           "version" => 1,
           "profile_id" => "default",
           "action" => "mix_compile",
           "result_adapter" => "mix_compile_v1",
           "context_keys" => ["path", "workspace_id"],
           "static_parameters" => %{
             "timeout" => 900_000,
             "warnings_as_errors" => true
           }
         }},
        {"cross_app", 900_000,
         %{
           "version" => 1,
           "profile_id" => "cross_app",
           "action" => "coding_cross_app_validate",
           "result_adapter" => "cross_app_v1",
           "context_keys" => [
             "workspace_id",
             "cross_app_progress",
             "cross_app_progress_binding",
             "coding_plan_work_packet_digest"
           ],
           "static_parameters" => %{
             "max_original_batches_per_window" =>
               Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window(),
             "stage_timeout" => 900_000,
             "test_stage_timeout" => 900_000,
             "timeout" => 900_000
           }
         }},
        {"security_regression", 120_000,
         %{
           "version" => 1,
           "profile_id" => "security_regression",
           "action" => "coding_security_regression_validate",
           "result_adapter" => "security_regression_v1",
           "context_keys" => ["review_attestation_id"],
           "static_parameters" => %{
             "timeout" => 120_000,
             "stage_timeout" => 120_000
           }
         }},
        {"contract_change", 900_000,
         %{
           "version" => 1,
           "profile_id" => "contract_change",
           "action" => "coding_contract_change_validate",
           "result_adapter" => "contract_change_v1",
           "context_keys" => ["workspace_id"],
           "static_parameters" => %{
             "timeout" => 900_000,
             "stage_timeout" => 900_000
           }
         }}
      ]

      assert ValidationProgram.version() == 1

      for {profile_id, wall_clock_ms, expected} <- cases do
        strategy = strategy!(profile_id)
        budgets = %{"wall_clock_ms" => wall_clock_ms}

        assert {:ok, ^expected} = ValidationProgram.build(strategy, budgets)
        assert {:ok, ^expected} = ValidationProgram.build(strategy, budgets)
        assert :ok = ValidationProgram.validate(expected)
        assert {:ok, _json} = Jason.encode(expected)
      end
    end

    test "derives per-operation and aggregate timeouts from the reviewed wall-clock budget" do
      cases = [
        {"default", 120_000, %{"timeout" => 120_000, "warnings_as_errors" => true}},
        {"default", 900_000, %{"timeout" => 900_000, "warnings_as_errors" => true}},
        {"default", 1_500_000, %{"timeout" => 1_200_000, "warnings_as_errors" => true}},
        {"security_regression", 900_000,
         %{
           "timeout" => 900_000,
           "stage_timeout" => 900_000
         }},
        {"security_regression", 1_500_000,
         %{
           "timeout" => 1_200_000,
           "stage_timeout" => 1_500_000
         }},
        {"contract_change", 120_000, %{"timeout" => 120_000, "stage_timeout" => 120_000}},
        {"contract_change", 1_500_000,
         %{
           "timeout" => 1_200_000,
           "stage_timeout" => 1_500_000
         }},
        {"contract_change", 9_000_000,
         %{
           "timeout" => 1_200_000,
           "stage_timeout" =>
             Arbor.Actions.Host.Validation.contract_change_maximum_stage_timeout_ms()
         }},
        {"cross_app", 120_000,
         %{
           "max_original_batches_per_window" =>
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window(),
           "timeout" => 120_000,
           "test_stage_timeout" => 120_000,
           "stage_timeout" => 120_000
         }},
        {"cross_app", 1_500_000,
         %{
           "max_original_batches_per_window" =>
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window(),
           "timeout" => 1_200_000,
           "test_stage_timeout" => 1_500_000,
           "stage_timeout" => 1_500_000
         }},
        {"cross_app", 5_000_000,
         %{
           "max_original_batches_per_window" =>
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window(),
           "timeout" => 1_200_000,
           "test_stage_timeout" => 4_200_000,
           "stage_timeout" => 5_000_000
         }},
        {"cross_app", 8_000_000,
         %{
           "max_original_batches_per_window" =>
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window(),
           "timeout" => 1_200_000,
           "test_stage_timeout" => 4_200_000,
           "stage_timeout" => Arbor.Actions.Host.CrossApp.cross_app_maximum_stage_timeout_ms()
         }}
      ]

      for {profile_id, wall_clock_ms, expected_parameters} <- cases do
        assert {:ok, program} =
                 ValidationProgram.build(strategy!(profile_id), %{
                   "wall_clock_ms" => wall_clock_ms
                 })

        assert program["static_parameters"] == expected_parameters
      end
    end

    test "fails closed for unsupported, malformed, and drifted strategy data" do
      for profile_id <- @unsupported_ids do
        assert {:ok, profile} = Profiles.fetch(profile_id)

        assert {:error, {:unsupported_validation_strategy, _enforcement}} =
                 ValidationProgram.build(profile["validation_strategy"], %{
                   "wall_clock_ms" => 900_000
                 })
      end

      default = strategy!("default")

      malformed = [
        %{},
        Map.delete(default, "action"),
        Map.delete(default, "context_keys"),
        Map.delete(default, "timeout_budget_param"),
        Map.put(default, "context_keys", ["workspace_id", "path"]),
        Map.put(default, "result_adapter", "cross_app_v1"),
        Map.put(default, "result_adapter", "unreviewed_adapter"),
        Map.put(default, "static_parameters", %{}),
        Map.put(default, "timeout_budget_param", "stage_timeout"),
        Map.put(default, "timeout_budget_source", "unreviewed.budget"),
        Map.put(default, "extra_authority", true)
      ]

      for strategy <- malformed do
        assert {:error, :invalid_validation_strategy} =
                 ValidationProgram.build(strategy, %{"wall_clock_ms" => 900_000})
      end

      assert {:error, {:unsupported_validation_strategy, "unreviewed_validate"}} =
               ValidationProgram.build(
                 Map.put(default, "action", "unreviewed_validate"),
                 %{"wall_clock_ms" => 900_000}
               )
    end

    test "resolves canonical action, adapter, context keys, and timeout budget param from Profiles" do
      for profile_id <- @executable_ids do
        assert {:ok, profile} = Profiles.fetch_executable(profile_id)
        strategy = profile["validation_strategy"]

        assert is_binary(strategy["action"])
        assert is_binary(strategy["result_adapter"])
        assert is_list(strategy["context_keys"]) and strategy["context_keys"] != []
        assert strategy["timeout_budget_param"] in ["timeout", "stage_timeout"]

        assert {:ok, program} =
                 ValidationProgram.build(strategy, %{"wall_clock_ms" => 900_000})

        # ValidationProgram must not invent ownership fields; it only materializes
        # the executable profile's reviewed declarations into a closed program.
        assert program["profile_id"] == profile["id"]
        assert program["action"] == strategy["action"]
        assert program["result_adapter"] == strategy["result_adapter"]
        assert program["context_keys"] == strategy["context_keys"]
        assert :ok = ValidationProgram.validate(program)

        assert {:ok, attrs} = ValidationProgram.project_onto(program, %{})
        assert attrs["action"] == "coding_reviewed_validation"
        assert attrs["param.pinned_action"] == strategy["action"]
        assert attrs["param.pinned_profile_id"] == profile["id"]
        assert {:ok, pinned_params} = Jason.decode(attrs["param.pinned_params_json"])
        assert pinned_params == program["static_parameters"]
        assert attrs["context_keys"] == Enum.join(strategy["context_keys"], ",")
        assert attrs["timeout_budget.param"] == strategy["timeout_budget_param"]

        assert attrs["param.#{strategy["timeout_budget_param"]}"] ==
                 program["static_parameters"][strategy["timeout_budget_param"]]
      end
    end

    test "rejects cross-profile and field-level ownership drift" do
      default = strategy!("default")
      security = strategy!("security_regression")

      drifted = [
        Map.put(default, "action", security["action"]),
        Map.put(default, "result_adapter", security["result_adapter"]),
        Map.put(default, "context_keys", security["context_keys"]),
        Map.put(default, "timeout_budget_param", security["timeout_budget_param"]),
        Map.put(security, "timeout_budget_param", "timeout"),
        Map.put(security, "context_keys", ["workspace_id"])
      ]

      for strategy <- drifted do
        assert {:error, reason} =
                 ValidationProgram.build(strategy, %{"wall_clock_ms" => 900_000})

        assert reason == :invalid_validation_strategy or
                 match?({:unsupported_validation_strategy, _}, reason)
      end
    end

    test "rejects malformed reviewed budget inputs" do
      strategy = strategy!("default")

      for budgets <- [
            nil,
            %{},
            %{"wall_clock_ms" => nil},
            %{"wall_clock_ms" => 0},
            %{
              "wall_clock_ms" => 1.5
            }
          ] do
        assert {:error, :invalid_validation_budget} =
                 ValidationProgram.build(strategy, budgets)
      end
    end
  end

  describe "project_onto/2" do
    test "projects exact context and static attrs while removing template parameter drift" do
      base_attrs = %{
        "type" => "exec",
        "target" => "action",
        "action" => "mix_compile",
        "context_keys" => "stale",
        "output_prefix" => "stale",
        "max_retries" => "0",
        "param.warnings_as_errors" => false,
        "param.unreviewed" => true,
        "arg.legacy" => "stale"
      }

      expected_controlled = %{
        "default" => %{
          "action" => "coding_reviewed_validation",
          "context_keys" => "path,workspace_id",
          "output_prefix" => "validation",
          "param.pinned_action" => "mix_compile",
          "param.pinned_profile_id" => "default"
        },
        "cross_app" => %{
          "action" => "coding_reviewed_validation",
          "context_keys" =>
            "workspace_id,cross_app_progress,cross_app_progress_binding,coding_plan_work_packet_digest",
          "output_prefix" => "validation",
          "param.pinned_action" => "coding_cross_app_validate",
          "param.pinned_profile_id" => "cross_app"
        },
        "security_regression" => %{
          "action" => "coding_reviewed_validation",
          "context_keys" => "review_attestation_id",
          "output_prefix" => "validation",
          "param.pinned_action" => "coding_security_regression_validate",
          "param.pinned_profile_id" => "security_regression"
        },
        "contract_change" => %{
          "action" => "coding_reviewed_validation",
          "context_keys" => "workspace_id",
          "output_prefix" => "validation",
          "param.pinned_action" => "coding_contract_change_validate",
          "param.pinned_profile_id" => "contract_change"
        }
      }

      for profile_id <- @executable_ids do
        assert {:ok, program} =
                 ValidationProgram.build(strategy!(profile_id), %{"wall_clock_ms" => 900_000})

        assert {:ok, attrs} = ValidationProgram.project_onto(program, base_attrs)

        assert Map.take(attrs, Map.keys(expected_controlled[profile_id])) ==
                 expected_controlled[profile_id]

        assert attrs["type"] == "exec"
        assert attrs["target"] == "action"
        assert attrs["max_retries"] == "0"
        assert is_binary(attrs["param.pinned_params_json"])
        assert {:ok, pinned} = Jason.decode(attrs["param.pinned_params_json"])
        assert is_map(pinned)
        assert is_integer(pinned["timeout"]) and pinned["timeout"] > 0

        assert {:ok, profile} = Profiles.fetch_executable(profile_id)

        binding = profile["validation_strategy"]["timeout_budget_param"]
        assert attrs["timeout_budget.param"] == binding
        assert is_integer(attrs["param.#{binding}"]) and attrs["param.#{binding}"] > 0
        assert attrs["param.#{binding}"] == pinned[binding]

        refute Map.has_key?(attrs, "param.unreviewed")
        refute Map.has_key?(attrs, "arg.legacy")
      end
    end

    test "rejects cross_app programs that drop or change max_original_batches_per_window" do
      assert {:ok, program} =
               ValidationProgram.build(strategy!("cross_app"), %{"wall_clock_ms" => 900_000})

      assert program["static_parameters"]["max_original_batches_per_window"] ==
               Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

      dropped =
        update_in(
          program,
          ["static_parameters"],
          &Map.delete(&1, "max_original_batches_per_window")
        )

      changed = put_in(program, ["static_parameters", "max_original_batches_per_window"], 19)

      assert {:error, :invalid_validation_program} = ValidationProgram.validate(dropped)
      assert {:error, :invalid_validation_program} = ValidationProgram.validate(changed)
      assert {:error, :invalid_validation_program} = ValidationProgram.project_onto(dropped, %{})
      assert {:error, :invalid_validation_program} = ValidationProgram.project_onto(changed, %{})
    end

    test "rejects drifted descriptors instead of projecting them" do
      assert {:ok, program} =
               ValidationProgram.build(strategy!("default"), %{"wall_clock_ms" => 900_000})

      invalid_programs = [
        Map.put(program, "version", 2),
        Map.put(program, "profile_id", "cross_app"),
        Map.put(program, "action", "coding_security_regression_validate"),
        Map.put(program, "result_adapter", "cross_app_v1"),
        Map.put(program, "context_keys", ["workspace_id"]),
        put_in(program, ["static_parameters", "timeout"], 1_200_001),
        Map.put(program, "extra", true)
      ]

      for invalid <- invalid_programs do
        assert {:error, :invalid_validation_program} = ValidationProgram.validate(invalid)

        assert {:error, :invalid_validation_program} =
                 ValidationProgram.project_onto(invalid, %{})
      end
    end
  end

  describe "largest_timeout_ms/1" do
    test "returns ordinary profile timeout" do
      assert {:ok, program} =
               ValidationProgram.build(strategy!("default"), %{"wall_clock_ms" => 900_000})

      assert {:ok, 900_000} = ValidationProgram.largest_timeout_ms(program)
    end

    test "returns the largest timeout-named static parameter for compound programs" do
      stage_max = Arbor.Actions.Host.CrossApp.cross_app_maximum_stage_timeout_ms()

      assert {:ok, program} =
               ValidationProgram.build(strategy!("cross_app"), %{"wall_clock_ms" => 8_000_000})

      assert program["static_parameters"]["timeout"] == 1_200_000
      assert program["static_parameters"]["test_stage_timeout"] == 4_200_000
      assert program["static_parameters"]["stage_timeout"] == stage_max
      assert {:ok, ^stage_max} = ValidationProgram.largest_timeout_ms(program)
    end

    test "uses equal timeouts when compound parameters share the same bound" do
      assert {:ok, program} =
               ValidationProgram.build(strategy!("cross_app"), %{"wall_clock_ms" => 900_000})

      assert {:ok, 900_000} = ValidationProgram.largest_timeout_ms(program)
    end

    test "rejects invalid programs and programs without positive timeout-named integers" do
      assert {:error, :invalid_validation_program} =
               ValidationProgram.largest_timeout_ms(%{})

      assert {:error, :invalid_validation_program} =
               ValidationProgram.largest_timeout_ms(nil)

      assert {:ok, program} =
               ValidationProgram.build(strategy!("default"), %{"wall_clock_ms" => 900_000})

      without_timeout =
        put_in(program, ["static_parameters"], %{"warnings_as_errors" => true})

      # Drifted static parameters fail closed as an invalid program first.
      assert {:error, :invalid_validation_program} =
               ValidationProgram.largest_timeout_ms(without_timeout)
    end
  end

  defp strategy!(profile_id) do
    {:ok, profile} = Profiles.fetch_executable(profile_id)
    profile["validation_strategy"]
  end
end
