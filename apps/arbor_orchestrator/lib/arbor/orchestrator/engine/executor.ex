defmodule Arbor.Orchestrator.Engine.Executor.AuthorizationProbe do
  @moduledoc false

  use Arbor.Orchestrator.Middleware

  alias Arbor.Orchestrator.Engine.Outcome
  alias Arbor.Orchestrator.Middleware.Token

  @marker "cached-node-authorization-validated"

  @impl true
  def before_node(token) do
    Token.halt(token, @marker, %Outcome{status: :success, notes: @marker})
  end

  def authorized?(%Outcome{status: :success, notes: @marker}), do: true
  def authorized?(_outcome), do: false
end

defmodule Arbor.Orchestrator.Engine.Executor do
  @moduledoc """
  Execution and retry logic for the pipeline engine.

  Handles node execution with configurable retry policies, backoff strategies,
  and exception-based retry decisions.
  """

  require Logger

  alias Arbor.Orchestrator.Engine.{Authorization, Backoff, Outcome, Placement}
  alias Arbor.Orchestrator.Engine.Executor.AuthorizationProbe
  alias Arbor.Orchestrator.Event
  alias Arbor.Orchestrator.EventEmitter
  alias Arbor.Orchestrator.Handlers.{ComputeHandler, LlmHandler}
  alias Arbor.Orchestrator.Handlers.Registry

  import Arbor.Orchestrator.Handlers.Helpers

  # --- Execution with retry ---

  @doc false
  def execute_with_retry(node, context, graph, retries, opts) do
    {handler, node} = resolve_handler(node)
    execute_with_retry(handler, node, context, graph, retries, opts)
  end

  @doc false
  def execute_with_retry(handler, node, context, graph, retries, opts) do
    case resolve_placement(node, opts, handler) do
      {:remote, target_node, handler} ->
        # Execute on remote node — placement resolution succeeded
        outcome = Placement.remote_execute(target_node, handler, node, context, graph, opts)
        {outcome, retries}

      :local ->
        # Normal local execution path
        do_local_execute_with_retry(handler, node, context, graph, retries, opts)

      {:error, reason} ->
        # Placement resolution failed
        outcome = %Outcome{
          status: :fail,
          failure_reason: "placement failed: #{inspect(reason)}"
        }

        {outcome, retries}
    end
  end

  @doc false
  def authorize_cached(handler, node, context, graph, opts) do
    middleware = Keyword.get(opts, :middleware, []) |> List.wrap()

    # Chain.build/3 prepends every mandatory middleware before Engine-provided
    # middleware. The probe therefore halts only after all mandatory before-node
    # gates, including canonical action capability derivation, have passed.
    opts = Keyword.put(opts, :middleware, [AuthorizationProbe | middleware])

    case Authorization.authorize_and_execute(handler, node, context, graph, opts) do
      %Outcome{} = outcome ->
        if AuthorizationProbe.authorized?(outcome),
          do: :ok,
          else: {:error, cached_authorization_failure(outcome)}

      other ->
        {:error, "cached authorization returned invalid result: #{inspect(other)}"}
    end
  rescue
    exception ->
      {:error, "cached authorization raised: #{Exception.message(exception)}"}
  catch
    kind, reason ->
      {:error, "cached authorization #{kind}: #{inspect(reason)}"}
  end

  defp resolve_placement(node, opts, handler) do
    placement_str = node.placement || Map.get(node.attrs, "placement")

    case Placement.parse(placement_str) do
      nil ->
        :local

      parsed ->
        if authorized_explicit_remote?(parsed, opts) do
          {:error, :authorized_remote_placement_requires_signed_lease}
        else
          resolve_parsed_placement(parsed, node, opts, handler)
        end
    end
  end

  defp cached_authorization_failure(%Outcome{failure_reason: reason})
       when is_binary(reason) and reason != "",
       do: reason

  defp cached_authorization_failure(%Outcome{} = outcome),
    do: "cached authorization denied: #{inspect(outcome)}"

  defp resolve_parsed_placement(parsed, node, opts, handler) do
    case Placement.resolve(parsed) do
      nil ->
        :local

      {:ok, target_node} ->
        if target_node == Node.self() do
          :local
        else
          if Keyword.get(opts, :authorization, false) do
            {:error, :authorized_remote_placement_requires_signed_lease}
          else
            resolve_remote_handler(target_node, node, handler)
          end
        end

      {:error, {:placement_peer_denied, _peer} = reason} ->
        # A peer-policy denial is never downgraded to local execution, even
        # without placement_required: that would silently change where code runs.
        {:error, reason}

      {:error, reason} ->
        if Keyword.get(opts, :placement_required, false) do
          {:error, reason}
        else
          Logger.warning(
            "Placement: node #{node.id} failed to resolve (#{inspect(reason)}), executing locally"
          )

          :local
        end
    end
  end

  defp resolve_remote_handler(target_node, node, handler) do
    if is_atom(handler) do
      {:remote, target_node, handler}
    else
      Logger.warning(
        "Placement: node #{node.id} resolved to #{target_node} but handler " <>
          "is a function — functions can't be RPC'd. Executing locally."
      )

      :local
    end
  end

  defp authorized_explicit_remote?(parsed, opts) do
    Keyword.get(opts, :authorization, false) and
      (Map.get(parsed, :node) not in [nil, Node.self()] or
         present_remote_node_string?(Map.get(parsed, :node_str)))
  end

  defp present_remote_node_string?(nil), do: false

  defp present_remote_node_string?(node_string) when is_binary(node_string) do
    node_string != Atom.to_string(Node.self())
  end

  defp do_local_execute_with_retry(handler, node, context, graph, retries, opts) do
    max_attempts = parse_max_attempts(node, graph)
    current_retry_count = parse_int(Map.get(retries, node.id, 0), 0)

    do_execute_with_retry(
      handler,
      node,
      context,
      graph,
      retries,
      opts,
      current_retry_count + 1,
      max_attempts
    )
  end

  defp do_execute_with_retry(handler, node, context, graph, retries, opts, attempt, max_attempts) do
    outcome = Authorization.authorize_and_execute(handler, node, context, graph, opts)

    case outcome.status do
      status when status in [:success, :partial_success] ->
        handle_success(outcome, node, retries, opts, status)

      status when status in [:retry, :fail] ->
        handle_retry_or_fail(
          outcome,
          status,
          handler,
          node,
          context,
          graph,
          retries,
          opts,
          attempt,
          max_attempts
        )

      :skipped ->
        handle_skipped(outcome, node, retries, opts)
    end
  rescue
    exception ->
      handle_exception(
        exception,
        handler,
        node,
        context,
        graph,
        retries,
        opts,
        attempt,
        max_attempts
      )
  end

  defp handle_success(outcome, node, retries, opts, status) do
    duration_ms =
      System.monotonic_time(:millisecond) - Keyword.get(opts, :stage_started_at, 0)

    # Carry the per-node outcome detail on the event so it's durably queryable
    # via the EventLog/Historian — not just in the on-disk status.json dump. The
    # event persist boundary sanitizes non-JSON terms, so pass the raw fields.
    emit(
      opts,
      Event.stage_completed(node.id, status,
        duration_ms: duration_ms,
        context_updates: outcome.context_updates,
        notes: outcome.notes
      )
    )

    {outcome, Map.delete(retries, node.id)}
  end

  defp handle_skipped(outcome, node, retries, opts) do
    duration_ms =
      System.monotonic_time(:millisecond) - Keyword.get(opts, :stage_started_at, 0)

    emit(opts, Event.stage_completed(node.id, :skipped, duration_ms: duration_ms))

    {outcome, retries}
  end

  defp handle_retry_or_fail(
         outcome,
         status,
         handler,
         node,
         context,
         graph,
         retries,
         opts,
         attempt,
         max_attempts
       ) do
    if attempt < max_attempts and not trusted_probe_refusal?(handler, node, outcome) do
      delay = retry_delay_ms(node, graph, attempt, opts)

      if status == :fail do
        emit(
          opts,
          Event.stage_failed(node.id, outcome.failure_reason || "stage failed", will_retry: true)
        )
      end

      emit(opts, Event.stage_retrying(node.id, attempt, delay))

      sleep(opts, delay)

      retries = Map.put(retries, node.id, attempt)

      do_execute_with_retry(
        handler,
        node,
        context,
        graph,
        retries,
        opts,
        attempt + 1,
        max_attempts
      )
    else
      terminal_outcome = build_terminal_outcome(outcome, status, node)
      emit_stage_terminal(opts, node.id, terminal_outcome)
      {terminal_outcome, retries}
    end
  end

  defp trusted_probe_refusal?(ComputeHandler, node, %Outcome{status: :fail} = outcome) do
    Outcome.probe_session_unavailable?(outcome) and
      ComputeHandler.execution_delegates(node) == {:ok, [{"compute:llm", LlmHandler}]}
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp trusted_probe_refusal?(_, _, _), do: false

  defp build_terminal_outcome(_outcome, :retry, node) do
    if truthy?(Map.get(node.attrs, "allow_partial", false)) do
      %Outcome{status: :partial_success, notes: "retries exhausted, partial accepted"}
    else
      %Outcome{status: :fail, failure_reason: "max retries exceeded"}
    end
  end

  defp build_terminal_outcome(outcome, :fail, _node), do: outcome

  defp handle_exception(
         exception,
         handler,
         node,
         context,
         graph,
         retries,
         opts,
         attempt,
         max_attempts
       ) do
    if should_retry_exception?(exception) and attempt < max_attempts do
      delay = retry_delay_ms(node, graph, attempt, opts)

      emit(opts, Event.stage_failed(node.id, Exception.message(exception), will_retry: true))
      emit(opts, Event.stage_retrying(node.id, attempt, delay))

      sleep(opts, delay)

      retries = Map.put(retries, node.id, attempt)

      do_execute_with_retry(
        handler,
        node,
        context,
        graph,
        retries,
        opts,
        attempt + 1,
        max_attempts
      )
    else
      outcome = %Outcome{status: :fail, failure_reason: Exception.message(exception)}

      duration_ms =
        System.monotonic_time(:millisecond) - Keyword.get(opts, :stage_started_at, 0)

      emit(
        opts,
        Event.stage_failed(node.id, Exception.message(exception),
          will_retry: false,
          duration_ms: duration_ms
        )
      )

      {outcome, retries}
    end
  end

  # Resolve once from executable attrs. A caller-supplied compiled graph may
  # contain a stale or forged handler_module; it is static-analysis output, not
  # runtime authority. The returned handler is carried through classification,
  # placement, authorization, and every retry without another registry lookup.
  @doc false
  def resolve_handler(node), do: Registry.resolve_with_attrs(node)

  defp emit_stage_terminal(opts, node_id, %Outcome{status: :fail, failure_reason: reason}) do
    duration_ms = System.monotonic_time(:millisecond) - Keyword.get(opts, :stage_started_at, 0)
    emit(opts, Event.stage_failed(node_id, reason, will_retry: false, duration_ms: duration_ms))
  end

  defp emit_stage_terminal(opts, node_id, %Outcome{status: status}) do
    duration_ms = System.monotonic_time(:millisecond) - Keyword.get(opts, :stage_started_at, 0)
    emit(opts, Event.stage_completed(node_id, status, duration_ms: duration_ms))
  end

  @doc false
  def should_retry_exception?(exception) do
    message =
      exception
      |> Exception.message()
      |> String.downcase()

    cond do
      String.contains?(message, "timeout") -> true
      String.contains?(message, "timed out") -> true
      String.contains?(message, "network") -> true
      String.contains?(message, "connection") -> true
      String.contains?(message, "rate limit") -> true
      String.contains?(message, "429") -> true
      String.contains?(message, "5xx") -> true
      String.contains?(message, "server error") -> true
      String.contains?(message, "401") -> false
      String.contains?(message, "403") -> false
      String.contains?(message, "400") -> false
      String.contains?(message, "validation") -> false
      true -> false
    end
  end

  # --- Retry delay and policy helpers ---

  def retry_delay_ms(node, graph, attempt, opts) do
    profile = retry_profile(node, graph)

    initial_delay =
      parse_int(Map.get(node.attrs, "retry_initial_delay_ms"), profile.initial_delay_ms)

    factor = parse_float(Map.get(node.attrs, "retry_backoff_factor"), profile.backoff_factor)
    max_delay = parse_int(Map.get(node.attrs, "retry_max_delay_ms"), profile.max_delay_ms)
    jitter? = parse_bool(Map.get(node.attrs, "retry_jitter"), profile.jitter)

    delay = trunc(initial_delay * :math.pow(factor, attempt - 1))
    delay = min(delay, max_delay)
    maybe_apply_jitter(delay, jitter?, opts)
  end

  defp maybe_apply_jitter(delay, false, _opts), do: delay
  defp maybe_apply_jitter(delay, _jitter, _opts) when delay <= 0, do: delay

  defp maybe_apply_jitter(delay, true, opts) do
    rand_fn = Keyword.get(opts, :rand_fn, &:rand.uniform/0)

    rand =
      rand_fn.()
      |> case do
        v when is_float(v) -> v
        v when is_integer(v) -> v / 1
        _ -> 0.5
      end
      |> min(1.0)
      |> max(0.0)

    jitter_factor = 0.5 + rand
    trunc(delay * jitter_factor)
  end

  def parse_max_attempts(node, graph) do
    cond do
      Map.has_key?(node.attrs, "max_retries") ->
        parse_int(Map.get(node.attrs, "max_retries"), 0) + 1

      Map.has_key?(graph.attrs, "default_max_retries") ->
        parse_int(Map.get(graph.attrs, "default_max_retries"), 0) + 1

      true ->
        retry_profile(node, graph).max_attempts
    end
  end

  defp parse_float(nil, default), do: default
  defp parse_float(value, _default) when is_float(value), do: value
  defp parse_float(value, _default) when is_integer(value), do: value / 1

  defp parse_float(value, default) when is_binary(value) do
    case Float.parse(value) do
      {parsed, _} -> parsed
      :error -> default
    end
  end

  defp parse_float(_, default), do: default

  defp parse_bool(nil, default), do: default
  defp parse_bool(value, _default) when is_boolean(value), do: value
  defp parse_bool("true", _default), do: true
  defp parse_bool("false", _default), do: false
  defp parse_bool(1, _default), do: true
  defp parse_bool(0, _default), do: false
  defp parse_bool(_, default), do: default

  defp retry_profile(node, graph) do
    preset_name =
      Map.get(node.attrs, "retry_policy", Map.get(graph.attrs, "retry_policy", "none"))
      |> to_string()

    Backoff.from_string(preset_name)
  end

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(1), do: true
  defp truthy?(_), do: false

  defp emit(opts, event) do
    pipeline_id = Keyword.get(opts, :pipeline_id, :all)
    EventEmitter.emit(pipeline_id, event, opts)
  end

  defp sleep(opts, delay_ms) do
    sleep_fn = Keyword.get(opts, :sleep_fn, fn ms -> Process.sleep(ms) end)
    sleep_fn.(delay_ms)
  end
end
