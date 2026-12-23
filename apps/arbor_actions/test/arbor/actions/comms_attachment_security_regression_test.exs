defmodule Arbor.Actions.CommsAttachmentSecurityRegressionTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Actions.Comms.SendMessage
  alias Arbor.Actions.Support.MockChannelSender

  # 2026-10-11 cross-library review F-010: attachment paths were read verbatim
  # (`File.read!` / `--attachment=`), so a model could mail `~/.arbor/oauth/*`
  # to any recipient once `arbor://comms/send` was allowed.
  setup do
    {:ok, _} = Application.ensure_all_started(:arbor_capabilities)
    :ok
  end

  test "security regression (F-010): attachments without a bound principal are refused" do
    assert {:error, :attachments_require_principal} =
             SendMessage.run(
               %{channel: :email, to: "x@example.com", message: "m", attachments: ["/etc/hosts"]},
               %{}
             )
  end

  test "security regression (F-010): attachments outside the principal's fs capability are refused" do
    assert {:error, {:attachment_unauthorized, "/etc/hosts"}} =
             SendMessage.run(
               %{channel: :email, to: "x@example.com", message: "m", attachments: ["/etc/hosts"]},
               %{agent_id: "agent_no_fs_caps_#{System.unique_integer([:positive])}"}
             )
  end

  # `FileGuard.authorize/3`, which decides about attachments, ran no reflexes.
  test "security regression: a grant for the home directory does not mail a credential file" do
    previous_home = System.get_env("HOME")
    previous_senders = Application.get_env(:arbor_actions, :channel_senders)
    previous_reflexes = Application.get_env(:arbor_capabilities, :reflex_checking_enabled)
    unique = System.unique_integer([:positive])
    home = Path.join(System.tmp_dir!(), "comms_attachment_#{unique}")
    agent_id = "agent_comms_attachment_#{unique}"

    on_exit(fn ->
      restore_env(:arbor_capabilities, :reflex_checking_enabled, previous_reflexes)
      restore_env(:arbor_actions, :channel_senders, previous_senders)
      if previous_home, do: System.put_env("HOME", previous_home), else: System.delete_env("HOME")
      File.rm_rf!(home)
    end)

    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, true)
    Application.put_env(:arbor_actions, :channel_senders, %{mock: MockChannelSender})
    System.put_env("HOME", home)

    File.mkdir_p!(Path.join(home, ".aws"))
    credentials = Path.join(home, ".aws/credentials")
    notes = Path.join(home, "notes.txt")
    link = Path.join(home, "report.txt")
    for path <- [credentials, notes], do: File.write!(path, "synthetic")
    File.ln_s!(credentials, link)

    {:ok, capability} =
      Arbor.Security.grant_fixture(principal: agent_id, resource: "arbor://fs/read#{home}/**")

    on_exit(fn -> Arbor.Security.revoke_fixture(capability.id) end)

    send_with = fn attachments ->
      SendMessage.run(
        %{channel: :mock, to: "x@example.com", message: "m", attachments: attachments},
        %{agent_id: agent_id}
      )
    end

    assert {:ok, %{status: :sent}} = send_with.([notes])
    assert_received {:mock_send, "x@example.com", "m", [attachments: [copy]]}
    assert Path.basename(copy) == "notes.txt"

    for path <- [credentials, link] do
      assert {:error, {:attachment_unauthorized, ^path}} = send_with.([notes, path])
      refute_received {:mock_send, _to, _message, _opts}
    end
  end

  test "the recipient is the egress destination" do
    assert SendMessage.egress_destination(%{to: "x@example.com"}, %{}) == "x@example.com"
    assert is_nil(SendMessage.egress_destination(%{}, %{}))
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end
