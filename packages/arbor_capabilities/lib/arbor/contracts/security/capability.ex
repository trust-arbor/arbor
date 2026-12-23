defmodule Arbor.Contracts.Security.Capability do
  @moduledoc """
  Represents a permission grant for resource access.

  This is the fundamental security primitive in the Arbor system. Capabilities
  are unforgeable tokens that grant specific permissions to access resources
  or perform operations.

  ## Capability Model

  - **Resource-oriented**: Each capability grants access to a specific resource
  - **Time-limited**: Capabilities can have expiration times
  - **Delegatable**: Capabilities can be delegated with reduced permissions
  - **Constrainable**: Additional constraints can limit capability scope

  ## Resource URIs

  Resources are identified by URIs following the pattern:
  `arbor://{type}/{operation}/{path}`

  Examples:
  - `arbor://fs/read/project/docs` - Read access to directory
  - `arbor://tool/execute/code_analyzer` - Execute specific tool
  - `arbor://api/call/external_service` - Call external API

  ## Usage

      {:ok, cap} = Capability.new(
        resource_uri: "arbor://fs/read/project/src",
        principal_id: "agent_abc123",
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      )
  """

  use TypedStruct

  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Types

  @derive {Jason.Encoder,
           only: [
             :id,
             :resource_uri,
             :principal_id,
             :granted_at,
             :expires_at,
             :not_before,
             :parent_capability_id,
             :delegation_depth,
             :max_uses,
             :allowed_delegatees,
             :session_id,
             :task_id,
             :principal_scope,
             :constraints,
             :issuer_id,
             :signed_at,
             :delegation_chain,
             :metadata
           ]}
  typedstruct enforce: true do
    @typedoc "A capability granting access to a specific resource"

    field(:id, Types.capability_id())
    field(:resource_uri, Types.resource_uri())
    field(:principal_id, Types.agent_id())
    field(:granted_at, DateTime.t())
    field(:expires_at, DateTime.t(), enforce: false)
    field(:not_before, DateTime.t(), enforce: false)
    field(:parent_capability_id, Types.capability_id(), enforce: false)
    field(:delegation_depth, non_neg_integer(), default: 3)
    field(:max_uses, pos_integer(), enforce: false)
    field(:allowed_delegatees, [binary()], enforce: false)
    field(:session_id, binary(), enforce: false)
    field(:task_id, binary(), enforce: false)
    # Multi-user: binds this capability to a specific user principal (nil = any user)
    field(:principal_scope, binary(), enforce: false)
    field(:constraints, map(), default: %{})
    # NOTE: `issuer_signature` is the live capability signature. There is no
    # separate top-level `signature` field — it was dead (never set or
    # verified) and was removed per crypto review C11 so nothing mistakes it
    # for a real signature.
    field(:issuer_id, Types.agent_id(), enforce: false)
    field(:issuer_signature, Types.signature(), enforce: false)
    field(:signed_at, DateTime.t(), enforce: false)
    field(:delegation_chain, [Types.delegation_record()], default: [])
    field(:metadata, map(), default: %{})
  end

  @doc """
  Create a new capability with validation.

  ## Options

  - `:resource_uri` (required) - URI of the resource this capability grants access to
  - `:principal_id` (required) - ID of the agent receiving this capability
  - `:expires_at` - When this capability expires (optional)
  - `:parent_capability_id` - Parent capability if this is a delegation
  - `:not_before` - Capability is not valid before this time (optional)
  - `:delegation_depth` - How many times this capability can be delegated (default: 3, 0 = non-delegatable)
  - `:max_uses` - Maximum number of successful authorizations before auto-revoke (nil = unlimited)
  - `:allowed_delegatees` - List of agent IDs this cap can be delegated to (nil = anyone)
  - `:session_id` - Bind capability to a specific session (nil = any session)
  - `:task_id` - Bind capability to a specific task/pipeline execution (nil = any task)
  - `:principal_scope` - Bind capability to a specific user principal (nil = any user)
  - `:constraints` - Additional constraints on capability usage
  - `:metadata` - Additional metadata

  ## Examples

      # Basic capability
      {:ok, cap} = Capability.new(
        resource_uri: "arbor://fs/read/project/docs",
        principal_id: "agent_worker001"
      )

      # Time-limited capability
      {:ok, cap} = Capability.new(
        resource_uri: "arbor://api/call/openai",
        principal_id: "agent_llm001",
        expires_at: DateTime.utc_now() |> DateTime.add(1, :hour),
        constraints: %{max_requests: 100}
      )
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, term()}
  def new(attrs) do
    capability = %__MODULE__{
      id: attrs[:id] || generate_capability_id(),
      resource_uri: Keyword.fetch!(attrs, :resource_uri),
      principal_id: Keyword.fetch!(attrs, :principal_id),
      granted_at: attrs[:granted_at] || DateTime.utc_now(),
      expires_at: attrs[:expires_at],
      not_before: attrs[:not_before],
      parent_capability_id: attrs[:parent_capability_id],
      delegation_depth: attrs[:delegation_depth] || 3,
      max_uses: attrs[:max_uses],
      allowed_delegatees: attrs[:allowed_delegatees],
      session_id: attrs[:session_id],
      task_id: attrs[:task_id],
      principal_scope: attrs[:principal_scope],
      constraints: atomize_known_constraint_keys(attrs[:constraints] || %{}),
      issuer_id: attrs[:issuer_id],
      issuer_signature: attrs[:issuer_signature],
      delegation_chain: attrs[:delegation_chain] || [],
      metadata: attrs[:metadata] || %{}
    }

    case validate_capability(capability) do
      :ok -> {:ok, capability}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Check if a capability is currently valid.

  A capability is valid if:
  - It has not expired
  - Its not_before time has passed (if set)
  - It has delegation depth remaining (if delegated)
  """
  @spec valid?(t()) :: boolean()
  def valid?(%__MODULE__{} = cap) do
    not_expired?(cap) and not_before_passed?(cap) and has_delegation_depth?(cap)
  end

  @doc """
  Check if a capability grants access to a specific resource.

  Supports exact matching and explicit terminal wildcard patterns for
  hierarchical resources. Concrete capability URIs grant only the exact
  resource; subtree access requires `/*` or `/**`.
  """
  @spec grants_access?(t(), String.t()) :: boolean()
  def grants_access?(%__MODULE__{resource_uri: cap_uri}, resource_uri) do
    CapabilityUri.capability_match?(cap_uri, resource_uri)
  end

  @doc """
  Whether a person has to approve each use of a capability.

  This is what the `:requires_approval` constraint says. Only `nil` and `false`
  mean no: a value that nobody can read is not permission to skip the question.
  The key may be an atom or, in a capability restored from storage, a string.

  ## Examples

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.requires_approval?(%{constraints: %{requires_approval: true}})
      true

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.requires_approval?(%{constraints: %{rate_limit: 50}})
      false
  """
  @spec requires_approval?(t() | map()) :: boolean()
  def requires_approval?(%{constraints: nil}), do: false

  def requires_approval?(%{constraints: constraints}) when is_map(constraints) do
    Enum.any?([:requires_approval, "requires_approval"], fn key ->
      Map.get(constraints, key) not in [nil, false]
    end)
  end

  def requires_approval?(_unreadable), do: true

  @doc """
  Check if URI pattern `child` is a subset of URI pattern `parent`.

  A child URI pattern is a subset of a parent URI pattern when every concrete
  URI matched by `child` is also matched by `parent`. Supports the same
  terminal wildcard suffixes as capability authorization. Concrete parent URIs
  are exact; they do not implicitly cover child paths.

  Used to enforce that delegated/declared capabilities stay within the bounds
  of their parent or issuer envelope.

  ## Examples

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.uri_subset?("arbor://fs/write/X", "arbor://fs/write/**")
      true

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.uri_subset?("arbor://fs/write/X/Y/**", "arbor://fs/write/X/**")
      true

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.uri_subset?("arbor://fs/write/**", "arbor://fs/write/X/**")
      false

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.uri_subset?("arbor://fs/write/X", "arbor://fs/read/X")
      false
  """
  @spec uri_subset?(String.t(), String.t()) :: boolean()
  def uri_subset?(child, parent) when is_binary(child) and is_binary(parent) do
    CapabilityUri.capability_subset?(child, parent)
  end

  def uri_subset?(_, _), do: false

  @doc """
  Check if `child` constraints are at-least-as-restrictive as `parent` constraints.

  An absent constraint means "no limit" to every enforcer, so the check runs in
  both directions.

  Every limit of the parent must still be in the child:

    - Each `parent` entry that imposes a limit must be in `child` under the
      same key, with a value that is at least as strict. A child that leaves
      the key out is NOT a subset.
    - One exception to "the same key": a limit the parent carries under a
      string key may be carried under the atom key of the same name. The atom
      key is the one every enforcer reads and the one `new/1` moves known
      constraints to, while a capability restored from storage can come back
      with string keys. The reverse is NOT a subset:
      `Arbor.Security.Constraint` reads atom keys only, so a limit moved to a
      string key would no longer be enforced.
    - "At least as strict" means an equal value; for integers (`rate_limit`,
      `max_depth`, `max_size`, ...) a child value `<=` the parent's; for
      `requires_approval`, `true` when the parent says `true`. Any other pair
      of values is NOT a subset. That is conservative: `allowed_paths`,
      `time_window`, `patterns`, `exclude` and unknown constraints have no
      ordering rule and must match exactly.
    - A `parent` entry imposes no limit, and may be left out, only when its
      value is one the enforcers ignore: `requires_approval: false`; `nil` for
      `rate_limit`, `time_window`, `allowed_paths`, `requires_approval`,
      `patterns`, `exclude` or `max_depth`; `[]` for `patterns` or `exclude`.
      `allowed_paths: []` denies every path and `max_depth: 0` allows only the
      capability's root, so both are limits. A constraint that no enforcer
      knows is always a limit, whatever its value.

  And the child must not add authority:

    - An entry the parent does not limit may be added: it can only restrict.
    - Except `egress`. It grants standing instead of limiting it
      (`Arbor.Security.EgressGate` lets a covering `egress` entry answer an
      egress `:ask` with `:allow`). A child may carry the parent's `egress`
      entry unchanged or leave it out, nothing else.
    - And except a `taint_policy` looser than having none. `taint_policy/1`
      reads an absent one as `:permissive`, so a child may add `:strict` or
      `:permissive` but not `:audit_only`, which blocks nothing.
    - And except a key that is neither an atom nor a string. No enforcer reads
      one, but `signing_payload/1` and the capability store turn every key into
      a string, so `~c"egress"` would come back as an `egress` grant once the
      store has reloaded it.
    - An atom key and a string key with the same name are one constraint
      (`:exclude` and `"exclude"`). When the parent limits it under one
      spelling only, a child entry under the other spelling must be at least
      as strict as that limit too. `Arbor.Security.FileGuard` reads the atom
      key first, so an atom-keyed `exclude: []` would otherwise switch off a
      string-keyed parent limit.

  Returns `true` if `child` is such a subset and `false` otherwise, including
  when either argument is not a map.

  ## Examples

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{rate_limit: 50}, %{rate_limit: 100})
      true

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{rate_limit: 200}, %{rate_limit: 100})
      false

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{requires_approval: false}, %{requires_approval: true})
      false

  A child cannot shed a limit by leaving it out:

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{}, %{rate_limit: 100})
      false

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{rate_limit: 50}, %{requires_approval: true})
      false

  A parent value the enforcers ignore may be left out:

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{}, %{requires_approval: false, rate_limit: nil})
      true

  A limit only the child has is a restriction. A grant only the child has is not:

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{max_size: 1024}, %{})
      true

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{egress: %{max_tier: :external_provider}}, %{})
      false

  The other spelling of a key does not get round a parent limit:

      iex> alias Arbor.Contracts.Security.Capability
      iex> parent = %{"exclude" => ["*.secret"]}
      iex> Capability.constraints_subset?(%{"exclude" => ["*.secret"], exclude: []}, parent)
      false

  A limit under a string key may be carried under the atom key, never the
  other way round:

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{max_depth: 2}, %{"max_depth" => 2})
      true

      iex> alias Arbor.Contracts.Security.Capability
      iex> Capability.constraints_subset?(%{"rate_limit" => 5}, %{rate_limit: 5})
      false
  """
  @spec constraints_subset?(map(), map()) :: boolean()
  def constraints_subset?(child, parent) when is_map(child) and is_map(parent) do
    twin_limits = limits_by_spelling(parent)
    child_atom_values = atom_keyed_values(child)

    Enum.all?(parent, fn {key, value} ->
      parent_limit_carried?(key, value, child, child_atom_values)
    end) and
      Enum.all?(child, fn {key, value} ->
        child_constraint_admissible?(key, value, parent, twin_limits)
      end)
  end

  def constraints_subset?(_, _), do: false

  # Constraint names whose entry GRANTS authority instead of limiting it. A
  # capability whose `egress` entry covers a request lets
  # `Arbor.Security.EgressGate` answer an egress `:ask` with `:allow`. A new
  # constraint that grants must be listed here, or a child could add it.
  @authority_granting_constraints ["egress"]

  # Constraint names for which every enforcer reads `nil` as "not set":
  # `Arbor.Security.Constraint`, `Arbor.Security.FileGuard` and the approval
  # gates.
  @nil_means_no_limit [
    "rate_limit",
    "time_window",
    "allowed_paths",
    "requires_approval",
    "patterns",
    "exclude",
    "max_depth"
  ]

  # `Arbor.Security.FileGuard` skips an empty `patterns` or `exclude` list.
  @empty_list_means_no_limit ["patterns", "exclude"]

  # Whether the child still carries a parent entry. An entry that sets no
  # limit may be left out. A limit must be there under the same key; its value
  # is checked by `child_constraint_admissible?/4`. A limit under a string key
  # may instead be carried under the atom key: no enforcer reads a string key
  # without reading the atom key as well, `new/1` moves the constraints it
  # knows to their atom key, and a capability restored from storage has string
  # keys for the constraints the serializer does not know. Never the other way
  # round: `Arbor.Security.Constraint` reads atom keys only.
  defp parent_limit_carried?(key, parent_value, child, child_atom_values) do
    name = constraint_name(key)

    not constraint_limits?(name, parent_value) or Map.has_key?(child, key) or
      (is_binary(key) and carried_under_atom_key?(name, parent_value, child_atom_values))
  end

  defp carried_under_atom_key?(name, parent_value, child_atom_values) do
    case Map.fetch(child_atom_values, name) do
      {:ok, child_value} -> constraint_value_subset?(name, child_value, parent_value)
      :error -> false
    end
  end

  # The child's atom-keyed entries by constraint name, so the atom spelling of
  # a string key is found without turning strings into atoms.
  defp atom_keyed_values(child) do
    for {key, value} <- child, is_atom(key), into: %{}, do: {Atom.to_string(key), value}
  end

  defp child_constraint_admissible?(key, child_value, parent, twin_limits) do
    name = constraint_name(key)

    case Map.fetch(parent, key) do
      {:ok, ^child_value} ->
        true

      {:ok, parent_value} ->
        if constraint_limits?(name, parent_value) do
          constraint_value_subset?(name, child_value, parent_value)
        else
          unlimited_constraint_admissible?(key, name, child_value, twin_limits)
        end

      :error ->
        unlimited_constraint_admissible?(key, name, child_value, twin_limits)
    end
  end

  # The parent sets no limit under this exact key: the key is absent there, or
  # its value is one the enforcers ignore. An entry that grants authority can
  # never be added, nor can a key without a name, which storage could turn into
  # one that grants. A limit can, but when the parent limits the same constraint
  # under the other spelling of the key, this entry must respect that limit too.
  defp unlimited_constraint_admissible?(_key, name, _child_value, _twin_limits)
       when is_nil(name) or name in @authority_granting_constraints,
       do: false

  defp unlimited_constraint_admissible?(key, name, child_value, twin_limits) do
    case Map.fetch(twin_limits, {name, not is_atom(key)}) do
      {:ok, parent_value} -> constraint_value_subset?(name, child_value, parent_value)
      :error -> at_least_as_strict_as_absent?(name, child_value)
    end
  end

  # An absent constraint means "no limit", so any value restricts. The one
  # constraint with a default is `taint_policy`: `taint_policy/1` reads an
  # absent one as `:permissive`, which blocks more than `:audit_only`.
  defp at_least_as_strict_as_absent?("taint_policy", value),
    do: value in [:strict, :permissive, "strict", "permissive"]

  defp at_least_as_strict_as_absent?(_name, _value), do: true

  # The parent's limits by constraint name and key type (`true` for an atom
  # key), so the entry under the other spelling of a child key is found
  # without turning strings into atoms.
  defp limits_by_spelling(parent) do
    for {key, value} <- parent,
        name = constraint_name(key),
        constraint_limits?(name, value),
        into: %{},
        do: {{name, is_atom(key)}, value}
  end

  # The atom and the string spelling of a key name one constraint. A key of
  # any other type has no name: a child may carry it on from its parent, never
  # add it.
  defp constraint_name(key) when is_atom(key), do: Atom.to_string(key)
  defp constraint_name(key) when is_binary(key), do: key
  defp constraint_name(_key), do: nil

  # Whether a parent entry restricts the capability, so that a child must keep
  # it. Only the values the enforcers ignore do not. An entry that grants
  # authority is not a limit either: leaving it out narrows the child.
  defp constraint_limits?(name, _value) when name in @authority_granting_constraints, do: false
  defp constraint_limits?(name, nil) when name in @nil_means_no_limit, do: false
  defp constraint_limits?("requires_approval", false), do: false
  defp constraint_limits?(name, []) when name in @empty_list_means_no_limit, do: false
  defp constraint_limits?(_name, _value), do: true

  defp constraint_value_subset?("requires_approval", child, parent)
       when is_boolean(child) and is_boolean(parent) do
    # parent=true requires approval; child must also require approval (can't remove)
    # parent=false: child can either require approval (tighter) or skip it (equal)
    parent == false or child == true
  end

  defp constraint_value_subset?(_name, child, parent)
       when is_integer(child) and is_integer(parent) do
    child <= parent
  end

  defp constraint_value_subset?(_name, value, value), do: true
  defp constraint_value_subset?(_name, _child, _parent), do: false

  @doc """
  Check whether capability `child` is fully contained within capability `parent`.

  Combines `uri_subset?/2` AND `constraints_subset?/2`. Used both for delegation
  attenuation enforcement (a delegated cap must not widen its parent) and for
  verifying capabilities declared in a `.caps.json` file fit within their
  issuer's max-envelope capability.

  The parent's constraints are not inherited here. A child that leaves out a
  limit the parent carries is NOT contained, so a child built independently of
  `delegate/3` has to state every limit of its parent or envelope itself.
  `max_depth` counts from a capability's own root: a child whose root lies
  deeper than the parent's has to state a number lower by that many levels.

  Note: this does NOT check `expires_at`, `not_before`, `delegation_depth`,
  `max_uses`, `session_id`, `task_id`, `principal_scope`, or
  `allowed_delegatees`. `delegation_scope_attenuated?/2` compares those.
  """
  @spec envelope_subset?(t(), t()) :: boolean()
  def envelope_subset?(%__MODULE__{} = child, %__MODULE__{} = parent) do
    uri_subset?(child.resource_uri, parent.resource_uri) and
      constraints_subset?(child.constraints, constraints_at(parent, child.resource_uri))
  end

  # The parent's constraints as they apply to a capability for `resource_uri`,
  # a part of the parent's resource. `Arbor.Security.FileGuard` counts
  # `max_depth` from the root of the capability it checks, so each level
  # between the two roots uses up one. With the parent's number unchanged, a
  # deeper root would reach files the parent cannot.
  defp constraints_at(%__MODULE__{} = parent, resource_uri) do
    levels = root_level(resource_uri) - root_level(parent.resource_uri)

    Map.new(parent.constraints, fn
      {key, depth} when key in [:max_depth, "max_depth"] and is_integer(depth) ->
        {key, depth - levels}

      constraint ->
        constraint
    end)
  end

  # `arbor://fs/**` covers every operation and starts at the same directory as
  # `arbor://fs/read/**`, so the operation is not a level.
  defp root_level(resource_uri) do
    case CapabilityUri.parse(resource_uri) do
      {:ok, %{segments: segments, wildcard: :none}} -> max(length(segments), 2)
      {:ok, %{segments: segments}} -> max(length(segments) - 1, 2)
      {:error, _reason} -> 2
    end
  end

  @doc """
  Check that a delegated capability `child` reaches no further than its
  `parent` in time, uses, bindings and onward delegation.

  `child` must name `parent` as its parent, and:

    - Its holder is one of the parent's `allowed_delegatees`.
    - `delegation_depth` is lower than the parent's and not negative.
    - `not_before` is not earlier, `expires_at` is not later, and `max_uses` is
      positive and not higher than the parent's.
    - `session_id`, `task_id` and `principal_scope` equal the parent's.
    - `allowed_delegatees` names nobody that the parent's list leaves out.

  Where the parent has no limit (`nil`), the child may have any. Where it has
  one, a child with `nil` has dropped it and does not pass. Resource and
  constraints are the part of `envelope_subset?/2`.

  Both `delegate/3` and the system authority's admission check apply this rule.
  The authority cannot rely on `delegate/3`, because a caller can assemble a
  child by hand and sign a correct delegation record for it.
  """
  @spec delegation_scope_attenuated?(t(), t()) :: boolean()
  def delegation_scope_attenuated?(%__MODULE__{} = child, %__MODULE__{} = parent) do
    child.parent_capability_id == parent.id and
      delegatee_allowed?(child.principal_id, parent.allowed_delegatees) and
      child.delegation_depth >= 0 and
      child.delegation_depth < parent.delegation_depth and
      datetime_not_earlier?(child.not_before, parent.not_before) and
      datetime_not_later?(child.expires_at, parent.expires_at) and
      integer_limit_attenuated?(child.max_uses, parent.max_uses) and
      binding_attenuated?(child.session_id, parent.session_id) and
      binding_attenuated?(child.task_id, parent.task_id) and
      binding_attenuated?(child.principal_scope, parent.principal_scope) and
      delegatees_attenuated?(child.allowed_delegatees, parent.allowed_delegatees)
  end

  defp delegatee_allowed?(_principal_id, nil), do: true

  defp delegatee_allowed?(principal_id, allowed) when is_list(allowed),
    do: principal_id in allowed

  defp delegatee_allowed?(_principal_id, _allowed), do: false

  defp datetime_not_earlier?(_child, nil), do: true
  defp datetime_not_earlier?(nil, %DateTime{}), do: false

  defp datetime_not_earlier?(%DateTime{} = child, %DateTime{} = parent),
    do: DateTime.compare(child, parent) in [:eq, :gt]

  defp datetime_not_earlier?(_child, _parent), do: false

  defp datetime_not_later?(_child, nil), do: true
  defp datetime_not_later?(nil, %DateTime{}), do: false

  defp datetime_not_later?(%DateTime{} = child, %DateTime{} = parent),
    do: DateTime.compare(child, parent) in [:eq, :lt]

  defp datetime_not_later?(_child, _parent), do: false

  defp integer_limit_attenuated?(_child, nil), do: true

  defp integer_limit_attenuated?(child, parent)
       when is_integer(child) and is_integer(parent),
       do: child > 0 and child <= parent

  defp integer_limit_attenuated?(_child, _parent), do: false

  defp binding_attenuated?(_child, nil), do: true
  defp binding_attenuated?(binding, binding) when is_binary(binding), do: true
  defp binding_attenuated?(_child, _parent), do: false

  defp delegatees_attenuated?(_child, nil), do: true
  defp delegatees_attenuated?(nil, parent) when is_list(parent), do: false

  defp delegatees_attenuated?(child, parent) when is_list(child) and is_list(parent) do
    child_set = MapSet.new(child)
    parent_set = MapSet.new(parent)
    MapSet.subset?(child_set, parent_set)
  end

  defp delegatees_attenuated?(_child, _parent), do: false

  @doc """
  Check if a capability's scope bindings match the given context.

  A capability matches if:
  - Its `session_id` is nil (unbound) or matches `context[:session_id]`
  - Its `task_id` is nil (unbound) or matches `context[:task_id]`
  - Its `principal_scope` is nil (unbound) or matches `context[:principal_scope]`

  Returns `true` if scope matches, `false` otherwise.
  """
  @spec scope_matches?(t(), keyword()) :: boolean()
  def scope_matches?(%__MODULE__{} = cap, context \\ []) do
    session_ok = cap.session_id == nil or cap.session_id == context[:session_id]
    task_ok = cap.task_id == nil or cap.task_id == context[:task_id]

    principal_ok =
      cap.principal_scope == nil or cap.principal_scope == context[:principal_scope]

    session_ok and task_ok and principal_ok
  end

  @doc """
  Create a delegated capability with reduced permissions.

  The new capability will have:
  - The parent's resource, or the part of it that `:resource_uri` names. A
    resource the parent does not cover is refused with
    `{:error, :widens_envelope}`, see `uri_subset?/2`.
  - Reduced delegation depth
  - Same or shorter expiration time
  - The parent's constraints, and additional ones as specified. `max_depth`
    counts from a capability's own root, so it is lowered by one for each level
    that `:resource_uri` lies below the parent's root.
  - The parent's `not_before`, session, task and principal bindings, and
    allowed delegatees, or a narrower value from the options of these names. A
    wider one is refused with `{:error, :widens_scope}`, see
    `delegation_scope_attenuated?/2`.
  - `:metadata` as given, without a `provenance` marker (see
    `provenance_marked?/1`). The parent's metadata is not inherited.
  """
  @spec delegate(t(), Types.agent_id(), keyword()) :: {:ok, t()} | {:error, term()}
  def delegate(%__MODULE__{} = parent, new_principal_id, opts \\ []) do
    resource_uri = opts[:resource_uri] || parent.resource_uri
    inherited_constraints = constraints_at(parent, resource_uri)
    new_constraints = Map.merge(inherited_constraints, opts[:constraints] || %{})

    cond do
      parent.delegation_depth <= 0 ->
        {:error, :delegation_depth_exhausted}

      parent.allowed_delegatees != nil and
          new_principal_id not in parent.allowed_delegatees ->
        {:error, {:delegatee_not_allowed, new_principal_id}}

      not uri_subset?(resource_uri, parent.resource_uri) ->
        {:error, :widens_envelope}

      # Envelope enforcement: the merged constraints must not widen the parent's
      # constraints. `Map.merge` lets `opts[:constraints]` override parent values,
      # so without this check a delegator could call delegate/3 with
      # `constraints: %{rate_limit: 1_000_000}` and silently expand a parent
      # cap that only allowed 100/sec. Reject construction.
      not constraints_subset?(new_constraints, inherited_constraints) ->
        {:error, :widens_envelope}

      true ->
        new_expires_at = min_datetime(parent.expires_at, opts[:expires_at])
        new_not_before = opts[:not_before] || parent.not_before

        # max_uses on delegated cap: use opts if given, else inherit parent's
        new_max_uses = min_pos_integer(parent.max_uses, opts[:max_uses])

        # Build delegation chain: inherit parent's chain + new entry if delegator info provided
        delegation_chain =
          case opts[:delegation_record] do
            nil -> parent.delegation_chain
            record -> parent.delegation_chain ++ [record]
          end

        # Scope binding: inherit parent's session/task/principal binding. It
        # can't be dropped, and the check below refuses a different one.
        session_id = opts[:session_id] || parent.session_id
        task_id = opts[:task_id] || parent.task_id
        principal_scope = opts[:principal_scope] || parent.principal_scope

        # Attenuation: delegated caps can only restrict, never expand
        new(
          resource_uri: resource_uri,
          principal_id: new_principal_id,
          expires_at: new_expires_at,
          not_before: new_not_before,
          parent_capability_id: parent.id,
          delegation_depth:
            min(
              parent.delegation_depth - 1,
              opts[:delegation_depth] || parent.delegation_depth - 1
            ),
          max_uses: new_max_uses,
          allowed_delegatees: opts[:allowed_delegatees] || parent.allowed_delegatees,
          session_id: session_id,
          task_id: task_id,
          principal_scope: principal_scope,
          constraints: new_constraints,
          delegation_chain: delegation_chain,
          metadata: drop_provenance(opts[:metadata] || %{})
        )
        |> refuse_wider_scope(parent)
    end
  end

  # The options can name any start time, binding or delegatee, so the finished
  # child is compared with its parent.
  defp refuse_wider_scope({:ok, child}, parent) do
    if delegation_scope_attenuated?(child, parent),
      do: {:ok, child},
      else: {:error, :widens_scope}
  end

  defp refuse_wider_scope({:error, _reason} = error, _parent), do: error

  @doc """
  Whether the capability's metadata carries the `provenance` marker.

  The marker says that a grant went through an approval, and
  `Arbor.Trust.ApprovalGuard` lets a capability that carries it past a trust
  policy that would otherwise ask. Only an authorized grant may set it, so
  `delegate/3` drops it and the system authority refuses a delegated capability
  that has it.

  A key counts by the name the signed payload and the capability store give it:
  `:provenance`, `"provenance"` and `~c"provenance"` are the same marker,
  whatever the value.
  """
  @spec provenance_marked?(t()) :: boolean()
  def provenance_marked?(%__MODULE__{metadata: metadata}) when is_map(metadata),
    do: metadata |> Map.keys() |> Enum.any?(&provenance_key?/1)

  def provenance_marked?(%__MODULE__{}), do: false

  defp drop_provenance(metadata) when is_map(metadata),
    do: Map.reject(metadata, fn {key, _value} -> provenance_key?(key) end)

  defp drop_provenance(metadata), do: metadata

  defp provenance_key?(key) do
    to_string(key) == "provenance"
  rescue
    # A key without a string form cannot be signed or stored either.
    _ -> false
  end

  # Signed-payload version. Bumped when the signed field set or the
  # canonicalization changes. The version string is itself part of the
  # signed bytes (domain separation), so a v1 signature can never validate
  # against a v2 payload — an unambiguous, fail-closed upgrade boundary.
  #
  # v2 (2026-06-09, crypto-review C1 / review L2): added parent_capability_id,
  # principal_scope, allowed_delegatees, and metadata to the payload. Before
  # v2 these were signature-UNcovered, so anyone able to mutate a stored or
  # in-transit capability could strip the user binding / delegatee allowlist,
  # or ADD `metadata.provenance` to forge the ceiling-bypass marker, all
  # without invalidating issuer_signature. Every field the authorizer reads
  # must be in the signed payload.
  @signing_version "arbor-cap-sig-v2"

  # Intentional exclusions from the signing payload (machine-readable for the
  # SignedFieldCoverage detector). `delegation_chain` is excluded because each
  # record in it is independently signed by its delegator — it is not an input
  # to THIS capability's signature. (`*_signature` fields are auto-excluded.)
  @signing_excluded [:delegation_chain]

  @doc "Fields intentionally excluded from `signing_payload/1` (see the attribute)."
  @spec signing_excluded_fields() :: [atom()]
  def signing_excluded_fields, do: @signing_excluded

  @doc """
  Compute the canonical signing payload for a capability.

  This is the deterministic binary that gets signed by the issuer (and, for
  delegation records, by the delegator — see `Arbor.Security.Capability.Signer`).
  Excludes `issuer_signature`, `delegation_chain` signatures, and the legacy
  `signature` field (those ARE the signatures, not inputs to them).

  Covers every security-relevant field the authorizer reads, including
  `metadata` (which carries the pre-approval `provenance` marker),
  `principal_scope` (multi-user binding), `allowed_delegatees` (delegation
  allowlist), and `parent_capability_id`.

  Each variable-length field is length-prefixed (`<<byte_size::32, field::binary>>`)
  to prevent field-boundary ambiguity attacks. Map/list fields
  (`constraints`, `metadata`, `allowed_delegatees`) use a recursive
  canonical JSON (keys sorted at every depth) so serialization is stable
  regardless of in-memory map ordering.
  """
  @spec signing_payload(t()) :: binary()
  def signing_payload(%__MODULE__{} = cap) do
    expires_bin = if cap.expires_at, do: DateTime.to_iso8601(cap.expires_at), else: ""
    not_before_bin = if cap.not_before, do: DateTime.to_iso8601(cap.not_before), else: ""

    # allowed_delegatees is an allowlist (set semantics) — sort so member
    # reordering doesn't change the signature.
    delegatees =
      case cap.allowed_delegatees do
        nil -> nil
        list when is_list(list) -> Enum.sort(list)
        other -> other
      end

    length_prefix(@signing_version) <>
      length_prefix(cap.id) <>
      length_prefix(cap.resource_uri) <>
      length_prefix(cap.principal_id) <>
      length_prefix(cap.issuer_id || "") <>
      length_prefix(cap.parent_capability_id || "") <>
      length_prefix(DateTime.to_iso8601(cap.granted_at)) <>
      length_prefix(expires_bin) <>
      length_prefix(not_before_bin) <>
      length_prefix(Integer.to_string(cap.delegation_depth)) <>
      length_prefix(if(cap.max_uses, do: Integer.to_string(cap.max_uses), else: "")) <>
      length_prefix(cap.session_id || "") <>
      length_prefix(cap.task_id || "") <>
      length_prefix(cap.principal_scope || "") <>
      length_prefix(canonical_json(delegatees)) <>
      length_prefix(canonical_json(cap.constraints)) <>
      length_prefix(canonical_json(cap.metadata)) <>
      length_prefix(if cap.signed_at, do: DateTime.to_iso8601(cap.signed_at), else: "")
  end

  @doc false
  # The signed-payload version string, exposed for tests / tooling.
  @spec signing_version() :: String.t()
  def signing_version, do: @signing_version

  # Deterministic JSON for maps/lists: every map is turned into a
  # key-sorted list of [key, value] pairs (recursively) BEFORE Jason sees
  # it, so no map ordering ever reaches the encoder. Lists keep their order
  # (callers that need set semantics sort first). Scalars/atoms/structs are
  # encoded by Jason as-is.
  defp canonical_json(term), do: term |> canonicalize() |> Jason.encode!()

  defp canonicalize(m) when is_map(m) and not is_struct(m) do
    m
    |> Enum.map(fn {k, v} -> [to_string(k), canonicalize(v)] end)
    |> Enum.sort_by(fn [k, _v] -> k end)
  end

  defp canonicalize(l) when is_list(l), do: Enum.map(l, &canonicalize/1)
  defp canonicalize(other), do: other

  defp length_prefix(field) when is_binary(field) do
    <<byte_size(field)::32, field::binary>>
  end

  @doc """
  Returns true if the capability has been signed (has a non-nil, non-empty issuer_signature).
  """
  @spec signed?(t()) :: boolean()
  def signed?(%__MODULE__{issuer_signature: nil}), do: false
  def signed?(%__MODULE__{issuer_signature: sig}) when byte_size(sig) == 0, do: false
  def signed?(%__MODULE__{}), do: true

  # Private functions

  defp generate_capability_id do
    "cap_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  end

  # Constraint keys the enforcer recognizes (see Arbor.Security.Constraint).
  # Constraints crossing a JSON / gateway / LLM boundary may arrive with
  # string keys; the enforcer reads atom keys, so unrecognized string
  # variants would silently disable enforcement. Atomize at the data-entry
  # point to make the cap match the operator's intent regardless of how
  # the grant was constructed.
  @known_constraint_keys [
    :time_window,
    :allowed_paths,
    :rate_limit,
    :requires_approval,
    :taint_policy
  ]

  defp atomize_known_constraint_keys(constraints) when is_map(constraints) do
    Enum.reduce(@known_constraint_keys, constraints, fn key, acc ->
      string_key = Atom.to_string(key)

      case Map.pop(acc, string_key) do
        {nil, _} -> acc
        {value, rest} -> Map.put(rest, key, value)
      end
    end)
  end

  defp atomize_known_constraint_keys(other), do: other

  defp validate_capability(%__MODULE__{} = cap) do
    validators = [
      &validate_resource_uri/1,
      &validate_principal_id/1,
      &validate_expiration/1,
      &validate_not_before/1,
      &validate_delegation_depth/1,
      &validate_issuer_id/1
    ]

    Enum.reduce_while(validators, :ok, fn validator, :ok ->
      case validator.(cap) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp validate_resource_uri(%{resource_uri: uri}) do
    if valid_resource_uri?(uri) do
      :ok
    else
      {:error, {:invalid_resource_uri, uri}}
    end
  end

  defp validate_principal_id(%{principal_id: id}) do
    if String.starts_with?(id, "agent_") or String.starts_with?(id, "human_") do
      :ok
    else
      {:error, {:invalid_principal_id, id}}
    end
  end

  defp validate_expiration(%{granted_at: _granted, expires_at: nil}), do: :ok

  defp validate_expiration(%{granted_at: granted, expires_at: expires}) do
    if DateTime.compare(expires, granted) == :gt do
      :ok
    else
      {:error, {:expires_before_granted, expires, granted}}
    end
  end

  defp validate_not_before(%{not_before: nil}), do: :ok

  defp validate_not_before(%{not_before: not_before, expires_at: nil}) do
    if is_struct(not_before, DateTime), do: :ok, else: {:error, {:invalid_not_before, not_before}}
  end

  defp validate_not_before(%{not_before: not_before, expires_at: expires_at}) do
    cond do
      not is_struct(not_before, DateTime) ->
        {:error, {:invalid_not_before, not_before}}

      DateTime.compare(not_before, expires_at) != :lt ->
        {:error, {:not_before_after_expires, not_before, expires_at}}

      true ->
        :ok
    end
  end

  defp validate_delegation_depth(%{delegation_depth: depth}) when depth >= 0 and depth <= 10 do
    :ok
  end

  defp validate_delegation_depth(%{delegation_depth: depth}) do
    {:error, {:invalid_delegation_depth, depth}}
  end

  defp validate_issuer_id(%{issuer_id: nil}), do: :ok

  defp validate_issuer_id(%{issuer_id: id}) do
    if String.starts_with?(id, "agent_") or id == "system_authority" do
      :ok
    else
      {:error, {:invalid_issuer_id, id}}
    end
  end

  defp valid_resource_uri?(uri) when is_binary(uri) do
    with {:ok, parsed} <- CapabilityUri.parse(uri) do
      CapabilityUri.capability_match?(uri, CapabilityUri.canonical(parsed))
    else
      {:error, _reason} -> false
    end
  end

  defp valid_resource_uri?(_), do: false

  defp not_expired?(%{expires_at: nil}), do: true

  defp not_expired?(%{expires_at: expires_at}) do
    DateTime.compare(expires_at, DateTime.utc_now()) == :gt
  end

  defp not_before_passed?(%{not_before: nil}), do: true

  defp not_before_passed?(%{not_before: not_before}) do
    DateTime.compare(DateTime.utc_now(), not_before) != :lt
  end

  defp has_delegation_depth?(%{delegation_depth: depth}), do: depth >= 0

  defp min_datetime(nil, nil), do: nil
  defp min_datetime(dt, nil), do: dt
  defp min_datetime(nil, dt), do: dt

  defp min_datetime(dt1, dt2) do
    case DateTime.compare(dt1, dt2) do
      :lt -> dt1
      _ -> dt2
    end
  end

  # Attenuation for max_uses: delegated cap gets the smaller of parent/opts values
  defp min_pos_integer(nil, nil), do: nil
  defp min_pos_integer(n, nil), do: n
  defp min_pos_integer(nil, n), do: n
  defp min_pos_integer(a, b), do: min(a, b)

  # =============================================================================
  # Taint Policy Accessors
  # =============================================================================

  @valid_taint_policies [:strict, :permissive, :audit_only]

  @doc """
  Get the taint policy from a capability's constraints.

  Taint policies control how tainted data is handled for actions:
  - `:permissive` (default) — Block `:untrusted`/`:hostile` on `:control` params.
    Allow `:derived` on `:control` (audited but not blocked).
  - `:strict` — Block `:derived`, `:untrusted`, `:hostile` on `:control` params.
    Only `:trusted` allowed for control parameters.
  - `:audit_only` — Log taint violations but don't block execution.

  ## Examples

      iex> {:ok, cap} = Capability.new(
      ...>   resource_uri: "arbor://shell/exec",
      ...>   principal_id: "agent_001",
      ...>   constraints: %{taint_policy: :strict}
      ...> )
      iex> Capability.taint_policy(cap)
      :strict

      iex> {:ok, cap} = Capability.new(
      ...>   resource_uri: "arbor://shell/exec",
      ...>   principal_id: "agent_001"
      ...> )
      iex> Capability.taint_policy(cap)
      :permissive
  """
  @spec taint_policy(t()) :: :strict | :permissive | :audit_only
  def taint_policy(%__MODULE__{constraints: constraints}) do
    Map.get(constraints, :taint_policy, :permissive)
  end

  @doc """
  Check if a taint policy value is valid.

  Valid policies are `:strict`, `:permissive`, and `:audit_only`.

  ## Examples

      iex> Capability.valid_taint_policy?(:strict)
      true

      iex> Capability.valid_taint_policy?(:permissive)
      true

      iex> Capability.valid_taint_policy?(:audit_only)
      true

      iex> Capability.valid_taint_policy?(:invalid)
      false
  """
  @spec valid_taint_policy?(term()) :: boolean()
  def valid_taint_policy?(policy) when policy in @valid_taint_policies, do: true
  def valid_taint_policy?(_), do: false

  @doc """
  Returns the list of valid taint policies.
  """
  @spec valid_taint_policies() :: [atom()]
  def valid_taint_policies, do: @valid_taint_policies
end
