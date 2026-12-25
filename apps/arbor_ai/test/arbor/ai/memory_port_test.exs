defmodule Arbor.AI.MemoryPortTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.AI.{MemoryPort, SystemPromptBuilder}

  @moduletag :fast
  @config_key :memory_provider_module
  @pid_key :memory_port_test_pid

  defmodule Provider do
    @behaviour Arbor.Contracts.AI.MemoryProvider

    def allocate(budgets, context_size) do
      send(test_pid(), {:allocate, context_size})
      Map.new(budgets, fn {section, _limit} -> {section, 1_000} end)
    end

    def get_self_knowledge(agent_id) do
      send(test_pid(), {:self_knowledge, agent_id})
      %{summary: "self-knowledge sentinel"}
    end

    def summarize_self_knowledge(%{summary: summary}), do: summary

    def get_active_goals(agent_id) do
      send(test_pid(), {:goals, agent_id})
      [%{description: "goal sentinel", progress: 0.5, priority: :high}]
    end

    def get_working_memory(agent_id) do
      send(test_pid(), {:working_memory, agent_id})

      %{
        recent_thoughts: [%{content: "[hb] hidden"}, %{content: "retained thought"}],
        curiosity: ["[hb] hidden", "retained question"],
        active_skills: []
      }
    end

    def working_memory_prompt_text(memory) do
      send(test_pid(), {:formatted_memory, memory})

      Enum.map_join(memory.recent_thoughts, ", ", & &1.content) <>
        " | " <> Enum.join(memory.curiosity, ", ")
    end

    def cached_graph_prompt(agent_id, opts) do
      send(test_pid(), {:graph, agent_id, opts})
      "graph sentinel"
    end

    def thinking_running?, do: true

    def record_thinking(agent_id, text, opts) do
      send(test_pid(), {:thinking, agent_id, text, opts})
      {:ok, %{text: text}}
    end

    defp test_pid, do: Application.fetch_env!(:arbor_ai, :memory_port_test_pid)
  end

  defmodule GoalsOnlyProvider do
    def get_active_goals(_agent_id),
      do: [%{description: "partial provider goal", progress: 0.0, priority: :low}]
  end

  defmodule RaisingBudgetProvider do
    def allocate(_budgets, _context_size), do: raise("budget callback failed")
  end

  defmodule FailingSectionsProvider do
    def get_self_knowledge(_agent_id), do: raise("self-knowledge callback failed")
    def summarize_self_knowledge(_knowledge), do: "unused"
    def get_active_goals(_agent_id), do: raise("goals callback failed")
    def cached_graph_prompt(_agent_id, _opts), do: exit(:graph_callback_failed)
  end

  defmodule FailingWorkingMemoryProvider do
    def get_working_memory(_agent_id), do: raise("working-memory read failed")
    def working_memory_prompt_text(_memory), do: raise("formatter should not run")
  end

  defmodule ExitingWorkingMemoryFormatterProvider do
    def get_working_memory(_agent_id),
      do: %{recent_thoughts: [], curiosity: [], active_skills: []}

    def working_memory_prompt_text(_memory), do: exit(:formatter_failed)
  end

  defmodule DatedGoalsProvider do
    def get_active_goals(_agent_id) do
      [
        %{
          description: "dated goal",
          progress: 0.25,
          priority: :high,
          deadline: ~D[2030-01-02],
          referenced_date: ~D[2030-02-03]
        }
      ]
    end
  end

  defmodule FailingThinkingProvider do
    def thinking_running?, do: true
    def record_thinking(_agent_id, _text, _opts), do: {:error, :backend_failure}
  end

  defmodule StoppedThinkingProvider do
    def thinking_running?, do: false
    def record_thinking(_agent_id, _text, _opts), do: raise("stopped owner was called")
  end

  defmodule SwitchingProvider do
    def get_self_knowledge(_agent_id) do
      Application.put_env(
        :arbor_ai,
        :memory_provider_module,
        Arbor.AI.MemoryPortTest.OtherProvider
      )

      %{summary: "original provider"}
    end

    def summarize_self_knowledge(%{summary: summary}), do: summary
  end

  defmodule OtherProvider do
    def get_self_knowledge(_agent_id), do: %{summary: "new provider"}
    def summarize_self_knowledge(%{summary: summary}), do: summary
  end

  setup do
    old_provider = Application.fetch_env(:arbor_ai, @config_key)
    old_pid = Application.fetch_env(:arbor_ai, @pid_key)
    Application.put_env(:arbor_ai, @pid_key, self())

    on_exit(fn ->
      restore_env(@config_key, old_provider)
      restore_env(@pid_key, old_pid)
    end)

    :ok
  end

  test "an absent provider leaves standalone AI available with its existing section fallbacks" do
    Application.delete_env(:arbor_ai, @config_key)

    assert :unavailable = MemoryPort.provider_for(:goals, [{:get_active_goals, 1}])
    assert :unavailable = MemoryPort.provider_for(:budgets, [{:allocate, 2}])

    prompt = SystemPromptBuilder.build_volatile_context("memory-port-absent")
    refute prompt =~ "## Active Goals"
    refute prompt =~ "## Knowledge"
    assert :ok = Arbor.AI.record_thinking("memory-port-absent", %{thinking: [%{text: "x"}]})
  end

  test "an invalid provider logs bounded information and follows unavailable results" do
    Application.put_env(:arbor_ai, @config_key, %{secret: "do-not-log-this"})

    log =
      capture_log(fn ->
        assert :unavailable = MemoryPort.provider_for(:goals, [{:get_active_goals, 1}])
      end)

    assert log =~ "configured AI Memory provider unavailable for goals"
    refute log =~ "do-not-log-this"
  end

  test "a partially implemented provider is checked per operation" do
    Application.put_env(:arbor_ai, @config_key, GoalsOnlyProvider)

    assert {:ok, GoalsOnlyProvider} =
             MemoryPort.provider_for(:goals, [{:get_active_goals, 1}])

    assert :unavailable =
             MemoryPort.provider_for(:knowledge_graph, [{:cached_graph_prompt, 2}])

    prompt = SystemPromptBuilder.build_volatile_context("memory-port-partial")
    assert prompt =~ "partial provider goal"
    refute prompt =~ "## Knowledge"
  end

  test "the provider is selected once for a multi-callback section" do
    Application.put_env(:arbor_ai, @config_key, SwitchingProvider)

    prompt = SystemPromptBuilder.build_stable_system_prompt("memory-port-switch")
    assert prompt =~ "## Self-Awareness\noriginal provider"
    refute prompt =~ "new provider"
  end

  test "the product-shaped port supplies raw sections while AI keeps formatting and filtering" do
    Application.put_env(:arbor_ai, @config_key, Provider)
    agent_id = "memory-port-sections-#{System.unique_integer([:positive])}"

    stable = SystemPromptBuilder.build_stable_system_prompt(agent_id, nonce: "port_nonce")
    volatile = SystemPromptBuilder.build_volatile_context(agent_id, nonce: "port_nonce")

    assert stable =~
             "<data_port_nonce>## Self-Awareness\nself-knowledge sentinel</data_port_nonce>"

    assert volatile =~ "<data_port_nonce>## Active Goals\n- [50%] goal sentinel"
    assert volatile =~ "<data_port_nonce>## Working Memory\nretained thought | retained question"
    assert volatile =~ "<data_port_nonce>## Knowledge\ngraph sentinel</data_port_nonce>"
    refute volatile =~ "[hb] hidden"

    assert_received {:allocate, 100_000}
    assert_received {:self_knowledge, ^agent_id}
    assert_received {:goals, ^agent_id}
    assert_received {:working_memory, ^agent_id}
    assert_received {:working_memory, ^agent_id}
    refute_received {:working_memory, ^agent_id}
    assert_received {:formatted_memory, filtered}
    assert filtered.recent_thoughts == [%{content: "retained thought"}]
    assert filtered.curiosity == ["retained question"]
    assert_received {:graph, ^agent_id, [max_nodes: 20]}

    isolated_opts =
      [nonce: "port_nonce", project_context: :disabled, skills: :disabled, tools: :disabled]

    Application.delete_env(:arbor_ai, @config_key)
    absent = SystemPromptBuilder.build_prompt_context(agent_id, isolated_opts)
    assert absent.sensitivity == :public

    Application.put_env(:arbor_ai, @config_key, Provider)
    context = SystemPromptBuilder.build_prompt_context(agent_id, isolated_opts)
    assert context.sensitivity == :restricted
  end

  test "section exceptions and exits still omit only that section; budget failures still propagate" do
    Application.put_env(:arbor_ai, @config_key, FailingSectionsProvider)

    prompt = SystemPromptBuilder.build_volatile_context("memory-port-errors")
    refute prompt =~ "## Active Goals"
    refute prompt =~ "## Knowledge"
    stable = SystemPromptBuilder.build_stable_system_prompt("memory-port-errors")
    refute stable =~ "## Self-Awareness"

    Application.put_env(:arbor_ai, @config_key, RaisingBudgetProvider)

    assert_raise RuntimeError, "budget callback failed", fn ->
      SystemPromptBuilder.build_volatile_context("memory-port-errors")
    end
  end

  test "working-memory read and formatting failures omit the section and active skills" do
    for provider <- [FailingWorkingMemoryProvider, ExitingWorkingMemoryFormatterProvider] do
      Application.put_env(:arbor_ai, @config_key, provider)

      prompt = SystemPromptBuilder.build_volatile_context("memory-port-wm-failure")
      refute prompt =~ "## Working Memory"
      refute prompt =~ "## Active Skills"
    end
  end

  test "AI retains goal progress, priority, and date formatting for host data" do
    Application.put_env(:arbor_ai, @config_key, DatedGoalsProvider)

    prompt = SystemPromptBuilder.build_volatile_context("memory-port-goal-format")

    assert prompt =~
             "## Active Goals\n- [25%] dated goal (priority: high) [deadline: Jan 2, ref: Feb 3]"
  end

  test "thinking skips absent owners and records each nonempty block once" do
    Application.put_env(:arbor_ai, @config_key, GoalsOnlyProvider)
    assert :ok = Arbor.AI.record_thinking("memory-port-thoughts", %{thinking: [%{text: "x"}]})

    Application.put_env(:arbor_ai, @config_key, Provider)
    assert :ok = Arbor.AI.record_thinking("memory-port-thoughts", %{thinking: []})
    refute_received {:thinking, _, _, _}

    Application.put_env(:arbor_ai, @config_key, StoppedThinkingProvider)
    assert :ok = Arbor.AI.record_thinking("memory-port-thoughts", %{thinking: [%{text: "x"}]})

    Application.put_env(:arbor_ai, @config_key, Provider)

    assert {:ok, [%{text: "first"}, %{text: "second"}]} =
             Arbor.AI.record_thinking(
               "memory-port-thoughts",
               %{thinking: [%{text: "first"}, %{"text" => "second"}]},
               significant: true
             )

    assert_received {:thinking, "memory-port-thoughts", "first", [significant: true]}
    assert_received {:thinking, "memory-port-thoughts", "second", [significant: true]}

    Application.put_env(:arbor_ai, @config_key, FailingThinkingProvider)

    assert_raise MatchError, fn ->
      Arbor.AI.record_thinking("memory-port-thoughts", %{thinking: [%{text: "bad"}]})
    end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:arbor_ai, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:arbor_ai, key)
end
