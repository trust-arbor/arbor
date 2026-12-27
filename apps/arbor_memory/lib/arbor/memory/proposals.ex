defmodule Arbor.Memory.Proposals do
  @moduledoc """
  Review operations for Memory proposals.

  `Arbor.Memory.Proposal` remains the stored value and implementation owner.
  This facade exposes only the operations used by other libraries.
  """

  alias Arbor.Memory.Proposal

  @doc "Create a review proposal for an agent."
  @spec create_proposal(String.t(), Proposal.proposal_type(), map()) ::
          {:ok, Proposal.t() | :reinforced} | {:error, term()}
  defdelegate create_proposal(agent_id, type, data), to: Proposal, as: :create

  @doc "List an agent's pending proposals, optionally filtered by type or limit."
  @spec get_proposals(String.t(), keyword()) :: {:ok, [Proposal.t()]} | {:error, term()}
  defdelegate get_proposals(agent_id, opts \\ []), to: Proposal, as: :list_pending

  @doc "Accept a proposal and return the knowledge node id."
  @spec accept_proposal(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  defdelegate accept_proposal(agent_id, proposal_id), to: Proposal, as: :accept

  @doc "Reject a proposal, optionally recording a reason."
  @spec reject_proposal(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  defdelegate reject_proposal(agent_id, proposal_id, opts \\ []), to: Proposal, as: :reject

  @doc "Defer a proposal for later review."
  @spec defer_proposal(String.t(), String.t()) :: :ok | {:error, term()}
  defdelegate defer_proposal(agent_id, proposal_id), to: Proposal, as: :defer

  @doc "Accept all pending proposals, optionally filtered by type."
  @spec accept_all_proposals(String.t(), Proposal.proposal_type() | nil) ::
          {:ok, [{String.t(), String.t()}]} | {:error, term()}
  defdelegate accept_all_proposals(agent_id, type), to: Proposal, as: :accept_all

  @doc "Return an agent's proposal statistics."
  @spec proposal_stats(String.t()) :: map()
  defdelegate proposal_stats(agent_id), to: Proposal, as: :stats
end
