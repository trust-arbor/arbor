defmodule Arbor.Actions.Channel do
  @moduledoc """
  Channel actions for internal Arbor channel communication.

  These actions allow agents to interact with unified channels (group, dm,
  public, ops_room) managed by `Arbor.Comms`. Unlike `Arbor.Actions.Comms`
  which bridges external services (Signal, Email), these operate on internal
  channels.

  All calls go through a runtime bridge (`Code.ensure_loaded?` + `apply/3`)
  so that `arbor_actions` has no compile-time dependency on `arbor_comms`.
  """

  @comms_module Arbor.Comms

  defp comms_available? do
    Code.ensure_loaded?(@comms_module)
  end

  @doc false
  def call_comms(fun, args) do
    if comms_available?() do
      apply(@comms_module, fun, args)
    else
      {:error, :comms_unavailable}
    end
  end

  # ============================================================================
  # Channel.List
  # ============================================================================

  defmodule List do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    List active channels with their metadata.

    Returns channel IDs, names, types, member counts, and encryption info.
    Supports filtering by type, name, owner, and member.
    """

    use Jido.Action,
      name: "channel_list",
      description: "List active internal channels with optional filters",
      category: "channel",
      tags: ["channel", "list", "discovery"],
      schema: [
        type: [
          type: :string,
          doc: "Filter by type (group, dm, public, private, ops_room)"
        ],
        name: [
          type: :string,
          doc: "Filter by name substring (case-insensitive)"
        ],
        owner_id: [
          type: :string,
          doc: "Filter by owner agent ID"
        ],
        member_id: [
          type: :string,
          doc: "Filter by member agent ID"
        ],
        limit: [
          type: :integer,
          default: 50,
          doc: "Maximum number of channels to return"
        ]
      ]

    def taint_roles do
      %{type: :data, name: :data, owner_id: :data, member_id: :data, limit: :data}
    end

    @impl true
    def run(params, _context) do
      ActionObservations.emit_started(__MODULE__, params)

      has_filters? = params[:name] || params[:owner_id] || params[:member_id]

      channel_infos =
        if has_filters? do
          search_with_filters(params)
        else
          list_and_enrich(params)
        end

      result = %{channels: channel_infos}
      ActionObservations.emit_completed(__MODULE__, result)
      {:ok, result}
    rescue
      _ ->
        ActionObservations.emit_failed(__MODULE__, :unexpected_error)
        {:ok, %{channels: []}}
    catch
      :exit, _ ->
        ActionObservations.emit_failed(__MODULE__, :comms_unavailable)
        {:ok, %{channels: []}}
    end

    defp search_with_filters(params) do
      opts =
        []
        |> maybe_add(:name, params[:name])
        |> maybe_add(:type, params[:type])
        |> maybe_add(:owner_id, params[:owner_id])
        |> maybe_add(:member_id, params[:member_id])
        |> maybe_add(:limit, params[:limit])

      case Arbor.Actions.Channel.call_comms(:search_channels, [opts]) do
        {:error, _} -> []
        results when is_list(results) -> Enum.map(results, &normalize_info/1)
      end
    end

    defp list_and_enrich(params) do
      case Arbor.Actions.Channel.call_comms(:list_channels, []) do
        {:error, _} ->
          []

        channels when is_list(channels) ->
          channels
          |> Enum.map(fn {channel_id, _pid} ->
            case Arbor.Actions.Channel.call_comms(:get_channel_info, [channel_id]) do
              {:ok, info} -> normalize_info(Map.put(info, :channel_id, channel_id))
              _ -> nil
            end
          end)
          |> Enum.reject(&is_nil/1)
          |> maybe_filter_type(params[:type])
          |> Enum.take(params[:limit] || 50)
      end
    end

    defp normalize_info(info) do
      %{
        channel_id: Map.get(info, :channel_id),
        name: Map.get(info, :name, "unnamed"),
        type: Map.get(info, :type, :group),
        owner_id: Map.get(info, :owner_id),
        member_count: Map.get(info, :member_count, 0),
        message_count: Map.get(info, :message_count, 0),
        encrypted: Map.get(info, :encrypted, false),
        encryption_type: Map.get(info, :encryption_type)
      }
    end

    defp maybe_add(opts, _key, nil), do: opts
    defp maybe_add(opts, key, value), do: [{key, value} | opts]

    defp maybe_filter_type(channels, nil), do: channels

    defp maybe_filter_type(channels, type_str) when is_binary(type_str) do
      type_atom = String.to_existing_atom(type_str)
      Enum.filter(channels, &(&1.type == type_atom))
    rescue
      ArgumentError -> channels
    end
  end

  # ============================================================================
  # Channel.Read
  # ============================================================================

  defmodule Read do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Read message history from a channel.

    Returns messages oldest-first with sender info and timestamps.
    """

    use Jido.Action,
      name: "channel_read",
      description: "Read message history from an internal channel",
      category: "channel",
      tags: ["channel", "read", "history"],
      schema: [
        channel_id: [
          type: :string,
          required: true,
          doc: "Channel ID to read from"
        ],
        limit: [
          type: :integer,
          default: 20,
          doc: "Maximum number of messages to return"
        ]
      ]

    def taint_roles do
      %{channel_id: :control, limit: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)
      channel_id = params.channel_id
      limit = params[:limit] || 20
      channel_authority = Map.get(context, :channel_authority)

      case Arbor.Actions.Channel.call_comms(:channel_history, [channel_id, [limit: limit]]) do
        {:error, :comms_unavailable} = err ->
          ActionObservations.emit_failed(__MODULE__, :comms_unavailable)
          err

        {:error, :not_found} ->
          ActionObservations.emit_failed(__MODULE__, :not_found)
          {:error, :not_found}

        {:ok, messages} when is_list(messages) ->
          formatted =
            Enum.map(messages, fn msg ->
              content = Map.get(msg, :content, "")

              # Attempt DM decryption if content is DM-encrypted
              content = maybe_dm_decrypt(content, channel_authority)

              %{
                sender_name: Map.get(msg, :sender_name, "unknown"),
                sender_type: Map.get(msg, :sender_type, :unknown),
                content: content,
                timestamp: Map.get(msg, :timestamp) |> format_timestamp(),
                signed: Map.get(msg, :signed, false),
                verified: verify_message(msg)
              }
            end)

          result = %{channel_id: channel_id, messages: formatted, count: length(formatted)}
          ActionObservations.emit_completed(__MODULE__, result)
          {:ok, result}
      end
    end

    defp verify_message(%{signature: nil}), do: nil
    defp verify_message(%{signed: false}), do: nil

    defp verify_message(msg) do
      case Arbor.Actions.Channel.call_comms(:verify_message_signature, [msg]) do
        verified when verified in [true, false, nil] -> verified
        _ -> nil
      end
    rescue
      _ -> nil
    catch
      :exit, _ -> nil
    end

    defp maybe_dm_decrypt(content, channel_authority) when is_binary(content) do
      case Jason.decode(content) do
        {:ok, %{"__dm_encrypted__" => true, "sender_id" => sender_id, "sealed" => sealed_data}} ->
          decrypt_dm_message(channel_authority, sender_id, sealed_data)

        _ ->
          content
      end
    rescue
      _ -> content
    end

    defp maybe_dm_decrypt(content, _channel_authority), do: content

    defp decrypt_dm_message(nil, _sender_id, _sealed_data),
      do: "[encrypted — channel authority required]"

    defp decrypt_dm_message(channel_authority, sender_id, sealed_data) do
      sealed = deserialize_sealed(sealed_data)

      case Arbor.Security.Channel.unseal(channel_authority, sender_id, sealed) do
        {:ok, plaintext} -> plaintext
        {:error, _reason} -> "[encrypted — cannot decrypt]"
        _ -> "[encrypted — cannot decrypt]"
      end
    rescue
      _ -> "[encrypted — error]"
    catch
      :exit, _ -> "[encrypted — error]"
    end

    defp deserialize_sealed(%{"type" => "ratchet"} = data) do
      {:ok, header_bin} = Base.decode64(data["header"])
      {:ok, ciphertext} = Base.decode64(data["ciphertext"])

      header = decode_ratchet_header(header_bin)

      %{
        __ratchet__: true,
        header: header,
        ciphertext: ciphertext
      }
    end

    defp deserialize_sealed(%{"type" => "ecdh"} = data) do
      {:ok, ciphertext} = Base.decode64(data["ciphertext"])
      {:ok, iv} = Base.decode64(data["iv"])
      {:ok, tag} = Base.decode64(data["tag"])
      {:ok, sender_public} = Base.decode64(data["sender_public"])

      %{
        ciphertext: ciphertext,
        iv: iv,
        tag: tag,
        sender_public: sender_public
      }
    end

    defp format_timestamp(nil), do: nil
    defp format_timestamp(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
    defp format_timestamp(other), do: to_string(other)

    # M9: binary_to_term/2 with [:safe] only blocks atom-table exhaustion —
    # it still allows arbitrary lists, maps, and tuples of existing atoms. A
    # compromised persistence backend or a malicious peer that can publish
    # ratchet payloads could feed structurally-bogus terms into the Double
    # Ratchet header parser. Validate the term shape against the expected
    # %{dh_public: binary, n: non_neg_integer, pn: non_neg_integer} contract
    # before letting it reach DoubleRatchet code.
    #
    # Public (@doc false) for the M9 regression test.
    @doc false
    def decode_ratchet_header(header_bin) when is_binary(header_bin) do
      term = :erlang.binary_to_term(header_bin, [:safe])

      case term do
        %{dh_public: dh, n: n, pn: pn}
        when is_binary(dh) and is_integer(n) and n >= 0 and is_integer(pn) and pn >= 0 ->
          term

        other ->
          raise ArgumentError,
                "Invalid ratchet header shape (M9): expected " <>
                  "%{dh_public: binary, n: non_neg_integer, pn: non_neg_integer}, " <>
                  "got #{inspect(other)}"
      end
    end
  end

  # ============================================================================
  # Channel.Send
  # ============================================================================

  defmodule Send do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Send a message to an internal channel.

    Extracts sender identity from the execution context (`agent_id`, `agent_name`).
    """

    use Jido.Action,
      name: "channel_send",
      description: "Send a message to an internal channel",
      category: "channel",
      tags: ["channel", "send", "messaging"],
      schema: [
        channel_id: [
          type: :string,
          required: true,
          doc: "Channel ID to send to"
        ],
        content: [
          type: :string,
          required: true,
          doc: "Message content"
        ],
        metadata: [
          type: :map,
          default: %{},
          doc: "Optional message metadata"
        ]
      ]

    def taint_roles do
      %{channel_id: :control, content: :data, metadata: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      channel_id = params.channel_id
      content = params.content
      metadata = (params[:metadata] || %{}) |> Map.delete(:signature)
      sender_name = Map.get(context, :agent_name, "Agent")
      sender_type = :agent

      # A DM is never downgraded to plaintext. If the caller has no live
      # keychain authority, refuse before the channel receives any content.
      with {:ok, channel_authority} <- fetch_channel_authority(context),
           {:ok, sender_id} <-
             Arbor.Security.Channel.principal(channel_authority, :send),
           {:ok, send_content, send_metadata} <-
             maybe_dm_encrypt(
               channel_id,
               sender_id,
               content,
               metadata,
               channel_authority
             ),
           {:ok, signature} <-
             Arbor.Security.Channel.sign(channel_authority, channel_id, send_content),
           send_metadata = Map.put(send_metadata, :signature, signature) do
        case Arbor.Actions.Channel.call_comms(:send_to_channel, [
               channel_id,
               sender_id,
               sender_name,
               sender_type,
               send_content,
               send_metadata
             ]) do
          {:error, :comms_unavailable} = err ->
            ActionObservations.emit_failed(__MODULE__, :comms_unavailable)
            err

          {:error, :not_found} ->
            ActionObservations.emit_failed(__MODULE__, :not_found)
            {:error, :not_found}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, reason}

          {:ok, message} ->
            result = %{
              channel_id: channel_id,
              message_id: Map.get(message, :id, "unknown"),
              status: :sent,
              signed: Map.get(message, :signed, false)
            }

            ActionObservations.emit_completed(__MODULE__, result)
            {:ok, result}
        end
      else
        {:error, reason} = error ->
          ActionObservations.emit_failed(__MODULE__, reason)
          error
      end
    end

    defp fetch_channel_authority(context) do
      case Map.fetch(context, :channel_authority) do
        {:ok, authority} -> {:ok, authority}
        :error -> {:error, :channel_authority_required}
      end
    end

    defp maybe_dm_encrypt(
           channel_id,
           sender_id,
           content,
           metadata,
           channel_authority
         ) do
      # Check if this is a DM channel
      case Arbor.Actions.Channel.call_comms(:get_channel_info, [channel_id]) do
        {:ok, %{type: :dm}} ->
          dm_encrypt(channel_id, sender_id, content, metadata, channel_authority)

        {:ok, %{type: _type}} ->
          {:ok, content, metadata}

        {:error, reason} ->
          {:error, reason}

        _malformed ->
          {:error, :channel_encryption_state_unavailable}
      end
    rescue
      _ -> {:error, :channel_encryption_state_unavailable}
    catch
      :exit, _ -> {:error, :channel_encryption_state_unavailable}
    end

    defp dm_encrypt(channel_id, sender_id, content, metadata, channel_authority) do
      with {:ok, peer_id} <- find_dm_peer(channel_id, sender_id) do
        case Arbor.Security.Channel.seal(channel_authority, peer_id, content) do
          {:ok, sealed} ->
            encrypted_content =
              Jason.encode!(%{
                "__dm_encrypted__" => true,
                "sender_id" => sender_id,
                "sealed" => serialize_sealed(sealed)
              })

            {:ok, encrypted_content, Map.put(metadata, :dm_encrypted, true)}

          {:error, reason} ->
            {:error, {:dm_encryption_failed, reason}}
        end
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :dm_encryption_failed}
      end
    rescue
      _ -> {:error, :dm_encryption_failed}
    catch
      :exit, _ -> {:error, :dm_encryption_failed}
    end

    defp serialize_sealed(%{__ratchet__: true} = sealed) do
      %{
        "type" => "ratchet",
        "header" => Base.encode64(:erlang.term_to_binary(sealed.header)),
        "ciphertext" => Base.encode64(sealed.ciphertext)
      }
    end

    defp serialize_sealed(sealed) do
      %{
        "type" => "ecdh",
        "ciphertext" => Base.encode64(sealed.ciphertext),
        "iv" => Base.encode64(sealed.iv),
        "tag" => Base.encode64(sealed.tag),
        "sender_public" => Base.encode64(sealed.sender_public)
      }
    end

    defp find_dm_peer(channel_id, sender_id) do
      case Arbor.Actions.Channel.call_comms(:channel_members, [channel_id]) do
        {:ok, members} ->
          case Enum.find(members, fn m -> m.id != sender_id end) do
            nil -> {:error, :no_peer}
            peer -> {:ok, peer.id}
          end

        _ ->
          {:error, :cannot_find_peer}
      end
    end
  end

  # ============================================================================
  # Channel.Join
  # ============================================================================

  defmodule Join do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Join an internal channel.

    Builds a member map from the execution context and adds the agent as a member.
    """

    use Jido.Action,
      name: "channel_join",
      description: "Join an internal channel",
      category: "channel",
      tags: ["channel", "join", "membership"],
      schema: [
        channel_id: [
          type: :string,
          required: true,
          doc: "Channel ID to join"
        ]
      ]

    def taint_roles do
      %{channel_id: :control}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      channel_id = params.channel_id
      agent_id = Map.get(context, :agent_id, "unknown")
      agent_name = Map.get(context, :agent_name, "Agent")

      member = %{id: agent_id, name: agent_name, type: :agent}

      case Arbor.Actions.Channel.call_comms(:join_channel, [channel_id, member]) do
        {:error, :comms_unavailable} = err ->
          ActionObservations.emit_failed(__MODULE__, :comms_unavailable)
          err

        {:error, :not_found} ->
          ActionObservations.emit_failed(__MODULE__, :not_found)
          {:error, :not_found}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}

        :ok ->
          result = %{channel_id: channel_id, status: :joined}
          ActionObservations.emit_completed(__MODULE__, result)
          {:ok, result}
      end
    end
  end

  # ============================================================================
  # Channel.Create
  # ============================================================================

  defmodule Create do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Create a new internal channel.

    The calling agent becomes the owner and first member automatically.
    """

    use Jido.Action,
      name: "channel_create",
      description: "Create a new internal channel",
      category: "channel",
      tags: ["channel", "create", "management"],
      schema: [
        name: [
          type: :string,
          required: true,
          doc: "Display name for the channel"
        ],
        type: [
          type: :string,
          default: "group",
          doc: "Channel type (group, public, private, ops_room)"
        ]
      ]

    def taint_roles do
      %{name: :data, type: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      name = params.name
      type = String.to_existing_atom(params[:type] || "group")
      owner_id = Map.get(context, :agent_id, "unknown")
      owner_name = Map.get(context, :agent_name, "Agent")

      opts = [
        type: type,
        owner_id: owner_id,
        members: [%{id: owner_id, name: owner_name, type: :agent}],
        rate_limit_ms: 2000
      ]

      case Arbor.Actions.Channel.call_comms(:create_channel, [name, opts]) do
        {:ok, channel_id} ->
          result = %{channel_id: channel_id, name: name, type: type, status: :created}
          ActionObservations.emit_completed(__MODULE__, result)
          {:ok, result}

        {:error, :comms_unavailable} = err ->
          ActionObservations.emit_failed(__MODULE__, :comms_unavailable)
          err

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    rescue
      ArgumentError ->
        ActionObservations.emit_failed(__MODULE__, :invalid_type)
        {:error, :invalid_type}
    end
  end

  # ============================================================================
  # Channel.Members
  # ============================================================================

  defmodule Members do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    List members of a channel.

    Returns member list with id, name, type, and joined_at timestamp.
    """

    use Jido.Action,
      name: "channel_members",
      description: "List members of an internal channel",
      category: "channel",
      tags: ["channel", "members", "discovery"],
      schema: [
        channel_id: [
          type: :string,
          required: true,
          doc: "Channel ID to list members for"
        ]
      ]

    def taint_roles do
      %{channel_id: :control}
    end

    @impl true
    def run(params, _context) do
      ActionObservations.emit_started(__MODULE__, params)
      channel_id = params.channel_id

      case Arbor.Actions.Channel.call_comms(:channel_members, [channel_id]) do
        {:ok, members} when is_list(members) ->
          formatted =
            Enum.map(members, fn m ->
              %{
                id: m.id,
                name: m.name,
                type: m.type,
                joined_at: format_timestamp(m[:joined_at])
              }
            end)

          result = %{channel_id: channel_id, members: formatted, count: length(formatted)}
          ActionObservations.emit_completed(__MODULE__, result)
          {:ok, result}

        {:error, :comms_unavailable} = err ->
          ActionObservations.emit_failed(__MODULE__, :comms_unavailable)
          err

        {:error, :not_found} ->
          ActionObservations.emit_failed(__MODULE__, :not_found)
          {:error, :not_found}
      end
    end

    defp format_timestamp(nil), do: nil
    defp format_timestamp(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
    defp format_timestamp(other), do: to_string(other)
  end

  # ============================================================================
  # Channel.Update
  # ============================================================================

  defmodule Update do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Update a channel's name or topic. Owner-only.

    Checks that the calling agent is the channel owner before applying changes.
    """

    use Jido.Action,
      name: "channel_update",
      description: "Update channel name or topic (owner only)",
      category: "channel",
      tags: ["channel", "update", "management"],
      schema: [
        channel_id: [
          type: :string,
          required: true,
          doc: "Channel ID to update"
        ],
        name: [
          type: :string,
          doc: "New display name"
        ],
        topic: [
          type: :string,
          doc: "New channel topic"
        ]
      ]

    def taint_roles do
      %{channel_id: :control, name: :data, topic: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      channel_id = params.channel_id
      agent_id = Map.get(context, :agent_id)

      with {:ok, info} <- Arbor.Actions.Channel.call_comms(:get_channel_info, [channel_id]),
           :ok <- check_owner(info, agent_id) do
        opts =
          []
          |> maybe_add(:name, params[:name])
          |> maybe_add(:topic, params[:topic])

        case Arbor.Actions.Channel.call_comms(:update_channel, [channel_id, opts]) do
          :ok ->
            result = %{channel_id: channel_id, status: :updated}
            ActionObservations.emit_completed(__MODULE__, result)
            {:ok, result}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, reason}
        end
      else
        {:error, :not_owner} ->
          ActionObservations.emit_failed(__MODULE__, :not_owner)
          {:error, :not_owner}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end

    defp check_owner(%{owner_id: owner_id}, agent_id) when owner_id == agent_id, do: :ok
    defp check_owner(_, _), do: {:error, :not_owner}

    defp maybe_add(opts, _key, nil), do: opts
    defp maybe_add(opts, key, value), do: [{key, value} | opts]
  end

  # ============================================================================
  # Channel.Invite
  # ============================================================================

  defmodule Invite do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Invite a member to a channel (owner-only).

    Adds the invitee as a member. For private channels, the existing ECDH key
    distribution in `Channel.add_member/2` handles encryption automatically.
    """

    use Jido.Action,
      name: "channel_invite",
      description: "Invite a member to a channel (owner only)",
      category: "channel",
      tags: ["channel", "invite", "management"],
      schema: [
        channel_id: [
          type: :string,
          required: true,
          doc: "Channel ID to invite to"
        ],
        invitee_id: [
          type: :string,
          required: true,
          doc: "Agent/user ID to invite"
        ],
        invitee_name: [
          type: :string,
          default: "Agent",
          doc: "Display name of the invitee"
        ],
        invitee_type: [
          type: :string,
          default: "agent",
          doc: "Type: agent, human, or system"
        ]
      ]

    def taint_roles do
      %{channel_id: :control, invitee_id: :data, invitee_name: :data, invitee_type: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      channel_id = params.channel_id
      agent_id = Map.get(context, :agent_id)
      invitee_id = params.invitee_id

      with {:ok, info} <- Arbor.Actions.Channel.call_comms(:get_channel_info, [channel_id]),
           :ok <- check_owner(info, agent_id) do
        member = %{
          id: invitee_id,
          name: params[:invitee_name] || "Agent",
          type: normalize_type(params[:invitee_type] || "agent")
        }

        case Arbor.Actions.Channel.call_comms(:join_channel, [channel_id, member]) do
          :ok ->
            result = %{channel_id: channel_id, invitee_id: invitee_id, status: :invited}
            ActionObservations.emit_completed(__MODULE__, result)
            {:ok, result}

          {:error, :already_member} ->
            result = %{channel_id: channel_id, invitee_id: invitee_id, status: :already_member}
            ActionObservations.emit_completed(__MODULE__, result)
            {:ok, result}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, reason}
        end
      else
        {:error, :not_owner} ->
          ActionObservations.emit_failed(__MODULE__, :not_owner)
          {:error, :not_owner}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end

    defp check_owner(%{owner_id: owner_id}, agent_id) when owner_id == agent_id, do: :ok
    defp check_owner(_, _), do: {:error, :not_owner}

    defp normalize_type("human"), do: :human
    defp normalize_type("agent"), do: :agent
    defp normalize_type("system"), do: :system
    defp normalize_type(_), do: :agent
  end

  # ============================================================================
  # Channel.Leave
  # ============================================================================

  defmodule Leave do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Leave an internal channel.

    Uses `agent_id` from the execution context as the member to remove.
    """

    use Jido.Action,
      name: "channel_leave",
      description: "Leave an internal channel",
      category: "channel",
      tags: ["channel", "leave", "membership"],
      schema: [
        channel_id: [
          type: :string,
          required: true,
          doc: "Channel ID to leave"
        ]
      ]

    def taint_roles do
      %{channel_id: :control}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      channel_id = params.channel_id
      agent_id = Map.get(context, :agent_id, "unknown")

      case Arbor.Actions.Channel.call_comms(:leave_channel, [channel_id, agent_id]) do
        {:error, :comms_unavailable} = err ->
          ActionObservations.emit_failed(__MODULE__, :comms_unavailable)
          err

        {:error, :not_found} ->
          ActionObservations.emit_failed(__MODULE__, :not_found)
          {:error, :not_found}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}

        :ok ->
          result = %{channel_id: channel_id, status: :left}
          ActionObservations.emit_completed(__MODULE__, result)
          {:ok, result}
      end
    end
  end
end
