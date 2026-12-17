# Add children to the empty app supervisors (start_children: false leaves them empty)
# Order matters: TopicRegistry first (for topic-based routing), Registry, then Supervisor,
# then EventStore, then Coordinator
children = [
  Arbor.Consensus.TopicRegistry,
  Arbor.Consensus.EventStore,
  {Registry, keys: :unique, name: Arbor.Consensus.EvaluatorAgent.Registry},
  Arbor.Consensus.EvaluatorAgent.Supervisor,
  Arbor.Consensus.ConsultationFinalizer.Supervisor,
  Arbor.Consensus.Coordinator
]

for child <- children do
  Supervisor.start_child(Arbor.Consensus.Supervisor, child)
end

# Disable LLM topic classification in tests by default.
# Without this, unmatched topics trigger synchronous Arbor.AI.generate_text
# calls inside the Coordinator's handle_call, causing 5-second GenServer timeouts.
# Tests that specifically need LLM classification can re-enable it.
Application.put_env(:arbor_consensus, :llm_topic_classification_enabled, false)

# Register common test topics so proposals don't trigger LLM classification.
# Without this, submitting a proposal with topic: :code_modification triggers
# TopicMatcher -> Arbor.AI.generate_text synchronously inside the Coordinator's
# handle_call, causing 5-second GenServer.call timeouts.
alias Arbor.Consensus.TopicRegistry

for topic <- [:code_modification, :test_change] do
  TopicRegistry.register_topic(%{
    topic: topic,
    min_quorum: :majority,
    match_patterns: [to_string(topic)]
  })
end

# Security processes and their durable backing stores — force_approve/force_reject
# check admin capabilities.
:ok = Arbor.Security.TestBootstrap.start!()

# Grant consensus admin capabilities to test agents used in force_approve/force_reject tests.
# We create capabilities directly because Capability.new validates principal_id starts
# with "agent_", but test agents use simple names like "admin" and "admin_1".
for agent <- ["admin", "admin_1"] do
  # Audit admission requires cap_ plus 32 lowercase hex. Capability.new/1 also
  # refuses these principal ids because they do not start with "agent_".
  cap = %Arbor.Contracts.Security.Capability{
    id: "cap_" <> Base.encode16(:erlang.md5("consensus-admin-" <> agent), case: :lower),
    resource_uri: "arbor://consensus/admin",
    principal_id: agent,
    granted_at: DateTime.utc_now(),
    expires_at: nil,
    constraints: %{},
    delegation_depth: 0,
    metadata: %{"test" => true}
  }

  {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)
end

ExUnit.start(exclude: [:database, :llm, :llm_local])
