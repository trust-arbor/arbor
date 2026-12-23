defmodule Arbor.Gateway.Chat.SocketFrameLimitSecurityRegressionTest do
  @moduledoc """
  Security regression: the chat socket of a signed or JWT caller had no frame
  limit of its own.

  The protocol refuses a message over 256 KiB, but only once it has the whole
  message. The WebSocket library let it grow to its own default of 10 MB first,
  so every authenticated connection could make the gateway hold that much.

  Each test signs a real upgrade request and talks to a real listener.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Gateway.Chat.Protocol
  alias Arbor.Security

  @moduletag :integration

  @path "/api/chat/socket"
  @text 1
  @continuation 0
  @close 8
  @ping 9
  @pong 10
  @message_too_big 1009

  setup do
    previous = Application.fetch_env(:arbor_gateway, :rate_limit)
    Application.put_env(:arbor_gateway, :rate_limit, max_requests: 10_000, window_seconds: 60)

    {:ok, identity} = Security.generate_identity(name: "socket-frame-limit")
    :ok = Security.register_identity_fixture(identity)

    listener = {__MODULE__, make_ref()}

    {:ok, _} =
      Plug.Cowboy.http(Arbor.Gateway.Router, [], ref: listener, ip: {127, 0, 0, 1}, port: 0)

    on_exit(fn ->
      :ok = Plug.Cowboy.shutdown(listener)
      Security.deregister_identity_fixture(identity.agent_id)

      case previous do
        {:ok, value} -> Application.put_env(:arbor_gateway, :rate_limit, value)
        :error -> Application.delete_env(:arbor_gateway, :rate_limit)
      end
    end)

    %{socket: connect!(:ranch.get_port(listener), identity)}
  end

  test "security regression: an oversized frame is refused before its payload is read", %{
    socket: socket
  } do
    # Only the header goes out, so the answer cannot depend on the payload.
    :ok = :gen_tcp.send(socket, frame_header(@text, Protocol.max_message_bytes() + 1))

    assert {@close, <<@message_too_big::16, _::binary>>} = recv_frame!(socket)
  end

  test "security regression: fragments cannot add up to more than the limit", %{socket: socket} do
    fragment = String.duplicate("a", div(Protocol.max_message_bytes(), 2) + 1)

    :ok = send_frame(socket, @text, fragment, fin: false)
    :ok = send_frame(socket, @continuation, fragment, fin: false)

    assert {@close, <<@message_too_big::16, _::binary>>} = recv_frame!(socket)
  end

  test "the largest message the protocol decodes still reaches it", %{socket: socket} do
    # Not a valid envelope: the answer comes from the protocol, which has the
    # whole message, and the connection stays open.
    :ok = send_frame(socket, @text, String.duplicate("a", Protocol.max_message_bytes()))

    assert {@text, answer} = recv_frame!(socket)
    assert %{"type" => "error"} = Jason.decode!(answer)

    :ok = send_frame(socket, @ping, "still open")
    assert {@pong, "still open"} = recv_frame!(socket)
  end

  defp connect!(port, identity) do
    {:ok, signed} =
      SignedRequest.sign("GET\n#{@path}\n", identity.agent_id, identity.private_key)

    proof =
      %{
        "agent_id" => signed.agent_id,
        "timestamp" => DateTime.to_iso8601(signed.timestamp),
        "nonce" => Base.encode64(signed.nonce),
        "signature" => Base.encode64(signed.signature)
      }
      |> Jason.encode!()
      |> Base.encode64(padding: false)

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
    on_exit(fn -> :gen_tcp.close(socket) end)

    :ok =
      :gen_tcp.send(socket, """
      GET #{@path} HTTP/1.1\r
      Host: 127.0.0.1:#{port}\r
      Upgrade: websocket\r
      Connection: Upgrade\r
      Sec-WebSocket-Key: #{Base.encode64(:crypto.strong_rand_bytes(16))}\r
      Sec-WebSocket-Version: 13\r
      Authorization: Signature #{proof}\r
      \r
      """)

    assert recv_headers!(socket, "") =~ "HTTP/1.1 101"
    socket
  end

  # The server sends nothing before the first client frame, so reading one byte
  # at a time only has to stop at the end of the headers.
  defp recv_headers!(socket, bytes) do
    if String.ends_with?(bytes, "\r\n\r\n") do
      bytes
    else
      {:ok, byte} = :gen_tcp.recv(socket, 1, 10_000)
      recv_headers!(socket, bytes <> byte)
    end
  end

  defp recv_frame!(socket) do
    assert {:ok, <<1::1, 0::3, opcode::4, 0::1, size::7>>} = :gen_tcp.recv(socket, 2, 10_000)
    assert size < 126

    if size == 0 do
      {opcode, ""}
    else
      {:ok, body} = :gen_tcp.recv(socket, size, 10_000)
      {opcode, body}
    end
  end

  # A zero mask leaves the payload as it is.
  defp send_frame(socket, opcode, payload, opts \\ []) do
    :gen_tcp.send(socket, [frame_header(opcode, byte_size(payload), opts), payload])
  end

  defp frame_header(opcode, size, opts \\ []) do
    fin = if Keyword.get(opts, :fin, true), do: 1, else: 0

    length =
      cond do
        size < 126 -> <<size::7>>
        size < 65_536 -> <<126::7, size::16>>
        true -> <<127::7, size::64>>
      end

    <<fin::1, 0::3, opcode::4, 1::1, length::bitstring, 0::32>>
  end
end
