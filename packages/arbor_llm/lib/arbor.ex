defmodule Arbor do
  @moduledoc false

  # Boundary classifies only the modules compiled by this OTP application.
  # This common namespace groups the preserved historical helper names with LLM;
  # it defines no facade or ownership over modules from other applications.
  use Boundary,
    top_level?: true,
    type: :strict,
    deps: [
      Arbor.Common.OAuth,
      Arbor.Common.PromptSanitizer,
      Arbor.Common.SensitiveData,
      Arbor.Common.SensitivityClassifier,
      Arbor.Contracts,
      Arbor.Eval.Subject,
      Arbor.Identifiers,
      Finch,
      Jason,
      LLMDB,
      Logger,
      Mint.TransportError,
      Plug,
      Plug.Cowboy,
      Req,
      ReqLLM,
      TypedStruct
    ],
    exports: [
      {LLM, []},
      {LLM.Payloads, []},
      {LLM.ProviderCatalog, []},
      {LLM.ProviderRoutes, []},
      {LLM.Accounts, []},
      {LLM.Eval, []},
      {LLM.OAuth.Login.AuthorizationPrompt, []},
      {LLM.OAuth.Login.LoopbackPrompt, []},
      {LLM.OAuth.Login.DevicePrompt, []},
      {LLM.DirectCompletion, []},
      {LLM.OpenCodeZen.Admission, []},
      {LLM.OpenCodeZen.Catalog, []},
      {LLM.OpenCodeZen.DisclosurePrompt, []},
      {LLM.OpenCodeZen.ProbeAuthorization, []},
      {LLM.Request, []},
      {LLM.Response, []},
      {LLM.Fallback, []},
      {LLM.Dispatcher, []},
      {LLM.ToolLoop, []},
      {LLM.Message, []},
      {LLM.ContentPart, []},
      {LLM.RequestTimeoutError, []},
      {LLM.Eval.Subject, []},
      {Contracts, []},
      AI.LLMError,
      Orchestrator.ToolHooks
    ]
end
