defmodule Arbor.Actions.CommsAttachmentBytesSecurityRegressionTest do
  @moduledoc """
  Security regression: `comms_send_message` checked the path of an attachment and
  gave the channel the text of the call. The channel opened that later, by itself:
  a link could lead somewhere else by then, a relative path started at the working
  directory of the server and not at the workspace, and the rules of the trust
  profile were not asked. What was checked is what is sent.
  """
  use ExUnit.Case, async: false

  import Bitwise

  alias Arbor.Actions
  alias Arbor.Actions.Comms.SendMessage
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :fast
  @moduletag :security_regression

  # Opens the files when it sends, as the real channels do.
  defmodule Channel do
    @behaviour Arbor.Contracts.Comms.ChannelSender

    @impl true
    def format_for_channel(message), do: message

    @impl true
    def send_message(_to, _message, opts) do
      hook(:before_open)
      paths = Keyword.get(opts, :attachments, [])
      send(self(), {:sent, for(path <- paths, do: {Path.basename(path), File.read!(path)})})
      hook(:after_open)
    end

    defp hook(name), do: Process.get({__MODULE__, name}, fn -> :ok end).()
  end

  defmodule Log do
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    @impl true
    def persist_security_event(type, data) do
      send(self(), {:stored, type, data})
      :ok
    end

    @impl true
    def read_security_events(_opts), do: {:ok, []}
  end

  # Something changes between the question about the rules and the read.
  defmodule LateSecurity do
    def read_authorized_file(agent_id, path, opts) do
      Process.get(__MODULE__).()
      Security.read_authorized_file(agent_id, path, opts)
    end
  end

  setup do
    for {app, key, value} <- [
          {:arbor_actions, :channel_senders, %{fake: Channel}},
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, true}
        ],
        do: put_env(app, key, value)

    for {module, opts} <- [
          {Trust.EventStore, []},
          {Trust.Store, []},
          {Trust.Manager, [circuit_breaker: false, decay: false, event_store: true]}
        ],
        is_nil(Process.whereis(module)),
        do: start_supervised!({module, opts})

    {:ok, root} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    root = Path.join(root, "comms_bytes_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    ws = Path.join(root, "workspace")

    for {name, content} <- [
          {"plain.txt", "plain"},
          {"a/report.txt", "report a"},
          {"b/report.txt", "report b"},
          {"secrets/key.txt", "secret"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(ws, name)))
      File.write!(Path.join(ws, name), content)
    end

    # A temp folder of its own, so that a test sees every copy that is made or left.
    use_tmp_dir(Path.join(root, "tmp"))

    {:ok, identity} = Security.generate_identity()
    :ok = Security.register_identity_fixture(identity)
    agent_id = identity.agent_id
    {:ok, _profile} = Trust.create_trust_profile(agent_id)

    rules = %{
      "arbor://comms/send" => :auto,
      "arbor://fs/read" => :auto,
      "arbor://fs/read#{ws}/secrets" => :block
    }

    {:ok, _profile} = Trust.Store.update_profile(agent_id, &%{&1 | baseline: :ask, rules: rules})

    for resource <- ["arbor://comms/send", "arbor://fs/read#{ws}/**"],
        do: {:ok, _grant} = Security.grant_fixture(principal: agent_id, resource: resource)

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(agent_id)
      Security.deregister_identity_fixture(agent_id)
    end)

    {:ok, agent_id: agent_id, ws: ws}
  end

  test "security regression: the recipient gets the bytes that were checked", ctx do
    link = Path.join(ctx.ws, "link.txt")
    File.ln_s!("plain.txt", link)
    channel(:before_open, fn -> point(link, "secrets/key.txt") end)

    assert {:ok, %{status: :sent}} = send_files(ctx, [link])
    assert_received {:sent, [{"link.txt", "plain"}]}
  end

  test "security regression: a relative path names a file of the workspace", ctx do
    # The server has a file of this name in its working directory.
    assert File.exists?("mix.exs")
    assert {:error, {:attachment_not_found, "mix.exs"}} = send_files(ctx, ["mix.exs"])
    refute_received {:sent, _files}

    File.write!(Path.join(ctx.ws, "mix.exs"), "of the workspace")
    assert {:ok, %{status: :sent}} = send_files(ctx, ["mix.exs"])
    assert_received {:sent, [{"mix.exs", "of the workspace"}]}
  end

  test "security regression: a file that the trust profile blocks is not sent", ctx do
    File.ln_s!("secrets/key.txt", Path.join(ctx.ws, "link.txt"))

    for name <- ["secrets/key.txt", "link.txt"], path <- [Path.join(ctx.ws, name), name] do
      assert {path, send_files(ctx, [path])} ==
               {path, {:error, {:attachment_unauthorized, path}}}
    end

    refute_received {:sent, _files}
  end

  test "the rules are asked about the file that was read, not only about its name", ctx do
    link = Path.join(ctx.ws, "link.txt")
    File.ln_s!("plain.txt", link)
    Process.put(LateSecurity, fn -> point(link, "secrets/key.txt") end)
    put_env(:arbor_actions, :security_module, LateSecurity)

    assert {:error, {:attachment_unauthorized, "link.txt"}} = send_files(ctx, ["link.txt"])
    refute_received {:sent, _files}
  end

  test "security regression: a file that is asked about needs an approved message", ctx do
    rule(ctx, "arbor://fs/read#{ctx.ws}/a", :ask)
    link = Path.join(ctx.ws, "link.txt")
    File.ln_s!("a/report.txt", link)

    for path <- ["a/report.txt", "link.txt", link] do
      assert {path, send_files(ctx, ["plain.txt", path])} ==
               {path, {:error, {:attachment_needs_approval, path}}}
    end

    refute_received {:sent, _files}
    assert copies() == []
  end

  test "security regression: a file that would need an approval is recorded as refused", ctx do
    put_env(:arbor_capabilities, :event_log_adapter, Log)
    rule(ctx, "arbor://fs/read#{ctx.ws}/a", :ask)

    assert {:error, {:attachment_needs_approval, _path}} =
             send_files(ctx, ["plain.txt", "a/report.txt"])

    assert refused() == [{ctx.agent_id, "arbor://fs/read#{ctx.ws}/a/report.txt"}]

    assert {:ok, %{status: :sent}} = send_files(ctx, ["plain.txt"])
    assert refused() == []
  end

  test "whoever approves a message approves its attachments, but no blocked file", ctx do
    rule(ctx, "arbor://comms/send", :ask)
    rule(ctx, "arbor://fs/read#{ctx.ws}/a", :ask)

    assert {:ok, %{status: :sent}} = send_approved(ctx, ["a/report.txt"])
    assert_received {:sent, [{"report.txt", "report a"}]}

    assert {:error, {:attachment_unauthorized, "secrets/key.txt"}} =
             send_approved(ctx, ["a/report.txt", "secrets/key.txt"])

    refute_received {:sent, _files}
  end

  test "one refused attachment refuses the message and leaves no copy", ctx do
    for {refused, reason} <- [
          {"secrets/key.txt", :attachment_unauthorized},
          {"../elsewhere.txt", :attachment_unauthorized},
          {"missing.txt", :attachment_not_found}
        ] do
      assert {:error, {^reason, ^refused}} = send_files(ctx, ["plain.txt", refused])
      refute_received {:sent, _files}
      assert copies() == []
    end
  end

  test "each file arrives under its own name", ctx do
    files = ["a/report.txt", Path.join(ctx.ws, "b/report.txt"), "plain.txt"]
    assert {:ok, %{status: :sent}} = send_files(ctx, files)

    assert_received {:sent,
                     [
                       {"report.txt", "report a"},
                       {"report.txt", "report b"},
                       {"plain.txt", "plain"}
                     ]}
  end

  test "the copies are private and are deleted, however the send ends", ctx do
    for ending <- [
          fn -> :ok end,
          fn -> {:error, :not_delivered} end,
          fn -> raise "broken channel" end,
          fn -> exit(:broken_channel) end,
          fn -> throw(:broken_channel) end
        ] do
      channel(:after_open, fn ->
        send(self(), {:copies, copies()})
        ending.()
      end)

      try do
        send_files(ctx, ["plain.txt"])
      catch
        _kind, _reason -> :ended
      end

      assert_received {:copies, [0o700]}
      assert copies() == []
    end
  end

  test "the copies are deleted when the process that sends is killed", ctx do
    test = self()

    sender =
      spawn(fn ->
        channel(:after_open, fn ->
          send(test, {:copies, copies()})
          Process.sleep(:infinity)
        end)

        send_files(ctx, ["plain.txt"])
      end)

    assert_receive {:copies, [0o700]}, 10_000
    Process.exit(sender, :kill)
    assert eventually(fn -> copies() == [] end)
  end

  defp send_files(ctx, paths, context \\ %{}) do
    context = Map.put(context, :workspace, ctx.ws)
    Actions.authorize_and_execute(ctx.agent_id, SendMessage, message(paths), context)
  end

  defp send_approved(ctx, paths) do
    {:ok, digest} = Security.ApprovalReceipts.argument_digest(message(paths))

    {:ok, receipt} =
      Security.TestApprovalReceipts.issue(
        ctx.agent_id,
        "arbor://comms/send",
        :execute,
        digest,
        "irq_test"
      )

    send_files(ctx, paths, %{approved_invocation: receipt})
  end

  defp message(paths),
    do: %{channel: :fake, to: "x@example.com", message: "m", attachments: paths}

  defp rule(ctx, uri, mode) do
    {:ok, _profile} =
      Trust.Store.update_profile(ctx.agent_id, &%{&1 | rules: Map.put(&1.rules, uri, mode)})
  end

  defp channel(hook, fun), do: Process.put({Channel, hook}, fun)

  defp point(link, target) do
    File.rm!(link)
    File.ln_s!(target, link)
  end

  defp refused do
    receive do
      {:stored, :authorization_denied, data} ->
        [{data.principal_id, data.resource_uri} | refused()]

      {:stored, _type, _data} ->
        refused()
    after
      0 -> []
    end
  end

  # The permissions of everything in the temp folder.
  defp copies do
    tmp = System.tmp_dir!()
    for name <- File.ls!(tmp), do: File.stat!(Path.join(tmp, name)).mode &&& 0o777
  end

  defp eventually(fun, attempts \\ 200) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(25) && eventually(fun, attempts - 1)
    end
  end

  defp use_tmp_dir(dir) do
    File.mkdir_p!(dir)
    previous = System.get_env("TMPDIR")
    System.put_env("TMPDIR", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("TMPDIR", previous),
        else: System.delete_env("TMPDIR")
    end)
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
