defmodule Arbor.Agent.NotifyRateLimitDriftTest do
  # Cross-app drift guard for the A1 notify channel's rate-limit budget.
  #
  # The value lives in two independently configured places:
  #   * the product host's frozen Trust grant template (what gets enforced), and
  #   * the action's declared budget, Arbor.Actions.Comms.NotifySession.default_rate_limit/0.
  # arbor_agent depends on both, so this guard asserts they stay in sync.
  use ExUnit.Case, async: true

  alias Arbor.Actions.Comms.NotifySession
  alias Arbor.Trust.Config

  @moduletag :fast

  @product_templates [
    %{resource_uri: "arbor://code/read/self/*", constraints: %{}},
    %{resource_uri: "arbor://consensus/propose/self", constraints: %{rate_limit: 10}},
    %{resource_uri: "arbor://agent/profile/self/*", constraints: %{}},
    %{resource_uri: "arbor://comms/notify/session", constraints: %{rate_limit: 30}}
  ]

  test "product config preserves the four historical baseline grants" do
    assert Application.fetch_env!(:arbor_trust, :base_capability_templates) == @product_templates
    assert {:ok, @product_templates} = Config.base_capabilities()
  end

  test "granted notify rate-limit matches NotifySession.default_rate_limit/0" do
    assert {:ok, templates} = Config.base_capabilities()

    notify =
      templates
      |> Enum.find(&(&1.resource_uri == "arbor://comms/notify/session"))

    assert notify, "notify capability not in the universal baseline"

    assert notify.constraints[:rate_limit] == NotifySession.default_rate_limit(),
           """
           A1 notify rate-limit drift: the baseline grant constraint
           (#{inspect(notify.constraints[:rate_limit])}) and
           NotifySession.default_rate_limit/0 (#{inspect(NotifySession.default_rate_limit())})
           disagree. Update the product's Trust baseline template and the
           :arbor_actions, :notify_session_rate_limit config / its default together.
           """
  end
end
