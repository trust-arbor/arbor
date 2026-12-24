defmodule Arbor.Agent.UnreadableStoreSecurityRegressionTest do
  @moduledoc """
  A store that cannot be read is not an empty store. All settings of a user are one
  record, so a change after a failed read replaced all of them, API keys included.
  """
  use ExUnit.Case, async: false

  alias Arbor.Agent.{Manager, ProfileStore, UserConfig}
  alias Arbor.Persistence.BufferedStore

  @moduletag :fast

  defmodule Backend do
    @moduledoc false
    # Accepts writes, but nothing can be read.
    @behaviour Arbor.Contracts.Persistence.Store

    @impl true
    def put(key, _value, _opts), do: written(key)
    @impl true
    def delete(key, _opts), do: written(key)
    @impl true
    def get(_key, _opts), do: {:error, :unreachable}
    @impl true
    def list(_opts), do: {:error, :unreachable}

    defp written(key) do
      send(Arbor.Agent.UnreadableStoreSecurityRegressionTest, {:written, key})
      :ok
    end
  end

  setup do
    Process.register(self(), __MODULE__)
    :ok
  end

  test "security regression: settings that cannot be read are not replaced" do
    start_store!(:arbor_user_config)
    user = "human_unreadable"

    assert {:error, _reason} = UserConfig.put(user, :timezone, "UTC")
    assert {:error, _reason} = UserConfig.put_many(user, %{timezone: "UTC"})
    assert {:error, _reason} = UserConfig.put_api_key(user, :openai, "new")
    assert {:error, _reason} = UserConfig.update(user, :linked_identities, &[&1])
    assert {:error, _reason} = UserConfig.delete(user, :timezone)

    refute_received {:written, _key}
    assert UserConfig.get_all(user) == %{}
  end

  test "an unreadable profile store does not look like one without agents" do
    start_store!(:arbor_agent_profiles)

    assert_raise RuntimeError, ~r/profiles cannot be listed/, &ProfileStore.list_profiles/0
    # `:not_found` would make the caller create the agent a second time.
    assert_raise RuntimeError, fn -> Manager.find_existing_profile("Ada", nil) end
  end

  defp start_store!(name) do
    if Process.whereis(name), do: flunk("#{name} is already running")
    opts = [name: name, backend: Backend, write_mode: :sync, collection: "unreadable"]
    start_supervised!({BufferedStore, opts})
  end
end
