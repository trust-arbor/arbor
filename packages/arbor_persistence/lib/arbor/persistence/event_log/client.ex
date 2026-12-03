defmodule Arbor.Persistence.EventLog.Client do
  @moduledoc """
  Public client operations for a configured EventLog backend.

  A caller supplies the store name and backend. The host owns backend lifetime,
  authorization, and any product-specific persistence configuration.
  """

  alias Arbor.Persistence.Contracts.AppendOperation
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog
  alias Arbor.Persistence.EventLog.BoundedWorker

  # ---------------------------------------------------------------
  # EventLog operations
  # ---------------------------------------------------------------

  @doc "Construct an event through the public persistence boundary; does not append it."
  @spec new_event(String.t(), String.t(), map(), keyword()) :: Event.t()
  def new_event(stream_id, type, data, opts \\ []),
    do: Event.new(stream_id, type, data, opts)

  @doc "Append events to a stream."
  @spec append(atom(), module(), String.t(), [Event.t()] | Event.t(), keyword()) ::
          EventLog.append_result()
  def append(name, backend, stream_id, events, opts \\ []) do
    EventLog.with_operation_deadline(opts, fn normalized_opts, deadline_mono ->
      with :ok <- validate_store_name(name),
           :ok <- validate_backend(backend, :append, 3),
           backend_opts = Keyword.put(normalized_opts, :name, name),
           {:ok, events, _preconditions, operation, ^deadline_mono} <-
             EventLog.prepare_append(stream_id, events, backend_opts) do
        case dispatch_backend(fn -> backend.append(stream_id, events, backend_opts) end) do
          {:ok, result} ->
            EventLog.accept_completion(
              result,
              operation,
              deadline_mono,
              System.monotonic_time(:millisecond)
            )

          {:error, :dispatch_uncertain} ->
            EventLog.indeterminate(operation)
        end
      end
    end)
  end

  @doc """
  Compute the canonical identity fingerprint for one EventLog event.

  This is the public adapter boundary for components that must construct or
  validate committed append acknowledgements without depending on EventLog
  internals. Invalid stream or event input returns `nil`.
  """
  @spec canonical_event_fingerprint(String.t(), Event.t()) :: String.t() | nil
  def canonical_event_fingerprint(stream_id, event),
    do: EventLog.event_fingerprint(stream_id, event)

  @doc """
  Verify that one positioned committed event is the exact durable
  acknowledgement of a submitted event.

  Assigned positions may differ because the backend owns them. Event identity,
  content, stream, and the backend-reported operation fingerprint must match the
  canonical submitted event.
  """
  @spec committed_event_matches_submission?(String.t(), Event.t(), Event.t()) :: boolean()
  def committed_event_matches_submission?(
        stream_id,
        %Event{id: submitted_id, stream_id: submitted_stream_id} = submitted,
        %Event{
          id: committed_id,
          stream_id: committed_stream_id,
          event_number: event_number,
          global_position: global_position,
          operation_fingerprint: reported_fingerprint
        } = committed
      )
      when submitted_stream_id == stream_id and committed_stream_id == stream_id and
             submitted_id == committed_id and is_integer(event_number) and event_number > 0 and
             is_integer(global_position) and global_position > 0 and
             is_binary(reported_fingerprint) do
    expected_fingerprint = EventLog.event_fingerprint(stream_id, submitted)

    is_binary(expected_fingerprint) and reported_fingerprint == expected_fingerprint and
      EventLog.event_fingerprint_matches?(stream_id, committed, expected_fingerprint)
  rescue
    _ -> false
  end

  def committed_event_matches_submission?(_stream_id, _submitted, _committed), do: false

  @doc "Reconcile an indeterminate append by exact event identity."
  @spec reconcile_append(atom(), module(), AppendOperation.t(), keyword()) ::
          EventLog.append_reconciliation()
  def reconcile_append(name, backend, operation, opts \\ []) do
    EventLog.with_operation_deadline(opts, fn normalized_opts, deadline_mono ->
      with :ok <- validate_store_name(name),
           {:ok, operation} <- EventLog.validate_operation(operation),
           :ok <- validate_backend(backend, :reconcile_append, 2),
           backend_opts = Keyword.put(normalized_opts, :name, name) do
        case dispatch_backend(fn -> backend.reconcile_append(operation, backend_opts) end) do
          {:ok, result} ->
            EventLog.accept_completion(
              result,
              operation,
              deadline_mono,
              System.monotonic_time(:millisecond)
            )

          {:error, :dispatch_uncertain} ->
            EventLog.indeterminate(operation)
        end
      else
        {:error, :backend_unavailable} -> {:error, :reconciliation_not_supported}
        {:error, _reason} = error -> error
      end
    end)
  end

  @doc """
  Permanently purge one complete EventLog stream.

  The supported backend must prove that its event, version, identity, and
  operation-fence surfaces no longer retain the stream before returning `:ok`.
  Timeout or worker failure after dispatch returns
  `{:error, {:purge_indeterminate, stream_id}}`; retrying is idempotent.
  """
  @spec purge_stream(atom(), module(), String.t(), keyword()) :: EventLog.purge_result()
  def purge_stream(name, backend, stream_id, opts \\ []) do
    EventLog.with_operation_deadline(opts, :purge, fn normalized_opts, deadline_mono ->
      backend_opts = Keyword.put(normalized_opts, :name, name)

      with :ok <- validate_store_name(name),
           {:ok, backend_opts, ^deadline_mono} <-
             EventLog.prepare_purge(stream_id, backend_opts),
           :ok <- validate_backend(backend, :purge_stream, 2) do
        case BoundedWorker.run(
               fn ->
                 EventLog.with_inherited_deadline(deadline_mono, fn ->
                   backend.purge_stream(stream_id, backend_opts)
                   |> EventLog.stamp_completion()
                 end)
               end,
               deadline_mono
             ) do
          {:ok, completion} ->
            EventLog.accept_purge_completion(completion, stream_id, deadline_mono)

          {:error, _uncertain} ->
            EventLog.purge_indeterminate(stream_id)
        end
      else
        {:error, :backend_unavailable} -> {:error, :purge_not_supported}
        {:error, _reason} = error -> error
      end
    end)
  end

  @doc """
  Prove whether one complete EventLog stream is absent.

  Read-only authority for every backend-owned event, version, identity,
  subscriber, and operation-fence surface on the exact stream. Returns
  `{:ok, true}` only after a serialized complete-state check proves absence,
  `{:ok, false}` when retained state is observed, and a closed error for
  unsupported backends or post-dispatch uncertainty.
  """
  @spec event_stream_absent?(atom(), module(), String.t(), keyword()) :: EventLog.absence_result()
  def event_stream_absent?(name, backend, stream_id, opts \\ []) do
    EventLog.with_operation_deadline(opts, :absence, fn normalized_opts, deadline_mono ->
      backend_opts = Keyword.put(normalized_opts, :name, name)

      with :ok <- validate_store_name(name),
           {:ok, backend_opts, ^deadline_mono} <-
             EventLog.prepare_absence(stream_id, backend_opts),
           :ok <- validate_backend(backend, :stream_absent, 2) do
        case BoundedWorker.run(
               fn ->
                 EventLog.with_inherited_deadline(deadline_mono, fn ->
                   backend.stream_absent(stream_id, backend_opts)
                   |> EventLog.stamp_completion()
                 end)
               end,
               deadline_mono
             ) do
          {:ok, completion} ->
            EventLog.accept_absence_completion(completion, stream_id, deadline_mono)

          {:error, _uncertain} ->
            EventLog.absence_indeterminate(stream_id)
        end
      else
        {:error, :backend_unavailable} -> {:error, :absence_not_supported}
        {:error, _reason} = error -> error
      end
    end)
  end

  @doc "Read events from a stream."
  @spec read_stream(atom(), module(), String.t(), keyword()) ::
          {:ok, [Event.t()]} | {:error, term()}
  def read_stream(name, backend, stream_id, opts \\ []) do
    backend.read_stream(stream_id, Keyword.put(opts, :name, name))
  end

  @doc "Read a bounded page from an inclusive stream event-number range."
  @spec read_stream_range(atom(), module(), String.t(), keyword()) ::
          {:ok, [Event.t()]} | {:error, term()}
  def read_stream_range(name, backend, stream_id, opts \\ []) do
    with :ok <- validate_store_name(name),
         :ok <- validate_backend(backend, :read_stream_range, 2),
         {:ok, _range} <- EventLog.validate_stream_range(stream_id, opts) do
      backend.read_stream_range(stream_id, Keyword.put(opts, :name, name))
    end
  end

  @doc "Read one stream-scoped immutable event fingerprint by exact ID."
  @spec event_identity(atom(), module(), String.t(), String.t(), keyword()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def event_identity(name, backend, stream_id, event_id, opts \\ []) do
    with :ok <- validate_store_name(name),
         :ok <- validate_backend(backend, :event_identity, 3),
         {:ok, _max_event_number} <- EventLog.validate_identity_read(stream_id, event_id, opts) do
      backend.event_identity(stream_id, event_id, Keyword.put(opts, :name, name))
    end
  end

  @doc "Read at most five exact event records and their pinned head, without stream replay."
  def read_event_records(name, backend, stream_id, event_ids, opts \\ []) do
    reader = Arbor.Persistence.EventLog.EventRecords

    with :ok <- validate_store_name(name),
         {:ok, bound} <- reader.validate_request(stream_id, event_ids, opts),
         true <-
           is_atom(backend) and Code.ensure_loaded?(backend) and
             function_exported?(backend, :read_event_records, 3),
         {:ok, result} <-
           backend.read_event_records(stream_id, event_ids, Keyword.put(opts, :name, name)) do
      reader.validate_result(stream_id, event_ids, bound, result)
    else
      false -> {:error, :event_records_not_supported}
      {:error, _} = error -> error
      _ -> {:error, :event_records_invalid}
    end
  rescue
    _ -> {:error, :backend_unavailable}
  catch
    _, _ -> {:error, :backend_unavailable}
  end

  @doc "Read the current stream head, optionally bounded by backend-owned freshness."
  @spec read_stream_head(atom(), module(), String.t(), keyword()) ::
          {:ok, Event.t() | nil} | {:error, term()}
  def read_stream_head(name, backend, stream_id, opts \\ []) do
    backend_opts = Keyword.put(opts, :name, name)

    with {:ok, _max_current_age_ms} <- EventLog.validate_head_read(stream_id, backend_opts) do
      backend.read_stream_head(stream_id, backend_opts)
    end
  end

  @doc "Read all events across all streams."
  @spec read_all(atom(), module(), keyword()) :: {:ok, [Event.t()]} | {:error, term()}
  def read_all(name, backend, opts \\ []) do
    backend.read_all(Keyword.put(opts, :name, name))
  end

  @doc "Check if a stream exists."
  @spec stream_exists?(atom(), module(), String.t(), keyword()) :: boolean()
  def stream_exists?(name, backend, stream_id, opts \\ []) do
    backend.stream_exists?(stream_id, Keyword.put(opts, :name, name))
  end

  @doc """
  Get the authoritative current version of a stream.

  A non-authoritative projection returns
  `{:error, :stream_version_unavailable}`. Use
  `resident_projected_stream_version/4` only when explicitly inspecting
  projection residency.
  """
  @spec stream_version(atom(), module(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def stream_version(name, backend, stream_id, opts \\ []) do
    backend.stream_version(stream_id, Keyword.put(opts, :name, name))
  end

  @doc """
  Return the highest event number currently resident for one projected stream.

  This value is non-authoritative observation only. It returns zero when no
  event for the stream is resident. Unsupported backends return
  `{:error, :projection_not_supported}` and authoritative backends return
  `{:error, :projection_mode_required}`.
  """
  @spec resident_projected_stream_version(atom(), module(), String.t(), keyword()) ::
          {:ok, non_neg_integer()}
          | {:error, EventLog.projection_control_error()}
  def resident_projected_stream_version(name, backend, stream_id, opts \\ []) do
    with :ok <- validate_store_name(name),
         {:ok, normalized_opts} <-
           EventLog.validate_projection_stream_request(stream_id, opts),
         :ok <- validate_backend(backend, :resident_projected_stream_version, 2) do
      backend.resident_projected_stream_version(
        stream_id,
        Keyword.put(normalized_opts, :name, name)
      )
    else
      {:error, :backend_unavailable} -> {:error, :projection_not_supported}
      {:error, _reason} = error -> error
    end
  end

  @doc "List all known stream IDs."
  @spec list_streams(atom(), module(), keyword()) :: {:ok, [String.t()]}
  def list_streams(name, backend, opts \\ []) do
    backend.list_streams(Keyword.put(opts, :name, name))
  end

  @doc "Get the number of distinct streams."
  @spec stream_count(atom(), module(), keyword()) :: {:ok, non_neg_integer()}
  def stream_count(name, backend, opts \\ []) do
    backend.stream_count(Keyword.put(opts, :name, name))
  end

  @doc "Get the total number of events across all streams."
  @spec event_count(atom(), module(), keyword()) :: {:ok, non_neg_integer()}
  def event_count(name, backend, opts \\ []) do
    backend.event_count(Keyword.put(opts, :name, name))
  end

  @doc """
  Project events another component already committed durably into a backend.

  This is a **non-authoritative** operation: the caller supplies each event's
  exact `event_number`, `global_position`, and canonical `operation_fingerprint`,
  and the backend assigns nothing. The complete batch is validated before any
  mutation, so a conflict leaves every backend surface unchanged, and
  re-projecting a byte-identical batch is idempotent.

  Backends that do not implement projection return
  `{:error, :projection_not_supported}`; a backend running in its ordinary
  authoritative mode returns `{:error, :projection_mode_required}`. Check
  `supports_projection?/1` first when the backend is not statically known.
  """
  @spec project_committed_events(atom(), module(), [Event.t()], keyword()) ::
          EventLog.projection_result() | {:error, :projection_not_supported}
  def project_committed_events(name, backend, events, opts \\ []) do
    with :ok <- validate_store_name(name),
         :ok <- validate_backend(backend, :project_committed_events, 2),
         {:ok, normalized_opts} <- EventLog.normalize_opts(opts) do
      backend.project_committed_events(events, Keyword.put(normalized_opts, :name, name))
    else
      {:error, :backend_unavailable} -> {:error, :projection_not_supported}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Evict every resident projection surface for exactly one stream.

  This is an idempotent cache operation, not a durable purge. Success reports
  only the number of resident event payloads removed and makes no claim that
  the stream is absent from its authoritative store. Byte-identical events may
  be projected again afterward.

  `:timeout_ms` sets one `1..60_000` millisecond facade deadline (default
  `5_000`) across backend dispatch and reply. The timeout control is consumed
  by this facade and is never passed into the backend's sealed projection opts.
  Timeout or worker failure returns `{:error, :backend_unavailable}`; eviction
  is idempotent and may be retried after that uncertainty.
  """
  @spec evict_projected_stream(atom(), module(), String.t(), keyword()) ::
          EventLog.projection_eviction_result()
  def evict_projected_stream(name, backend, stream_id, opts \\ []) do
    with :ok <- validate_store_name(name),
         {:ok, backend_opts, deadline_mono} <-
           EventLog.prepare_projection_eviction(stream_id, opts),
         :ok <- validate_backend(backend, :evict_projected_stream, 2) do
      case BoundedWorker.run(
             fn ->
               backend.evict_projected_stream(
                 stream_id,
                 Keyword.put(backend_opts, :name, name)
               )
             end,
             deadline_mono
           ) do
        {:ok, result} -> result
        {:error, _uncertain} -> {:error, :backend_unavailable}
      end
    else
      {:error, :backend_unavailable} -> {:error, :projection_not_supported}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  True when the backend module is loaded and exports `project_committed_events/2`.
  """
  @spec supports_projection?(module()) :: boolean()
  def supports_projection?(backend) when is_atom(backend) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :project_committed_events, 2)
  end

  def supports_projection?(_backend), do: false

  defp validate_store_name(name) when is_atom(name) and not is_nil(name), do: :ok
  defp validate_store_name(_name), do: {:error, :invalid_precondition}

  defp validate_backend(backend, function, arity) when is_atom(backend) do
    if Code.ensure_loaded?(backend) and function_exported?(backend, function, arity),
      do: :ok,
      else: {:error, :backend_unavailable}
  end

  defp validate_backend(_backend, _function, _arity), do: {:error, :backend_unavailable}

  defp dispatch_backend(fun) do
    {:ok, fun.()}
  rescue
    _error -> {:error, :dispatch_uncertain}
  catch
    _kind, _reason -> {:error, :dispatch_uncertain}
  end
end
