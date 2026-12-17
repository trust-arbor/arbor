defmodule Arbor.Test.BehavioralCase do
  @moduledoc """
  ExUnit case template for behavioral integration tests.

  Starts full process trees across multiple apps in the correct order,
  configures test-friendly defaults, and cleans up on exit.

  ## Usage

      use Arbor.Test.BehavioralCase

  All tests using this case are tagged with `@moduletag :behavioral`.
  Run them with: `mix test --only behavioral`

  ## What Gets Started

  In dependency order:
  1. Signals (Store + Bus) — event infrastructure
  2. Security (SystemAuthority, CapabilityStore, Reflex.Registry, Identity) — auth layer
  3. Memory (ETS tables, stores, index) — agent memory
  4. Consensus (TopicRegistry, EventStore, Coordinator) — council
  5. Agent (Registry, Supervisor, Executor) — agent runtime

  ## Configuration

  - `capability_signing_required: false` — test capabilities don't need signatures
  - LLM topic classification disabled — prevents sync LLM calls in Coordinator
  - Common test topics pre-registered
  """

  use ExUnit.CaseTemplate

  alias Arbor.Consensus.TopicRegistry
  alias Arbor.Contracts.Security.Capability

  using do
    quote do
      @moduletag :behavioral
      import Arbor.Test.LLMAssertions
    end
  end

  setup_all do
    # Ensure all required apps are loaded
    for app <- [
          :arbor_kernel_runtime,
          :arbor_capabilities,
          :arbor_memory,
          :arbor_consensus,
          :arbor_agent
        ] do
      Application.ensure_all_started(app)
    end

    :ok
  end

  setup do
    # 1. Signals — event infrastructure
    ensure_started(Arbor.Signals.Supervisor, [
      {Arbor.Signals.Store, []},
      {Arbor.Signals.Bus, []}
    ])

    # 2. Security — auth layer
    ensure_started(Arbor.Security.Supervisor, [
      {Arbor.Security.Identity.Registry, []},
      {Arbor.Security.Identity.NonceCache, []},
      {Arbor.Security.SystemAuthority, []},
      {Arbor.Security.CapabilityStore, []},
      {Arbor.Security.Reflex.Registry, []}
    ])

    # Security config this case depends on. Behavioral tests use unsigned test
    # capabilities (`grant_test_capabilities/1`) and call `authorize/2` without a
    # signed request, so they require capability signing OFF and strict-identity
    # OFF. Set these EXPLICITLY rather than trusting the global default —
    # config/test.exs defaults them false, but another app's test can flip them
    # in a combined umbrella run (e.g. arbor_security's strict-identity tests),
    # which previously broke these tests with `{:error, :missing_signed_request}`.
    # Tests here are `async: false`, so a per-test set holds for the test, and we
    # restore the prior values on exit.
    prev_security =
      for key <- [:capability_signing_required, :strict_identity_mode, :identity_verification] do
        {key, Application.get_env(:arbor_capabilities, key)}
      end

    Application.put_env(:arbor_capabilities, :capability_signing_required, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :identity_verification, false)

    on_exit(fn ->
      for {key, value} <- prev_security do
        if is_nil(value),
          do: Application.delete_env(:arbor_capabilities, key),
          else: Application.put_env(:arbor_capabilities, key, value)
      end
    end)

    # 3. Memory — ETS tables + stores
    for table <- [
          :arbor_memory_graphs,
          :arbor_working_memory,
          :arbor_memory_proposals,
          :arbor_chat_history,
          :arbor_preferences
        ] do
      if :ets.whereis(table) == :undefined do
        :ets.new(table, [:named_table, :public, :set])
      end
    end

    if Process.whereis(:arbor_memory_durable) == nil do
      start_supervised!(
        {Arbor.Persistence.BufferedStore,
         name: :arbor_memory_durable, backend: nil, write_mode: :sync}
      )
    end

    if Process.whereis(Arbor.Memory.Provenance) == nil do
      start_supervised!({Arbor.Memory.Provenance, []})
    end

    ensure_started(Arbor.Memory.Supervisor, [
      {Registry, keys: :unique, name: Arbor.Memory.Registry},
      {Arbor.Memory.IndexSupervisor, []},
      {Arbor.Memory.GoalStore, []},
      {Arbor.Memory.IntentStore, []},
      {Arbor.Memory.Thinking, []},
      {Arbor.Memory.CodeStore, []}
    ])

    # 4. Consensus — topic routing + evaluation
    ensure_started(Arbor.Consensus.Supervisor, [
      Arbor.Consensus.TopicRegistry,
      Arbor.Consensus.EventStore,
      {Registry, keys: :unique, name: Arbor.Consensus.EvaluatorAgent.Registry},
      Arbor.Consensus.EvaluatorAgent.Supervisor,
      Arbor.Consensus.Coordinator
    ])

    # Disable LLM classification in tests
    Application.put_env(:arbor_consensus, :llm_topic_classification_enabled, false)

    # Register common test topics
    for topic <- [:test_topic, :code_modification, :test_change] do
      TopicRegistry.register_topic(%{
        topic: topic,
        min_quorum: :majority,
        match_patterns: [to_string(topic)]
      })
    end

    # 5. Agent — runtime
    ensure_started(Arbor.Agent.AppSupervisor, [
      {Registry, keys: :unique, name: Arbor.Agent.ExecutorRegistry},
      {Registry, keys: :unique, name: Arbor.Agent.ReasoningLoopRegistry},
      Arbor.Agent.Registry,
      Arbor.Agent.Supervisor
    ])

    # Generate a unique test agent ID
    agent_id = "agent_test_#{:erlang.unique_integer([:positive])}"

    # Grant basic capabilities for the test agent
    grant_test_capabilities(agent_id)

    {:ok, agent_id: agent_id}
  end

  defp ensure_started(supervisor, children) do
    if Process.whereis(supervisor) do
      for child <- children do
        try do
          case Supervisor.start_child(supervisor, child) do
            {:ok, _pid} -> :ok
            {:error, {:already_started, _pid}} -> :ok
            {:error, :already_present} -> :ok
            _other -> :ok
          end
        catch
          :exit, _ -> :ok
        end
      end
    end
  end

  defp grant_test_capabilities(agent_id) do
    capabilities = [
      "arbor://ai/request/auto",
      "arbor://ai/request/anthropic",
      "arbor://ai/request/openai",
      "arbor://ai/request/gemini",
      "arbor://memory/read",
      "arbor://memory/write",
      "arbor://consensus/propose",
      "arbor://consensus/evaluate"
    ]

    for uri <- capabilities do
      cap = %Capability{
        id: "cap_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
        resource_uri: uri,
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: nil,
        constraints: %{},
        delegation_depth: 0,
        metadata: %{"test" => true, "behavioral" => true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)
    end
  end
end
