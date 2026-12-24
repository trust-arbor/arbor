defmodule Arbor.Security.TrustCanonicalDomainOwnersConfigTest do
  use ExUnit.Case, async: true

  @expected_owners %{
    "egress" => :arbor_capabilities,
    "security" => :arbor_capabilities,
    "voice" => :arbor_voice,
    "shell" => :arbor_shell,
    "historian" => :arbor_historian,
    "persistence" => :arbor_persistence_host,
    "sandbox" => :arbor_sandbox,
    "agent" => :arbor_agent,
    "chat" => :arbor_gateway,
    "memory" => :arbor_memory,
    "consensus" => :arbor_consensus,
    "comms" => :arbor_comms,
    "signals" => :arbor_kernel_runtime,
    "mcp" => :arbor_gateway,
    "mcp_server" => :arbor_gateway,
    "tool" => :arbor_gateway,
    "status" => :arbor_gateway,
    "fs" => :arbor_capabilities,
    "code" => :arbor_actions,
    "forge" => :arbor_actions,
    "action" => :arbor_actions,
    "ai" => :arbor_ai,
    "llm" => :arbor_llm,
    "net" => :arbor_actions,
    "eval" => :arbor_actions,
    "identity" => :arbor_agent,
    "monitor" => :arbor_kernel_runtime,
    "skill" => :arbor_kernel_runtime,
    "trust" => :arbor_trust,
    "governance" => :arbor_trust,
    "acp" => :arbor_gateway,
    "orchestrator" => :arbor_orchestrator,
    "pipeline" => :arbor_orchestrator,
    "handler" => :arbor_orchestrator
  }

  test "product host preserves the canonical domain owner policy" do
    assert Application.fetch_env!(:arbor_trust, :canonical_domain_owners) == @expected_owners

    assert Application.fetch_env!(:arbor_trust, :feature_domain_owners) == %{
             "coding" => :arbor_orchestrator
           }
  end
end
