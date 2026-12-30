defmodule Arbor.Trust.CeilingEvaluationSecurityRegressionTest do
  @moduledoc """
  Security regression: how mode resolution evaluates supplied ceilings.

  Mode resolution used to compute the default ceilings from live application
  config on every call, also when ceilings were supplied. A missing or
  malformed `:passive_profile_specs` then raised out of a resolution that had
  everything it needed, and a caller that rescues to `:allow` turned the raise
  into permission.

  A ceiling supplied by the caller was matched by a second matcher that did not
  strip a trailing glob, so `arbor://shell/**` matched nothing and the
  tightening its author asked for was dropped without a word.
  """
  use ExUnit.Case, async: false

  alias Arbor.Trust
  alias Arbor.Trust.{Manager, PolicyHost, ProfileResolver, Store}

  import Arbor.Trust.TestHelpers, only: [stop_trust_application: 0]

  @moduletag :fast
  @moduletag :security_regression

  @shell_git "arbor://shell/exec/git"
  @fs_write "arbor://fs/write/notes.md"

  setup do
    # The shipped host ceiling already holds shell at :ask. Relax it, so that
    # the caller's own ceiling is all that can tighten the profile's :auto rule.
    freeze_host_ceilings!(%{"arbor://shell" => :auto})
    start_supervised!({Store, []})
    start_supervised!({Manager, [circuit_breaker: false, decay: false, event_store: false]})

    agent_id = "agent_ceilings_#{System.unique_integer([:positive])}"
    rules = %{"arbor://shell" => :auto, "arbor://fs" => :auto}
    {:ok, _} = Trust.ensure_trust_profile(agent_id, baseline: :ask, rules: rules)

    assert Arbor.Trust.Policy.effective_mode(agent_id, @shell_git) == :auto
    assert Arbor.Trust.Policy.effective_mode(agent_id, @fs_write) == :ask

    {:ok, agent_id: agent_id}
  end

  for {label, specs} <- [
        missing: :missing,
        empty: Macro.escape(%{high_risk: [], low_friction: []}),
        malformed: :not_a_catalogue
      ] do
    test "security regression: supplied ceilings decide while the default catalogue is #{label}",
         %{agent_id: agent_id} do
      break_default_ceilings!(unquote(specs))

      # The policy host supplies its frozen ceilings on every public call.
      assert Arbor.Trust.Policy.effective_mode(agent_id, @shell_git) == :auto
      assert Arbor.Trust.Policy.confirmation_mode(agent_id, @fs_write) == :gated

      assert %{user_mode: :auto, security_ceiling: :ask, effective_mode: :ask} =
               Arbor.Trust.Policy.explain(agent_id, @fs_write)

      opts = [security_ceilings: %{"arbor://shell" => :ask}]
      assert Arbor.Trust.Policy.effective_mode(agent_id, @shell_git, opts) == :ask

      assert %{user_mode: :auto, security_ceiling: :ask, effective_mode: :ask} =
               Arbor.Trust.Policy.explain(agent_id, @shell_git, opts)
    end
  end

  for key <- [
        "arbor://shell",
        "arbor://shell/**",
        "arbor://shell/*",
        "arbor://shell/exec/git/**",
        "arbor://**"
      ] do
    test "security regression: the caller ceiling #{key} caps a permitted command at :ask",
         %{agent_id: agent_id} do
      opts = [security_ceilings: %{unquote(key) => :ask}]

      assert Arbor.Trust.Policy.effective_mode(agent_id, @shell_git, opts) == :ask
      assert Arbor.Trust.Policy.confirmation_mode(agent_id, @shell_git, opts) == :gated

      assert %{user_mode: :auto, security_ceiling: :ask, effective_mode: :ask} =
               Arbor.Trust.Policy.explain(agent_id, @shell_git, opts)
    end
  end

  test "security regression: two spellings of one caller ceiling resolve to the stricter mode",
       %{agent_id: agent_id} do
    opts = [security_ceilings: %{"arbor://shell" => :auto, "arbor://shell/**" => :block}]
    assert Arbor.Trust.Policy.effective_mode(agent_id, @shell_git, opts) == :block
  end

  test "security regression: a caller ceiling that cannot match is refused, not ignored",
       %{agent_id: agent_id} do
    for key <- [
          "arbor://shell/*/git",
          "arbor://shell/exec/gi*",
          "arbor://shell/exec/../exec",
          "arbor://shell/./exec",
          "arbor://shell/",
          "arbor://shell//exec",
          "arbor://Shell",
          " arbor://shell",
          "arbor://",
          "shell/exec",
          "**"
        ] do
      opts = [security_ceilings: %{key => :ask, "arbor://memory" => :ask}]

      assert {key, Arbor.Trust.Policy.effective_mode(agent_id, @shell_git, opts)} == {key, :block}

      assert {key, Arbor.Trust.Policy.confirmation_mode(agent_id, @shell_git, opts)} ==
               {key, :deny}

      assert %{error: :malformed_policy_opts, effective_mode: :block} =
               Arbor.Trust.Policy.explain(agent_id, @shell_git, opts)
    end
  end

  test "security regression: ceilings given as a struct are refused and do not raise",
       %{agent_id: agent_id} do
    # A struct passes is_map/1 but is not a map of prefixes.
    opts = [security_ceilings: ~D[2026-12-22]]

    assert Arbor.Trust.Policy.effective_mode(agent_id, @shell_git, opts) == :block

    assert %{error: :malformed_policy_opts, effective_mode: :block} =
             Arbor.Trust.Policy.explain(agent_id, @shell_git, opts)
  end

  test "a caller ceiling leaves other resources and looser modes alone", %{agent_id: agent_id} do
    for ceilings <- [
          %{},
          %{"arbor://memory/**" => :block},
          %{"arbor://shell/exec/rm" => :block},
          %{"arbor://shellx/**" => :block},
          %{"arbor://shell/**" => :auto}
        ] do
      assert {ceilings,
              Arbor.Trust.Policy.effective_mode(agent_id, @shell_git, security_ceilings: ceilings)} ==
               {ceilings, :auto}
    end

    # A caller can only tighten: the host's own ceiling still holds fs writes.
    assert Arbor.Trust.Policy.effective_mode(agent_id, @fs_write,
             security_ceilings: %{"arbor://fs" => :auto}
           ) ==
             :ask
  end

  defp freeze_host_ceilings!(ceilings) do
    previous = Application.fetch_env(:arbor_trust, :security_ceilings)
    Application.put_env(:arbor_trust, :security_ceilings, ceilings)

    on_exit(fn ->
      restore_env(:security_ceilings, previous)
      refreeze_host!()
    end)

    refreeze_host!()
  end

  defp refreeze_host! do
    _ = stop_trust_application()
    :ok = PolicyHost.release_claim()
    {:ok, _} = Application.ensure_all_started(:arbor_trust)
    :ok
  end

  # The host snapshot stays intact; only the live config the default ceilings
  # are computed from is broken.
  defp break_default_ceilings!(specs) do
    previous = Application.fetch_env(:arbor_trust, :passive_profile_specs)
    on_exit(fn -> restore_env(:passive_profile_specs, previous) end)

    case specs do
      :missing -> Application.delete_env(:arbor_trust, :passive_profile_specs)
      broken -> Application.put_env(:arbor_trust, :passive_profile_specs, broken)
    end

    assert_raise ArgumentError, fn -> ProfileResolver.default_security_ceilings() end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:arbor_trust, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:arbor_trust, key)
end
