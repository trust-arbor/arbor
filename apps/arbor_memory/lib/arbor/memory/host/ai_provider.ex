defmodule Arbor.Memory.Host.AIProvider do
  @moduledoc """
  Arbor's host binding for AI's optional Memory port.

  This adapter belongs to the umbrella host. Move it to `arbor_memory_host`
  when Memory becomes a package; the Memory package must not depend on AI.
  """

  @behaviour Arbor.Contracts.AI.MemoryProvider

  alias Arbor.Memory.{
    GoalIntentOps,
    IdentityOps,
    SelfKnowledge,
    SessionOps,
    ThinkingOps,
    TokenBudget,
    Views,
    WorkingMemory
  }

  @impl true
  def allocate(budgets, context_size), do: TokenBudget.allocate(budgets, context_size)

  @impl true
  def get_self_knowledge(agent_id), do: IdentityOps.get_self_knowledge(agent_id)

  @impl true
  def summarize_self_knowledge(knowledge), do: SelfKnowledge.summarize(knowledge)

  @impl true
  def get_active_goals(agent_id), do: GoalIntentOps.get_active_goals(agent_id)

  @impl true
  def get_working_memory(agent_id), do: SessionOps.get_working_memory(agent_id)

  @impl true
  def working_memory_prompt_text(memory), do: WorkingMemory.to_prompt_text(memory)

  @impl true
  def cached_graph_prompt(agent_id, opts), do: Views.cached_graph_prompt(agent_id, opts)

  @impl true
  def thinking_running? do
    Code.ensure_loaded?(Arbor.Memory.Thinking) and ThinkingOps.thinking_running?()
  end

  @impl true
  def record_thinking(agent_id, text, opts), do: ThinkingOps.record_thinking(agent_id, text, opts)
end
