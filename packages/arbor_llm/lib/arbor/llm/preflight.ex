defmodule Arbor.LLM.Preflight do
  @moduledoc """
  Bounded live inventory and model-name classification for local LLM providers.

  LM Studio may serve another loaded model for an unknown configured id, while
  Ollama rejects an unknown name. Hosts can compare their configured ids with
  the live inventory through `Arbor.LLM.ProviderCatalog` without making an
  inference request. LM Studio lists a bare id for one loaded quant and
  suffixed ids when multiple quants are loaded.
  """

  alias Arbor.LLM.{Deadline, Endpoint, ExternalTerm, ProviderRegistry, ResponseBudget}

  @http_timeout 4_000
  @max_inventory_response_bytes 1_048_576
  @max_loaded_models 10_000
  @max_model_id_bytes 512

  @type status :: :ok | {:wrong_quant, String.t()} | :unverified_quant | :missing

  @doc """
  Classify a configured `model` against a provider's `loaded` ids. Provider-aware
  because the two locals name things differently.

  **Ollama** (`name:tag`, strict per-tag) — but a bare name resolves to the `:latest`
  tag, so `mxbai-embed-large` matches a loaded `mxbai-embed-large:latest`:

    * `:ok` — exact, or bare-name matches the loaded `name:latest`.
    * `:missing` — otherwise (Ollama 404s on an unknown name/tag at call time).

  **LM Studio** (`@quant` suffix; `/v1/models` adaptive to load state):

    * `:ok` — exact match; served as-is.
    * `{:wrong_quant, served}` — base loaded under a *different* quant; `served` is used.
    * `:unverified_quant` — base loaded but listed without a quant tag (one quant
      loaded → bare id); the one loaded quant is served, can't confirm it's the
      configured one.
    * `:missing` — base not loaded at all; LM Studio silently substitutes another model.
  """
  @spec classify(atom(), String.t(), [String.t()]) :: status()
  def classify(:ollama, model, loaded) do
    cond do
      model in loaded -> :ok
      not String.contains?(model, ":") and "#{model}:latest" in loaded -> :ok
      true -> :missing
    end
  end

  def classify(_lm_studio_or_other, model, loaded) do
    cond do
      model in loaded ->
        :ok

      true ->
        base = strip_quant(model)
        same_base = Enum.filter(loaded, &(strip_quant(&1) == base))

        cond do
          same_base == [] -> :missing
          base in same_base -> :unverified_quant
          true -> {:wrong_quant, hd(same_base)}
        end
    end
  end

  @doc "Strip an LM Studio `@quant` suffix (`gemma-4-e4b-it@q4_k_xl` -> `gemma-4-e4b-it`). No-op for Ollama `name:tag` ids."
  @spec strip_quant(String.t()) :: String.t()
  def strip_quant(model), do: model |> String.split("@", parts: 2) |> hd()

  @doc """
  Query a local provider's *loaded* models. Returns `{:ok, [id]}` or `{:error, reason}`.
  """
  @spec loaded_models(atom() | String.t(), String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def loaded_models(provider, base_url, opts \\ []) do
    with {:ok, provider} <- normalize_inventory_provider(provider),
         {:ok, opts, _timeout} <- Deadline.normalize_options(opts, @http_timeout),
         {:ok, receipt} <- Deadline.receipt(opts) do
      Deadline.run(
        fn ->
          with {:ok, url} <- Endpoint.model_inventory(provider, base_url),
               {:ok, body} <- get_inventory(url, receipt),
               {:ok, ids} <- extract_inventory_ids(provider, body) do
            {:ok, ids}
          end
        end,
        receipt,
        {:inventory_deadline_exceeded, receipt.timeout_ms}
      )
    end
  end

  defp normalize_inventory_provider(provider) when is_atom(provider),
    do: normalize_inventory_provider(Atom.to_string(provider))

  defp normalize_inventory_provider(provider) when is_binary(provider) do
    case ProviderRegistry.normalize(provider) do
      "lm_studio" -> {:ok, :lm_studio}
      "ollama" -> {:ok, :ollama}
      other -> {:error, {:unsupported_provider, ExternalTerm.sanitize(other)}}
    end
  end

  defp normalize_inventory_provider(other),
    do: {:error, {:unsupported_provider, ExternalTerm.sanitize(other)}}

  # ── helpers ──────────────────────────────────────────────────────────

  defp get_inventory(url, receipt) do
    request =
      Req.new(
        url: url,
        method: :get,
        receive_timeout: max(receipt.deadline_ms - System.monotonic_time(:millisecond), 1),
        retry: false
      )
      |> ResponseBudget.apply_req_receipt(@max_inventory_response_bytes)

    case Req.request(request) do
      {:ok,
       %Req.Response{
         private: %{arbor_response_overflow: @max_inventory_response_bytes}
       }} ->
        {:error, {:response_bytes_exceeded, @max_inventory_response_bytes}}

      {:ok, %Req.Response{private: %{arbor_response_error: reason}}} ->
        {:error, {:invalid_inventory_response, reason}}

      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    exception -> {:error, {:inventory_request_failed, exception.__struct__}}
  catch
    kind, _reason -> {:error, {:inventory_request_failed, kind}}
  end

  defp extract_inventory_ids(:lm_studio, %{"data" => entries}),
    do: collect_inventory_ids(entries, "id", [], 0)

  defp extract_inventory_ids(:ollama, %{"models" => entries}),
    do: collect_inventory_ids(entries, "name", [], 0)

  defp extract_inventory_ids(_provider, _body),
    do: {:error, :invalid_inventory_response}

  defp collect_inventory_ids([], _key, acc, _count), do: {:ok, Enum.reverse(acc)}

  defp collect_inventory_ids(_entries, _key, _acc, count)
       when count >= @max_loaded_models,
       do: {:error, {:loaded_model_count_exceeded, @max_loaded_models}}

  defp collect_inventory_ids([entry | rest], key, acc, count) when is_map(entry) do
    case Map.get(entry, key) do
      id
      when is_binary(id) and byte_size(id) > 0 and byte_size(id) <= @max_model_id_bytes ->
        if String.valid?(id),
          do: collect_inventory_ids(rest, key, [id | acc], count + 1),
          else: {:error, :invalid_loaded_model_id}

      _invalid ->
        {:error, :invalid_loaded_model_id}
    end
  end

  defp collect_inventory_ids(_improper_or_invalid, _key, _acc, _count),
    do: {:error, :invalid_inventory_response}
end
