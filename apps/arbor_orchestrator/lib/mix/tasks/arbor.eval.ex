defmodule Mix.Tasks.Arbor.Eval do
  @shortdoc "Run LLM evaluation jobs and persist results"
  @moduledoc """
  Run evaluation jobs against LLM models across multiple domains,
  persisting results to Postgres for historical comparison.

  ## Run an eval

      mix arbor.eval --domain coding --model "kimi-k2.5:cloud" --provider ollama
      mix arbor.eval --domain heartbeat --model "gpt-oss-120b:free" --provider ollama
      mix arbor.eval --domain chat --model "claude-sonnet-4-5-20250929" --provider anthropic

  ## Multi-run for statistical analysis

      mix arbor.eval --domain coding --model "kimi-k2.5:cloud" --provider ollama --runs 10
      mix arbor.eval --domain heartbeat --model "gpt-oss-120b:free" --provider ollama --runs 5

  ## Multi-model eval

      mix arbor.eval --domain coding --models "kimi-k2.5:cloud,glm-5:cloud" --provider ollama

  ## List past runs

      mix arbor.eval --list
      mix arbor.eval --list --domain coding
      mix arbor.eval --list --domain coding --model "kimi-k2.5:cloud"

  ## Compare runs

      mix arbor.eval --compare <run_id_a> <run_id_b>

  ## Aggregate statistics across runs

      mix arbor.eval --stats --domain coding --model "kimi-k2.5:cloud"

  ## Options

    - `--domain` — eval domain: coding, heartbeat, chat, dot_compilation
    - `--model` — model identifier
    - `--models` — comma-separated model identifiers (multi-model mode)
    - `--provider` — provider name (ollama, lm_studio, anthropic, openai, etc.)
    - `--dataset` — override default dataset for domain
    - `--runs` — number of times to repeat the full eval (default: 1)
    - `--list` — list past runs
    - `--compare` — compare two runs (pass two run IDs as positional args)
    - `--stats` — show aggregate statistics across runs for a model+domain
    - `--limit` — limit number of samples
    - `--stream` — use streaming mode for TTFT measurement
    - `--timeout` — per-request timeout in ms (default: 60000)
    - `--save-outputs` — save raw model outputs to `.arbor/evals/dot_outputs/<model>/<sample>.dot`
    - `--base-url` — override the OpenAI-compatible base URL for the provider.
      Useful for pointing at a remote llama-server or non-default LM Studio port.
      Supports `lm_studio` and `ollama` providers. Examples:
      - `--base-url http://10.42.42.98:8080/v1 --provider lm_studio`  (P40 llama-server)
      - `--base-url http://localhost:1234/v1 --provider lm_studio`   (local LM Studio, default)
    - `--set key=value` — store metadata (repeatable). Examples:
      - `--set quantization=Q4_K_M --set params=4B --set context_length=8192`
      - `--set gpu=RTX4090 --set vram_used=6.2GB`
      - JSON values auto-parsed: `--set temperature=0.7` stores as number
  """

  use Mix.Task

  alias Arbor.LLM.Eval, as: LLMEval
  alias Arbor.Orchestrator.Eval
  alias Arbor.Orchestrator.Eval.Subjects

  @domain_datasets %{
    "coding" => "apps/arbor_orchestrator/priv/eval_datasets/elixir_coding.jsonl",
    "arbor_coding" => "apps/arbor_orchestrator/priv/eval_datasets/arbor_coding.jsonl",
    "heartbeat" => "apps/arbor_orchestrator/priv/eval_datasets/heartbeat_json.jsonl",
    "chat" => "apps/arbor_orchestrator/priv/eval_datasets/chat_quality.jsonl",
    "dot_compilation" => "apps/arbor_orchestrator/priv/eval_datasets/dot_compilation.jsonl",
    "preprocessor_tool_retrieval" =>
      "apps/arbor_orchestrator/priv/eval_datasets/preprocessor_tool_retrieval/corpus.jsonl",
    "preprocessor_tool_retrieval_llm" =>
      "apps/arbor_orchestrator/priv/eval_datasets/preprocessor_tool_retrieval/corpus.jsonl",
    "preprocessor_tool_retrieval_hybrid" =>
      "apps/arbor_orchestrator/priv/eval_datasets/preprocessor_tool_retrieval/corpus.jsonl"
  }

  @domain_graders %{
    "coding" => ["compile_check", "functional_test"],
    "arbor_coding" => ["compile_check", "functional_test"],
    "heartbeat" => ["json_valid"],
    "chat" => ["contains"],
    "dot_compilation" => ["dot_diff"],
    "preprocessor_tool_retrieval" => ["precision_at_1", "precision_at_5", "recall_at_5"],
    "preprocessor_tool_retrieval_llm" => ["precision_at_1", "precision_at_5", "recall_at_5"],
    "preprocessor_tool_retrieval_hybrid" => ["precision_at_1", "precision_at_5", "recall_at_5"]
  }

  @domain_subjects %{
    "preprocessor_tool_retrieval" => Arbor.Orchestrator.Eval.Subjects.EmbeddingRetrieval,
    "preprocessor_tool_retrieval_llm" => Arbor.Orchestrator.Eval.Subjects.LLMRouter,
    "preprocessor_tool_retrieval_hybrid" => Arbor.Orchestrator.Eval.Subjects.HybridRetrieval
  }

  @impl true
  def run(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [
          domain: :string,
          model: :string,
          models: :string,
          provider: :string,
          dataset: :string,
          runs: :integer,
          list: :boolean,
          compare: :boolean,
          stats: :boolean,
          limit: :integer,
          stream: :boolean,
          timeout: :integer,
          save_outputs: :boolean,
          set: :keep,
          base_url: :string
        ]
      )

    ensure_started()

    cond do
      Keyword.get(opts, :list, false) ->
        list_runs(opts)

      Keyword.get(opts, :compare, false) ->
        compare_runs(positional, opts)

      Keyword.get(opts, :stats, false) ->
        show_stats(opts)

      true ->
        run_eval(opts)
    end
  end

  # --- Run eval ---

  defp run_eval(opts) do
    domain = Keyword.get(opts, :domain, "coding")
    provider = Keyword.get(opts, :provider, "ollama")
    timeout = Keyword.get(opts, :timeout, 60_000)
    use_stream = Keyword.get(opts, :stream, false)
    limit = Keyword.get(opts, :limit)
    num_runs = Keyword.get(opts, :runs, 1)
    save_outputs = Keyword.get(opts, :save_outputs, false)
    base_url = Keyword.get(opts, :base_url)

    # If --base-url is set for an OpenAI-compatible provider, override the
    # adapter's Application config at runtime. Saved and restored so the
    # override only affects this eval run. Supports lm_studio, ollama, and
    # any other adapter that reads a `:base_url` from Application config.
    original_config =
      if base_url do
        key =
          case provider do
            "lm_studio" -> :lm_studio
            "ollama" -> :ollama
            _ -> nil
          end

        if key do
          orig = Application.get_env(:arbor_orchestrator, key, [])
          Application.put_env(:arbor_orchestrator, key, Keyword.put(orig, :base_url, base_url))
          Mix.shell().info("Base URL override: #{base_url} (provider: #{provider})")
          {key, orig}
        else
          Mix.shell().info(
            "Warning: --base-url set but provider '#{provider}' doesn't support runtime override"
          )

          nil
        end
      end

    preflight_provider!(provider, force_refresh: base_url != nil)

    models =
      case Keyword.get(opts, :models) do
        nil ->
          case Keyword.get(opts, :model) do
            nil ->
              Mix.shell().error("Error: --model or --models required")
              System.halt(1)

            model ->
              [model]
          end

        models_str ->
          String.split(models_str, ",", trim: true) |> Enum.map(&String.trim/1)
      end

    dataset = Keyword.get(opts, :dataset, Map.get(@domain_datasets, domain))

    unless dataset do
      Mix.shell().error("Error: no default dataset for domain '#{domain}'. Use --dataset.")
      System.halt(1)
    end

    graders = Map.get(@domain_graders, domain, ["contains"])

    # Parse --set key=value pairs into metadata map
    metadata = parse_set_flags(opts)

    Mix.shell().info("\nArbor Eval — #{domain}")
    Mix.shell().info("Models: #{Enum.join(models, ", ")}")
    Mix.shell().info("Provider: #{provider}")
    Mix.shell().info("Dataset: #{dataset}")
    Mix.shell().info("Graders: #{Enum.join(graders, ", ")}")

    if map_size(metadata) > 0 do
      Mix.shell().info("Metadata: #{inspect(metadata)}")
    end

    if num_runs > 1 do
      Mix.shell().info("Runs: #{num_runs}")
    end

    Mix.shell().info(String.duplicate("─", 50))

    alias Arbor.Orchestrator.Eval
    alias Arbor.Persistence

    {:ok, samples} = Eval.load_dataset(dataset, if(limit, do: [limit: limit], else: []))
    Mix.shell().info("Loaded #{length(samples)} samples\n")

    for model <- models do
      all_run_metrics =
        for run_num <- 1..num_runs do
          if num_runs > 1 do
            Mix.shell().info("=== #{model} (run #{run_num}/#{num_runs}) ===")
          else
            Mix.shell().info("=== #{model} ===")
          end

          subject_opts = [
            provider: provider,
            model: model,
            domain: domain,
            timeout: timeout,
            stream: use_stream,
            domain_system_prompt: domain_system_prompt(domain)
          ]

          run_id = Persistence.generate_eval_run_id(model, domain)
          start_time = System.monotonic_time(:millisecond)

          # Create run record (status: running)
          config = %{timeout: timeout, stream: use_stream}

          config =
            if num_runs > 1 do
              Map.merge(config, %{run_number: run_num, total_runs: num_runs})
            else
              config
            end

          Persistence.create_eval_run(%{
            id: run_id,
            domain: domain,
            model: model,
            provider: provider,
            dataset: dataset,
            graders: graders,
            status: "running",
            config: config,
            metadata: metadata
          })

          results = run_samples(samples, graders, subject_opts)

          duration_ms = System.monotonic_time(:millisecond) - start_time

          case infrastructure_failure(results) do
            nil ->
              metrics = compute_metrics(results, graders)

              # Complete run
              Persistence.complete_eval_run(run_id, metrics, length(results), duration_ms)

              # Persist individual results
              persist_results(run_id, model, results)

              # Also save to JSON file store for backwards compat
              save_to_runstore(run_id, model, provider, dataset, graders, metrics, results)

              # Save raw outputs to files for LLM-as-judge evaluation
              if save_outputs do
                save_model_outputs(model, domain, results)
              end

              pass_count = Enum.count(results, & &1.passed)
              n = length(results)

              Mix.shell().info(
                "  TOTALS: pass=#{pass_count}/#{n} (#{Float.round(pass_count / max(n, 1) * 100, 1)}%)"
              )

              Mix.shell().info("  Saved as #{run_id}\n")

              metrics

            failure ->
              case Persistence.fail_eval_run(run_id, failure) do
                :ok ->
                  :ok

                {:ok, _run} ->
                  :ok

                {:error, reason} ->
                  Mix.raise(
                    "Eval run #{run_id} hit provider infrastructure failure and could not " <>
                      "be terminalized: #{Arbor.LLM.inspect_external_reason(reason)}"
                  )
              end

              persist_results(run_id, model, results)

              Mix.raise(
                "Eval run #{run_id} failed due to provider infrastructure: #{failure}. " <>
                  "No model-quality metrics were published."
              )
          end
        end

      # Print cross-run statistics if multiple runs
      if num_runs > 1 do
        print_cross_run_stats(model, all_run_metrics)
      end
    end

    # Restore Application config if we overrode it for --base-url
    if original_config do
      {key, orig} = original_config
      Application.put_env(:arbor_orchestrator, key, orig)
    end

    Mix.shell().info("Done!")
  end

  defp compute_metrics(results, _graders) do
    compile_scores = extract_scores(results, "compile_check")
    func_scores = extract_scores(results, "functional_test")
    pass_count = Enum.count(results, & &1.passed)
    n = length(results)

    metrics = %{
      "accuracy" => if(n > 0, do: pass_count / n, else: 0),
      "full_pass_rate" => if(n > 0, do: pass_count / n, else: 0),
      "sample_count" => n
    }

    metrics =
      if compile_scores != [] do
        Map.put(
          metrics,
          "compile_accuracy",
          Enum.count(compile_scores, &(&1 == 1.0)) / n
        )
      else
        metrics
      end

    metrics =
      if func_scores != [] do
        Map.put(
          metrics,
          "functional_mean",
          Float.round(Enum.sum(func_scores) / n, 3)
        )
      else
        metrics
      end

    # Add timing metrics
    durations = Enum.map(results, & &1.duration_ms) |> Enum.filter(&(&1 > 0))

    timing =
      if durations != [] do
        sorted = Enum.sort(durations)
        avg = Float.round(Enum.sum(sorted) / length(sorted), 1)
        %{"avg_duration_ms" => avg}
      else
        %{}
      end

    Map.merge(metrics, timing)
  end

  defp persist_results(run_id, model, results) do
    alias Arbor.Persistence

    Enum.each(results, fn result ->
      Persistence.save_eval_result(%{
        id: Persistence.generate_eval_run_id(model, "result"),
        run_id: run_id,
        sample_id: result.id,
        input: encode_field(result.input),
        expected: encode_field(result.expected),
        actual: result.actual,
        passed: result.passed,
        scores: result.scores_map,
        duration_ms: result.duration_ms,
        ttft_ms: result.ttft_ms,
        tokens_generated: result.tokens_generated,
        metadata: infrastructure_metadata(result.infrastructure_error)
      })
    end)
  end

  defp infrastructure_metadata(nil), do: %{}

  defp infrastructure_metadata(failure),
    do: %{"infrastructure_error" => failure}

  @doc false
  def infrastructure_failure(results) when is_list(results) do
    Enum.find_value(results, fn
      %{infrastructure_error: failure} when is_binary(failure) and failure != "" -> failure
      _result -> nil
    end)
  end

  def infrastructure_failure(_results), do: "invalid eval result collection"

  defp save_model_outputs(model, domain, results) do
    slug = model |> String.replace(~r/[:\/.]+/, "-")
    date = Date.utc_today() |> Date.to_iso8601()
    base_dir = Path.join([".arbor", "evals", "#{domain}_outputs", "#{slug}_#{date}"])
    File.mkdir_p!(base_dir)

    saved =
      Enum.count(results, fn result ->
        if result.actual != "" do
          ext = if domain == "dot_compilation", do: ".dot", else: ".txt"
          path = Path.join(base_dir, "#{result.id}#{ext}")
          File.write!(path, result.actual)
          true
        else
          false
        end
      end)

    # Also save a summary with scores
    summary_path = Path.join(base_dir, "_summary.json")

    summary =
      Enum.map(results, fn r ->
        %{
          id: r.id,
          passed: r.passed,
          scores: r.scores_map,
          duration_ms: r.duration_ms,
          output_length: String.length(r.actual)
        }
      end)

    File.write!(summary_path, Jason.encode!(%{model: model, results: summary}, pretty: true))
    Mix.shell().info("  Saved #{saved} outputs to #{base_dir}/")
  end

  defp save_to_runstore(run_id, model, provider, dataset, graders, metrics, results) do
    alias Arbor.Persistence

    run_data = %{
      model: model,
      provider: provider,
      dataset: dataset,
      graders: graders,
      metrics: metrics,
      sample_count: length(results),
      results: Enum.map(results, &ensure_map/1)
    }

    slug = model |> String.replace(~r/[:\/.]+/, "-")
    date = Date.utc_today() |> Date.to_iso8601()
    Persistence.save_eval_run_file("#{slug}-#{date}-#{run_id_suffix(run_id)}", run_data)
  end

  defp run_id_suffix(run_id) do
    run_id |> String.split("-") |> List.last()
  end

  defp print_cross_run_stats(model, all_metrics) do
    Mix.shell().info("╔══════════════════════════════════════════════════")
    Mix.shell().info("║ Cross-run statistics: #{model} (#{length(all_metrics)} runs)")
    Mix.shell().info("╠══════════════════════════════════════════════════")

    # Collect all numeric metric keys
    all_keys =
      all_metrics
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.filter(fn key ->
        Enum.all?(all_metrics, fn m -> is_number(Map.get(m, key)) end)
      end)
      |> Enum.sort()

    for key <- all_keys do
      values = Enum.map(all_metrics, &Map.get(&1, key))
      n = length(values)
      mean = Enum.sum(values) / n
      sorted = Enum.sort(values)
      min_val = List.first(sorted)
      max_val = List.last(sorted)

      stddev =
        if n > 1 do
          variance = Enum.sum(Enum.map(values, fn v -> (v - mean) * (v - mean) end)) / (n - 1)
          :math.sqrt(variance)
        else
          0.0
        end

      ci_95 =
        if n > 1 do
          # t-value approximation for 95% CI
          t = if n <= 30, do: 2.0, else: 1.96
          t * stddev / :math.sqrt(n)
        else
          0.0
        end

      Mix.shell().info(
        "║ #{String.pad_trailing(key, 22)} mean=#{fmt(mean)}  stddev=#{fmt(stddev)}  " <>
          "ci95=±#{fmt(ci_95)}  range=[#{fmt(min_val)}, #{fmt(max_val)}]"
      )
    end

    Mix.shell().info("╚══════════════════════════════════════════════════\n")
  end

  defp fmt(val) when is_float(val), do: Float.round(val, 3) |> to_string()
  defp fmt(val) when is_integer(val), do: to_string(val)
  defp fmt(val), do: inspect(val)

  defp run_samples(samples, grader_names, subject_opts) do
    domain = Keyword.get(subject_opts, :domain)
    subject = Map.get(@domain_subjects, domain, Subjects.LLM)
    graders = Enum.map(grader_names, &Eval.grader/1) |> Enum.reject(&is_nil/1)
    domain_system = Keyword.get(subject_opts, :domain_system_prompt)

    Enum.map(samples, fn sample ->
      id = sample["id"]
      Mix.shell().info("  #{id}... ")

      input = sample["input"]
      expected = sample["expected"]

      # Inject domain-level system prompt if sample doesn't have one
      input = maybe_inject_system_prompt(input, domain_system)

      {actual, timing} =
        try do
          case subject.run(input, subject_opts) do
            {:ok, %{text: text} = result} ->
              {text,
               %{
                 duration_ms: result[:duration_ms] || 0,
                 ttft_ms: result[:ttft_ms],
                 tokens_generated: result[:tokens_generated]
               }}

            {:error, reason} ->
              failure = Arbor.LLM.inspect_external_reason(reason)
              Mix.shell().info("    INFRASTRUCTURE ERROR: #{failure}")

              {"",
               %{
                 duration_ms: 0,
                 ttft_ms: nil,
                 tokens_generated: nil,
                 infrastructure_error: failure
               }}
          end
        rescue
          e ->
            failure = Arbor.LLM.inspect_external_reason({:subject_exception, e})
            Mix.shell().info("    INFRASTRUCTURE CRASH: #{failure}")

            {"",
             %{
               duration_ms: 0,
               ttft_ms: nil,
               tokens_generated: nil,
               infrastructure_error: failure
             }}
        end

      # Pass sample input to graders (for intent conformance judging)
      grader_opts = Keyword.put(subject_opts, :sample_input, input)

      scores =
        Enum.map(graders, fn grader_mod ->
          try do
            grader_mod.grade(actual, expected, grader_opts)
          rescue
            e -> %{score: 0.0, passed: false, detail: "crash: #{Exception.message(e)}"}
          end
        end)

      passed = Enum.all?(scores, & &1.passed)

      scores_map =
        Enum.zip(grader_names, scores)
        |> Map.new(fn {name, score} -> {name, ensure_map(score)} end)

      score_strs =
        Enum.map(Enum.zip(grader_names, scores), fn {name, s} ->
          "#{name}=#{Float.round(s.score, 2)}"
        end)

      duration_str = if timing.duration_ms > 0, do: " (#{timing.duration_ms}ms)", else: ""

      if actual == "" do
        Mix.shell().info("    EMPTY RESPONSE #{duration_str}")
      else
        Mix.shell().info("    #{Enum.join(score_strs, ", ")}#{duration_str}")
      end

      # Show detail for failed samples to help diagnose issues
      if not passed do
        print_failure_details(scores, actual)
      end

      %{
        id: id,
        input: input,
        expected: expected,
        actual: actual,
        passed: passed,
        scores: scores,
        scores_map: scores_map,
        duration_ms: timing.duration_ms,
        ttft_ms: timing.ttft_ms,
        tokens_generated: timing.tokens_generated,
        infrastructure_error: timing[:infrastructure_error]
      }
    end)
  end

  defp domain_system_prompt("dot_compilation") do
    prompt_mod = Arbor.Actions.Skill.CompilationPrompt

    if Code.ensure_loaded?(prompt_mod) do
      apply(prompt_mod, :system_prompt, [])
    else
      nil
    end
  end

  defp domain_system_prompt(_), do: nil

  defp print_failure_details(scores, actual) do
    Enum.each(scores, fn s ->
      detail = Map.get(s, :detail, "")

      if detail != "" and not s.passed do
        Mix.shell().info("    detail: #{String.slice(to_string(detail), 0, 200)}")
      end
    end)

    first_line = actual |> String.trim() |> String.split("\n") |> List.first("")

    Mix.shell().info(
      "    output[#{String.length(actual)} chars]: #{String.slice(first_line, 0, 120)}"
    )
  end

  defp maybe_inject_system_prompt(input, nil), do: input

  defp maybe_inject_system_prompt(%{"system" => _} = input, _system), do: input

  defp maybe_inject_system_prompt(%{} = input, system) when is_binary(system) do
    Map.put(input, "system", system)
  end

  defp maybe_inject_system_prompt(input, _system), do: input

  # --- List runs ---

  defp list_runs(opts) do
    alias Arbor.Persistence

    filters =
      []
      |> maybe_filter(:domain, Keyword.get(opts, :domain))
      |> maybe_filter(:model, Keyword.get(opts, :model))
      |> maybe_filter(:provider, Keyword.get(opts, :provider))

    case Persistence.list_eval_runs(filters, []) do
      {:ok, runs} when is_list(runs) ->
        if runs == [] do
          Mix.shell().info("No eval runs found.")
        else
          Mix.shell().info("\nEval Runs (#{length(runs)} total)")
          Mix.shell().info(String.duplicate("─", 80))

          Enum.each(runs, fn run ->
            id = run_field(run, :id)
            domain = run_field(run, :domain)
            model = run_field(run, :model)
            provider = run_field(run, :provider)
            status = run_field(run, :status)
            metrics = run_field(run, :metrics) || %{}
            accuracy = metrics["accuracy"] || metrics["full_pass_rate"] || 0

            Mix.shell().info(
              "  #{id}  #{domain}  #{model}@#{provider}  #{status}  acc=#{Float.round(accuracy * 1.0, 2)}"
            )
          end)
        end

      other ->
        Mix.shell().error("Error listing runs: #{inspect(other)}")
    end
  end

  # --- Compare runs ---

  defp compare_runs([id_a, id_b], _opts) do
    alias Arbor.Persistence

    with {:ok, run_a} <- Persistence.get_eval_run(id_a, []),
         {:ok, run_b} <- Persistence.get_eval_run(id_b, []) do
      Mix.shell().info("\nComparing eval runs:")
      Mix.shell().info("  A: #{id_a}")
      Mix.shell().info("  B: #{id_b}")
      Mix.shell().info(String.duplicate("─", 50))

      metrics_a = run_field(run_a, :metrics) || %{}
      metrics_b = run_field(run_b, :metrics) || %{}

      all_keys = MapSet.union(MapSet.new(Map.keys(metrics_a)), MapSet.new(Map.keys(metrics_b)))

      Enum.each(Enum.sort(all_keys), fn key ->
        val_a = metrics_a[key]
        val_b = metrics_b[key]

        diff =
          if is_number(val_a) and is_number(val_b) do
            d = val_b - val_a
            sign = if d >= 0, do: "+", else: ""
            " (#{sign}#{Float.round(d * 1.0, 3)})"
          else
            ""
          end

        Mix.shell().info("  #{key}: #{inspect(val_a)} → #{inspect(val_b)}#{diff}")
      end)
    else
      {:error, reason} ->
        Mix.shell().error("Error: #{inspect(reason)}")
    end
  end

  defp compare_runs(_, _) do
    Mix.shell().error("Usage: mix arbor.eval --compare <run_id_a> <run_id_b>")
  end

  # --- Stats across runs ---

  defp show_stats(opts) do
    alias Arbor.Persistence

    domain = Keyword.get(opts, :domain)
    model = Keyword.get(opts, :model)

    unless domain do
      Mix.shell().error("Error: --stats requires --domain")
      System.halt(1)
    end

    filters =
      [domain: domain, status: "completed"]
      |> maybe_filter(:model, model)
      |> maybe_filter(:provider, Keyword.get(opts, :provider))

    case Persistence.list_eval_runs(filters, []) do
      {:ok, runs} when is_list(runs) and runs != [] ->
        # Group by model
        grouped = Enum.group_by(runs, fn r -> run_field(r, :model) end)

        Enum.each(Enum.sort(grouped), fn {model_name, model_runs} ->
          metrics_list =
            Enum.map(model_runs, fn r -> run_field(r, :metrics) || %{} end)

          Mix.shell().info("")
          print_cross_run_stats(model_name, metrics_list)
        end)

      {:ok, []} ->
        Mix.shell().info("No completed runs found for the given filters.")

      other ->
        Mix.shell().error("Error: #{inspect(other)}")
    end
  end

  # --- Helpers ---

  defp ensure_started do
    Application.ensure_all_started(:req)
    Application.ensure_all_started(:jason)

    # Mix (Elixir >= 1.15) PRUNES OTP application paths at task boot — OTP apps
    # that only transitive deps declare (req_llm -> :xmerl) can be dropped from
    # the code path even though the toolchain ships them. ensure_application!
    # is the canonical escape hatch: it re-adds the pruned path.
    # Regression: 2026-06-11/12 — {:xmerl, {'no such file or directory',
    # 'xmerl.app'}} on a toolchain where bare `erl` starts xmerl fine.
    if function_exported?(Mix, :ensure_application!, 1) do
      Mix.ensure_application!(:xmerl)
    end

    # Start the LLM dispatch layer. ReqLLM's cloud-provider registry lives in
    # :persistent_term and is only populated when :req_llm starts — without
    # this, ProviderCatalog sees ONLY local providers (acp/lm_studio/ollama)
    # and every cloud-provider eval fails with "unknown provider" while still
    # persisting 0.0-score runs. Regression: 2026-06-11 trinity-replacement
    # bake-off (this harness predates the req_llm migration). Loud on failure:
    # an LLM eval task without the LLM layer must not proceed.
    case Application.ensure_all_started(:arbor_llm) do
      {:ok, _} ->
        :ok

      {:error, {app, {~c"no such file or directory", _}} = reason}
      when app in [:xmerl, :ssl, :inets, :crypto, :public_key] ->
        Mix.raise("""
        Failed to start :arbor_llm — the OTP application #{inspect(app)} could not
        be found on the code path (#{inspect(reason)}).

        Most likely cause: Mix code-path pruning dropped it (try adding
        `Mix.ensure_application!(#{inspect(app)})` before startup — done for :xmerl
        already). Less likely: the running Erlang genuinely lacks it — check with:

            erl -noshell -eval 'io:format("~p~n",[application:ensure_all_started(#{app})]),halt().'
        """)

      {:error, reason} ->
        Mix.raise("Failed to start :arbor_llm (#{inspect(reason)})")
    end

    # Start persistence for DB-backed eval storage (optional — falls back to JSON)
    try do
      Application.ensure_all_started(:arbor_persistence_host)
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end

    # Start shell infrastructure for CLI-based providers
    try do
      Application.ensure_all_started(:arbor_shell)
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end
  end

  # Fail fast BEFORE creating any EvalRun records when the provider can't be
  # resolved or isn't reachable. Without this, an unresolvable provider produces
  # complete-looking runs scored 0.0 across the board — poisoning the
  # longitudinal eval store with infrastructure failures recorded as model
  # quality. (2026-06-11: three such garbage runs persisted during the
  # trinity-replacement bake-off before this guard existed.)
  @doc false
  def preflight_provider(provider, opts \\ []) do
    case LLMEval.preflight(provider, opts) do
      :ok ->
        :ok

      {:error, {:unknown_eval_provider, ^provider, known}} ->
        {:error,
         "Unknown provider: #{inspect(provider)}\nKnown providers: #{inspect(known)}\n" <>
           "If a cloud provider is missing entirely, the LLM layer may not have started."}

      {:error, {:eval_provider_unavailable, ^provider, {:oauth_status, status}}} ->
        {:error,
         "OAuth provider #{inspect(provider)} is not ready (status: #{status}).\n" <>
           "Complete provider login before running the eval; no EvalRun was created."}

      {:error, {:eval_provider_unavailable, ^provider, _reason}} ->
        {:error,
         "Provider #{inspect(provider)} is known but NOT currently available.\n" <>
           "Run `mix arbor.doctor` for diagnostics.\n" <>
           "Refusing to run: results would persist as 0.0 scores and poison the eval store."}

      {:error, reason} ->
        {:error, "Provider preflight failed: #{Arbor.LLM.inspect_external_reason(reason)}"}
    end
  rescue
    exception ->
      {:error, "Provider preflight failed: #{Exception.message(exception)}"}
  end

  defp preflight_provider!(provider, opts) do
    case preflight_provider(provider, opts) do
      :ok -> :ok
      {:error, message} -> Mix.raise(message)
    end
  end

  defp maybe_filter(filters, _key, nil), do: filters
  defp maybe_filter(filters, key, value), do: [{key, value} | filters]

  defp run_field(run, key) when is_map(run) do
    Map.get(run, key) || Map.get(run, to_string(key))
  end

  defp extract_scores(results, grader_name) do
    Enum.flat_map(results, fn result ->
      case Map.get(result.scores_map, grader_name) do
        %{score: score} -> [score]
        %{"score" => score} -> [score]
        _ -> []
      end
    end)
  end

  defp ensure_map(score) when is_struct(score), do: Map.from_struct(score)
  defp ensure_map(score) when is_map(score), do: score

  defp parse_set_flags(opts) do
    opts
    |> Keyword.get_values(:set)
    |> Enum.reduce(%{}, fn kv, acc ->
      case String.split(kv, "=", parts: 2) do
        [key, value] -> Map.put(acc, key, parse_set_value(value))
        _ -> acc
      end
    end)
  end

  defp parse_set_value(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> value
    end
  end

  defp encode_field(value) when is_binary(value), do: value
  defp encode_field(value) when is_map(value), do: Jason.encode!(value)
  defp encode_field(value) when is_list(value), do: Jason.encode!(value)
  defp encode_field(nil), do: nil
  defp encode_field(value), do: inspect(value)
end
