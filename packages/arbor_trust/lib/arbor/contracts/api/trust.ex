defmodule Arbor.Contracts.API.Trust do
  @moduledoc """
  Public API contract for the Arbor.Trust library.

  This contract defines the facade interface that external consumers use to
  interact with the trust system. It provides a unified entry point for:

  - **Trust Profiles** - Create and manage agent trust profiles
  - **Trust Events** - Record trust-affecting events
  - **Trust Freezing** - Make an agent ask before what it may otherwise do alone

  ## Quick Start

      # Start the trust system
      {:ok, _} = Arbor.Trust.start_link()

      # Create a trust profile for an agent
      {:ok, profile} = Arbor.Trust.create_trust_profile("agent_001")

      # Record trust events
      :ok = Arbor.Trust.record_trust_event("agent_001", :action_success, %{action: "sort"})

  @version "1.0.0"
  """

  use Boundary, top_level?: true, check: [out: false], exports: :all

  alias Arbor.Types

  # ===========================================================================
  # Types
  # ===========================================================================

  @type principal_id :: Types.agent_id()
  @type trust_profile :: map()

  # ===========================================================================
  # Trust Management
  # ===========================================================================

  @doc """
  Create a new trust profile for a principal.
  """
  @callback create_trust_profile(principal_id()) ::
              {:ok, trust_profile()} | {:error, :already_exists | term()}

  @doc """
  Get the complete trust profile for a principal.

  Returns the trust profile including baseline, rules, and frozen state.
  """
  @callback get_trust_profile(principal_id()) ::
              {:ok, trust_profile()} | {:error, :not_found}

  @doc """
  Record a trust-affecting event for a principal with metadata.

  Events are recorded for audit/observability and feed the circuit breaker.
  """
  @callback record_trust_event(
              principal_id(),
              event_type :: atom(),
              metadata :: map()
            ) :: :ok

  @doc """
  Freeze the trust of a principal with a stated reason.

  A frozen principal has to ask before what its rules let it do alone, and cannot
  earn more trust. It keeps the capabilities that were granted to it explicitly.
  """
  @callback freeze_trust(
              principal_id(),
              reason :: atom()
            ) :: :ok | {:error, term()}

  @doc """
  Lift the freeze of a principal's trust.
  """
  @callback unfreeze_trust(principal_id()) ::
              :ok | {:error, term()}

  # ===========================================================================
  # Lifecycle
  # ===========================================================================

  @doc """
  Start the trust system.
  """
  @callback start_link(opts :: keyword()) :: GenServer.on_start()

  @doc """
  Check if the trust system is running and healthy.
  """
  @callback healthy?() :: boolean()
end
