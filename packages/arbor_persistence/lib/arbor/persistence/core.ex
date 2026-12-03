defmodule Arbor.Persistence.Core do
  @moduledoc """
  Generic stores, acknowledged buffering, and authorized access to event logs.

  Product applications retain their own schema, credentials and lifetime composition.
  Authorization is selected through the fail-closed authorization provider port.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Persistence.BufferedStore,
      Arbor.Persistence.ContractProviders,
      Arbor.Persistence.Contracts,
      Arbor.Persistence.Event,
      Arbor.Persistence.EventLog,
      Arbor.Persistence.Filter,
      Arbor.Persistence.QueryableStore,
      Arbor.Persistence.Record
    ],
    exports: []

  alias Arbor.Persistence.{
    BufferedStore,
    ContractProviders,
    Event,
    EventLog,
    Filter,
    Record
  }

  alias Arbor.Persistence.Core.Authorization
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient

  # ---------------------------------------------------------------
  # Authorized API (for agent callers)
  # ---------------------------------------------------------------

  @doc """
  Store a value with authorization check.

  Verifies the agent has the `arbor://persistence/write/{store}` capability
  before storing. Use this for agent-initiated writes where authorization
  should be enforced.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `name` - The store name
  - `backend` - The backend module
  - `key` - The key to store under
  - `value` - The value to store
  - `opts` - Options passed to `put/5`, plus optional `:trace_id` for correlation

  ## Returns

  - `:ok` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  - `{:error, reason}` on other errors
  """
  @spec authorize_write(String.t(), atom(), module(), String.t(), term(), keyword()) ::
          :ok
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()} | term()}
  def authorize_write(agent_id, name, backend, key, value, opts \\ []) do
    with {:ok, opts} <- normalize_authorization_opts(opts),
         :ok <- validate_store_name(name) do
      resource = "arbor://persistence/write/#{name}"
      {trace_id, opts} = Keyword.pop(opts, :trace_id)

      case Authorization.authorize(agent_id, resource, :write, trace_id: trace_id) do
        {:ok, :authorized} -> put(name, backend, key, value, opts)
        {:ok, :pending_approval, proposal_id} -> {:ok, :pending_approval, proposal_id}
        {:error, reason} -> {:error, {:unauthorized, reason}}
      end
    end
  end

  @doc """
  Retrieve a value with authorization check.

  Verifies the agent has the `arbor://persistence/read/{store}` capability
  before reading. Use this for agent-initiated reads where authorization
  should be enforced.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `name` - The store name
  - `backend` - The backend module
  - `key` - The key to read
  - `opts` - Options passed to `get/4`, plus optional `:trace_id` for correlation

  ## Returns

  - `{:ok, value}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  - `{:error, :not_found}` if key doesn't exist
  - `{:error, reason}` on other errors
  """
  @spec authorize_read(String.t(), atom(), module(), String.t(), keyword()) ::
          {:ok, term()}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()} | :not_found | term()}
  def authorize_read(agent_id, name, backend, key, opts \\ []) do
    with {:ok, opts} <- normalize_authorization_opts(opts),
         :ok <- validate_store_name(name) do
      resource = "arbor://persistence/read/#{name}"
      {trace_id, opts} = Keyword.pop(opts, :trace_id)

      case Authorization.authorize(agent_id, resource, :read, trace_id: trace_id) do
        {:ok, :authorized} -> get(name, backend, key, opts)
        {:ok, :pending_approval, proposal_id} -> {:ok, :pending_approval, proposal_id}
        {:error, reason} -> {:error, {:unauthorized, reason}}
      end
    end
  end

  @doc """
  Append events to a stream with authorization check.

  Verifies the agent has the `arbor://persistence/write/{store}` capability
  before appending. Use this for agent-initiated event writes.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `name` - The store name
  - `backend` - The backend module
  - `stream_id` - The stream to append to
  - `events` - Event(s) to append
  - `opts` - Options passed to `EventLogClient.append/5`, plus optional `:trace_id` for correlation

  ## Returns

  - `{:ok, events}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  - `{:error, reason}` on other errors
  """
  @spec authorize_append(
          String.t(),
          atom(),
          module(),
          String.t(),
          [Event.t()] | Event.t(),
          keyword()
        ) ::
          {:ok, [Event.t()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()} | term()}
  def authorize_append(agent_id, name, backend, stream_id, events, opts \\ []) do
    result =
      EventLog.with_operation_deadline(opts, fn normalized_opts, _deadline_mono ->
        with :ok <- validate_store_name(name) do
          resource = "arbor://persistence/write/#{name}"
          {trace_id, append_opts} = Keyword.pop(normalized_opts, :trace_id)

          case Authorization.authorize(agent_id, resource, :write, trace_id: trace_id) do
            {:ok, :authorized} ->
              EventLogClient.append(name, backend, stream_id, events, append_opts)

            {:ok, :pending_approval, proposal_id} ->
              {:ok, :pending_approval, proposal_id}

            {:error, reason} ->
              {:error, {:unauthorized, reason}}
          end
        end
      end)

    case result do
      {:error, :invalid_precondition} -> {:error, :invalid_options}
      other -> other
    end
  end

  @doc """
  Read events from a stream with authorization check.

  Verifies the agent has the `arbor://persistence/read/{store}` capability
  before reading. Use this for agent-initiated stream reads.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `name` - The store name
  - `backend` - The backend module
  - `stream_id` - The stream to read from
  - `opts` - Options passed to `EventLogClient.read_stream/4`, plus optional `:trace_id` for correlation

  ## Returns

  - `{:ok, events}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  - `{:error, reason}` on other errors
  """
  @spec authorize_read_stream(String.t(), atom(), module(), String.t(), keyword()) ::
          {:ok, [Event.t()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()} | term()}
  def authorize_read_stream(agent_id, name, backend, stream_id, opts \\ []) do
    with {:ok, opts} <- normalize_authorization_opts(opts),
         :ok <- validate_store_name(name) do
      resource = "arbor://persistence/read/#{name}"
      {trace_id, opts} = Keyword.pop(opts, :trace_id)

      case Authorization.authorize(agent_id, resource, :read, trace_id: trace_id) do
        {:ok, :authorized} -> EventLogClient.read_stream(name, backend, stream_id, opts)
        {:ok, :pending_approval, proposal_id} -> {:ok, :pending_approval, proposal_id}
        {:error, reason} -> {:error, {:unauthorized, reason}}
      end
    end
  end

  # ---------------------------------------------------------------
  # Store operations
  # ---------------------------------------------------------------

  @doc """
  Return the code-owned authority mode of a named BufferedStore.

  Callers cannot override whether the store is deliberate ETS-only state or a
  configured backend, nor the backend's durability classification.
  """
  @spec buffered_store_authority_mode(atom()) ::
          {:ok,
           :ephemeral
           | {:backend,
              :volatile | :process_lifetime | :application_restart | :node_restart | :unknown}}
          | {:error, atom()}
  def buffered_store_authority_mode(name) when is_atom(name) do
    BufferedStore.authority_mode(name: name)
  end

  def buffered_store_authority_mode(_name), do: {:error, :invalid_store}

  @doc """
  Return closed startup hydration health for a named BufferedStore.

  Status payload includes only status, loaded_count, configured_limit, and a
  stable reason atom.
  """
  @spec buffered_store_hydration_status(atom()) ::
          {:ok,
           %{
             status: :ready | :failed | :unavailable,
             loaded_count: non_neg_integer(),
             configured_limit: pos_integer(),
             reason: atom()
           }}
          | {:error, atom()}
  def buffered_store_hydration_status(name) when is_atom(name) do
    BufferedStore.hydration_status(name: name)
  end

  def buffered_store_hydration_status(_name), do: {:error, :invalid_store}

  @doc "Authoritatively read a key through a named BufferedStore."
  @spec buffered_store_authoritative_get(atom(), String.t()) ::
          {:ok, term()} | {:error, :not_found | atom()}
  def buffered_store_authoritative_get(name, key) when is_atom(name) and is_binary(key) do
    BufferedStore.authoritative_get(key, name: name)
  end

  def buffered_store_authoritative_get(_name, _key), do: {:error, :invalid_request}

  @doc "Return a bounded deterministic authoritative key inventory from a named BufferedStore."
  @spec buffered_store_authoritative_list(atom()) :: {:ok, [String.t()]} | {:error, atom()}
  def buffered_store_authoritative_list(name) when is_atom(name) do
    BufferedStore.authoritative_list(name: name)
  end

  def buffered_store_authoritative_list(_name), do: {:error, :invalid_store}

  @doc "Return a bounded deterministic authoritative key inventory matching a prefix."
  @spec buffered_store_authoritative_list_by_prefix(atom(), String.t()) ::
          {:ok, [String.t()]} | {:error, atom()}
  def buffered_store_authoritative_list_by_prefix(name, prefix)
      when is_atom(name) and is_binary(prefix) do
    BufferedStore.authoritative_list_by_prefix(prefix, name: name)
  end

  def buffered_store_authoritative_list_by_prefix(_name, _prefix),
    do: {:error, :invalid_request}

  @doc "Return a bounded deterministic authoritative key/value snapshot."
  @spec buffered_store_authoritative_entries(atom()) ::
          {:ok, [{String.t(), term()}]} | {:error, atom()}
  def buffered_store_authoritative_entries(name) when is_atom(name) do
    BufferedStore.authoritative_entries(name: name)
  end

  def buffered_store_authoritative_entries(_name), do: {:error, :invalid_store}

  @doc "Synchronously acknowledge a named BufferedStore put before cache projection."
  @spec buffered_store_acknowledged_put(atom(), String.t(), term()) ::
          {:ok, term()} | {:error, atom()}
  def buffered_store_acknowledged_put(name, key, value)
      when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_put(key, value, name: name)
  end

  def buffered_store_acknowledged_put(_name, _key, _value),
    do: {:error, :invalid_request}

  @doc "Synchronously acknowledge a named BufferedStore delete before cache projection."
  @spec buffered_store_acknowledged_delete(atom(), String.t()) :: :ok | {:error, atom()}
  def buffered_store_acknowledged_delete(name, key) when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_delete(key, name: name)
  end

  def buffered_store_acknowledged_delete(_name, _key), do: {:error, :invalid_request}

  @doc "Perform acknowledged CAS through a named BufferedStore and update its cache."
  @spec buffered_store_acknowledged_compare_and_swap(
          atom(),
          String.t(),
          :not_found | {:value, term()},
          term()
        ) :: {:ok, term()} | {:error, atom()}
  def buffered_store_acknowledged_compare_and_swap(name, key, expected, replacement)
      when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_compare_and_swap(key, expected, replacement, name: name)
  end

  def buffered_store_acknowledged_compare_and_swap(_name, _key, _expected, _replacement),
    do: {:error, :invalid_request}

  @doc "Atomically compare-delete through a named BufferedStore and evict its cache on success."
  @spec buffered_store_acknowledged_compare_and_delete(atom(), String.t(), term()) ::
          :ok | {:error, atom()}
  def buffered_store_acknowledged_compare_and_delete(name, key, expected)
      when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_compare_and_delete(key, expected, name: name)
  end

  def buffered_store_acknowledged_compare_and_delete(_name, _key, _expected),
    do: {:error, :invalid_request}

  @doc "Store a value under the given key using the specified backend."
  @spec put(atom(), module(), String.t(), term(), keyword()) :: :ok | {:error, term()}
  def put(name, backend, key, value, opts \\ []) do
    backend.put(key, value, Keyword.put(opts, :name, name))
  end

  @doc "Retrieve a value by key using the specified backend."
  @spec get(atom(), module(), String.t(), keyword()) ::
          {:ok, term()} | {:error, :not_found} | {:error, term()}
  def get(name, backend, key, opts \\ []) do
    backend.get(key, Keyword.put(opts, :name, name))
  end

  @doc "Delete a value by key."
  @spec delete(atom(), module(), String.t(), keyword()) :: :ok | {:error, term()}
  def delete(name, backend, key, opts \\ []) do
    backend.delete(key, Keyword.put(opts, :name, name))
  end

  @doc "List all keys."
  @spec list(atom(), module(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def list(name, backend, opts \\ []) do
    backend.list(Keyword.put(opts, :name, name))
  end

  @doc "Check if a key exists."
  @spec exists?(atom(), module(), String.t(), keyword()) :: boolean()
  def exists?(name, backend, key, opts \\ []) do
    if function_exported?(backend, :exists?, 2) do
      backend.exists?(key, Keyword.put(opts, :name, name))
    else
      case get(name, backend, key, opts) do
        {:ok, _} -> true
        _ -> false
      end
    end
  end

  @doc """
  Atomically compare-and-swap a key via the public facade.

  Delegates only when the backend exports `compare_and_swap/4`. Otherwise
  returns `{:error, :unsupported}`. Consumers must not call backend internals.
  """
  @spec compare_and_swap(
          atom(),
          module(),
          String.t(),
          :not_found | {:value, term()},
          term(),
          keyword()
        ) ::
          {:ok, term()} | {:error, :conflict | :unsupported | term()}
  def compare_and_swap(name, backend, key, expected, replacement, opts \\ []) do
    if supports_compare_and_swap?(backend) do
      backend.compare_and_swap(key, expected, replacement, Keyword.put(opts, :name, name))
    else
      {:error, :unsupported}
    end
  end

  @doc """
  Atomically compare-and-delete a live key via the public facade.

  Delegates only when the backend exports `compare_and_delete/3`. Otherwise
  returns `{:error, :unsupported}`. Structured Records fence on
  generation+revision; ordinary values use exact term equality and retain the
  documented delete/reinsert ABA limitation.
  """
  @spec compare_and_delete(atom(), module(), String.t(), term(), keyword()) ::
          :ok | {:error, :conflict | :unsupported | term()}
  def compare_and_delete(name, backend, key, expected, opts \\ []) do
    if supports_compare_and_delete?(backend) do
      backend.compare_and_delete(key, expected, Keyword.put(opts, :name, name))
    else
      {:error, :unsupported}
    end
  end

  @doc """
  Report a backend's code-owned durability class via the public facade.

  Returns `{:ok, class}` when the backend exports `durability_class/1`, else
  `{:error, :unsupported}`.
  """
  @spec durability_class(atom(), module(), keyword()) ::
          {:ok, :volatile | :process_lifetime | :application_restart | :node_restart}
          | {:error, :unsupported}
  def durability_class(name, backend, opts \\ []) do
    if supports_durability_class?(backend) do
      callback_opts =
        opts
        |> Keyword.drop([:durability_class, :durability])
        |> Keyword.put(:name, name)

      class = backend.durability_class(callback_opts)
      {:ok, class}
    else
      {:error, :unsupported}
    end
  end

  @doc """
  True when the backend module is loaded and exports linearizable `compare_and_swap/4`.
  """
  @spec supports_compare_and_swap?(module()) :: boolean()
  def supports_compare_and_swap?(backend) when is_atom(backend) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :compare_and_swap, 4)
  end

  def supports_compare_and_swap?(_backend), do: false

  @doc """
  True when the backend module is loaded and exports linearizable
  `compare_and_delete/3`.
  """
  @spec supports_compare_and_delete?(module()) :: boolean()
  def supports_compare_and_delete?(backend) when is_atom(backend) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :compare_and_delete, 3)
  end

  def supports_compare_and_delete?(_backend), do: false

  @doc """
  True when the backend module is loaded and exports `durability_class/1`.
  """
  @spec supports_durability_class?(module()) :: boolean()
  def supports_durability_class?(backend) when is_atom(backend) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :durability_class, 1)
  end

  def supports_durability_class?(_backend), do: false

  # ---------------------------------------------------------------
  # QueryableStore operations
  # ---------------------------------------------------------------

  @doc "Query records using a Filter."
  @spec query(atom(), module(), Filter.t(), keyword()) ::
          {:ok, [Record.t()]} | {:error, term()}
  def query(name, backend, filter, opts \\ []) do
    if owner_validates_filter?(backend) or ContractProviders.filter?(filter),
      do: backend.query(filter, Keyword.put(opts, :name, name)),
      else: {:error, :invalid_filter}
  end

  @doc "Count records matching a Filter."
  @spec count(atom(), module(), Filter.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def count(name, backend, filter, opts \\ []) do
    if owner_validates_filter?(backend) or ContractProviders.filter?(filter),
      do: backend.count(filter, Keyword.put(opts, :name, name)),
      else: {:error, :invalid_filter}
  end

  @doc "Aggregate a numeric field across matching records."
  @spec aggregate(atom(), module(), Filter.t(), atom(), atom(), keyword()) ::
          {:ok, number() | nil} | {:error, term()}
  def aggregate(name, backend, filter, field, operation, opts \\ []) do
    if owner_validates_filter?(backend) or ContractProviders.filter?(filter),
      do: backend.aggregate(filter, field, operation, Keyword.put(opts, :name, name)),
      else: {:error, :invalid_filter}
  end

  # These backends admit the exact Filter under their selected owner's binding.
  # Avoid checking the current global composition before they can select that owner.
  defp owner_validates_filter?(backend) do
    backend in [
      BufferedStore,
      Arbor.Persistence.QueryableStore.Agent,
      Arbor.Persistence.QueryableStore.ETS
    ]
  end

  defp normalize_authorization_opts(opts) do
    case EventLog.normalize_opts(opts) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _reason} -> {:error, :invalid_options}
    end
  end

  defp validate_store_name(name) when is_atom(name) and not is_nil(name), do: :ok
  defp validate_store_name(_name), do: {:error, :invalid_precondition}
end
