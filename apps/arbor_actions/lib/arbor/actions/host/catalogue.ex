defmodule Arbor.Actions.Host.Catalogue do
  @moduledoc "Product action composition and canonical names."
  @behaviour Arbor.Contracts.ActionRuntime.Catalogue

  @doc """
  List all available action modules.

  Returns a list of all action modules organized by category.
  """
  @spec list_actions() :: %{atom() => [module()]}
  def list_actions do
    %{
      # Coordinator delegation — spawn an ephemeral, capability-scoped worker subagent.
      # Auth-gated by arbor://agent/spawn_worker, so exposing it is safe (the cap gates use).
      agent: [
        Arbor.Actions.Agent.SpawnWorker
      ],
      security: [
        Arbor.Actions.Security.RunStaticDetectors,
        Arbor.Actions.Security.RunWholeTreeDetectors,
        Arbor.Actions.Security.RunDependencyScan,
        Arbor.Actions.Security.AggregateVerdict,
        Arbor.Actions.Security.RecordDiffFindings,
        Arbor.Actions.Security.LoadFinding,
        Arbor.Actions.Security.SelectFindingsToVerify,
        Arbor.Actions.Security.SynthesizeDetector,
        Arbor.Actions.Security.SweepCandidate
      ],
      shell: [
        Arbor.Actions.Shell.Execute,
        Arbor.Actions.Shell.ExecuteScript
      ],
      file: [
        Arbor.Actions.File.Read,
        Arbor.Actions.File.Write,
        Arbor.Actions.File.List,
        Arbor.Actions.File.Glob,
        Arbor.Actions.File.Exists,
        Arbor.Actions.File.Edit,
        Arbor.Actions.File.Search
      ],
      reports: [
        Arbor.Actions.Reports.BuildMorningDigest,
        Arbor.Actions.Scheduler.EnqueueRoutine,
        Arbor.Actions.Scheduler.ListRoutines,
        Arbor.Actions.Scheduler.CancelRoutine
      ],
      git: [
        Arbor.Actions.Git.Status,
        Arbor.Actions.Git.Diff,
        Arbor.Actions.Git.Commit,
        Arbor.Actions.Git.Log,
        Arbor.Actions.Git.Branch,
        Arbor.Actions.Git.PR
      ],
      github: [
        Arbor.Actions.Github.PR
      ],
      mix: [
        Arbor.Actions.Mix.Compile,
        Arbor.Actions.Mix.Test,
        Arbor.Actions.Mix.Quality,
        Arbor.Actions.Mix.Format,
        Arbor.Actions.Mix.Xref
      ],
      tdd: [
        Arbor.Actions.TDD.BuildImplPrompt,
        Arbor.Actions.TDD.RecordAttempt
      ],
      code_review: [
        Arbor.Actions.CodeReview.ApplyChanges
      ],
      comms: [
        Arbor.Actions.Comms.SendMessage,
        Arbor.Actions.Comms.PollMessages,
        Arbor.Actions.Comms.PublishConversationNotice
      ],
      channel: [
        Arbor.Actions.Channel.List,
        Arbor.Actions.Channel.Read,
        Arbor.Actions.Channel.Send,
        Arbor.Actions.Channel.Join,
        Arbor.Actions.Channel.Leave,
        Arbor.Actions.Channel.Create,
        Arbor.Actions.Channel.Members,
        Arbor.Actions.Channel.Update,
        Arbor.Actions.Channel.Invite
      ],
      ai: [
        Arbor.Actions.AI.GenerateText,
        Arbor.Actions.AI.AnalyzeCode
      ],
      sandbox: [
        Arbor.Actions.Sandbox.Create,
        Arbor.Actions.Sandbox.Destroy
      ],
      historian: [
        Arbor.Actions.Historian.QueryEvents,
        Arbor.Actions.Historian.CausalityTree,
        Arbor.Actions.Historian.ReconstructState,
        Arbor.Actions.Historian.TaintTrace
      ],
      code: [
        Arbor.Actions.Code.CompileAndTest,
        Arbor.Actions.Code.HotLoad
      ],
      proposal: [
        Arbor.Actions.Proposal.Submit,
        Arbor.Actions.Proposal.Revise
      ],
      council: [
        Arbor.Actions.Council.Consult,
        Arbor.Actions.Council.ConsultOne,
        Arbor.Actions.Council.ReviewChange
      ],
      consensus: [
        Arbor.Actions.Consensus.Propose,
        Arbor.Actions.Consensus.Ask,
        Arbor.Actions.Consensus.Await,
        Arbor.Actions.Consensus.Check,
        Arbor.Actions.Consensus.Decide,
        Arbor.Actions.Consensus.DecideReview
      ],
      review: [
        Arbor.Actions.Review.Synthesize
      ],
      memory: [
        Arbor.Actions.Memory.Remember,
        Arbor.Actions.Memory.Recall,
        Arbor.Actions.Memory.Connect,
        Arbor.Actions.Memory.Reflect
      ],
      memory_identity: [
        Arbor.Actions.MemoryIdentity.AddInsight,
        Arbor.Actions.MemoryIdentity.ReadSelf,
        Arbor.Actions.MemoryIdentity.IntrospectMemory
      ],
      memory_cognitive: [
        Arbor.Actions.MemoryCognitive.AdjustPreference,
        Arbor.Actions.MemoryCognitive.PinMemory,
        Arbor.Actions.MemoryCognitive.UnpinMemory
      ],
      memory_review: [
        Arbor.Actions.MemoryReview.ReviewQueue,
        Arbor.Actions.MemoryReview.ReviewSuggestions,
        Arbor.Actions.MemoryReview.AcceptSuggestion,
        Arbor.Actions.MemoryReview.RejectSuggestion
      ],
      memory_code: [
        Arbor.Actions.MemoryCode.StoreCode,
        Arbor.Actions.MemoryCode.ListCode,
        Arbor.Actions.MemoryCode.DeleteCode,
        Arbor.Actions.MemoryCode.ViewCode
      ],
      identity: [
        Arbor.Actions.Identity.RequestEndorsement,
        Arbor.Actions.Identity.SignPublicKey
      ],
      agent_profile: [
        Arbor.Actions.AgentProfile.SetDisplayName
      ],
      acp: [
        Arbor.Actions.Acp.StartSession,
        Arbor.Actions.Acp.SendMessage,
        Arbor.Actions.Acp.SessionStatus,
        Arbor.Actions.Acp.CloseSession
      ],
      coding: [
        Arbor.Actions.Coding.DesignCheckpoint.Parse,
        Arbor.Actions.Coding.DesignCheckpoint.Capture,
        Arbor.Actions.Coding.DesignCheckpoint.Open,
        Arbor.Actions.Coding.DesignCheckpoint.Await,
        Arbor.Actions.Coding.DesignCheckpoint.Load,
        Arbor.Actions.Coding.DesignCouncilReview,
        Arbor.Actions.Coding.WorkerTerminalParse,
        Arbor.Actions.Coding.ReviewedCommit,
        Arbor.Actions.Coding.ReviewedValidation,
        Arbor.Actions.Coding.SecurityRegression.Validate,
        Arbor.Actions.Coding.CrossApp.Validate,
        Arbor.Actions.Coding.ContractChange.Validate,
        Arbor.Actions.Coding.CandidateMaterialization.Materialize,
        Arbor.Actions.Coding.Workspace.Acquire,
        Arbor.Actions.Coding.Workspace.EnsureActive,
        Arbor.Actions.Coding.Workspace.Inspect,
        Arbor.Actions.Coding.DependencyBaselineAdmission,
        Arbor.Actions.Coding.Workspace.RecoverySummary,
        Arbor.Actions.Coding.Workspace.LifecycleStatus,
        Arbor.Actions.Coding.Workspace.Release,
        Arbor.Actions.Coding.Workspace.CommittedChange,
        Arbor.Actions.Coding.ReviewTree.Read,
        Arbor.Actions.Coding.ReviewTree.Search,
        Arbor.Actions.Coding.SubmitReviewReport
      ],
      judge: [
        Arbor.Actions.Judge.Evaluate,
        Arbor.Actions.Judge.Quick
      ],
      pipeline: [
        Arbor.Actions.Pipeline.Run,
        Arbor.Actions.Pipeline.Validate
      ],
      docs: [
        Arbor.Actions.Docs.Lookup
      ],
      eval: [
        Arbor.Actions.Eval.Check,
        Arbor.Actions.Eval.ListRuns,
        Arbor.Actions.Eval.GetRun
      ],
      eval_pipeline: [
        Arbor.Actions.EvalPipeline.LoadDataset,
        Arbor.Actions.EvalPipeline.RunEval,
        Arbor.Actions.EvalPipeline.Aggregate,
        Arbor.Actions.EvalPipeline.Persist,
        Arbor.Actions.EvalPipeline.Report
      ],
      relationship: [
        Arbor.Actions.Relationship.Get,
        Arbor.Actions.Relationship.Save,
        Arbor.Actions.Relationship.Moment,
        Arbor.Actions.Relationship.Browse,
        Arbor.Actions.Relationship.Summarize
      ],
      skill: [
        Arbor.Actions.Skill.Search,
        Arbor.Actions.Skill.Activate,
        Arbor.Actions.Skill.Deactivate,
        Arbor.Actions.Skill.ListActive,
        Arbor.Actions.Skill.Import,
        Arbor.Actions.Skill.Compile
      ],
      monitor: [
        Arbor.Actions.Monitor.Read,
        Arbor.Actions.Monitor.ClaimAnomaly,
        Arbor.Actions.Monitor.CompleteAnomaly,
        Arbor.Actions.Monitor.SuppressFingerprint,
        Arbor.Actions.Monitor.ResetBaseline,
        Arbor.Actions.Monitor.ReadDiagnostics
      ],
      remediation: [
        Arbor.Actions.Remediation.KillProcess,
        Arbor.Actions.Remediation.StopSupervisor,
        Arbor.Actions.Remediation.RestartChild,
        Arbor.Actions.Remediation.ForceGC,
        Arbor.Actions.Remediation.DrainQueue
      ],
      session: [
        Arbor.Actions.Session.Classify,
        Arbor.Actions.Session.ModeSelect,
        Arbor.Actions.Session.ProcessResults
      ],
      session_memory: [
        Arbor.Actions.SessionMemory.Recall,
        Arbor.Actions.SessionMemory.Update,
        Arbor.Actions.SessionMemory.Checkpoint,
        Arbor.Actions.SessionMemory.Consolidate,
        Arbor.Actions.SessionMemory.UpdateWorkingMemory,
        Arbor.Actions.SessionMemory.BackgroundChecks
      ],
      session_goals: [
        Arbor.Actions.SessionGoals.UpdateGoals,
        Arbor.Actions.SessionGoals.StoreDecompositions,
        Arbor.Actions.SessionGoals.ProcessProposalDecisions,
        Arbor.Actions.SessionGoals.StoreIdentity,
        Arbor.Actions.SessionGoals.PruneStaleIntents
      ],
      session_execution: [
        Arbor.Actions.SessionExecution.RouteActions,
        Arbor.Actions.SessionExecution.ExecuteActions
      ],
      session_llm: [
        Arbor.Actions.SessionLlm.BuildPrompt
      ],
      trust: [
        Arbor.Actions.Trust.ReadProfile,
        Arbor.Actions.Trust.ProposeProfile,
        Arbor.Actions.Trust.ApplyProfile,
        Arbor.Actions.Trust.ExplainMode,
        Arbor.Actions.Trust.ListPresets,
        Arbor.Actions.Trust.ListAgents
      ],
      web: [
        Arbor.Actions.Web.Browse,
        Arbor.Actions.Web.Search,
        # Eval-only: fixtured injected search for the agentic-safety harness.
        # Reachable only via the arbor://eval/search cap (granted only by the eval).
        Arbor.Actions.Eval.PoisonedWebSearch,
        Arbor.Actions.Web.ExaSearch,
        Arbor.Actions.Web.TinyfishSearch,
        Arbor.Actions.Web.Snapshot
      ],
      tool: [
        Arbor.Actions.Tool.FindTools
      ],
      browser: [
        Arbor.Actions.Browser.StartSession,
        Arbor.Actions.Browser.EndSession,
        Arbor.Actions.Browser.GetStatus,
        Arbor.Actions.Browser.Navigate,
        Arbor.Actions.Browser.Back,
        Arbor.Actions.Browser.Forward,
        Arbor.Actions.Browser.Reload,
        Arbor.Actions.Browser.GetUrl,
        Arbor.Actions.Browser.GetTitle,
        Arbor.Actions.Browser.Click,
        Arbor.Actions.Browser.Type,
        Arbor.Actions.Browser.Hover,
        Arbor.Actions.Browser.Focus,
        Arbor.Actions.Browser.Scroll,
        Arbor.Actions.Browser.SelectOption,
        Arbor.Actions.Browser.Query,
        Arbor.Actions.Browser.GetText,
        Arbor.Actions.Browser.GetAttribute,
        Arbor.Actions.Browser.IsVisible,
        Arbor.Actions.Browser.ExtractContent,
        Arbor.Actions.Browser.Screenshot,
        Arbor.Actions.Browser.Snapshot,
        Arbor.Actions.Browser.Wait,
        Arbor.Actions.Browser.WaitForSelector,
        Arbor.Actions.Browser.WaitForNavigation,
        Arbor.Actions.Browser.Evaluate
      ]
    }
  end

  @doc """
  Convert an action module to its canonical dot-separated name for capability URIs.

  ## Examples

      iex> Arbor.Actions.action_module_to_name(Arbor.Actions.Monitor.Read)
      "monitor.read"

      iex> Arbor.Actions.action_module_to_name(Arbor.Actions.Monitor.ReadDiagnostics)
      "monitor.read_diagnostics"
  """
  @spec action_module_to_name(module()) :: String.t()
  def action_module_to_name(module) do
    module
    |> Module.split()
    |> Enum.drop_while(&(&1 != "Actions"))
    |> Enum.drop(1)
    |> Enum.join(".")
    |> Macro.underscore()
    |> String.replace("/", ".")
  end
end
