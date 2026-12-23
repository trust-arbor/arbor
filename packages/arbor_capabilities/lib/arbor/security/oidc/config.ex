defmodule Arbor.Security.OIDC.Config do
  @moduledoc """
  Configuration for OIDC authentication.

  Reads from `Application.get_env(:arbor_capabilities, :oidc, [])`.

  ## Configuration

      config :arbor_capabilities, :oidc,
        providers: [
          %{
            issuer: "https://accounts.google.com",
            client_id: "...",
            client_secret: "...",
            scopes: ["openid", "email", "profile"],
            allowed_subjects: ["provider-subject-id"],
            allowed_email_domains: ["example.com"],
            allow_http: false
          }
        ],
        device_flow: %{
          issuer: "https://accounts.google.com",
          client_id: "..."
        },
        token_cache_path: ".arbor/identity/oidc_tokens.enc"

  `allow_http` is required for `http://` issuers (local Zitadel). Configured
  entries may set it explicitly. When omitted, this module resolves it through
  `allow_http?/2` as the entry is read, keeping `runtime.exs` independent of
  application BEAMs while retaining one fail-closed policy authority.

  `allowed_subjects` and `allowed_email_domains` say who may log in. A person
  needs to be in one of them: by the `sub` claim, or by the domain of an e-mail
  address that the provider reports as verified. Browser and device-flow logins
  check this every time, so with neither set nobody gets in, and taking somebody
  off stops their next login. The terminal chat login registers nobody and goes
  by conversation ownership instead. `config :arbor_capabilities,
  oidc_registration_mode: :allow` turns the check off and admits everybody the
  provider knows.
  """

  # This isolated reader preserves its existing guarded Mix.env/0 fallback.
  # It owns no Core calls and cannot acquire a reverse dependency on Security.
  # Optional providers may be absent from a consumer's dependency closure.
  # This build-time declaration never changes the runtime provider selector.
  if Code.ensure_loaded?(Arbor.Capabilities.OIDC) do
    use Boundary,
      top_level?: true,
      deps: [Arbor.Capabilities.OIDC, Mix],
      exports: []
  else
    use Boundary,
      top_level?: true,
      deps: [Mix],
      exports: []
  end

  @app :arbor_capabilities

  @admission_keys [
    :allowed_subjects,
    :allowed_email_domains,
    "allowed_subjects",
    "allowed_email_domains"
  ]

  @doc """
  Trusted optional protocol provider, without consulting its availability.

  An absent selector uses the extracted provider. A present selector is
  authoritative, including `nil`, `false`, or an invalid value. Protocol
  invocation fails closed for those values; configured OIDC policy stays
  configured regardless of provider health.
  """
  @spec protocol_adapter() :: term()
  def protocol_adapter do
    case Application.fetch_env(@app, :oidc_adapter) do
      {:ok, adapter} -> adapter
      :error -> Arbor.Capabilities.OIDC
    end
  end

  @doc "Returns the full OIDC configuration map."
  @spec get() :: keyword()
  def get do
    @app
    |> Application.get_env(:oidc, [])
    |> materialize_allow_http()
  end

  @doc "Whether OIDC is configured with at least one provider or device flow."
  @spec enabled?() :: boolean()
  def enabled? do
    config = get()
    has_providers?(config) or has_device_flow?(config)
  end

  @doc "Returns the list of configured OIDC providers."
  @spec providers() :: [map()]
  def providers do
    get() |> Keyword.get(:providers, [])
  end

  @doc "Returns the device flow configuration, if any."
  @spec device_flow() :: map() | nil
  def device_flow do
    get() |> Keyword.get(:device_flow)
  end

  @doc """
  The part of a provider entry that belongs to the login protocol.

  Who may log in is for the registration policy alone. The protocol adapter
  refuses settings it does not know, and the provider need not learn who is on
  the list.
  """
  @spec protocol_settings(term()) :: term()
  def protocol_settings(entry) when is_map(entry) and not is_struct(entry),
    do: Map.drop(entry, @admission_keys)

  def protocol_settings(entry), do: entry

  @doc "Returns the path for encrypted token cache."
  @spec token_cache_path() :: String.t()
  def token_cache_path do
    default = Path.join([System.user_home!(), ".arbor", "identity", "oidc_tokens.enc"])
    get() |> Keyword.get(:token_cache_path, default)
  end

  @doc """
  Whether an issuer may use `http://`.

  `OIDC_ALLOW_HTTP` is an explicit operator override (`true`/`1`/`yes` or
  `false`/`0`/`no`; unknown values fail closed). When unset:

  * `:prod` stays closed
  * non-prod loopback HTTP issuers (`localhost`, `127.0.0.1`, `::1`) default
    open so the documented local Zitadel compose path works

  Options:

    * `:env` — override the `OIDC_ALLOW_HTTP` value (string or `nil`)
    * `:config_env` — `:dev | :test | :prod`. Defaults to `Mix.env/0` when Mix
      is loaded, otherwise `:prod` (fail closed).
  """
  @spec allow_http?(term(), keyword()) :: boolean()
  def allow_http?(issuer, opts \\ [])

  def allow_http?(issuer, opts) when is_list(opts) do
    case parse_allow_http_env(Keyword.get(opts, :env, System.get_env("OIDC_ALLOW_HTTP"))) do
      {:ok, value} ->
        value

      :unset ->
        default_allow_http?(issuer, Keyword.get(opts, :config_env, inferred_config_env()))
    end
  end

  defp inferred_config_env do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) do
      Mix.env()
    else
      :prod
    end
  end

  defp parse_allow_http_env(nil), do: :unset

  defp parse_allow_http_env(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> :unset
      flag when flag in ["true", "1", "yes"] -> {:ok, true}
      flag when flag in ["false", "0", "no"] -> {:ok, false}
      _unknown -> {:ok, false}
    end
  end

  defp parse_allow_http_env(_value), do: {:ok, false}

  defp default_allow_http?(_issuer, :prod), do: false
  defp default_allow_http?(issuer, _config_env), do: loopback_http_issuer?(issuer)

  defp loopback_http_issuer?(issuer) when is_binary(issuer) do
    case URI.new(issuer) do
      {:ok, %URI{scheme: "http", host: host}} when is_binary(host) ->
        String.downcase(host) in ["localhost", "127.0.0.1", "::1"]

      _ ->
        false
    end
  end

  defp loopback_http_issuer?(_issuer), do: false

  defp materialize_allow_http(config) when is_list(config) do
    config
    |> update_if_present(:providers, &materialize_providers/1)
    |> update_if_present(:device_flow, &materialize_entry/1)
  end

  defp materialize_allow_http(config), do: config

  defp update_if_present(config, key, update) do
    case Keyword.fetch(config, key) do
      {:ok, value} -> Keyword.put(config, key, update.(value))
      :error -> config
    end
  end

  defp materialize_providers(providers) when is_list(providers) do
    Enum.map(providers, &materialize_entry/1)
  end

  defp materialize_providers(providers), do: providers

  defp materialize_entry(entry) when is_map(entry) do
    if Map.has_key?(entry, :allow_http) or Map.has_key?(entry, "allow_http") do
      entry
    else
      issuer = Map.get(entry, :issuer) || Map.get(entry, "issuer")
      Map.put(entry, :allow_http, allow_http?(issuer))
    end
  end

  defp materialize_entry(entry), do: entry

  defp has_providers?(config) do
    case Keyword.get(config, :providers) do
      providers when is_list(providers) and providers != [] -> true
      _ -> false
    end
  end

  defp has_device_flow?(config) do
    case Keyword.get(config, :device_flow) do
      %{issuer: _, client_id: _} -> true
      _ -> false
    end
  end
end
