defmodule Arbor.Contracts.ActionRuntime do
  @moduledoc "Host ports owned by the passive action runtime. Provider selection is compiled."
  use Boundary,
    top_level?: true,
    deps: [],
    exports: [
      Authority,
      VerifiedContext,
      UriComparison,
      Trust,
      Policy,
      InvocationAudit,
      ApprovalReceipts,
      Registry,
      Taint,
      Catalogue,
      Resources,
      MemoryWrite,
      SpecialAdmission,
      ObservationPayload,
      DurableSignals,
      Signals
    ]
end

defmodule Arbor.Contracts.ActionRuntime.Authority do
  @moduledoc "Read capability availability and grants, normalize a host resource with its scope options, and record the authorization result. Availability must return literal true before facade authorization may continue."
  @callback capability_authorization_available?() :: boolean()
  @callback normalize_authorization_resource_uri(resource :: String.t(), opts :: keyword()) ::
              {:ok, String.t()} | {:error, term()}
  @callback list_capabilities(principal :: String.t()) :: {:ok, [map()]} | {:error, term()}
  @callback capability_authorizes?(capability :: map(), resource :: String.t(), opts :: keyword()) ::
              boolean()
  @callback record_authorization(
              principal :: String.t(),
              resource :: String.t(),
              result :: term()
            ) :: term()
end

defmodule Arbor.Contracts.ActionRuntime.VerifiedContext do
  @moduledoc "Mark an already-verified authorization context after the runtime has checked its principal and paired signed request. This operation does not authenticate a new request."
  @callback mark_verified(context :: struct()) :: struct()
end

defmodule Arbor.Contracts.ActionRuntime.UriComparison do
  @moduledoc "Compare resource prefixes using the authority owner’s segment-aware capability URI rules. This is not a raw string-prefix comparison."
  @callback prefix_match?(resource :: String.t(), prefix :: String.t()) :: boolean()
end

defmodule Arbor.Contracts.ActionRuntime.Trust do
  @moduledoc "Authorize execution and report held or policy-mintable authority. Also record outside-content reads and issue the existing one-use approval receipt for an answered request."
  @callback authorize(
              principal :: String.t(),
              resource :: String.t(),
              action :: atom(),
              opts :: keyword()
            ) :: term()
  @callback note_outside_content(principal :: String.t()) :: :ok | {:error, term()}
  @callback enumerate_authority(principal :: String.t(), resources :: [String.t()]) ::
              {:ok, map()} | {:error, term()}
  @callback effective_authority_entry?(entry :: map()) :: boolean()
  @callback issue_approval_receipt(
              source :: atom(),
              request_id :: String.t(),
              decision :: map(),
              params :: map()
            ) :: {:ok, term()} | {:error, term()}
end

defmodule Arbor.Contracts.ActionRuntime.Policy do
  @moduledoc "Read live policy through a fixed provider selection. Taint and egress getters return existing raw configured data; the runtime keeps its strictest-policy normalization, explicit option precedence and literal-true metadata checks."
  @callback effective_mode(principal :: String.t(), resource :: String.t(), opts :: keyword()) ::
              :block | :ask | :allow | :auto
  @callback default_taint_policy() :: term()
  @callback gate_on_premises_egress() :: term()
  @callback egress_gate_enforcing() :: term()
end

defmodule Arbor.Contracts.ActionRuntime.InvocationAudit do
  @moduledoc "Wrap the admitted invocation, expose its source-generated ID, and record effect admission before run/2. Failure must prevent entry to the effect; this is independent of optional observation."
  @callback run(audit :: map(), continuation :: (-> term())) :: term()
  @callback current_id() :: String.t() | nil
  @callback admit_effect() :: :ok | {:error, term()}
end

defmodule Arbor.Contracts.ActionRuntime.ApprovalReceipts do
  @moduledoc "Digest exact arguments, establish an approved one-use invocation, or clear inherited approval around an ordinary child invocation. The callback owns receipt validation and consumption."
  @callback argument_digest(params :: map()) :: {:ok, String.t()} | {:error, term()}
  @callback run_approved(
              receipt :: term(),
              principal :: String.t(),
              resource :: String.t(),
              action :: atom(),
              digest :: term(),
              continuation :: (-> term())
            ) :: term()
  @callback run_unapproved(continuation :: (-> term())) :: term()
end

defmodule Arbor.Contracts.ActionRuntime.Registry do
  @moduledoc "Resolve an action/tool name to a module in the host’s registry. A miss permits catalogue lookup; this port neither starts a registry nor grants execution authority."
  @callback resolve(name :: String.t()) :: {:ok, module()} | {:error, term()}
end

defmodule Arbor.Contracts.ActionRuntime.Taint do
  @moduledoc "Provide the existing atom-level control-use, sanitization-bit and propagation operations. Missing required predicates cannot admit control input."
  @callback can_use_as?(level :: atom(), role :: atom()) :: boolean()
  @callback sanitized?(mask :: integer(), sanitization :: atom()) :: boolean()
  @callback propagate(levels :: [atom()]) :: atom()
end

defmodule Arbor.Contracts.ActionRuntime.Catalogue do
  @moduledoc "Supply the fixed category-to-module catalogue and a module’s canonical product name. Returned modules retain their existing name, schema and to_tool callbacks."
  @callback list_actions() :: %{atom() => [module()]}
  @callback action_module_to_name(action :: module()) :: String.t()
end

defmodule Arbor.Contracts.ActionRuntime.Resources do
  @moduledoc "Supply product resource identities, URI prefixes, inline profiles, channel operations and file-scope options. valid_resource?/1 preserves the host’s admitted resource syntax before context binding."
  @callback canonical_uri_for(action :: module(), params :: map()) :: String.t()
  @callback capability_uri_prefixes() :: [String.t()]
  @callback action_namespace_capability_profiles() :: [struct()]
  @callback channel_authority_operation(action :: module()) :: {:ok, atom()} | :error
  @callback authorization_file_opts(
              action :: module(),
              resource :: String.t(),
              params :: map(),
              context :: map()
            ) :: keyword()
  @callback valid_resource?(resource :: String.t()) :: boolean()
end

defmodule Arbor.Contracts.ActionRuntime.MemoryWrite do
  @moduledoc "Apply the host’s private-turn and memory-write admission checks before principal/resource admission, and again before an admitted action runs."
  @callback check(action :: module(), params :: map(), context :: map()) :: :ok | {:error, term()}
end

defmodule Arbor.Contracts.ActionRuntime.SpecialAdmission do
  @moduledoc "Classify at the runtime’s existing special branch point. A special gate receives only the private authorized-execution continuation; it must retain host custody cleanup on every exit."
  @callback classify(action :: module()) :: :ordinary | :special
  @callback execute(
              action :: module(),
              principal :: String.t(),
              params :: map(),
              context :: map(),
              authorized :: (map() -> term())
            ) :: term()
end

defmodule Arbor.Contracts.ActionRuntime.ObservationPayload do
  @moduledoc "Project an observation before emission. The ordinary zero-arity continuation supplies sanitized data; private actions can return a restricted projection without invoking it. Error or malformed output drops the event."
  @callback project(type :: atom(), action :: module(), value :: term(), ordinary :: (-> map())) ::
              {:ok, map()} | {:error, term()}
end

defmodule Arbor.Contracts.ActionRuntime.DurableSignals do
  @moduledoc "Persist/deliver required security events under the supplied topic. Only the existing restricted-durable-storage-unavailable error is mapped to success by the runtime; other errors remain errors."
  @callback durable_emit(topic :: atom(), type :: atom(), data :: map()) :: :ok | {:error, term()}
end

defmodule Arbor.Contracts.ActionRuntime.Signals do
  @moduledoc "Emit optional observations under a supplied host topic. An absent provider omits the observation and never bypasses audit, authorization or taint enforcement."
  @callback emit(topic :: atom(), type :: atom(), data :: map()) :: term()
end
