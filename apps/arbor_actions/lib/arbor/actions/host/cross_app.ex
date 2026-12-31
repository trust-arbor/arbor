defmodule Arbor.Actions.Host.CrossApp do
  @moduledoc "Product CrossApp operations owned by the Actions host."

  @doc """
  Reviewed hard maximum for the cross-app aggregate sequential test-stage
  budget in milliseconds.

  Distinct from the intensive Shell per-process ceiling (`1_200_000` ms).
  Coding-plan profiles bind plan wall-clock against this Actions-owned value
  when compiling `param.test_stage_timeout`; callers must not import
  `Arbor.Actions.Coding.CrossApp.Core` directly.
  """
  @spec cross_app_maximum_test_stage_timeout_ms() :: pos_integer()
  def cross_app_maximum_test_stage_timeout_ms do
    Arbor.Actions.Coding.CrossApp.Core.maximum_test_stage_timeout()
  end

  @doc """
  Reviewed hard maximum for the cross-app whole-validation stage budget in
  milliseconds.

  Derived as three intensive pre-test child ceilings plus the aggregate
  test-stage maximum. Coding-plan profiles bind plan wall-clock against this
  Actions-owned value when compiling `param.stage_timeout`; callers must not
  import `Arbor.Actions.Coding.CrossApp.Core` directly or restate the numeric
  product outside this facade.
  """
  @spec cross_app_maximum_stage_timeout_ms() :: pos_integer()
  def cross_app_maximum_stage_timeout_ms do
    Arbor.Actions.Coding.CrossApp.Core.maximum_stage_timeout()
  end

  @doc """
  Compiler-owned CrossApp original-batch work-unit pin.

  Newly compiled `cross_app` validation programs always project this value as
  `max_original_batches_per_window`. Direct action calls may omit the field.
  Callers must not import `Arbor.Actions.Coding.CrossApp.Core` or restate `20`.
  """
  @spec original_batch_pin() :: pos_integer()
  def original_batch_pin do
    Arbor.Actions.Coding.CrossApp.Core.max_original_batches_per_window()
  end

  @doc """
  Reviewed finite maximum for optional `max_original_batches_per_window` input.

  Derived from the current 20-file original-batch producer ceiling. Coding-plan
  profiles must not restate the numeric result.
  """
  @spec original_batch_ceiling() :: pos_integer()
  def original_batch_ceiling do
    Arbor.Actions.Coding.CrossApp.Core.maximum_original_batches_per_window()
  end

  @doc "Canonical digest of Core-normalized CrossApp configuration."
  @spec coding_cross_app_configuration_digest(map()) ::
          {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_configuration_digest(params) do
    Arbor.Actions.Coding.CrossApp.Core.configuration_digest(params)
  end

  @doc "Project a complete path-bearing CrossApp batch plan to compact validation batches."
  @spec coding_cross_app_compact_batch_plan(term()) :: {:ok, [map()]} | {:error, term()}
  def coding_cross_app_compact_batch_plan(batches) do
    Arbor.Actions.Coding.CrossApp.Core.compact_batch_plan(batches)
  end

  @doc "Construct a passed receipt for one full original CrossApp batch."
  @spec coding_cross_app_passed_batch_receipt(term()) :: {:ok, map()} | {:error, term()}
  def coding_cross_app_passed_batch_receipt(batch) do
    Arbor.Actions.Coding.CrossApp.Core.passed_batch_receipt(batch)
  end

  @doc "Admit a closed CrossApp identities map."
  @spec coding_cross_app_admit_identities(term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_admit_identities(identities) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.EvidenceCore.admit_identities(identities)
    end)
  end

  @doc "Canonical SHA-256 digest of a JSON-clean CrossApp evidence value."
  @spec coding_cross_app_digest(term()) :: {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_digest(value) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.EvidenceCore.digest(value)
    end)
  end

  @doc """
  Deterministic stored lineage key from admitted identities.

  Still emits the historical `xappc_` prefix so static-receipt `continuation_id`
  values remain admit-compatible. This is identity evidence, not live
  continuation authority.
  """
  @spec coding_cross_app_identity_lineage_key(term()) :: {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_identity_lineage_key(identities) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.EvidenceCore.lineage_key_for_identities(identities)
    end)
  end

  @doc "Static-receipt schema version owned by StaticReceiptCore."
  @spec coding_cross_app_static_receipt_schema_version() :: 1
  def coding_cross_app_static_receipt_schema_version do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.schema_version()
    end)
  end

  @doc "Derived JSON ceilings for CrossApp static receipts."
  @spec coding_cross_app_static_receipt_limits() :: %{required(String.t()) => pos_integer()}
  def coding_cross_app_static_receipt_limits do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.limits()
    end)
  end

  @doc "Construct a closed static pretest receipt from identities and successful checks."
  @spec coding_cross_app_static_receipt_new(term(), term()) ::
          {:ok, map(), String.t()} | {:error, atom()}
  def coding_cross_app_static_receipt_new(identities, checks) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.new_static_stage_receipt(
        identities,
        checks
      )
    end)
  end

  @doc "Admit an arbitrary closed static pretest receipt."
  @spec coding_cross_app_static_receipt_admit(term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_static_receipt_admit(receipt) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.admit_static_stage_receipt(receipt)
    end)
  end

  @doc "Canonical SHA-256 digest of an admitted static pretest receipt."
  @spec coding_cross_app_static_receipt_digest(term()) :: {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_static_receipt_digest(receipt) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.static_receipt_digest(receipt)
    end)
  end

  @doc "Compact CrossApp progress schema version owned by ProgressCore."
  @spec coding_cross_app_progress_schema_version() :: 2
  def coding_cross_app_progress_schema_version do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.schema_version()
    end)
  end

  @doc "Derived JSON ceilings for compact CrossApp progress."
  @spec coding_cross_app_progress_limits() :: %{required(String.t()) => pos_integer()}
  def coding_cross_app_progress_limits do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.limits()
    end)
  end

  @doc "Construct fresh compact CrossApp progress from injected bindings."
  @spec coding_cross_app_progress_new(term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_progress_new(bindings) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.new(bindings)
    end)
  end

  @doc "Rehydrate compact CrossApp progress against freshly injected bindings."
  @spec coding_cross_app_progress_admit(term(), term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_progress_admit(snapshot, bindings) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.admit(snapshot, bindings)
    end)
  end

  @doc "Return the closed JSON snapshot of compact CrossApp progress, or fail closed."
  @spec coding_cross_app_progress_show(term()) :: map() | {:error, atom()}
  def coding_cross_app_progress_show(state) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.show(state)
    end)
  end

  @doc "Advance compact CrossApp progress with a window observation."
  @spec coding_cross_app_progress_advance(term(), term(), term()) ::
          {:ok, map()} | {:error, atom()}
  def coding_cross_app_progress_advance(state, bindings, observation) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.advance(state, bindings, observation)
    end)
  end

  defp wrap_cross_app(fun) when is_function(fun, 0) do
    fun.()
  rescue
    _ -> {:error, :malformed_state}
  catch
    _, _ -> {:error, :malformed_state}
  end
end
