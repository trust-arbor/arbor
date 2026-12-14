defmodule Arbor.Orchestrator.LLMPreflight do
  @moduledoc """
  Warn-only check of the local LLM models selected by Arbor's preprocessor.

  The host owns the stage list, configuration provider, default local URLs,
  per-run inventory cache, and startup logging. The LLM package supplies the
  bounded live inventory query and provider-aware model classification.
  """

  require Logger

  alias Arbor.LLM.ProviderCatalog

  @type status :: :ok | {:wrong_quant, String.t()} | :unverified_quant | :missing | :unreachable
  @type entry :: %{
          stage: atom(),
          kind: :chat | :embed,
          provider: atom(),
          model: String.t(),
          base_url: String.t()
        }
  @type result :: %{entry: entry(), status: status()}

  @doc """
  Run the preflight check against the live providers and log the outcome.

  Warn-only: logs a warning for `:missing`/`:unreachable`, info for soft mismatches,
  and a single debug line when everything checks out. Never raises.
  """
  @spec check_and_log() :: :ok
  def check_and_log do
    results = check()
    log_results(results)
    :ok
  rescue
    e ->
      Logger.warning(
        "[Preflight] model check failed (non-fatal): " <>
          Arbor.LLM.external_exception_message(e)
      )

      :ok
  catch
    _kind, _reason -> :ok
  end

  @doc """
  Check all configured model ids against their providers' loaded models.

  `fetch_fn` resolves `(provider, base_url) -> {:ok, [loaded_id]} | {:error, reason}`;
  defaults to a live HTTP query and is injectable for tests.
  """
  @spec check((atom(), String.t() -> {:ok, [String.t()]} | {:error, term()})) :: [result()]
  def check(fetch_fn \\ &ProviderCatalog.loaded_models/2) do
    {results, _cache} =
      Enum.map_reduce(configured_models(), %{}, fn entry, cache ->
        key = {entry.provider, entry.base_url}

        {loaded, cache} =
          case Map.fetch(cache, key) do
            {:ok, cached} ->
              {cached, cache}

            :error ->
              fetched = fetch_fn.(entry.provider, entry.base_url)
              {fetched, Map.put(cache, key, fetched)}
          end

        status =
          case loaded do
            {:ok, ids} -> ProviderCatalog.classify(entry.provider, entry.model, ids)
            {:error, _} -> :unreachable
          end

        {%{entry: entry, status: status}, cache}
      end)

    results
  end

  @doc """
  Collect every model id the orchestrator is configured to call on a *local* provider
  (`:lm_studio` / `:ollama`). Cloud providers have no "loaded model" concept and error
  cleanly on unknown ids, so they're out of scope for this check.

  Pulls from the preprocessor config (every stage, enabled or not — a disabled stage
  is still a configured id that would be used once enabled), including the retrieval
  embedding model.
  """
  @spec configured_models() :: [entry()]
  def configured_models do
    provider = Application.get_env(:arbor_llm, :preprocessor_provider)
    cfg = if is_nil(provider), do: [], else: apply(provider, :preprocessor, [])

    stage_entries =
      for stage <- [:needs_tools, :complexity, :intent, :decompose, :retrieval],
          opts = cfg[stage],
          is_list(opts),
          model = opts[:model],
          is_binary(model),
          local_provider?(opts[:provider]) do
        %{
          stage: stage,
          kind: :chat,
          provider: opts[:provider],
          model: model,
          base_url: base_url_for(opts)
        }
      end

    embed_entries =
      case cfg[:retrieval] do
        opts when is_list(opts) ->
          embed = opts[:embed_model]

          if is_binary(embed) and local_provider?(opts[:provider]) do
            [
              %{
                stage: :retrieval,
                kind: :embed,
                provider: opts[:provider],
                model: embed,
                base_url: base_url_for(opts)
              }
            ]
          else
            []
          end

        _ ->
          []
      end

    Enum.uniq(stage_entries ++ embed_entries)
  end

  defp local_provider?(p), do: p in [:lm_studio, :ollama]

  defp base_url_for(opts) do
    case opts[:base_url] do
      url when is_binary(url) -> url
      _ -> default_base_url(opts[:provider])
    end
  end

  defp default_base_url(:lm_studio), do: "http://localhost:1234/v1"

  # Ollama's loaded-model probe hits the native /api/tags endpoint (see
  # loaded_models/2), so this default must be the BARE base URL (no /v1).
  # Honour ARBOR_OLLAMA_BASE_URL so CI / homelab deployments point the
  # preflight check at the same Ollama the call path uses.
  defp default_base_url(:ollama) do
    (System.get_env("ARBOR_OLLAMA_BASE_URL") || "http://localhost:11434")
    |> String.replace_suffix("/v1", "")
  end

  defp default_base_url(_), do: ""

  defp log_results(results) do
    Enum.each(results, fn %{entry: e, status: status} ->
      tag = "#{e.stage}/#{e.kind} #{e.provider} #{e.model}"

      case status do
        :ok ->
          :ok

        :missing ->
          Logger.warning(
            "[Preflight] #{tag}: NOT LOADED on #{e.base_url}. " <>
              if(e.provider == :lm_studio,
                do: "LM Studio will SILENTLY serve a different model.",
                else: "Provider will 404 at call time."
              )
          )

        {:wrong_quant, served} ->
          Logger.info(
            "[Preflight] #{tag}: configured quant not loaded; provider will serve '#{served}' instead."
          )

        :unverified_quant ->
          Logger.info(
            "[Preflight] #{tag}: base model loaded but listed without a quant tag; " <>
              "the one loaded quant will be served (can't confirm it matches the configured quant)."
          )

        :unreachable ->
          Logger.warning(
            "[Preflight] #{tag}: could not reach #{e.base_url} to verify the model is loaded."
          )
      end
    end)

    ok_count = Enum.count(results, &(&1.status == :ok))

    Logger.debug(
      "[Preflight] #{ok_count}/#{length(results)} configured local models verified loaded"
    )
  end
end
