defmodule Arbor.Agent.ContextCompactionSensitivitySecurityRegressionTest do
  use ExUnit.Case, async: false

  alias Arbor.Agent.{ContextCompactor, SessionConfig}
  alias Arbor.AI.UnifiedBridge
  alias Arbor.LLM.Client

  @moduletag :fast

  defmodule RefusalLog do
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    def persist_security_event(:authorization_denied, data) do
      send(:persistent_term.get(__MODULE__), {:refused, data.principal_id, data.resource_uri})
      :ok
    end

    def persist_security_event(_type, _data), do: :ok
    def read_security_events(_opts), do: {:ok, []}
  end

  defmodule Model do
    @behaviour Arbor.LLM.ProviderAdapter

    def provider, do: "openai"

    def complete(_request, opts) do
      send(:persistent_term.get(RefusalLog), {:model_called, opts})
      {:error, :offline}
    end
  end

  test "security regression: recorded restricted prose remains restricted across successive narrative summaries" do
    observer = self()

    compactor =
      ContextCompactor.new(
        effective_window: 3_000,
        enable_llm_compaction: true,
        summarizer: fn _prompt, config ->
          send(observer, {:summary_input_sensitivity, Map.get(config, :sensitivity)})
          {:ok, "The earlier conversation discussed the project plan."}
        end
      )
      |> talk(:restricted)

    first = advance_until_summary(compactor, 1, 1)

    assert ContextCompactor.stats(first).narrative_count >= 1
    assert_receive {:summary_input_sensitivity, :restricted}
    assert summary(first).sensitivity == :restricted

    # The next incoming records and generated summary are all plain prose.
    # Their bytes cannot reconstruct the original record's restricted label.
    second = advance_until_summary(first, ContextCompactor.stats(first).narrative_count + 1, 101)

    assert ContextCompactor.stats(second).narrative_count >
             ContextCompactor.stats(first).narrative_count

    assert_receive {:summary_input_sensitivity, :restricted}
    assert summary(second).sensitivity == :restricted
  end

  # The gate that refuses knows where the text would go, but not whose it is. A coding CLI
  # would work with the tools and the rights of the `:agent_id`.
  test "security regression: a refused summary names the session's agent, a permitted one gives no rights" do
    :persistent_term.put(RefusalLog, self())
    put_env!(:arbor_capabilities, :event_log_adapter, RefusalLog)
    put_env!(:arbor_llm, :sensitivity_policy, Arbor.AI)
    put_env!(:arbor_agent, :compaction_provider, :openai)
    put_env!(:arbor_agent, :compaction_model, "gpt-4o-mini")

    # The client asks the gate for an adapter that is not known to ask by itself.
    previous = :persistent_term.get({UnifiedBridge, :client})
    on_exit(fn -> :persistent_term.put({UnifiedBridge, :client}, previous) end)
    :persistent_term.put({UnifiedBridge, :client}, Client.new(adapters: %{"openai" => Model}))

    session = SessionConfig.build("agent_of_the_session", effective_window: 3_000)
    {ContextCompactor, opts} = Keyword.fetch!(session, :compactor)

    summarize = fn sensitivity ->
      opts
      |> ContextCompactor.new()
      |> talk(sensitivity)
      |> advance_until(1, &(&1.narrative_failures >= 1))
    end

    summarize.(:restricted)
    assert_received {:refused, "agent_of_the_session", "arbor://ai/sensitivity"}
    refute_received {:refused, _principal, _uri}
    refute_received {:model_called, _opts}

    summarize.(:public)
    assert_received {:model_called, model_opts}
    refute Keyword.has_key?(model_opts, :agent_id)
    refute_received {:refused, _principal, _uri}
  end

  defp talk(compactor, sensitivity) do
    compactor
    |> ContextCompactor.append(%{role: :system, content: "Keep a concise conversation record."})
    |> ContextCompactor.append(%{role: :user, content: "Let us discuss the project plan."})
    |> ContextCompactor.append(%{
      role: :assistant,
      content: "The launch plan contains these ordinary planning notes. " <> filler(),
      sensitivity: sensitivity
    })
  end

  defp put_env!(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp advance_until_summary(compactor, target_count, first_turn),
    do: advance_until(compactor, first_turn, &(&1.narrative_count >= target_count))

  defp advance_until(compactor, first_turn, reached?) do
    Enum.reduce_while(first_turn..(first_turn + 80), compactor, fn turn, current ->
      current =
        current
        |> ContextCompactor.append(%{
          role: :user,
          content: "Public discussion turn #{turn}. " <> filler()
        })
        |> ContextCompactor.append(%{
          role: :assistant,
          content: "These are ordinary public follow-up notes. " <> filler()
        })
        |> ContextCompactor.maybe_compact()

      if reached?.(ContextCompactor.stats(current)),
        do: {:halt, current},
        else: {:cont, current}
    end)
  end

  defp summary(compactor) do
    compactor
    |> ContextCompactor.llm_messages()
    |> Enum.find(&(Map.get(&1, :compactor_kind) == :summary))
  end

  defp filler, do: String.duplicate("ordinary planning discussion material ", 60)
end
