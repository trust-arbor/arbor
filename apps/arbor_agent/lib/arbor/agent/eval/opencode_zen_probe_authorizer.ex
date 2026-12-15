defmodule Arbor.Agent.Eval.OpenCodeZenProbeAuthorizer do
  @moduledoc """
  Host authorization for a short-lived OpenCode Zen probe session.

  The caller supplies its own active human identity, caller-owned signing
  authority, and a fresh signed request. The request binds the caller process,
  canonical candidate set, and the host's explicit session TTL. Authorization
  requires one live, direct, ordinary, unlimited, unconstrained capability for
  the literal probe URI. No probe capability is granted here. A private pin
  lets the host check the same human key and exact grant before each dispatch
  without retaining the authority or signed request.
  """

  alias Arbor.Contracts.Security.{Capability, SignedRequest}
  alias Arbor.Security

  @probe_uri "arbor://llm/opencode_zen/probe"
  @request_domain :arbor_opencode_zen_probe_session_v1
  @ttl_config :opencode_zen_probe_session_ttl_ms
  @max_ttl_ms 2_147_483_647
  @max_candidate_ids 32
  @max_candidate_id_bytes 512

  @doc """
  Produce the exact payload the caller signs for a probe session request.

  The host must explicitly configure `:opencode_zen_probe_session_ttl_ms` under
  `:arbor_agent`. An absent or invalid setting refuses the request.
  """
  @spec request_payload(pid(), [binary()]) :: {:ok, binary()} | {:error, atom()}
  def request_payload(owner_pid, candidate_ids) do
    with {:ok, payload, _ttl_ms} <- build_request(owner_pid, candidate_ids) do
      {:ok, payload}
    end
  end

  @doc """
  Authorize the actual calling process for one probe session.

  `evidence` has exactly `:principal_id`, `:authority`, and `:signed_request`.
  The signing authority must belong to `owner_pid`; a named principal or a
  covering capability is never sufficient. The signed request is consumed by
  `Security.authorize/4`, including its replay check.
  """
  @spec authorize_probe_session(pid(), [binary()], term()) ::
          {:ok, %{ttl_ms: pos_integer(), liveness_pin: map()}} | {:error, term()}
  def authorize_probe_session(owner_pid, candidate_ids, evidence) do
    with {:ok, payload, ttl_ms} <- build_request(owner_pid, candidate_ids),
         {:ok, principal_id, authority, signed_request} <- parse_evidence(evidence, payload),
         :ok <- require_active_identity(principal_id),
         :ok <- Security.validate_signing_authority_owner(authority, owner_pid, principal_id),
         {:ok, %Capability{id: cap_id} = cap} <- one_exact_capability(principal_id),
         {:ok, opening_public_key} <- Security.lookup_public_key(principal_id),
         opening_capability_digest = digest(Capability.signing_payload(cap)),
         opening_public_key_digest = digest(opening_public_key),
         {:ok, :authorized} <-
           Security.authorize(principal_id, @probe_uri, :execute,
             signed_request: signed_request,
             verify_identity: true,
             expected_resource: payload,
             exact_capability_id: cap_id
           ),
         {:ok, current_capability_digest} <-
           Security.exact_ordinary_capability_digest(cap_id, principal_id, @probe_uri),
         :ok <- require_same_digest(current_capability_digest, opening_capability_digest),
         {:ok, current_public_key} <- Security.lookup_public_key(principal_id),
         :ok <- require_same_digest(digest(current_public_key), opening_public_key_digest),
         :ok <- require_active_identity(principal_id) do
      pin = %{
        principal_id: principal_id,
        capability_id: cap_id,
        capability_digest: opening_capability_digest,
        public_key_digest: opening_public_key_digest
      }

      {:ok, %{ttl_ms: ttl_ms, liveness_pin: pin}}
    else
      {:error, _} = error -> error
      _ -> {:error, :probe_authorization_denied}
    end
  rescue
    _ -> {:error, :probe_authorization_unavailable}
  catch
    _, _ -> {:error, :probe_authorization_unavailable}
  end

  @doc """
  Check the opening identity key and exact signed grant without authorizing
  another use. Only a live, unchanged pin may dispatch; any lookup failure
  refuses it. The LLM session store owns sticky teardown after a refusal.
  """
  @spec probe_session_live?(term()) :: :ok | {:error, :probe_session_revoked}
  def probe_session_live?(
        %{
          principal_id: principal_id,
          capability_id: cap_id,
          capability_digest: capability_digest,
          public_key_digest: public_key_digest
        } = pin
      )
      when map_size(pin) == 4 and is_binary(principal_id) and is_binary(cap_id) and
             is_binary(capability_digest) and byte_size(capability_digest) == 32 and
             is_binary(public_key_digest) and byte_size(public_key_digest) == 32 do
    with true <- human_principal?(principal_id),
         :ok <- require_active_identity(principal_id),
         {:ok, public_key} <- Security.lookup_public_key(principal_id),
         :ok <- require_same_digest(digest(public_key), public_key_digest),
         {:ok, current_capability_digest} <-
           Security.exact_ordinary_capability_digest(cap_id, principal_id, @probe_uri),
         :ok <- require_same_digest(current_capability_digest, capability_digest),
         :ok <- require_active_identity(principal_id),
         {:ok, public_key_after} <- Security.lookup_public_key(principal_id),
         :ok <- require_same_digest(digest(public_key_after), public_key_digest) do
      :ok
    else
      _ -> {:error, :probe_session_revoked}
    end
  rescue
    _ -> {:error, :probe_session_revoked}
  catch
    _, _ -> {:error, :probe_session_revoked}
  end

  def probe_session_live?(_pin), do: {:error, :probe_session_revoked}

  defp digest(binary) when is_binary(binary), do: :crypto.hash(:sha256, binary)

  defp require_same_digest(actual, expected)
       when is_binary(actual) and byte_size(actual) == 32 and is_binary(expected) and
              byte_size(expected) == 32 do
    if :crypto.hash_equals(actual, expected),
      do: :ok,
      else: {:error, :probe_authorization_changed}
  end

  defp require_same_digest(_, _), do: {:error, :probe_authorization_changed}

  defp require_active_identity(principal_id) do
    if Security.identity_active?(principal_id),
      do: :ok,
      else: {:error, :probe_identity_inactive}
  end

  defp build_request(owner_pid, candidate_ids) do
    with :ok <- validate_owner(owner_pid),
         {:ok, ids} <- canonical_candidate_ids(candidate_ids),
         {:ok, ttl_ms} <- configured_ttl_ms() do
      # SigningAuthority accepts capability URIs, not arbitrary term binaries.
      # Hash the complete domain-separated request into a URI descendant while
      # authorizing the literal parent URI through an exact ordinary grant.
      material = :erlang.term_to_binary({@request_domain, @probe_uri, owner_pid, ids, ttl_ms})
      digest = :crypto.hash(:sha256, material) |> Base.encode16(case: :lower)
      payload = @probe_uri <> "/request/" <> digest
      {:ok, payload, ttl_ms}
    end
  rescue
    _ -> {:error, :invalid_probe_request}
  catch
    _, _ -> {:error, :invalid_probe_request}
  end

  defp validate_owner(owner_pid) when is_pid(owner_pid) do
    if node(owner_pid) == node() and Process.alive?(owner_pid),
      do: :ok,
      else: {:error, :invalid_probe_owner}
  end

  defp validate_owner(_owner_pid), do: {:error, :invalid_probe_owner}

  defp canonical_candidate_ids(ids) when is_list(ids) do
    case validate_candidate_ids(ids, [], 0) do
      {:ok, validated} -> {:ok, validated |> Enum.uniq() |> Enum.sort()}
      error -> error
    end
  end

  defp canonical_candidate_ids(_ids), do: {:error, :invalid_probe_candidate_ids}

  defp validate_candidate_ids([], acc, count) when count > 0, do: {:ok, Enum.reverse(acc)}
  defp validate_candidate_ids([], _acc, _count), do: {:error, :invalid_probe_candidate_ids}

  defp validate_candidate_ids([id | rest], acc, count) when count < @max_candidate_ids do
    if valid_candidate_id?(id),
      do: validate_candidate_ids(rest, [id | acc], count + 1),
      else: {:error, :invalid_probe_candidate_ids}
  end

  defp validate_candidate_ids(_, _, _), do: {:error, :invalid_probe_candidate_ids}

  defp valid_candidate_id?(id) when is_binary(id) do
    id != "" and byte_size(id) <= @max_candidate_id_bytes and String.valid?(id) and
      String.trim(id) == id and
      not Enum.any?(:binary.bin_to_list(id), &(&1 <= 31 or &1 == 127)) and
      not Regex.match?(~r/\R/u, id)
  end

  defp valid_candidate_id?(_id), do: false

  defp configured_ttl_ms do
    case Application.fetch_env(:arbor_agent, @ttl_config) do
      {:ok, value} when is_integer(value) and value > 0 and value <= @max_ttl_ms ->
        {:ok, value}

      _ ->
        {:error, :probe_session_ttl_not_configured}
    end
  end

  defp parse_evidence(evidence, payload)
       when is_map(evidence) and map_size(evidence) == 3 do
    with {:ok, principal_id} <- Map.fetch(evidence, :principal_id),
         true <- human_principal?(principal_id),
         {:ok, authority} <- Map.fetch(evidence, :authority),
         {:ok, raw_request} <- Map.fetch(evidence, :signed_request),
         {:ok, signed_request} <- SignedRequest.canonicalize(raw_request),
         true <- signed_request.agent_id == principal_id,
         true <- signed_request.payload == payload do
      {:ok, principal_id, authority, signed_request}
    else
      _ -> {:error, :invalid_probe_evidence}
    end
  end

  defp parse_evidence(_evidence, _payload), do: {:error, :invalid_probe_evidence}

  defp human_principal?("human_" <> suffix), do: suffix != ""
  defp human_principal?(_principal_id), do: false

  defp one_exact_capability(principal_id) do
    with {:ok, caps} when is_list(caps) <- Security.list_capabilities(principal_id) do
      case Enum.filter(caps, &exact_unscoped_capability?(&1, principal_id)) do
        [%Capability{} = cap] -> {:ok, cap}
        [] -> {:error, :probe_capability_missing}
        _ -> {:error, :probe_capability_ambiguous}
      end
    else
      _ -> {:error, :probe_capability_unavailable}
    end
  end

  defp exact_unscoped_capability?(%Capability{} = cap, principal_id) do
    cap.principal_id == principal_id and cap.resource_uri == @probe_uri and
      is_nil(cap.parent_capability_id) and cap.delegation_chain == [] and
      is_nil(cap.session_id) and is_nil(cap.task_id) and is_nil(cap.principal_scope) and
      is_nil(cap.max_uses) and is_map(cap.constraints) and map_size(cap.constraints) == 0
  end

  defp exact_unscoped_capability?(_cap, _principal_id), do: false
end
