defmodule Arbor.LLM.Dispatcher do
  @moduledoc """
  Public port for host-selected LLM dispatch.

  A host implements `dispatch/2` and configures its implementation under
  `:arbor_llm, :llm_dispatcher`. Callers use this port without depending on
  that implementation. If the host has not configured a loaded module with
  `dispatch/2`, dispatch returns `{:error, :llm_dispatcher_unavailable}`.

  ## Opts shape

  The port passes options to the selected implementation unchanged.
  Implementations may support:

    * `:policy` — selection and fallback policy
    * `:callbacks` — streaming callbacks such as `:on_text_delta`,
      `:on_thinking_delta`, `:on_tool_call`, and `:on_usage`
    * `:client` — a prebuilt `Arbor.LLM.Client`
    * `:telemetry_metadata` — fields for emitted telemetry

  The selected implementation defines the meaning of these options and
  any additional keys.
  """

  alias Arbor.LLM.Config
  alias Arbor.LLM.Request
  alias Arbor.LLM.Response

  @doc """
  Dispatch a request through the implementation's selection + runtime
  resolution + (optional) fallback chain. Returns the response or an
  error.
  """
  @callback dispatch(Request.t(), keyword()) ::
              {:ok, Response.t()} | {:error, term()}

  @doc """
  Resolve the configured dispatcher module from Application env.

  The host explicitly selects its implementation. Tests and alternate
  runtimes configure the same setting:

      Application.put_env(:arbor_llm, :llm_dispatcher, MyDispatcher)
  """
  @spec impl() :: module() | nil
  def impl, do: Config.dispatcher()

  @doc """
  Convenience wrapper that resolves the configured implementation and
  invokes its `dispatch/2`. Callers can use this directly instead of
  doing `impl().dispatch(request, opts)` themselves.

  The implementation is resolved at call time, so a caller has no
  compile-time dependency on it.
  """
  @spec dispatch(Request.t(), keyword()) :: {:ok, Response.t()} | {:error, term()}
  def dispatch(%Request{} = request, opts \\ []) do
    dispatcher = impl()

    if is_atom(dispatcher) and dispatcher not in [nil, true, false] and
         Code.ensure_loaded?(dispatcher) and function_exported?(dispatcher, :dispatch, 2) do
      apply(dispatcher, :dispatch, [request, opts])
    else
      {:error, :llm_dispatcher_unavailable}
    end
  end
end
