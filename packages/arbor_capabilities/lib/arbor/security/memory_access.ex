defmodule Arbor.Security.MemoryAccess do
  @moduledoc """
  Caller-owned private-memory admission and durable provenance.

  Exchange an authenticated chat receipt, activate its engagement, recheck live
  read/write authority, then close the admission from its owning process. A copied
  token does not transfer that ownership. Owner bindings recheck the current
  canonical conversation owner; receipt and admission tokens remain opaque.

  Attestation requires current admitted write authority. Historical verification
  proves origin under the persisted signing root; it does not grant a current
  read, establish freshness or authorize another principal. Records, transcript
  sources, goal snapshots and relationship snapshots keep distinct purposes.

  This facade also supplies the ten existing callbacks used by a host-configured
  Memory private-authority port. It starts no process and changes no policy,
  grant, timeout, token representation or stored module identity.
  """

  alias Arbor.Security
  alias Arbor.Security.Contracts.PrivateMemoryAdmission
  alias Arbor.Security.DeliveryReceiptBroker

  @type error_result :: {:error, term()}

  @doc "Exchange an exact authenticated chat receipt for a pending, caller-owned memory admission."
  @spec exchange_private_memory_receipt(term(), String.t(), String.t(), map()) ::
          {:ok, term()} | error_result()
  defdelegate exchange_private_memory_receipt(receipt, agent_id, sender_id, context),
    to: Arbor.Security.PrivateMemory,
    as: :exchange

  @doc "Activate a pending admission once, binding immutable engagement provenance."
  @spec activate_private_memory_admission(term(), String.t()) :: :ok | error_result()
  defdelegate activate_private_memory_admission(admission, engagement_id),
    to: Arbor.Security.PrivateMemory,
    as: :activate

  @doc "Compare a receipt-owned engagement fence with the resolved private scope without activating it."
  @spec check_private_memory_engagement(term(), String.t()) :: :ok | error_result()
  defdelegate check_private_memory_engagement(admission, engagement_id),
    to: Arbor.Security.PrivateMemory,
    as: :check_engagement

  @doc "Check live receipt-derived pair scope and current chat and memory capabilities."
  @spec authorize_private_memory_turn(term(), :read | :write) :: {:ok, map()} | error_result()
  defdelegate authorize_private_memory_turn(admission, operation),
    to: Arbor.Security.PrivateMemory,
    as: :authorize

  @doc "Close a memory admission. Only its owning process may close an active token."
  @spec close_private_memory_admission(term()) :: :ok | error_result()
  defdelegate close_private_memory_admission(admission),
    to: Arbor.Security.PrivateMemory,
    as: :close

  @doc "Attest one closed private memory record using admitted ownership and the persisted system root."
  @spec attest_private_memory_record(term(), map()) :: {:ok, map()} | error_result()
  defdelegate attest_private_memory_record(admission, descriptor),
    to: Arbor.Security.PrivateMemory,
    as: :attest

  @doc "Verify historical private record authenticity; this does not authorize a current read."
  @spec verify_private_memory_record(map(), map()) :: :ok | error_result()
  defdelegate verify_private_memory_record(descriptor, stamp),
    to: Arbor.Security.PrivateMemory,
    as: :verify

  @doc "Attest a closed transcript source before append; the stamp does not prove commit."
  @spec attest_private_memory_source(term(), map()) :: {:ok, map()} | error_result()
  defdelegate attest_private_memory_source(admission, descriptor),
    to: Arbor.Security.PrivateMemory,
    as: :attest_source

  @doc "Verify historical transcript source provenance against the current persisted root."
  @spec verify_private_memory_source(map(), map()) :: :ok | error_result()
  defdelegate verify_private_memory_source(descriptor, stamp),
    to: Arbor.Security.PrivateMemory,
    as: :verify_source

  @doc "Attest a vector record for a verified original source using current same-owner admission."
  @spec attest_private_memory_record_from_source(term(), map(), map(), map()) ::
          {:ok, map()} | error_result()
  defdelegate attest_private_memory_record_from_source(admission, descriptor, source, stamp),
    to: Arbor.Security.PrivateMemory,
    as: :attest_record_from_source

  @doc "Attest a closed private goal snapshot with current receipt-derived write authority."
  @spec attest_private_goal_snapshot(term(), map()) :: {:ok, map()} | error_result()
  defdelegate attest_private_goal_snapshot(admission, descriptor),
    to: Arbor.Security.PrivateMemory,
    as: :attest_goal_snapshot

  @doc "Verify private goal snapshot origin under the persisted current root; not read authority."
  @spec verify_private_goal_snapshot(map(), map()) :: :ok | error_result()
  defdelegate verify_private_goal_snapshot(descriptor, stamp),
    to: Arbor.Security.PrivateMemory,
    as: :verify_goal_snapshot

  @doc "Attest a closed private relationship snapshot with current receipt-derived write authority."
  @spec attest_private_relationship_snapshot(term(), map()) :: {:ok, map()} | error_result()
  defdelegate attest_private_relationship_snapshot(admission, descriptor),
    to: Arbor.Security.PrivateMemory,
    as: :attest_relationship_snapshot

  @doc "Verify private relationship origin under the current persisted root; not read authority or freshness."
  @spec verify_private_relationship_snapshot(map(), map()) :: :ok | error_result()
  defdelegate verify_private_relationship_snapshot(descriptor, stamp),
    to: Arbor.Security.PrivateMemory,
    as: :verify_relationship_snapshot

  @doc "Return the live admission binding after checking its current canonical conversation owner."
  @spec private_memory_owner_binding(term()) :: {:ok, map()} | error_result()
  def private_memory_owner_binding(admission) do
    with {:ok, token} <- PrivateMemoryAdmission.token(admission),
         {:ok, binding} <- DeliveryReceiptBroker.memory_binding(token),
         {:ok, owner} <- Security.resolve_conversation_owner(binding.authenticated_principal_id),
         true <- owner == binding.canonical_owner_id do
      {:ok, binding}
    else
      _ -> {:error, :unauthorized}
    end
  end
end
