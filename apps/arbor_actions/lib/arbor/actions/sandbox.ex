defmodule Arbor.Actions.Sandbox do
  @moduledoc """
  Sandbox operations as Jido actions.

  This module provides Jido-compatible actions for creating and destroying
  sandboxed execution environments. Actions wrap the `Arbor.Sandbox` facade
  and provide proper observability through signals.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `Create` | Create a Docker sandbox environment |
  | `Destroy` | Destroy a sandbox environment |

  ## Examples

      # Create a sandbox (caller principal is the authorize_and_execute envelope)
      {:ok, result} = Arbor.Actions.authorize_and_execute(
        "agent_caller",
        Arbor.Actions.Sandbox.Create,
        %{agent_id: "agent_target", level: "limited"},
        %{agent_id: "agent_caller"}
      )
      result.sandbox_id  # => "sbx_abc123..."

      # Destroy a sandbox
      {:ok, result} = Arbor.Actions.authorize_and_execute(
        "agent_caller",
        Arbor.Actions.Sandbox.Destroy,
        %{sandbox_id: "sbx_abc123..."},
        %{agent_id: "agent_caller"}
      )

  ## Authorization

  When using `Arbor.Actions.authorize_and_execute/4`, the capability URI
  is `arbor://sandbox/create` or `arbor://sandbox/destroy`. Direct `run/2`
  requires `Arbor.Actions.authorized_principal/2` and never falls back to a
  truthy `context[:agent_id]` or the unauthenticated host
  `Arbor.Sandbox.create/destroy` APIs. Params `agent_id` is the *target*
  the sandbox is created for, not the caller.
  """

  defmodule Create do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Create a Docker sandbox environment.

    Wraps `Arbor.Sandbox.authorize_create/3` as a Jido action. Missing
    `Arbor.Actions.authorized_principal/2` fails closed — this surface
    never treats a truthy `context[:agent_id]` as caller authority and
    never calls the unauthenticated host `Arbor.Sandbox.create/2`.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID the sandbox is created for |
    | `level` | string | no | Sandbox level: pure, limited, full, container (default: limited) |
    | `base_path` | string | no | Base path for filesystem sandbox |
    | `timeout` | integer | no | Sandbox timeout in seconds |

    ## Returns

    - `sandbox_id` - The unique sandbox identifier
    - `agent_id` - The agent ID the sandbox was created for
    - `level` - The sandbox level
    - `status` - Status of the sandbox (always "created")
    """

    use Jido.Action,
      name: "sandbox_create",
      description: "Create a Docker sandbox environment for an agent",
      category: "sandbox",
      tags: ["sandbox", "docker", "isolation", "create"],
      schema: [
        agent_id: [
          type: :string,
          required: true,
          doc: "Agent ID the sandbox is created for"
        ],
        level: [
          type: {:in, ["pure", "limited", "full", "container"]},
          default: "limited",
          doc: "Sandbox level determining isolation restrictions"
        ],
        base_path: [
          type: :string,
          doc: "Base path for filesystem sandbox"
        ],
        timeout: [
          type: :integer,
          doc: "Sandbox timeout in seconds"
        ]
      ]

    alias Arbor.Actions
    alias Arbor.Common.SafeAtom

    @allowed_levels [:pure, :limited, :full, :container]

    @doc """
    Declares taint roles for Sandbox.Create parameters.

    Control parameters:
    - `level` - Sandbox level directly affects security restrictions

    Data parameters:
    - `agent_id` - Identifier, doesn't affect security restrictions
    - `base_path` - While a path, this is within sandbox constraints
    - `timeout` - Numeric timeout doesn't affect security
    """
    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{
        level: :control,
        agent_id: :data,
        base_path: :data,
        timeout: :data
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(%{agent_id: agent_id} = params, context) do
      ActionObservations.emit_started(__MODULE__, %{agent_id: agent_id})

      with {:ok, opts} <- build_opts(params, context),
           {:ok, sandbox} <- call_create(agent_id, opts, context) do
        result = %{
          sandbox_id: sandbox.id,
          agent_id: sandbox.agent_id,
          level: sandbox.level,
          status: "created"
        }

        ActionObservations.emit_completed(__MODULE__, %{
          sandbox_id: sandbox.id,
          agent_id: agent_id,
          level: sandbox.level
        })

        {:ok, result}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    rescue
      e ->
        reason = Exception.message(e)
        ActionObservations.emit_failed(__MODULE__, reason)
        {:error, format_error(reason)}
    end

    defp build_opts(params, context) do
      with {:ok, level} <- normalize_level(params[:level]) do
        # SECURITY (codex authz.sandbox-create-unbounded-options):
        #   * Do NOT forward a caller-supplied base_path. It flowed into
        #     File.mkdir_p, letting an agent create directories at arbitrary
        #     host paths. Agent-created sandboxes always use the default
        #     isolated root. (The internal Arbor.Sandbox.create/2 API still
        #     accepts base_path for trusted/system callers.)
        #   * Thread the CALLER's declared sandbox ceiling (max_level) so
        #     determine_level caps the requested :level (a low-isolation agent can
        #     no longer self-elevate to :full/:container).
        opts =
          []
          |> maybe_add(:level, level)
          |> maybe_add(:max_level, caller_max_level(context))
          |> maybe_add(:timeout, params[:timeout])

        {:ok, opts}
      end
    end

    # The caller's sandbox ceiling as a code-sandbox level. The agent's declared
    # `sandbox_level` is threaded in via the execution context (from its
    # executor); translate it to the code-sandbox vocabulary. Defaults to the
    # most restrictive level (:strict → :pure) when the level is absent or the
    # caller is anonymous — never elevates. Replaces the former trust-tier cap.
    defp caller_max_level(context) do
      level = Map.get(context, :sandbox_level) || :strict

      Arbor.Contracts.Security.SandboxLevel.to_code(
        Arbor.Contracts.Security.SandboxLevel.coerce(level)
      )
    end

    defp normalize_level(nil), do: {:ok, nil}

    defp normalize_level(level) when is_binary(level) do
      case SafeAtom.to_allowed(level, @allowed_levels) do
        {:ok, atom} ->
          {:ok, atom}

        {:error, _} ->
          {:error,
           "Invalid sandbox level '#{level}'. Valid levels: pure, limited, full, container"}
      end
    end

    defp normalize_level(level) when is_atom(level) and level in @allowed_levels,
      do: {:ok, level}

    defp normalize_level(level),
      do:
        {:error,
         "Invalid sandbox level '#{inspect(level)}'. Valid levels: pure, limited, full, container"}

    defp call_create(agent_id, opts, context) do
      # Agent/extension surface: never fall back to unauthenticated create
      # or treat a caller-supplied context[:agent_id] as authority.
      case Actions.authorized_principal(context, __MODULE__) do
        {:ok, caller_id} ->
          Arbor.Sandbox.authorize_create(caller_id, agent_id, opts)

        {:error, reason} ->
          {:error, {:unauthorized, reason}}
      end
    end

    defp maybe_add(opts, _key, nil), do: opts
    defp maybe_add(opts, key, value), do: Keyword.put(opts, key, value)

    defp format_error({:unauthorized, reason}), do: Actions.unauthorized_message(reason)
    defp format_error(reason) when is_binary(reason), do: reason
    defp format_error(reason), do: "Sandbox creation failed: #{inspect(reason)}"
  end

  defmodule Destroy do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Destroy a sandbox environment.

    Wraps `Arbor.Sandbox.authorize_destroy/2` as a Jido action. Missing
    `Arbor.Actions.authorized_principal/2` fails closed — this surface
    never treats a truthy `context[:agent_id]` as caller authority and
    never calls the unauthenticated host `Arbor.Sandbox.destroy/1`.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `sandbox_id` | string | yes | The sandbox ID to destroy |

    ## Returns

    - `sandbox_id` - The destroyed sandbox ID
    - `status` - Status of the operation (always "destroyed")
    """

    use Jido.Action,
      name: "sandbox_destroy",
      description: "Destroy a sandbox environment",
      category: "sandbox",
      tags: ["sandbox", "docker", "cleanup", "destroy"],
      schema: [
        sandbox_id: [
          type: :string,
          required: true,
          doc: "The sandbox ID to destroy"
        ]
      ]

    alias Arbor.Actions

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(%{sandbox_id: sandbox_id}, context) do
      ActionObservations.emit_started(__MODULE__, %{sandbox_id: sandbox_id})

      result =
        case Actions.authorized_principal(context, __MODULE__) do
          {:ok, caller_id} ->
            Arbor.Sandbox.authorize_destroy(caller_id, sandbox_id)

          {:error, reason} ->
            {:error, {:unauthorized, reason}}
        end

      case result do
        :ok ->
          result = %{
            sandbox_id: sandbox_id,
            status: "destroyed"
          }

          ActionObservations.emit_completed(__MODULE__, result)
          {:ok, result}

        {:ok, :pending_approval, proposal_id} ->
          {:ok, %{status: "pending_approval", proposal_id: proposal_id}}

        {:error, {:unauthorized, _} = reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    end

    defp format_error(:not_found), do: "Sandbox not found"
    defp format_error({:unauthorized, reason}), do: Actions.unauthorized_message(reason)
    defp format_error(reason), do: "Sandbox destruction failed: #{inspect(reason)}"
  end
end
