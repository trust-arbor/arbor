defmodule Arbor.Agent.IdentityAliases do
  @moduledoc """
  Maps secondary OIDC identities to a primary Arbor identity.

  When a user has multiple OIDC logins (different providers, different accounts
  on the same provider), each login derives a different `human_<hash>`. Identity
  aliases let all of them resolve to a single primary identity.

  ## Storage

  Aliases are stored in the UserConfig store under a dedicated key per secondary
  identity: `"alias:<secondary_id>"` → `primary_id`.

  The primary identity also stores a list of its linked aliases under the
  `:linked_identities` config key.

  ## Usage

      # Link a secondary identity to a primary (caller must prove possession)
      IdentityAliases.link(caller_id, "human_new_hash", "human_existing_hash",
        signed_request: signed_request
      )

      # Resolve an identity (returns primary if aliased, or self)
      IdentityAliases.resolve("human_new_hash")
      #=> "human_existing_hash"

      # List all aliases for a primary identity
      IdentityAliases.list_aliases("human_existing_hash")
      #=> ["human_new_hash"]

  ## Security

  Link and unlink require **possession-proof plus capability**:

    1. a `SignedRequest` the *caller* produced from key material it holds
       (Ed25519 over a canonical payload bound to this exact mutation:
       version + operation + arguments, length-prefixed)
    2. that same caller holding `arbor://identity/alias/manage`

  Naming a principal is not proof. The server reconstructs the payload
  from the arguments it is about to act on and requires an exact match;
  it never takes the payload from the caller. It only verifies; it does
  not load a stored key and sign on a caller-named principal's behalf.

  A missing/malformed proof, a payload mismatch, and a capability denial
  are distinct `{:unauthorized_alias_management, reason}` values.

  Without this gate, alias mutation could redirect private conversation ownership.
  This is an admin-class operation. Resolve and list remain read-only; resolution
  does not authenticate a subject or transfer the primary identity's grants.
  """

  alias Arbor.Agent.IdentityAliasProofCore
  alias Arbor.Agent.UserConfig
  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Persistence.BufferedStore
  alias Arbor.Persistence.Core

  require Logger

  @store_name :arbor_user_config
  @alias_prefix "alias:"
  @manage_resource "arbor://identity/alias/manage"

  @doc """
  Link a secondary identity to a primary identity.

  Linking converges private conversation ownership on `primary_id`. The exact
  authenticated subject and its capability grants remain unchanged.
  Requires a caller-produced `SignedRequest`
  (`opts[:signed_request]`) proving possession of `caller_id`'s private
  key over this exact `link` mutation, and that principal must hold
  `arbor://identity/alias/manage` (M5).

  Returns `:ok` or `{:error, reason}`. After an error `secondary_id` is not linked to
  `primary_id`; repeating the call is safe.
  """
  @spec link(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def link(caller_id, secondary_id, primary_id, opts \\ [])
      when is_binary(caller_id) and is_binary(secondary_id) and is_binary(primary_id) do
    with :ok <- authorize_manage(caller_id, {:link, secondary_id, primary_id}, opts),
         :ok <- check_not_self(secondary_id, primary_id),
         :ok <- check_primary_not_aliased(primary_id) do
      Logger.info("[IdentityAliases] caller=#{caller_id} linking #{secondary_id} → #{primary_id}")

      do_link(secondary_id, primary_id)
    end
  end

  defp check_not_self(secondary_id, secondary_id), do: {:error, :cannot_alias_self}
  defp check_not_self(_secondary_id, _primary_id), do: :ok

  defp check_primary_not_aliased(primary_id) do
    case resolve(primary_id) do
      ^primary_id -> :ok
      resolved -> {:error, {:primary_is_alias, resolved}}
    end
  end

  # M5: authorize the caller against arbor://identity/alias/manage with a
  # caller-produced SignedRequest bound to THIS mutation. Reconstruct the
  # canonical payload from the arguments we are about to act on; never take
  # the payload from the caller. The function takes a string caller_id
  # (NOT a context map) because the callers that exist for this surface —
  # operator CLI, system-internal bootstrap, future admin LiveView — all
  # have a known principal at the call site. We never derive it from
  # process-dict ambient context here, and we never load a stored private
  # key to sign on a named principal's behalf.
  defp authorize_manage(caller_id, mutation, opts) do
    case IdentityAliasProofCore.canonical_payload(mutation) do
      {:ok, expected_payload} ->
        authorize_bound(caller_id, expected_payload, opts)

      {:error, reason} ->
        {:error, {:unauthorized_alias_management, reason}}
    end
  end

  defp authorize_bound(caller_id, expected_payload, opts) do
    case bind_mutation_proof(signed_request_from_opts(opts), expected_payload) do
      {:ok, bound_request} ->
        case Arbor.Security.authorize(caller_id, @manage_resource, :write,
               signed_request: bound_request,
               expected_resource: expected_payload,
               verify_identity: true
             ) do
          {:ok, :authorized} ->
            :ok

          {:error, reason} ->
            {:error, {:unauthorized_alias_management, reason}}

          {:ok, :pending_approval, _} ->
            {:error, {:unauthorized_alias_management, :pending_approval}}

          other ->
            {:error, {:unauthorized_alias_management, {:unexpected, other}}}
        end

      {:error, reason} ->
        {:error, {:unauthorized_alias_management, reason}}
    end
  end

  # Reconstruct, require an exact match, then proceed with the reconstructed
  # bytes so authorize never uses caller-supplied payload as the source of
  # truth. A mismatch is distinct from a proof failure and from a capability
  # denial.
  defp bind_mutation_proof(nil, _expected_payload), do: {:error, :missing_signed_request}

  defp bind_mutation_proof(signed_request, expected_payload) do
    case SignedRequest.canonicalize(signed_request) do
      {:ok, canonical} ->
        if canonical.payload == expected_payload do
          {:ok, %{canonical | payload: expected_payload}}
        else
          {:error, :payload_mismatch}
        end

      {:error, _reason} ->
        {:error, :malformed_request}
    end
  end

  defp signed_request_from_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: Keyword.get(opts, :signed_request)
  end

  defp signed_request_from_opts(_opts), do: nil

  @doc """
  Resolve an identity to its primary. Returns the input if no alias exists.
  """
  @spec resolve(String.t()) :: String.t()
  def resolve(agent_id) when is_binary(agent_id) do
    alias_key = @alias_prefix <> agent_id

    if available?() do
      case Core.get(@store_name, BufferedStore, alias_key) do
        {:ok, raw} ->
          case unwrap_data(raw) do
            %{primary_id: primary} -> primary
            %{"primary_id" => primary} -> primary
            _ -> agent_id
          end

        _ ->
          agent_id
      end
    else
      agent_id
    end
  end

  @doc """
  Resolve an alias without hiding missing or malformed storage.

  Only an authoritative `:not_found` result means the identity is unlinked.
  Availability probes followed by the display resolver are not sufficient: the
  store can fail between the probe and read.
  """
  @spec resolve_strict(String.t()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_strict(id) when is_binary(id) and byte_size(id) > 0 do
    case Core.get(@store_name, BufferedStore, @alias_prefix <> id) do
      {:ok, raw} ->
        case unwrap_data(raw) do
          %{primary_id: primary, secondary_id: ^id}
          when is_binary(primary) and byte_size(primary) > 0 ->
            {:ok, primary}

          %{"primary_id" => primary, "secondary_id" => ^id}
          when is_binary(primary) and byte_size(primary) > 0 ->
            {:ok, primary}

          _ ->
            {:error, :identity_alias_malformed}
        end

      {:error, :not_found} ->
        {:ok, id}

      _ ->
        {:error, :alias_store_unavailable}
    end
  rescue
    _ -> {:error, :alias_store_unavailable}
  catch
    _, _ -> {:error, :alias_store_unavailable}
  end

  def resolve_strict(_), do: {:error, :invalid_identity}

  @doc """
  Remove an alias, restoring the secondary identity as independent.

  Requires a caller-produced `SignedRequest` proving possession of
  `caller_id`'s private key over this exact `unlink` mutation, and that
  principal must hold `arbor://identity/alias/manage` (M5).
  Returns `:ok`, or `{:error, reason}` if unauthorized or if the alias could not be
  removed. It is still in force then, and the call can be repeated.
  """
  @spec unlink(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def unlink(caller_id, secondary_id, opts \\ [])
      when is_binary(caller_id) and is_binary(secondary_id) do
    with :ok <- authorize_manage(caller_id, {:unlink, secondary_id}, opts),
         :ok <- remove_from_list(secondary_id),
         :ok <- Core.delete(@store_name, BufferedStore, @alias_prefix <> secondary_id) do
      Logger.info("[IdentityAliases] caller=#{caller_id} unlinked #{secondary_id}")
      :ok
    end
  end

  @doc """
  List all secondary identities linked to a primary.
  """
  @spec list_aliases(String.t()) :: [String.t()]
  def list_aliases(primary_id) when is_binary(primary_id) do
    UserConfig.get(primary_id, :linked_identities) || []
  end

  @doc """
  Check if the alias store is available.
  """
  @spec available?() :: boolean()
  def available?, do: Process.whereis(@store_name) != nil

  # --- Private ---

  # The alias record is what `resolve/1` reads. It is changed last, so that after an error
  # the lists can be wrong but not the link, and a second attempt puts them right.
  defp do_link(secondary_id, primary_id) do
    alias_key = @alias_prefix <> secondary_id

    record =
      Record.new(alias_key, %{primary_id: primary_id, secondary_id: secondary_id},
        id: "identity_alias:#{secondary_id}"
      )

    with :ok <- remove_from_list(secondary_id),
         :ok <- change_list(primary_id, &Enum.uniq([secondary_id | &1])),
         :ok <- Core.put(@store_name, BufferedStore, alias_key, record) do
      Logger.info("[IdentityAliases] Linked #{secondary_id} → #{primary_id}")
      :ok
    end
  end

  defp remove_from_list(secondary_id) do
    case resolve_strict(secondary_id) do
      {:ok, ^secondary_id} -> :ok
      {:ok, primary_id} -> change_list(primary_id, &List.delete(&1, secondary_id))
      # It names no primary. It can still be replaced or removed.
      {:error, :identity_alias_malformed} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp change_list(primary_id, fun),
    do: UserConfig.update(primary_id, :linked_identities, &fun.(&1 || []))

  defp unwrap_data(%Record{data: data}), do: data
  defp unwrap_data(%{} = data), do: data
end
