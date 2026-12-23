defmodule Arbor.Trust.MigrationBaselineSecurityRegressionTest do
  @moduledoc """
  Security regression: the target of the legacy-baseline migration.

  An operator who mistyped the strict target (`--baseline blokc`) used to get
  every legacy profile migrated to `:ask`, the more permissive of the two
  targets, together with a clean result. An unrecognised target must stop the
  migration before it changes anything.
  """
  use ExUnit.Case, async: false

  import Arbor.Trust.TestHelpers, only: [actor_authority!: 0]

  alias Arbor.Contracts.Trust.Profile
  alias Arbor.Trust
  alias Arbor.Trust.Store

  @moduletag :fast
  @moduletag :security_regression

  @unrecognised ["blokc", :blokc, "BLOCK", "block ", "", nil, "auto", :allow, [:block]]

  setup do
    start_supervised!({Store, []})

    # Two profiles that still have a legacy permissive baseline, and one that
    # the migration must leave alone.
    legacy = for baseline <- [:auto, :allow], do: store_profile!(baseline, %{})

    {:ok, legacy: legacy, strict: store_profile!(:block, %{})}
  end

  test "security regression: an unrecognised baseline is refused and no profile is migrated",
       %{legacy: legacy, strict: strict} do
    before = stored(legacy ++ [strict])

    for baseline <- @unrecognised do
      assert {baseline, Trust.migrate_profile_exit_gate(baseline: baseline)} ==
               {baseline, {:error, :invalid_baseline}}

      assert stored(legacy ++ [strict]) == before
    end
  end

  test "security regression: an unrecognised baseline also stops the capability grants" do
    disable_capability_signing()
    {_identity, actor_authority} = actor_authority!()

    # An id that cannot hold a capability gets its auto rule demoted by the
    # grant step, so an unchanged rule shows that step did not run.
    ungrantable = store_profile!(:ask, %{"arbor://fs/read" => :auto})
    before = stored([ungrantable])
    opts = [grant_missing: true, actor_authority: actor_authority]

    assert Trust.migrate_profile_exit_gate([baseline: "blokc"] ++ opts) ==
             {:error, :invalid_baseline}

    assert stored([ungrantable]) == before

    assert {:ok, %{grants: [%{status: :demoted}]}} =
             Trust.migrate_profile_exit_gate([baseline: "block"] ++ opts)
  end

  for baseline <- [:ask, "ask", :block, "block"] do
    expected = if baseline in [:ask, "ask"], do: :ask, else: :block

    test "the documented baseline #{inspect(baseline)} migrates legacy profiles",
         %{legacy: legacy, strict: strict} do
      assert {:ok, %{baseline: unquote(expected), errors: []} = result} =
               Trust.migrate_profile_exit_gate(baseline: unquote(baseline))

      assert_migrated(result, legacy, strict, unquote(expected))
    end
  end

  test "an omitted baseline still migrates legacy profiles to :ask",
       %{legacy: legacy, strict: strict} do
    assert {:ok, %{baseline: :ask, errors: []} = result} = Trust.migrate_profile_exit_gate()
    assert_migrated(result, legacy, strict, :ask)
  end

  defp assert_migrated(result, legacy, strict, expected) do
    assert result.after.clean
    assert Enum.sort(Enum.map(result.baseline_migrations, & &1.agent_id)) == Enum.sort(legacy)
    assert Enum.map(stored(legacy), & &1.baseline) == [expected, expected]
    assert [%{baseline: :block}] = stored([strict])
  end

  defp store_profile!(baseline, rules) do
    agent_id = "migration_baseline_#{baseline}_#{System.unique_integer([:positive])}"
    {:ok, profile} = Profile.new(agent_id)
    :ok = Store.store_profile(%{profile | baseline: baseline, rules: rules})
    agent_id
  end

  defp stored(agent_ids) do
    Enum.map(agent_ids, fn agent_id ->
      assert {:ok, profile} = Store.get_profile(agent_id)
      profile
    end)
  end

  defp disable_capability_signing do
    previous = Application.fetch_env(:arbor_capabilities, :capability_signing_required)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)

    on_exit(fn ->
      case previous do
        {:ok, value} ->
          Application.put_env(:arbor_capabilities, :capability_signing_required, value)

        :error ->
          Application.delete_env(:arbor_capabilities, :capability_signing_required)
      end
    end)
  end
end
