defmodule Arbor.Security.AuditSealSecurityRegressionTest do
  @moduledoc """
  Security regression: security events can be stored so that only this installation
  can read them, also after a restart.

  Before, the only keys for them were in memory. Events were therefore either not
  stored at all or stored as plain text.
  """
  use ExUnit.Case, async: false

  alias Arbor.Security

  @moduletag :fast

  @content ~s({"type":"approval_granted","resource":"arbor://fs/read/secret/plan"})
  @context ["security:sealed:changes:2026-12-23", "evt_1", "2026-12-23T12:00:00.000000Z"]

  setup do
    dir = Path.join(System.tmp_dir!(), "audit_seal_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "master.key")
    File.write!(path, :crypto.strong_rand_bytes(32))

    previous = Application.fetch_env(:arbor_capabilities, :master_key_path)
    Application.put_env(:arbor_capabilities, :master_key_path, path)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_capabilities, :master_key_path, value)
        :error -> Application.delete_env(:arbor_capabilities, :master_key_path)
      end

      File.rm_rf!(dir)
    end)

    %{path: path}
  end

  test "security regression: a sealed record shows nothing and opens with the same master key" do
    assert {:ok, sealed} = Security.seal_audit_record(@content, @context)

    json = Jason.encode!(sealed)
    refute json =~ "approval_granted"
    refute json =~ "secret"
    refute json =~ Base.encode64(@content)

    # What the event log returns after a restart is the map as JSON made it.
    assert {:ok, @content} = Security.open_audit_record(Jason.decode!(json), @context)
  end

  test "equal events do not look equal" do
    {:ok, first} = Security.seal_audit_record(@content, @context)
    {:ok, second} = Security.seal_audit_record(@content, @context)

    assert first["key"] == second["key"]
    refute first["ct"] == second["ct"]
    refute first["iv"] == second["iv"]
  end

  test "security regression: a record opens only in the place it was sealed for" do
    {:ok, sealed} = Security.seal_audit_record(@content, @context)
    [stream, id, time] = @context

    for other <- [
          ["security:sealed:checks:2026-12-23", id, time],
          [stream, "evt_2", time],
          [stream, id, "2026-12-23T12:00:00.000001Z"],
          [stream, id],
          # The same letters, divided differently.
          [stream <> "e", "vt_1", time]
        ] do
      assert {:error, :decryption_failed} = Security.open_audit_record(sealed, other)
    end
  end

  test "security regression: a changed record does not open" do
    {:ok, sealed} = Security.seal_audit_record(@content, @context)

    for field <- ["ct", "iv", "tag"] do
      <<first, rest::binary>> = Base.decode64!(sealed[field])
      changed = Map.put(sealed, field, Base.encode64(<<Bitwise.bxor(first, 1), rest::binary>>))
      assert {:error, :decryption_failed} = Security.open_audit_record(changed, @context)
    end

    for changed <- [
          Map.delete(sealed, "tag"),
          %{sealed | "tag" => Base.encode64("short")},
          %{sealed | "ct" => "not base64!"},
          %{sealed | "v" => 2},
          %{}
        ] do
      assert {:error, :invalid_audit_record} = Security.open_audit_record(changed, @context)
    end
  end

  test "security regression: a missing master key is an error and is not replaced", %{path: path} do
    {:ok, sealed} = Security.seal_audit_record(@content, @context)
    File.rm!(path)

    assert {:error, :audit_key_unavailable} = Security.seal_audit_record(@content, @context)
    assert {:error, :audit_key_unavailable} = Security.open_audit_record(sealed, @context)
    refute File.exists?(path)
  end

  test "a record of another master key is named as such", %{path: path} do
    {:ok, sealed} = Security.seal_audit_record(@content, @context)
    File.write!(path, :crypto.strong_rand_bytes(32))

    assert {:error, :unknown_audit_key} = Security.open_audit_record(sealed, @context)
  end

  test "a context without parts, or with an empty one, is refused" do
    for context <- [[], [""], ["stream", nil], "stream", nil] do
      assert {:error, :invalid_audit_context} = Security.seal_audit_record(@content, context)
    end
  end
end
