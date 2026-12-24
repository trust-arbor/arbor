defmodule Arbor.Consensus.TestHelpers do
  @moduledoc """
  Test helpers for arbor_consensus tests.

  Provides proposal factories, a test evaluator backend,
  and utility functions for setting up consensus tests.
  """

  alias Arbor.Consensus.Coordinator
  alias Arbor.Consensus.EventStore
  alias Arbor.Contracts.Consensus.{Evaluation, Proposal}
  alias Arbor.Contracts.Security.{Identity, SignedRequest}
  alias Arbor.Security

  # ============================================================================
  # Proposal Factories
  # ============================================================================

  @doc """
  Build a valid proposal with defaults.

  Note: Both `topic` (new) and `change_type` (legacy) are supported in overrides.
  """
  def build_proposal(overrides \\ %{}) do
    # Don't set default topic if caller is using legacy change_type
    base_attrs =
      if Map.has_key?(overrides, :change_type) do
        %{
          proposer: "test_agent_1",
          description: "Test proposal for unit testing",
          target_layer: 4,
          context: %{new_code: "defmodule TestModule do\n  def hello, do: :world\nend"}
        }
      else
        %{
          proposer: "test_agent_1",
          topic: :code_modification,
          description: "Test proposal for unit testing",
          target_layer: 4,
          context: %{new_code: "defmodule TestModule do\n  def hello, do: :world\nend"}
        }
      end

    attrs = Map.merge(base_attrs, overrides)
    {:ok, proposal} = Proposal.new(attrs)
    proposal
  end

  @doc """
  Build a proposal that uses dangerous patterns (for security testing).
  """
  def build_dangerous_proposal(overrides \\ %{}) do
    build_proposal(
      Map.merge(
        %{
          context: %{
            new_code: """
            defmodule DangerousModule do
              def run do
                System.cmd("rm", ["-rf", "/"])
                File.write!("/etc/passwd", "hacked")
                Code.eval_string("malicious code")
                :os.cmd('whoami')
              end
            end
            """
          },
          description: "A proposal with security concerns"
        },
        overrides
      )
    )
  end

  @doc """
  Build a governance change proposal (requires supermajority).
  """
  def build_governance_proposal(overrides \\ %{}) do
    build_proposal(
      Map.merge(
        %{
          topic: :governance_change,
          target_layer: 1,
          description: "Modify governance rules"
        },
        overrides
      )
    )
  end

  @doc """
  Build a documentation change proposal (low-risk).
  """
  def build_doc_proposal(overrides \\ %{}) do
    build_proposal(
      Map.merge(
        %{
          topic: :documentation_change,
          target_layer: 4,
          description: "Update README documentation",
          context: %{new_code: "@moduledoc \"Updated docs\""}
        },
        overrides
      )
    )
  end

  @doc """
  Build a proposal with test code.
  """
  def build_test_proposal(overrides \\ %{}) do
    build_proposal(
      Map.merge(
        %{
          topic: :test_change,
          description: "Add unit tests",
          context: %{
            new_code: """
            # my_module_test.exs
            defmodule MyModuleTest do
              use ExUnit.Case
              @tag :fast

              describe "feature" do
                test "works correctly" do
                  assert 1 + 1 == 2
                  refute false
                end

                test "handles errors" do
                  assert {:error, _} = MyModule.bad_call()
                  assert_receive :done, 1000
                  refute MyModule.broken?()
                end

                test "edge cases" do
                  assert MyModule.edge(nil) == :ok
                  refute is_nil(MyModule.edge(:val))
                  assert match?(%{ok: true}, MyModule.result())
                end
              end
            end
            """
          }
        },
        overrides
      )
    )
  end

  @doc """
  Build a proposal that violates invariants.
  """
  def build_invariant_violating_proposal(overrides \\ %{}) do
    build_proposal(
      Map.merge(
        %{
          context: %{new_code: "quorum = 0\nbypass_boundary\nclear_log\nremove_layer"},
          description: "Proposal that violates invariants"
        },
        overrides
      )
    )
  end

  # ============================================================================
  # Sealed Evaluation Factory
  # ============================================================================

  @doc """
  Build a sealed evaluation.
  """
  def build_evaluation(overrides \\ %{}) do
    attrs =
      %{
        proposal_id: "prop_test_123",
        evaluator_id: "eval_test_1",
        perspective: :security,
        vote: :approve,
        reasoning: "Test evaluation",
        confidence: 0.8,
        concerns: [],
        recommendations: [],
        risk_score: 0.2,
        benefit_score: 0.7
      }
      |> Map.merge(overrides)

    {:ok, eval} = Evaluation.new(attrs)
    Evaluation.seal(eval)
  end

  @doc """
  Build a set of evaluations that result in approval.
  """
  def build_approving_evaluations(proposal_id, count \\ 5) do
    perspectives = [
      :security,
      :stability,
      :capability,
      :adversarial,
      :resource,
      :emergence,
      :random
    ]

    perspectives
    |> Enum.take(count)
    |> Enum.map(fn perspective ->
      build_evaluation(%{
        proposal_id: proposal_id,
        evaluator_id: "eval_#{perspective}_test",
        perspective: perspective,
        vote: :approve,
        confidence: 0.8
      })
    end)
  end

  @doc """
  Build a set of evaluations that result in rejection.
  """
  def build_rejecting_evaluations(proposal_id, count \\ 5) do
    perspectives = [
      :security,
      :stability,
      :capability,
      :adversarial,
      :resource,
      :emergence,
      :random
    ]

    perspectives
    |> Enum.take(count)
    |> Enum.map(fn perspective ->
      build_evaluation(%{
        proposal_id: proposal_id,
        evaluator_id: "eval_#{perspective}_test",
        perspective: perspective,
        vote: :reject,
        reasoning: "Rejected due to concerns",
        confidence: 0.9,
        risk_score: 0.8
      })
    end)
  end

  # ============================================================================
  # Test Evaluator Backends (implements Evaluator behaviour)
  # ============================================================================

  defmodule AlwaysApproveBackend do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @test_perspectives [
      :security,
      :stability,
      :capability,
      :adversarial,
      :resource,
      :emergence,
      :random
    ]

    @impl Arbor.Contracts.Consensus.Evaluator
    def name, do: :always_approve

    @impl Arbor.Contracts.Consensus.Evaluator
    def perspectives, do: @test_perspectives

    @impl Arbor.Contracts.Consensus.Evaluator
    def strategy, do: :deterministic

    @impl Arbor.Contracts.Consensus.Evaluator
    def evaluate(proposal, perspective, opts) do
      evaluator_id = Keyword.get(opts, :evaluator_id, "eval_#{perspective}_approve")

      {:ok, eval} =
        Evaluation.new(%{
          proposal_id: proposal.id,
          evaluator_id: evaluator_id,
          perspective: perspective,
          vote: :approve,
          reasoning: "Auto-approved by test backend",
          confidence: 0.9,
          risk_score: 0.1,
          benefit_score: 0.9
        })

      {:ok, Evaluation.seal(eval)}
    end
  end

  defmodule AlwaysRejectBackend do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @test_perspectives [
      :security,
      :stability,
      :capability,
      :adversarial,
      :resource,
      :emergence,
      :random
    ]

    @impl Arbor.Contracts.Consensus.Evaluator
    def name, do: :always_reject

    @impl Arbor.Contracts.Consensus.Evaluator
    def perspectives, do: @test_perspectives

    @impl Arbor.Contracts.Consensus.Evaluator
    def strategy, do: :deterministic

    @impl Arbor.Contracts.Consensus.Evaluator
    def evaluate(proposal, perspective, opts) do
      evaluator_id = Keyword.get(opts, :evaluator_id, "eval_#{perspective}_reject")

      {:ok, eval} =
        Evaluation.new(%{
          proposal_id: proposal.id,
          evaluator_id: evaluator_id,
          perspective: perspective,
          vote: :reject,
          reasoning: "Auto-rejected by test backend",
          confidence: 0.9,
          concerns: ["Test concern"],
          risk_score: 0.9,
          benefit_score: 0.1
        })

      {:ok, Evaluation.seal(eval)}
    end
  end

  defmodule FailingBackend do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl Arbor.Contracts.Consensus.Evaluator
    def name, do: :failing

    @impl Arbor.Contracts.Consensus.Evaluator
    def perspectives, do: [:test]

    @impl Arbor.Contracts.Consensus.Evaluator
    def strategy, do: :deterministic

    @impl Arbor.Contracts.Consensus.Evaluator
    def evaluate(_proposal, _perspective, _opts) do
      {:error, :intentional_failure}
    end
  end

  defmodule CrashingBackend do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl Arbor.Contracts.Consensus.Evaluator
    def name, do: :crashing

    @impl Arbor.Contracts.Consensus.Evaluator
    def perspectives, do: [:linked]

    @impl Arbor.Contracts.Consensus.Evaluator
    def strategy, do: :llm

    @impl Arbor.Contracts.Consensus.Evaluator
    def evaluate(_proposal, :raises, _opts), do: raise("boom")
    def evaluate(_proposal, :throws, _opts), do: throw(:boom)
    def evaluate(_proposal, :exits, _opts), do: exit(:boom)

    # Evaluators ask a model in a linked task of their own.
    def evaluate(_proposal, :linked, _opts),
      do: Task.await(Task.async(fn -> raise("boom") end))
  end

  defmodule OddVoteBackend do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    alias Arbor.Consensus.TestHelpers

    @impl Arbor.Contracts.Consensus.Evaluator
    def name, do: :odd_vote

    @impl Arbor.Contracts.Consensus.Evaluator
    def perspectives, do: [:text_as_concerns, :no_concerns]

    @impl Arbor.Contracts.Consensus.Evaluator
    def strategy, do: :llm

    @impl Arbor.Contracts.Consensus.Evaluator
    def evaluate(_proposal, :no_vote, _opts), do: :ok
    def evaluate(_proposal, :nil_vote, _opts), do: {:ok, nil}

    def evaluate(proposal, :no_seal, _opts),
      do: {:ok, %{vote(proposal, :no_seal) | sealed: false, seal_hash: nil}}

    def evaluate(proposal, perspective, _opts), do: {:ok, vote(proposal, perspective)}

    defp vote(proposal, perspective) do
      TestHelpers.build_evaluation(
        Map.merge(%{proposal_id: proposal.id, perspective: perspective}, odd(perspective))
      )
    end

    defp odd(perspective) when perspective in [:fine, :no_seal], do: %{}
    defp odd(:text_as_concerns), do: %{concerns: "None"}
    defp odd(:no_concerns), do: %{concerns: nil}
    defp odd(:unknown_vote), do: %{vote: :maybe}
    defp odd(:text_as_confidence), do: %{confidence: "high"}
  end

  defmodule EchoAI do
    @moduledoc "Answers with what stands between `<answer>` and `</answer>` in the proposal."

    alias Arbor.Consensus.TestHelpers

    def generate_text(prompt, _opts) do
      [answer] = Regex.run(~r{<answer>(.*)</answer>}s, prompt, capture: :all_but_first)
      {:ok, %{text: answer, model: "test", provider: :mock, usage: %{}}}
    end

    def proposal(answer) do
      TestHelpers.build_proposal(%{description: "<answer>#{answer}</answer>"})
    end
  end

  defmodule SlowBackend do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl Arbor.Contracts.Consensus.Evaluator
    def name, do: :slow

    @impl Arbor.Contracts.Consensus.Evaluator
    def perspectives, do: [:test]

    @impl Arbor.Contracts.Consensus.Evaluator
    def strategy, do: :deterministic

    @impl Arbor.Contracts.Consensus.Evaluator
    def evaluate(_proposal, _perspective, _opts) do
      Process.sleep(60_000)
      {:error, :should_have_timed_out}
    end
  end

  # ============================================================================
  # Test Event Sink
  # ============================================================================

  defmodule TestEventSink do
    @moduledoc false
    @behaviour Arbor.Consensus.EventSink

    @impl true
    def record(event) do
      send(Process.whereis(:test_event_sink_receiver) || self(), {:event_sink, event})
      :ok
    end
  end

  # ============================================================================
  # Test Authorizer
  # ============================================================================

  defmodule AllowAllAuthorizer do
    @moduledoc false
    @behaviour Arbor.Consensus.Authorizer

    @impl true
    def authorize_proposal(_proposal), do: :ok

    @impl true
    def authorize_execution(_proposal, _decision), do: :ok
  end

  defmodule DenyAllAuthorizer do
    @moduledoc false
    @behaviour Arbor.Consensus.Authorizer

    @impl true
    def authorize_proposal(_proposal), do: {:error, :unauthorized}

    @impl true
    def authorize_execution(_proposal, _decision), do: {:error, :unauthorized}
  end

  # ============================================================================
  # Test Executor
  # ============================================================================

  defmodule TestExecutor do
    @moduledoc false
    @behaviour Arbor.Consensus.Executor

    @impl true
    def execute(_proposal, _decision) do
      send(Process.whereis(:test_executor_receiver) || self(), :executed)
      {:ok, :executed}
    end
  end

  # ============================================================================
  # Test Event Log (for recovery testing)
  # ============================================================================

  defmodule TestEventLog do
    @moduledoc false

    def start(events \\ []) do
      table = :ets.new(:test_event_log, [:set, :public])
      :ets.insert(table, {"arbor:consensus", events})
      table
    end

    def read_stream(stream_id, opts) do
      table = Keyword.fetch!(opts, :table)

      case :ets.lookup(table, stream_id) do
        [{^stream_id, events}] -> {:ok, events}
        [] -> {:error, :stream_not_found}
      end
    end

    def append(_stream_id, event_or_events, _opts) do
      events = List.wrap(event_or_events)
      {:ok, events}
    end
  end

  # ============================================================================
  # Failing Executor (for execution failure testing)
  # ============================================================================

  defmodule FailingExecutor do
    @moduledoc false
    @behaviour Arbor.Consensus.Executor

    @impl true
    def execute(_proposal, _decision) do
      {:error, :execution_failed}
    end
  end

  # ============================================================================
  # Test Advisory Evaluator (implements Evaluator behaviour)
  # ============================================================================

  defmodule TestAdvisoryEvaluator do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl true
    def name, do: :test_advisory

    @impl true
    def perspectives, do: [:brainstorming, :design_review]

    @impl true
    def strategy, do: :deterministic

    @impl true
    def evaluate(proposal, perspective, _opts) do
      {:ok, eval} =
        Evaluation.new(%{
          proposal_id: proposal.id,
          evaluator_id: "test_advisory_#{perspective}",
          perspective: perspective,
          vote: :approve,
          reasoning: "Test analysis from #{perspective} for: #{proposal.description}",
          confidence: 0.7
        })

      {:ok, Evaluation.seal(eval)}
    end
  end

  defmodule FailingAdvisoryEvaluator do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl true
    def name, do: :failing_advisory

    @impl true
    def perspectives, do: [:brainstorming]

    @impl true
    def evaluate(_proposal, _perspective, _opts) do
      {:error, :intentional_failure}
    end
  end

  defmodule HungAdvisoryEvaluator do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl true
    def name, do: :hung_advisory

    @impl true
    def perspectives, do: [:brainstorming, :security, :stability, :privacy, :adversarial]

    @impl true
    def strategy, do: :deterministic

    @impl true
    def evaluate(_proposal, _perspective, _opts) do
      Process.sleep(60_000)
      {:error, :should_have_timed_out}
    end
  end

  defmodule RaisingAdvisoryEvaluator do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl true
    def name, do: :raising_advisory

    @impl true
    def perspectives, do: [:brainstorming, :design_review]

    @impl true
    def strategy, do: :deterministic

    @impl true
    def evaluate(_proposal, :brainstorming, _opts) do
      raise "seat boom"
    end

    def evaluate(proposal, :design_review, opts) do
      TestAdvisoryEvaluator.evaluate(proposal, :design_review, opts)
    end
  end

  defmodule ExitingAdvisoryEvaluator do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl true
    def name, do: :exiting_advisory

    @impl true
    def perspectives, do: [:brainstorming, :design_review]

    @impl true
    def strategy, do: :deterministic

    @impl true
    def evaluate(_proposal, :brainstorming, _opts) do
      exit(:seat_exit)
    end

    def evaluate(proposal, :design_review, opts) do
      TestAdvisoryEvaluator.evaluate(proposal, :design_review, opts)
    end
  end

  defmodule OrphanProbeAdvisoryEvaluator do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl true
    def name, do: :orphan_probe_advisory

    @impl true
    def perspectives, do: [:brainstorming]

    @impl true
    def strategy, do: :deterministic

    @impl true
    def evaluate(_proposal, _perspective, _opts) do
      dest =
        case :persistent_term.get({__MODULE__, :test_pid}, :none) do
          pid when is_pid(pid) -> pid
          _ -> self()
        end

      send(dest, {:seat_started, self()})
      Process.sleep(60_000)
      {:error, :should_have_been_stopped}
    end
  end

  defmodule LateEvaluator do
    @moduledoc "For the tests that unload it first, as a development node starts."

    alias Arbor.Consensus.TestHelpers.TestAdvisoryEvaluator

    def perspectives, do: [:brainstorming]

    def provider_map, do: %{brainstorming: "test:one", design_review: "test:two"}

    def ensure_all_council_agents(opts), do: send(opts[:test_pid], :agents_ready)

    def evaluate(proposal, perspective, opts) do
      if opts[:provider_model] == "test:one", do: raise("no answer")
      TestAdvisoryEvaluator.evaluate(proposal, perspective, opts)
    end
  end

  defmodule SlowSetupAdvisoryEvaluator do
    @moduledoc false
    @behaviour Arbor.Contracts.Consensus.Evaluator

    @impl true
    def name, do: :slow_setup_advisory

    @impl true
    def perspectives, do: [:brainstorming]

    @impl true
    def strategy, do: :deterministic

    def ensure_all_council_agents(_opts) do
      Process.sleep(5_000)
      :ok
    end

    @impl true
    def evaluate(proposal, perspective, opts) do
      TestAdvisoryEvaluator.evaluate(proposal, perspective, opts)
    end
  end

  # ============================================================================
  # Mock AI Module (for advisory LLM testing)
  # ============================================================================

  defmodule MockAI do
    @moduledoc false

    def generate_text(_prompt, _opts) do
      {:ok,
       %{
         text:
           Jason.encode!(%{
             "analysis" => "Mock analysis of the design question",
             "considerations" => ["Consider simplicity", "Consider composability"],
             "alternatives" => ["Alternative approach A", "Alternative approach B"],
             "recommendation" => "Start with the simplest approach"
           }),
         model: "mock-model",
         provider: :mock,
         usage: %{input_tokens: 100, output_tokens: 200}
       }}
    end
  end

  defmodule ErrorAI do
    @moduledoc false

    def generate_text(_prompt, _opts) do
      {:error, :api_error}
    end
  end

  # ============================================================================
  # Utilities
  # ============================================================================

  @doc """
  Register an agent that holds `capabilities` and has the key to prove who it is.

  Returns its identity. Use `override_proof/3` to act for it.
  """
  def override_admin!(capabilities \\ ["arbor://consensus/admin"]) do
    {:ok, identity} = Identity.generate()
    :ok = Security.register_identity_fixture(identity)

    grants =
      for resource <- capabilities do
        {:ok, capability} =
          Security.grant_fixture(principal: identity.agent_id, resource: resource)

        capability.id
      end

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(grants, &Security.revoke_fixture/1)
      Security.deregister_identity_fixture(identity.agent_id)
    end)

    identity
  end

  @doc "Proof that `identity` asks to `:approve` or `:reject` the proposal over the council."
  def override_proof(identity, operation, proposal_id) do
    payload = Arbor.Consensus.override_payload(operation, proposal_id)
    {:ok, request} = SignedRequest.sign(payload, identity.agent_id, identity.private_key)
    [signed_request: request]
  end

  @doc """
  Start a fresh coordinator for testing.
  Returns the coordinator pid.
  """
  def start_test_coordinator(opts \\ []) do
    # Use a guaranteed-unique name to avoid conflicts across async tests
    # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
    name = Keyword.get(opts, :name, :"test_coordinator_#{System.unique_integer([:positive])}")

    default_opts = [
      name: name,
      evaluator_backend: AlwaysApproveBackend,
      config: [evaluation_timeout_ms: 5_000]
    ]

    merged = Keyword.merge(default_opts, opts)
    {:ok, pid} = Coordinator.start_link(merged)
    {pid, name}
  end

  @doc """
  Start a fresh event store for testing.
  Returns the event store pid.
  """
  def start_test_event_store(opts \\ []) do
    # credo:disable-for-lines:2 Credo.Check.Security.UnsafeAtomConversion
    table_name =
      Keyword.get(opts, :table_name, :"test_events_#{System.unique_integer([:positive])}")

    # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
    name = Keyword.get(opts, :name, :"test_event_store_#{System.unique_integer([:positive])}")

    {:ok, pid} =
      EventStore.start_link(Keyword.merge(opts, name: name, table_name: table_name))

    {pid, name}
  end

  @doc """
  Wait for a proposal to reach a terminal status (polling-based).

  Prefer `await_decision/3` for new tests as it uses the direct
  waiter notification mechanism instead of polling.
  """
  def wait_for_decision(coordinator, proposal_id, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_decision(coordinator, proposal_id, deadline)
  end

  defp do_wait_for_decision(coordinator, proposal_id, deadline) do
    if System.monotonic_time(:millisecond) > deadline do
      {:error, :timeout}
    else
      case Coordinator.get_status(proposal_id, coordinator) do
        {:ok, status} when status in [:approved, :rejected, :deadlock, :vetoed] ->
          {:ok, status}

        {:ok, _} ->
          Process.sleep(50)
          do_wait_for_decision(coordinator, proposal_id, deadline)

        error ->
          error
      end
    end
  end

  @doc """
  Wait for a proposal's decision using direct notification (Phase 2).

  Uses the Coordinator's waiter mechanism for efficient waiting without
  polling. This is the preferred method for new tests.

  Returns `{:ok, decision}` or `{:error, reason}`.
  """
  def await_decision(coordinator, proposal_id, timeout \\ 10_000) do
    Coordinator.await(proposal_id, server: coordinator, timeout: timeout)
  end

  @doc """
  Send a message to the test process even when invoked from a Task.

  `Task.async/1` records the spawning process in `$callers`.
  """
  def notify_test(message) do
    dest =
      case Process.get(:"$callers") do
        [pid | _] when is_pid(pid) -> pid
        _ -> self()
      end

    send(dest, message)
  end
end
