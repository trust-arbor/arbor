defmodule Arbor.LLM.Accounts do
  @moduledoc """
  Subscription OAuth account health, model catalogues and login flows.

  Health is local readiness data, not proof of account or operator identity.
  The catalogue operations return closed provider-reported evidence. Both accept
  only the existing subscription route names, with their existing case handling;
  bare provider aliases do not select subscription accounts.

  Login returns the existing redacted prompt types and accepts their opaque
  legacy handles at completion. Credentials, token stores and refresh ownership
  remain private. `external_auth_payload/1` is the sole access-token payload
  operation and admits only the exact atom `:xai_oauth`.
  """

  alias Arbor.LLM.OAuth
  alias Arbor.LLM.OAuth.Login
  alias Arbor.LLM.OAuth.Login.AuthorizationPrompt
  alias Arbor.LLM.OAuth.Login.DevicePrompt
  alias Arbor.LLM.OAuth.ModelCatalog

  @doc """
  Local subscription-OAuth readiness for one exact route ID (`openai_oauth` / `xai_oauth`).

  Performs no network request and no token refresh, and returns no credential, token, account id,
  or filesystem path material — only the closed `Arbor.Contracts.LLM.OAuthHealth` contract. Any
  other provider name, including `grok` and a bare `xai`, is rejected rather than inferred.
  """
  @spec health(atom() | String.t()) ::
          {:ok, Arbor.Contracts.LLM.OAuthHealth.t()} | {:error, term()}
  def health(provider), do: OAuth.health(provider)

  @doc """
  Return the bounded access-token-only payload consumed by Grok's external auth provider.

  Only the exact atom route `:xai_oauth` is accepted. The returned JSON contains exactly
  `access_token` and `expires_in`; credential ownership and refresh-token material never cross
  this facade.
  """
  @spec external_auth_payload(:xai_oauth) ::
          {:ok, String.t()}
          | {:error, :unsupported_oauth_external_auth_route | :oauth_external_auth_unavailable}
  def external_auth_payload(:xai_oauth),
    do: OAuth.external_auth_payload(:xai_oauth)

  def external_auth_payload(_provider),
    do: {:error, :unsupported_oauth_external_auth_route}

  @doc """
  Fetch provider-reported subscription model catalog for one exact OAuth route
  (`openai_oauth` / `xai_oauth`). Returns closed ProviderModelCatalog evidence.
  Rejects aliases/lookalikes and forbidden options before credential or network I/O.
  """
  @spec subscription_catalog(atom() | String.t(), keyword()) ::
          {:ok, Arbor.Contracts.LLM.ProviderModelCatalog.t()} | {:error, term()}
  def subscription_catalog(route, opts \\ [])

  def subscription_catalog(route, opts) when is_list(opts),
    do: ModelCatalog.fetch(route, opts)

  def subscription_catalog(_route, _opts), do: {:error, :keyword_options_required}

  @doc """
  Start provider-specific OpenAI OAuth login with closed options.

  The only accepted option is a keyword list with optional `:redirect_uri`
  selector (`:port_1455` default, `:port_1457` alternative). Unknown keys,
  duplicate keys, non-keyword/improper options, and invalid selectors are
  rejected before any PKCE/state generation, endpoint request, or credential
  side effects.
  """
  @spec start_openai_login(keyword()) ::
          {:ok, OAuth.Login.AuthorizationPrompt.t()} | {:error, term()}
  def start_openai_login(opts \\ []), do: Login.start_openai_login(opts)

  @doc """
  Complete provider-specific OpenAI OAuth login with the returned
  `AuthorizationPrompt` or a legacy `handle`, plus OAuth `code` and the state
  value from the callback URL.

  This consumes the correlation handle one-shot and returns `:ok` only.
  """
  @spec complete_openai_login(AuthorizationPrompt.t() | String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def complete_openai_login(%AuthorizationPrompt{handle: handle}, code, state),
    do: Login.complete_openai_login(handle, code, state)

  def complete_openai_login(handle, code, state),
    do: Login.complete_openai_login(handle, code, state)

  @doc """
  Start an automatic OpenAI OAuth login on a pinned localhost callback port.

  All resolved localhost listeners are bound before the authorization URL is
  returned. The returned prompt deliberately exposes only that URL; the
  one-shot correlation handle remains owned by the supervised callback flow.
  """
  @spec start_openai_loopback_login(keyword()) ::
          {:ok, OAuth.Login.LoopbackPrompt.t()} | {:error, term()}
  def start_openai_loopback_login(opts \\ []), do: Login.start_openai_loopback_login(opts)

  @doc """
  Block until one OpenAI loopback flow reaches its own terminal result.

  Accepts the `LoopbackPrompt` from `start_openai_loopback_login/1` or that
  prompt's opaque `flow` handle. `:timeout_ms` bounds the wait; the default
  matches the OpenAI handle TTL. Success returns that flow's
  `health/1` snapshot. Denial, callback failure, and timeout are this
  flow's outcomes — not inferred from an unrelated route becoming ready.
  """
  @spec await_openai_loopback_login(
          OAuth.Login.LoopbackPrompt.t()
          | OAuth.Login.LoopbackFlow.t(),
          keyword()
        ) :: {:ok, Arbor.Contracts.LLM.OAuthHealth.t()} | {:error, term()}
  def await_openai_loopback_login(prompt_or_flow, opts \\ []),
    do: Login.await_openai_loopback_login(prompt_or_flow, opts)

  @doc """
  Start provider-specific xAI OAuth device login.

  Returns a `DevicePrompt` containing user-facing device fields and an opaque
  one-shot handle. Pass the prompt to `complete_xai_device_login/1`; the handle
  does not appear in prompt inspection or public errors.
  """
  @spec start_xai_device_login() ::
          {:ok, OAuth.Login.DevicePrompt.t()} | {:error, term()}
  def start_xai_device_login, do: Login.start_xai_device_login()

  @doc """
  Complete provider-specific xAI OAuth device login from the returned
  `DevicePrompt` or a legacy one-shot handle.
  """
  @spec complete_xai_device_login(DevicePrompt.t() | String.t()) :: :ok | {:error, term()}
  def complete_xai_device_login(%DevicePrompt{handle: handle}),
    do: Login.complete_xai_device_login(handle)

  def complete_xai_device_login(handle), do: Login.complete_xai_device_login(handle)
end
