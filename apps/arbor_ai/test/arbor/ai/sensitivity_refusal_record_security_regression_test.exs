defmodule Arbor.AI.SensitivityRefusalRecordSecurityRegressionTest do
  @moduledoc """
  Security regression: a model call that is refused for its content is stored, once.

  The gate that refuses knows where the content would go, but not for whom. Before, it only
  answered, and nothing in the log of security events said that an agent had tried.
  """
  use ExUnit.Case, async: false

  alias Arbor.AI
  alias Arbor.AI.AcpManaged.SessionRegistry
  alias Arbor.AI.LLM.Adapter.Acp
  alias Arbor.AI.UnifiedBridge
  alias Arbor.LLM.Adapter.ReqLLM, as: Adapter
  alias Arbor.LLM.Client

  @moduletag :fast
  @moduletag :security_regression

  @agent "agent_sensitivity_record"
  @uri "arbor://ai/sensitivity"
  @cloud [provider: :openai, model: "gpt-4o-mini", agent_id: @agent]

  defmodule Log do
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    @impl true
    def persist_security_event(type, data) do
      send(:persistent_term.get(__MODULE__), {:stored, type, data})
      :ok
    end

    @impl true
    def read_security_events(_opts), do: {:ok, []}
  end

  # Stands for the coding CLIs that answer calls to the provider `acp`.
  defmodule Cli do
    def checkout(_agent, opts) do
      send(:persistent_term.get(Log), {:checkout, opts})
      {:ok, :session}
    end

    def checkin(_session, _opts), do: :ok
    def status(_session), do: %{status: :ready}

    def send_message(_session, _prompt, _opts),
      do: {:ok, %{"text" => "In short", "stopReason" => "end_turn", "usage" => %{}}}
  end

  defmodule RefusingSession do
    def send_message(_pid, "Ordinary words", _opts), do: {:ok, %{"text" => "done"}}

    def send_message(_pid, _content, _opts),
      do: {:error, {:sensitivity_blocked, :destination_disallowed}}
  end

  setup do
    :persistent_term.put(Log, self())
    put_env(:arbor_capabilities, :event_log_adapter, Log)
    put_env(:arbor_llm, :sensitivity_policy, AI)

    previous = :persistent_term.get({Client, :default_client}, nil)
    Client.set_default_client(Client.new(adapters: %{"openai" => Adapter}))

    on_exit(fn ->
      if previous,
        do: :persistent_term.put({Client, :default_client}, previous),
        else: Client.clear_default_client()
    end)
  end

  test "security regression: each way to ask a model stores its refusal under the agent" do
    for ask <- [
          &AI.generate_text/2,
          &AI.stream_text/2,
          &AI.generate_text_with_tools/2
        ] do
      opts = [sensitivity: :restricted, system_prompt: "Answer."] ++ @cloud
      assert {:error, {:sensitivity_blocked, reason}} = ask.("Ordinary words", opts)
      assert stored() == [{@agent, @uri, inspect({:sensitivity_blocked, reason})}]
    end
  end

  test "security regression: the owner of the content is named and gives no rights" do
    put_env(:arbor_ai, :_test_acp_adapter_pool_mod, Cli)
    put_env(:arbor_ai, :_test_acp_adapter_session_mod, Cli)
    client = Client.new(adapters: %{"acp" => Acp, "openai" => Adapter})
    Client.set_default_client(client)

    # `generate_text/2` and `stream_text/2` keep a client of their own.
    previous = :persistent_term.get({UnifiedBridge, :client}, nil)
    on_exit(fn -> :persistent_term.put({UnifiedBridge, :client}, previous) end)
    :persistent_term.put({UnifiedBridge, :client}, client)

    owned = [content_owner: @agent, system_prompt: "Answer."]

    for ask <- [
          &AI.generate_text/2,
          &AI.stream_text/2,
          &AI.generate_text_with_tools/2
        ] do
      refused = [provider: :openai, model: "gpt-4o-mini", sensitivity: :restricted]
      assert {:error, {:sensitivity_blocked, _reason}} = ask.("Ordinary words", refused ++ owned)
      assert [{@agent, @uri, _reason}] = stored()
    end

    # A session with an owner gets the tools of this agent and may do what it may.
    for ask <- [&AI.generate_text/2, &AI.generate_text_with_tools/2] do
      cli = [provider: :acp, model: "sonnet", sensitivity: :public]
      assert {:ok, %{text: "In short"}} = ask.("Ordinary words", cli ++ owned)
      assert_received {:checkout, opts}
      refute Keyword.has_key?(opts, :agent_id)
      refute Keyword.has_key?(opts, :content_owner)

      assert {:ok, _} = ask.("Ordinary words", [agent_id: @agent] ++ cli ++ owned)
      assert_received {:checkout, opts}
      assert opts[:agent_id] == @agent
    end
  end

  test "security regression: a refused prompt for a coding agent is stored under its owner" do
    if Process.whereis(SessionRegistry) == nil, do: start_supervised!(SessionRegistry)
    session = start_supervised!({Agent, fn -> nil end})

    {:ok, %{worker_session_id: id}} =
      SessionRegistry.register(%{
        session_pid: session,
        session_module: RefusingSession,
        provider: :claude,
        model: nil,
        session_id: "session_sensitivity_record",
        status: "ready",
        pooled: false,
        return_to_pool: false,
        task_id: "task_sensitivity_record",
        principal_id: @agent
      })

    assert {:ok, _} = AI.acp_managed_send_message(id, "Ordinary words")
    assert stored() == []

    # The caller cannot name somebody else.
    assert {:error, {:sensitivity_blocked, _}} =
             AI.acp_managed_send_message(id, "The plan", principal_id: "agent_other")

    assert stored() == [{@agent, @uri, "{:sensitivity_blocked, :destination_disallowed}"}]
  end

  test "names out of the request do not get into the record" do
    :ok = AI.record_sensitivity_refusal(@agent, {:sensitivity_blocked, "gpt may not see it"})
    assert stored() == [{@agent, @uri, "{:sensitivity_blocked, :policy_denied}"}]

    :ok = AI.record_sensitivity_refusal(nil, {:sensitivity_blocked, :invalid})
    assert stored() == [{"system", @uri, "{:sensitivity_blocked, :invalid}"}]
  end

  test "a refusal after the person added something is stored, and nothing but refusals is" do
    refused = {:sensitivity_blocked, :destination_disallowed}
    :ok = AI.record_sensitivity_refusal(@agent, {:steering_delivery_ambiguous, refused})
    assert stored() == [{@agent, @uri, inspect(refused)}]

    for reason <- [:timeout, {:egress_blocked, :external_provider, :hostile}, nil] do
      :ok = AI.record_sensitivity_refusal(@agent, reason)
      :ok = AI.record_sensitivity_refusal(@agent, {:steering_delivery_ambiguous, reason})
    end

    assert stored() == []
  end

  defp stored do
    receive do
      {:stored, :authorization_denied, data} ->
        [{data.principal_id, data.resource_uri, data.reason} | stored()]
    after
      0 -> []
    end
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
