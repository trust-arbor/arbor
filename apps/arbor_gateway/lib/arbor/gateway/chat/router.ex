defmodule Arbor.Gateway.Chat.Router do
  @moduledoc """
  Chat sub-router — upgrades `GET /api/chat/socket` to a WebSocket handled by
  `Arbor.Gateway.Chat.Socket`, and serves `GET /api/chat/agents` (a signed HTTP
  GET listing the agents the principal may chat with — works while DETACHED).

  Auth already ran in the parent `Arbor.Gateway.Router` pipeline (SignedRequest /
  JWT / API key), so by here the connection is authenticated and
  `conn.assigns.agent_id` holds the principal (the human, via the device-flow →
  SignedRequest path the TUI uses). See `0-inbox/gateway-chat-api.md`.
  """

  use Plug.Router

  alias Arbor.Gateway.Chat.Agents
  alias Arbor.Gateway.Chat.Lifecycle
  alias Arbor.Gateway.Chat.Protocol
  alias Arbor.Gateway.SignedRequestAuth

  plug(:match)
  plug(:dispatch)

  # JSON request bodies are already parsed by the parent `Arbor.Gateway.Router`'s
  # `:conditional_parsers` plug (which reuses the signature-verified raw body), so
  # by here `conn.body_params` holds the decoded body for the POST routes below.

  # WebSocket upgrade. The authenticated principal is threaded into the socket's
  # initial state; the client then `attach`es to an engagement and exchanges turns.
  get "/socket" do
    if conn.private[:terminal_conversation] do
      case Arbor.Gateway.Chat.TerminalLogin.socket_state(conn) do
        {:ok, state} ->
          conn
          |> delete_req_header("authorization")
          |> WebSockAdapter.upgrade(Arbor.Gateway.Chat.Socket, state,
            timeout: Arbor.Gateway.Chat.Socket.keepalive_options().idle_timeout_ms,
            max_frame_size: Protocol.max_message_bytes()
          )
          |> halt()

        {:error, :session_in_use} ->
          conn
          |> put_resp_content_type("application/json")
          |> put_resp_header("cache-control", "no-store")
          |> send_resp(409, Jason.encode!(%{error: "session_in_use"}))

        _ ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(401, Jason.encode!(%{error: "unauthorized"}))
      end
    else
      case conn.assigns[:agent_id] do
        principal when is_binary(principal) ->
          conn
          |> WebSockAdapter.upgrade(Arbor.Gateway.Chat.Socket, %{principal: principal},
            timeout: 120_000,
            max_frame_size: Protocol.max_message_bytes()
          )
          |> halt()

        _ ->
          send_resp(conn, 401, "unauthorized")
      end
    end
  end

  # Signed HTTP GET listing the agents this principal may chat with. Used by the
  # TUI's `/agents` command — it works whether or not a WS is attached, since
  # discovery is exactly the detached case. The principal is the authenticated
  # `conn.assigns.agent_id` (same as the socket route); the listing is derived
  # from that principal's `arbor://chat/agent/<id>` capabilities.
  get "/agents" do
    case conn.assigns[:agent_id] do
      principal when is_binary(principal) ->
        agents = Agents.list_for_principal(principal)

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(%{agents: agents}))

      _ ->
        send_resp(conn, 401, "unauthorized")
    end
  end

  # Resolve before signing a conversation operation: the exact target id is part
  # of the signature, so the socket cannot rewrite an alias after verification.
  get "/agents/resolve/:token" do
    with_principal(conn, fn principal ->
      case Agents.resolve_token(principal, token) do
        {:ok, target} -> json(conn, 200, %{agent_id: target})
        {:error, :not_found} -> json(conn, 404, %{error: "agent not found"})
        {:error, {:ambiguous, _}} -> json(conn, 409, %{error: "agent name is ambiguous"})
      end
    end)
  end

  # Signed HTTP POST: create+start a new agent from a template, granting the
  # principal chat access to it. Gated on `arbor://agent/lifecycle/create`;
  # both effects use the human's lifecycle authority the parent pipeline
  # opened while verifying this request.
  # Body: {"template": "...", "name": "..."(opt), "model": "..."(opt)}.
  post "/agents" do
    with_principal(conn, fn principal ->
      with_lifecycle_authority(conn, fn opts ->
        lifecycle_result(conn, Lifecycle.create(principal, conn.body_params || %{}, opts))
      end)
    end)
  end

  # Signed HTTP POST: start an existing stopped agent. Gated on
  # `arbor://agent/lifecycle/start/<id>` through `Arbor.Agent.authorize_start/3`.
  post "/agents/:id/start" do
    with_principal(conn, fn principal ->
      with_lifecycle_authority(conn, fn opts ->
        lifecycle_result(conn, Lifecycle.start(principal, id, opts))
      end)
    end)
  end

  # Signed HTTP POST: stop a running agent. Gated on `arbor://agent/stop/<id>`.
  post "/agents/:id/stop" do
    with_principal(conn, fn principal ->
      lifecycle_result(conn, Lifecycle.stop(principal, id, sr_opts(conn)))
    end)
  end

  # Signed HTTP GET: the principal's saved agent aliases (name → agent_id).
  get "/aliases" do
    with_principal(conn, fn principal ->
      json(conn, 200, %{aliases: Agents.list_aliases(principal)})
    end)
  end

  # Signed HTTP POST: save an alias. Body: {"name": "...", "target": "..."}
  # where target is anything resolve_token accepts (id, prefix, or display_name).
  post "/aliases" do
    with_principal(conn, fn principal ->
      params = conn.body_params || %{}

      case {params["name"], params["target"]} do
        {name, target} when is_binary(name) and is_binary(target) ->
          case Agents.set_alias(principal, name, target) do
            {:ok, agent_id} -> json(conn, 200, %{"name" => name, "agent_id" => agent_id})
            {:error, reason} -> alias_error(conn, reason)
          end

        _ ->
          json(conn, 422, %{"error" => "name and target are required"})
      end
    end)
  end

  # Signed HTTP DELETE: remove an alias by name (idempotent).
  delete "/aliases/:name" do
    with_principal(conn, fn principal ->
      case Agents.remove_alias(principal, name) do
        :ok -> json(conn, 200, %{"name" => name, "removed" => true})
        {:error, reason} -> alias_error(conn, reason)
      end
    end)
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  # The parent pipeline rejects unauthenticated requests; this only ensures we
  # never act without a principal in assigns.
  defp with_principal(conn, fun) do
    case conn.assigns[:agent_id] do
      principal when is_binary(principal) -> fun.(principal)
      _ -> send_resp(conn, 401, "unauthorized")
    end
  end

  # The parent pipeline's SignedRequestAuth verified the Ed25519 signature and
  # stashed the bound `SignedRequest` struct in assigns. Forward it so the
  # capability-gated lifecycle ops can satisfy AuthDecision's identity-binding
  # step (`identity_verification` is config-ON in dev/prod) — without it the
  # gates reject authenticated requests as `:missing_signed_request`.
  defp sr_opts(conn), do: [signed_request: conn.assigns[:signed_request]]

  # Lifecycle mutations also need the human's `:agent_lifecycle` authority,
  # which `SignedRequestAuth` opened in this request process while verifying
  # the signature (decision 2026-10-08 D2). It is used for exactly this one
  # operation and closed afterwards. Without one (JWT/API-key auth, or a
  # non-human signer) the facade refuses the mutation.
  defp with_lifecycle_authority(conn, fun) do
    case SignedRequestAuth.agent_lifecycle_authority(conn) do
      nil ->
        fun.(sr_opts(conn))

      authority ->
        try do
          fun.(sr_opts(conn) ++ [actor_authority: authority])
        after
          SignedRequestAuth.close_agent_lifecycle_authority(conn)
        end
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp alias_error(conn, :store_unavailable),
    do: json(conn, 503, %{"error" => "store_unavailable"})

  defp alias_error(conn, reason), do: json(conn, 422, %{"error" => alias_message(reason)})

  defp alias_message(:empty_alias), do: "alias name cannot be empty"
  defp alias_message(:alias_has_spaces), do: "alias name cannot contain spaces"
  defp alias_message(:alias_looks_like_id), do: ~s(alias name cannot start with "agent_")
  defp alias_message(:not_found), do: "no agent matches that target"
  defp alias_message({:ambiguous, _}), do: "target is ambiguous — be more specific"

  defp lifecycle_result(conn, {:ok, body}) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  defp lifecycle_result(conn, {:error, status, message}) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
  end
end
