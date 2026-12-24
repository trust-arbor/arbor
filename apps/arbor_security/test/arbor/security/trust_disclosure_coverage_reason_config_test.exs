defmodule Arbor.Security.TrustDisclosureCoverageReasonConfigTest do
  use ExUnit.Case, async: false

  # The product's pre-extraction coverage text is pinned independently of config.
  @expected_reason "owned by arbor_security; deliberately outside trust-profile governance — an " <>
                     "exact interactive-disclosure authority bound to agent/session/turn/human " <>
                     "principal and revalidated before every external effect. Trust standing " <>
                     "cannot perform this override by design; see " <>
                     ".arbor/decisions/2026-08-03-interactive-egress-disclosure-capability.md"

  @probe_reason "owned by arbor_llm; the exact OpenCode Zen probe URI requires an explicit " <>
                  "direct human :execute grant, with no Trust standing profile or automatic " <>
                  "grant; the Agent host revalidates the human key and grant before each " <>
                  "model dispatch"

  @grant_reason "owned by arbor_capabilities; the right to grant capabilities comes only from an " <>
                  "operator's signed grant. It has no risk profile, so trust policy can never " <>
                  "mint it"

  test "product config preserves the coverage explanations exactly" do
    assert Application.fetch_env!(:arbor_trust, :not_profileable_reasons) == %{
             "arbor://egress/disclose" => @expected_reason,
             "arbor://llm/opencode_zen/probe" => @probe_reason,
             "arbor://security/grant" => @grant_reason
           }
  end
end
