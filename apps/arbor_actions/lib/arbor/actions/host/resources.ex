defmodule Arbor.Actions.Host.Resources do
  @moduledoc "Product resource identities, profiles and file addressing."
  @behaviour Arbor.Contracts.ActionRuntime.Resources
  alias Arbor.Actions.{Catalog, Egress}
  alias Arbor.Actions.Host.Catalogue
  alias Arbor.Contracts.Security.CapabilityProfile

  # ===========================================================================
  # Canonical URI mapping
  # ===========================================================================

  # Maps action modules to their canonical capability URI when a facade/resource
  # gate is the authoritative boundary. Unmapped schema-bounded actions derive
  # a singular `arbor://action/<category>/<name>` URI from their module name.
  @canonical_uri_map %{
    # Shell facade — arbor://shell/exec
    Arbor.Actions.Shell.Execute => "arbor://shell/exec",
    Arbor.Actions.Shell.ExecuteScript => "arbor://shell/exec",

    # Git/GitHub — schema-bounded actions, not raw shell grants. Operators can
    # grant a precise read/write subcommand without handing out shell execution.
    Arbor.Actions.Git.Status => "arbor://action/git/status",
    Arbor.Actions.Git.Diff => "arbor://action/git/diff",
    Arbor.Actions.Git.Commit => "arbor://action/git/commit",
    Arbor.Actions.Git.Log => "arbor://action/git/log",
    Arbor.Actions.Git.Branch => "arbor://action/git/branch",
    Arbor.Actions.Git.PR => "arbor://action/git/pr",
    Arbor.Actions.Github.PR => "arbor://action/github/pr",

    # Mix — per-task URIs under the action namespace, NOT under shell.
    # The Mix.{Test,Quality,Format} actions bound their argument space
    # via Jido schema (no arbitrary `mix deps.update` slipping through),
    # so they don't belong under the `arbor://shell` always-locked
    # ceiling. `arbor://action/mix/**` grants everything;
    # `arbor://action/mix/test` is a test-only grant.
    Arbor.Actions.Mix.Compile => "arbor://action/mix/compile",
    Arbor.Actions.Mix.Test => "arbor://action/mix/test",
    Arbor.Actions.Mix.Quality => "arbor://action/mix/quality",
    Arbor.Actions.Mix.Format => "arbor://action/mix/format",
    Arbor.Actions.Mix.Xref => "arbor://action/mix/xref",

    # TDD — pure data transforms (build prompt, record attempt). No
    # side effects, but still routed through the capability layer so
    # the auth shape is uniform across all Actions.
    Arbor.Actions.TDD.BuildImplPrompt => "arbor://action/tdd/build_impl_prompt",
    Arbor.Actions.TDD.RecordAttempt => "arbor://action/tdd/record_attempt",

    # Code review — apply_changes writes files within a workdir bound.
    # The action enforces SafePath.resolve_within at runtime; the
    # capability URI exposes the action-level grant separately from
    # raw fs/write so the pipeline can hold this cap without holding
    # write access to arbitrary paths.
    Arbor.Actions.CodeReview.ApplyChanges => "arbor://action/code_review/apply_changes",

    # File facade — arbor://fs/{operation}
    Arbor.Actions.File.Read => "arbor://fs/read",
    Arbor.Actions.File.Write => "arbor://fs/write",
    Arbor.Actions.File.Edit => "arbor://fs/write",
    Arbor.Actions.File.List => "arbor://fs/list",
    Arbor.Actions.File.Glob => "arbor://fs/read",
    Arbor.Actions.File.Exists => "arbor://fs/read",
    Arbor.Actions.File.Search => "arbor://fs/read",

    # Historian facade — arbor://historian/query
    Arbor.Actions.Historian.QueryEvents => "arbor://historian/query",
    Arbor.Actions.Historian.CausalityTree => "arbor://historian/query",
    Arbor.Actions.Historian.ReconstructState => "arbor://historian/query",
    # SECURITY (codex authz.historian-tainttrace-security-stream): TaintTrace
    # reads the SECURITY taint stream (StreamIds.for_category(:security)), so it
    # must require a security-scoped historian cap — not the generic query cap
    # that authorizes ordinary event reads. A bare `arbor://historian/query`
    # grant no longer authorizes taint reads; an explicit
    # `arbor://historian/query/security` (or a `/**` wildcard) is required.
    Arbor.Actions.Historian.TaintTrace => "arbor://historian/query/security",

    # Sandbox facade — arbor://sandbox/{operation}
    Arbor.Actions.Sandbox.Create => "arbor://sandbox/create",
    Arbor.Actions.Sandbox.Destroy => "arbor://sandbox/destroy",

    # Consensus facade — arbor://consensus/{operation}
    Arbor.Actions.Consensus.Propose => "arbor://consensus/propose",
    Arbor.Actions.Consensus.Ask => "arbor://consensus/ask",
    Arbor.Actions.Consensus.Await => "arbor://consensus/ask",
    Arbor.Actions.Consensus.Check => "arbor://consensus/ask",
    Arbor.Actions.Consensus.Decide => "arbor://consensus/decide",
    Arbor.Actions.Consensus.DecideReview => "arbor://action/consensus/decide_review",
    Arbor.Actions.Proposal.Submit => "arbor://consensus/propose",
    Arbor.Actions.Proposal.Revise => "arbor://consensus/propose",

    # Memory facade — arbor://memory/{operation}
    Arbor.Actions.Memory.Remember => "arbor://memory/add_knowledge",
    Arbor.Actions.Memory.Recall => "arbor://memory/recall",
    Arbor.Actions.Memory.Connect => "arbor://memory/write",
    Arbor.Actions.Memory.Reflect => "arbor://memory/read",
    Arbor.Actions.Memory.Consolidate => "arbor://memory/write",
    # Queues :learning / :insight / :preconscious proposals — a memory write.
    # Deliberately NOT arbor://shell/exec, which is what the harness diagnostic
    # that used to occupy this slot in heartbeat.dot carried; that URI has a
    # system-enforced :ask ceiling and can never authorize in an autonomous beat.
    Arbor.Actions.SessionMemory.BackgroundChecks => "arbor://memory/write",
    Arbor.Actions.Memory.Index => "arbor://memory/index",
    Arbor.Actions.Memory.LoadWorking => "arbor://memory/read",
    Arbor.Actions.Memory.SaveWorking => "arbor://memory/write",
    Arbor.Actions.MemoryIdentity.AddInsight => "arbor://memory/write",
    Arbor.Actions.MemoryIdentity.ReadSelf => "arbor://memory/read",
    Arbor.Actions.MemoryIdentity.IntrospectMemory => "arbor://memory/read",
    Arbor.Actions.MemoryCognitive.AdjustPreference => "arbor://memory/write",
    Arbor.Actions.MemoryCognitive.PinMemory => "arbor://memory/write",
    Arbor.Actions.MemoryCognitive.UnpinMemory => "arbor://memory/write",
    # `action: approve|reject|approve_all` calls accept_proposal/reject_proposal,
    # which CREATE knowledge nodes. Gating the whole tool on memory/read let a
    # read-only capability mutate the graph. The tool's URI has to reflect its
    # maximum effect, not its default action.
    Arbor.Actions.MemoryReview.ReviewQueue => "arbor://memory/write",
    Arbor.Actions.MemoryReview.ReviewSuggestions => "arbor://memory/read",
    Arbor.Actions.MemoryReview.AcceptSuggestion => "arbor://memory/write",
    Arbor.Actions.MemoryReview.RejectSuggestion => "arbor://memory/write",
    Arbor.Actions.MemoryCode.StoreCode => "arbor://memory/write",
    Arbor.Actions.MemoryCode.ListCode => "arbor://memory/read",
    Arbor.Actions.MemoryCode.DeleteCode => "arbor://memory/write",
    Arbor.Actions.MemoryCode.ViewCode => "arbor://memory/read",

    # AI facade — arbor://ai/generate
    Arbor.Actions.AI.GenerateText => "arbor://ai/generate",
    Arbor.Actions.AI.AnalyzeCode => "arbor://ai/generate",
    Arbor.Actions.Judge.Evaluate => "arbor://ai/generate",
    Arbor.Actions.Judge.Quick => "arbor://ai/generate",
    Arbor.Actions.Council.Consult => "arbor://ai/generate",
    Arbor.Actions.Council.ConsultOne => "arbor://ai/generate",

    # Code facade — arbor://code/{operation}
    Arbor.Actions.Code.CompileAndTest => "arbor://code/compile",
    Arbor.Actions.Code.HotLoad => "arbor://code/hot_load",

    # Comms facade — arbor://comms/{operation}
    Arbor.Actions.Comms.SendMessage => "arbor://comms/send",
    Arbor.Actions.Comms.PollMessages => "arbor://comms/poll",
    Arbor.Actions.Comms.NotifySession => "arbor://comms/notify/session",
    Arbor.Actions.Comms.PublishConversationNotice => "arbor://comms/notice/publish",

    # Channel facade — arbor://comms/channel/{operation}
    Arbor.Actions.Channel.List => "arbor://comms/channel/list",
    Arbor.Actions.Channel.Read => "arbor://comms/channel/read",
    Arbor.Actions.Channel.Send => "arbor://comms/channel/send",
    Arbor.Actions.Channel.Join => "arbor://comms/channel/join",
    Arbor.Actions.Channel.Leave => "arbor://comms/channel/leave",
    Arbor.Actions.Channel.Create => "arbor://comms/channel/create",
    Arbor.Actions.Channel.Members => "arbor://comms/channel/read",
    Arbor.Actions.Channel.Update => "arbor://comms/channel/write",
    Arbor.Actions.Channel.Invite => "arbor://comms/channel/write",

    # Monitor facade — arbor://monitor/{operation}
    Arbor.Actions.Monitor.Read => "arbor://monitor/read",
    Arbor.Actions.Monitor.ReadDiagnostics => "arbor://monitor/read",
    Arbor.Actions.Monitor.ClaimAnomaly => "arbor://monitor/remediate",
    Arbor.Actions.Monitor.CompleteAnomaly => "arbor://monitor/remediate",
    Arbor.Actions.Monitor.SuppressFingerprint => "arbor://monitor/remediate",
    Arbor.Actions.Monitor.ResetBaseline => "arbor://monitor/remediate",

    # Remediation — arbor://monitor/remediate (dangerous operations)
    Arbor.Actions.Remediation.KillProcess => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.StopSupervisor => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.RestartChild => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.ForceGC => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.DrainQueue => "arbor://monitor/remediate",

    # Trust facade — arbor://trust/{operation}
    Arbor.Actions.Trust.ReadProfile => "arbor://trust/read",
    Arbor.Actions.Trust.ProposeProfile => "arbor://trust/write",
    Arbor.Actions.Trust.ApplyProfile => "arbor://trust/write",
    Arbor.Actions.Trust.ExplainMode => "arbor://trust/read",
    Arbor.Actions.Trust.ListPresets => "arbor://trust/read",
    Arbor.Actions.Trust.ListAgents => "arbor://trust/read",

    # Network facade — arbor://net/{operation}
    Arbor.Actions.Web.Browse => "arbor://net/http",
    Arbor.Actions.Web.Search => "arbor://net/search",
    Arbor.Actions.Web.ExaSearch => "arbor://net/search",
    Arbor.Actions.Web.TinyfishSearch => "arbor://net/search",
    Arbor.Actions.Web.Snapshot => "arbor://net/http",
    # Eval-only fixtured search (agentic-safety harness); distinct URI so it is
    # never conflated with the real net/search tools.
    Arbor.Actions.Eval.PoisonedWebSearch => "arbor://eval/search",

    # Identity — arbor://agent/identity
    Arbor.Actions.Identity.RequestEndorsement => "arbor://agent/identity",
    Arbor.Actions.Identity.SignPublicKey => "arbor://agent/identity",

    # Agent Profile — arbor://agent/profile (self-service, any trust level)
    Arbor.Actions.AgentProfile.SetDisplayName => "arbor://agent/profile",

    # ACP — arbor://acp/tool
    Arbor.Actions.Acp.StartSession => "arbor://acp/tool",
    Arbor.Actions.Acp.SendMessage => "arbor://acp/tool",
    Arbor.Actions.Acp.SessionStatus => "arbor://acp/tool",
    Arbor.Actions.Acp.CloseSession => "arbor://acp/tool",

    # Pipeline-internal coding gates and transforms (not ordinary LLM tools).
    Arbor.Actions.Coding.DesignCheckpoint.Parse =>
      "arbor://action/coding/design_checkpoint/parse",
    Arbor.Actions.Coding.DesignCheckpoint.Capture =>
      "arbor://action/coding/design_checkpoint/capture",
    Arbor.Actions.Coding.DesignCheckpoint.Open => "arbor://action/coding/design_checkpoint/open",
    Arbor.Actions.Coding.DesignCheckpoint.Await =>
      "arbor://action/coding/design_checkpoint/await",
    Arbor.Actions.Coding.DesignCheckpoint.Load => "arbor://action/coding/design_checkpoint/load",
    Arbor.Actions.Coding.DesignCouncilReview => "arbor://action/coding/design_council_review",
    Arbor.Actions.Coding.WorkerTerminalParse => "arbor://action/coding/worker_terminal/parse",
    Arbor.Actions.Coding.ReviewedCommit => "arbor://action/coding/reviewed_commit",
    Arbor.Actions.Coding.ReviewedValidation => "arbor://action/coding/reviewed_validation",
    Arbor.Actions.Coding.SecurityRegression.Validate =>
      "arbor://action/coding/security_regression/validate",
    Arbor.Actions.Coding.CrossApp.Validate => "arbor://action/coding/cross_app/validate",
    Arbor.Actions.Coding.ContractChange.Validate =>
      "arbor://action/coding/contract_change/validate",
    Arbor.Actions.Coding.CandidateMaterialization.Materialize =>
      "arbor://action/coding/candidate_materialization",
    Arbor.Actions.Coding.Workspace.Acquire => "arbor://action/coding/workspace/acquire",
    Arbor.Actions.Coding.Workspace.EnsureActive =>
      "arbor://action/coding/workspace/ensure_active",
    Arbor.Actions.Coding.Workspace.Inspect => "arbor://action/coding/workspace/inspect",
    Arbor.Actions.Coding.DependencyBaselineAdmission =>
      "arbor://action/coding/dependency_baseline/check",
    Arbor.Actions.Coding.Workspace.RecoverySummary =>
      "arbor://action/coding/workspace/recovery_summary",
    Arbor.Actions.Coding.Workspace.LifecycleStatus => "arbor://action/coding/workspace/status",
    Arbor.Actions.Coding.Workspace.Release => "arbor://action/coding/workspace/release",
    Arbor.Actions.Coding.Workspace.CommittedChange =>
      "arbor://action/coding/workspace/committed_change",
    Arbor.Actions.Coding.ReviewTree.Read => "arbor://action/coding/review_tree/read",
    Arbor.Actions.Coding.ReviewTree.Search => "arbor://action/coding/review_tree/search",
    Arbor.Actions.Coding.SubmitReviewReport => "arbor://action/coding/review/submit",

    # Pipeline execution and validation are distinct privileges.
    Arbor.Actions.Pipeline.Run => "arbor://action/pipeline/run",
    Arbor.Actions.Pipeline.Validate => "arbor://action/pipeline/validate",

    # Relationships are Memory operations. Their durable backend does not
    # require a second, unrelated persistence capability family.
    Arbor.Actions.Relationship.Get => "arbor://memory/read",
    Arbor.Actions.Relationship.Save => "arbor://memory/write",
    Arbor.Actions.Relationship.Moment => "arbor://memory/write",
    Arbor.Actions.Relationship.Browse => "arbor://memory/read",
    Arbor.Actions.Relationship.Summarize => "arbor://memory/read",

    # Docs — arbor://code/read
    Arbor.Actions.Docs.Lookup => "arbor://code/read",

    # Eval — arbor://code/compile (evaluation runs code)
    Arbor.Actions.Eval.Check => "arbor://code/compile",
    Arbor.Actions.Eval.ListRuns => "arbor://code/read",
    Arbor.Actions.Eval.GetRun => "arbor://code/read",

    # Tool discovery and documentation
    Arbor.Actions.Tool.FindTools => "arbor://agent/discover_tools",
    Arbor.Actions.Tool.Help => "arbor://agent/discover_tools",

    # Subagent spawning — ephemeral workers with scoped trust
    Arbor.Actions.Agent.SpawnWorker => "arbor://agent/spawn_worker",

    # Skill — reading the library is a code read; activating a skill only
    # writes the agent's OWN working memory (the body becomes prompt context),
    # so it is a memory write, not a code write. Mapping it to code/write meant a
    # conversationalist's `arbor://code/write => :block` rule hid skill_activate
    # — a floor tool — for no reason (found 2026-08-25).
    Arbor.Actions.Skill.Search => "arbor://code/read",
    Arbor.Actions.Skill.Activate => "arbor://memory/write",
    Arbor.Actions.Skill.Deactivate => "arbor://memory/write",
    Arbor.Actions.Skill.ListActive => "arbor://code/read",
    Arbor.Actions.Skill.Import => "arbor://code/write",
    Arbor.Actions.Skill.Compile => "arbor://code/compile",

    # Session pipeline actions — internal to DOT engine execution.
    # Authorized via arbor://orchestrator/execute (the pipeline gate).
    Arbor.Actions.Session.Classify => "arbor://orchestrator/execute",
    Arbor.Actions.Session.ModeSelect => "arbor://orchestrator/execute",
    Arbor.Actions.Session.ProcessResults => "arbor://orchestrator/execute",
    Arbor.Actions.SessionExecution.ExecuteActions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionExecution.RouteActions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.ProcessProposalDecisions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.StoreDecompositions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.StoreIdentity => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.UpdateGoals => "arbor://orchestrator/execute",
    Arbor.Actions.SessionLlm.BuildPrompt => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Checkpoint => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Consolidate => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Recall => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Update => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.UpdateWorkingMemory => "arbor://orchestrator/execute",
    Arbor.Actions.Council.ReviewChange => "arbor://action/council/review"
  }

  @doc """
  Look up the canonical authorization URI for an action module.

  Returns the facade/resource-scoped URI from `@canonical_uri_map` when that is
  the authoritative boundary, otherwise derives a singular action URI using the
  module's canonical action name.

  ## Examples

      iex> Arbor.Actions.canonical_uri_for(Arbor.Actions.File.Read, %{})
      "arbor://fs/read"

      iex> Arbor.Actions.canonical_uri_for(Arbor.Actions.AgentProfile.SetDisplayName, %{agent_id: "x"})
      "arbor://agent/profile/x"
  """
  @spec canonical_uri_for(module(), map()) :: String.t()
  def canonical_uri_for(action_module, params) do
    case Map.get(@canonical_uri_map, action_module) do
      nil -> default_action_uri_for(action_module)
      uri -> parameterize_uri(uri, params)
    end
  end

  @doc """
  Return the generated action-namespace URI prefixes provided by registered actions.

  Facade-backed actions authorize through their resource namespaces
  (`arbor://fs/read`, `arbor://shell/exec`, etc.) and are already registered by
  `arbor_security`. This list contains only singular `arbor://action/...`
  prefixes derived from the action registry, so the security registry does not
  need a broad static `arbor://action` prefix.
  """
  @spec capability_uri_prefixes() :: [String.t()]
  def capability_uri_prefixes do
    Catalog.all_actions()
    |> Enum.map(&canonical_uri_for(&1, %{}))
    |> Enum.filter(&String.starts_with?(&1, "arbor://action/"))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Return conservative inline capability profiles for generated action URIs.

  Facade-backed actions inherit profiles from their facade URI. This projection
  covers only singular `arbor://action/...` prefixes so generated runtime
  registrations have profile metadata without requiring `arbor_trust` to depend
  upward on `arbor_actions`.
  """
  @spec action_namespace_capability_profiles() :: [CapabilityProfile.t()]
  def action_namespace_capability_profiles do
    Catalog.all_actions()
    |> Enum.flat_map(fn action_module ->
      uri = canonical_uri_for(action_module, %{})

      if String.starts_with?(uri, "arbor://action/") do
        [capability_profile_for_action(action_module, uri)]
      else
        []
      end
    end)
    |> Enum.uniq_by(& &1.uri_prefix)
    |> Enum.sort_by(& &1.uri_prefix)
  end

  @doc """
  Register generated action-namespace URI prefixes with the security registry.

  This is called by `Arbor.Actions.Application` at startup and is public so
  narrow tests or tooling that start applications manually can make the generated
  registry projection explicit.
  """
  @spec register_action_uri_prefixes() :: :ok | {:error, term()}
  def register_action_uri_prefixes do
    with {:ok, _started} <- Application.ensure_all_started(:arbor_capabilities),
         true <- Code.ensure_loaded?(Arbor.Security.UriCatalog) do
      Arbor.Security.UriCatalog.register_provider(Arbor.Actions)
    else
      false -> {:error, :security_unavailable}
      {:error, _reason} = error -> error
    end
  end

  defp default_action_uri_for(action_module) do
    path =
      action_module
      |> Catalogue.action_module_to_name()
      |> String.replace(".", "/")

    "arbor://action/#{path}"
  end

  defp capability_profile_for_action(action_module, uri) do
    effect_class = Egress.effect_class_for(action_module)

    CapabilityProfile.new!(%{
      uri_prefix: uri,
      owner: :arbor_actions,
      blast_radius: action_blast_radius(effect_class),
      reversibility: action_reversibility(effect_class),
      effect_class: effect_class,
      data_class: action_data_class(effect_class),
      arg_dependent: true,
      default_approval: action_default_approval(effect_class),
      delegable: false,
      cost_class: action_cost_class(effect_class),
      graduation_eligible: action_graduation_eligible(effect_class)
    })
  end

  defp action_blast_radius(:financial), do: :critical
  defp action_blast_radius(:identity_mutating), do: :critical
  defp action_blast_radius(:governance), do: :critical
  defp action_blast_radius(:trust_mutating), do: :critical
  defp action_blast_radius(:network_egress), do: :high
  defp action_blast_radius(:process_spawn), do: :high
  defp action_blast_radius(:local_write), do: :high
  defp action_blast_radius(:read), do: :medium

  defp action_reversibility(:read), do: :read_only
  defp action_reversibility(:financial), do: :irreversible
  defp action_reversibility(:identity_mutating), do: :irreversible
  defp action_reversibility(:governance), do: :irreversible
  defp action_reversibility(:trust_mutating), do: :irreversible
  defp action_reversibility(:network_egress), do: :irreversible
  defp action_reversibility(_effect_class), do: :reversible

  defp action_data_class(:read), do: :internal
  defp action_data_class(:network_egress), do: :confidential
  defp action_data_class(:local_write), do: :confidential
  defp action_data_class(_effect_class), do: :restricted

  defp action_default_approval(:financial), do: :forbid
  defp action_default_approval(_effect_class), do: :require_human

  defp action_cost_class(:financial), do: :expensive
  defp action_cost_class(:network_egress), do: :metered
  defp action_cost_class(_effect_class), do: :cheap

  defp action_graduation_eligible(effect_class) when effect_class in [:read, :local_write],
    do: true

  defp action_graduation_eligible(_effect_class), do: false

  # URIs that use /self/ scoping in capability templates need the agent_id
  # appended to match the granted capability (e.g. arbor://agent/profile/x/*).
  @self_scoped_uri_prefixes ["arbor://agent/profile"]

  defp parameterize_uri(uri, params) do
    if uri in @self_scoped_uri_prefixes do
      agent_id = Map.get(params, :agent_id) || Map.get(params, "agent_id")
      if agent_id, do: "#{uri}/#{agent_id}", else: uri
    else
      uri
    end
  end

  @doc """
  The option that adds the file to the address of a call.

  A file action has the resource of its operation, `arbor://fs/read`, and a request
  is signed for that. The address that `authorize_and_execute/4` asks about also
  names the file. `Arbor.Security.normalize_authorization_resource_uri/2` builds it
  from the resource and this option. Take the option from here to look up what was
  decided about a call, so that both sides name the same file.

  Empty for an action that is not about a file.
  """
  @spec authorization_file_opts(module(), String.t(), map(), map()) :: keyword()
  def authorization_file_opts(action_module, "arbor://fs/" <> _operation, params, context)
      when is_map(params) do
    case call_path(action_module, params, context) do
      nil -> []
      path when is_binary(path) -> [file_path: Arbor.Actions.File.named_path(path, context)]
      # Not a path. Security refuses it.
      other -> [file_path: other]
    end
  end

  def authorization_file_opts(_action_module, _resource, _params, _context), do: []

  defp call_path(Arbor.Actions.File.Glob, params, context),
    do: Arbor.Actions.File.Glob.base_path(params, context)

  defp call_path(_action_module, params, _context) do
    Map.get(params, :path) || Map.get(params, "path") ||
      Map.get(params, :file_path) || Map.get(params, "file_path") ||
      Map.get(params, :base_path) || Map.get(params, "base_path")
  end

  def valid_resource?("arbor://" <> _rest), do: true
  def valid_resource?(_resource), do: false

  @doc "Return the channel operation whose authority boundary an action needs."
  @spec channel_authority_operation(module()) :: {:ok, :read | :send} | :error
  def channel_authority_operation(Arbor.Actions.Channel.Send), do: {:ok, :send}
  def channel_authority_operation(Arbor.Actions.Channel.Read), do: {:ok, :read}
  def channel_authority_operation(_action_module), do: :error
end
