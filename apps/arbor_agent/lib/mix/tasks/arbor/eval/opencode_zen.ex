defmodule Mix.Tasks.Arbor.Eval.OpencodeZen do
  @shortdoc "Admit OpenCode Zen free models from recorded eval evidence"
  @moduledoc """
  Derive (or re-run) the OpenCode Zen free-tier admission list.

  Default: load `priv/opencode_zen/admission.json` and print the list
  derived from recorded evidence. This is how "running the admission eval
  reproduces the list" is checked without a live network call.

      mix arbor.eval.opencode_zen

  Live two-tier probe (requires disclosure acknowledgement):

      mix arbor.eval.opencode_zen --live --max-heartbeats 3

    * Tier 1 — mechanical well-formed tool call (cheap, per candidate)
    * Tier 2 — `mix arbor.eval.task` with a small `--max-heartbeats`

  Prints the data-disclosure warning. Live mode requires acknowledgement,
  OIDC authentication of a human operator, and that operator's explicit
  direct `arbor://llm/opencode_zen/probe` execute grant with unlimited uses
  and no constraints.
  """

  use Mix.Task

  alias Arbor.Agent.Eval.{OpenCodeZenAdmission, OpenCodeZenLive}
  alias Arbor.LLM.OpenCodeZen.{Admission, Catalog, DisclosurePrompt}
  alias Arbor.LLM.OpenCodeZen.ProbeAuthorization

  @switches [
    live: :boolean,
    max_heartbeats: :integer,
    model: :string
  ]

  @impl Mix.Task
  def run(args) do
    opts =
      case parse_options(args) do
        {:ok, parsed} -> parsed
        {:error, :invalid_max_heartbeats} -> Mix.raise("--max-heartbeats must be positive")
      end

    Mix.shell().info("")
    Mix.shell().info(Admission.show(Catalog.load()))

    if opts[:live] do
      run_live(opts)
    else
      Mix.shell().info("Derived from recorded evidence. Pass --live to re-probe.")
      Mix.shell().info("")
    end
  end

  @doc false
  @spec parse_options([String.t()]) :: {:ok, keyword()} | {:error, :invalid_max_heartbeats}
  def parse_options(args) do
    {opts, _, invalid} = OptionParser.parse(args, switches: @switches)

    if Enum.any?(invalid, fn {name, _value} -> name == "--max-heartbeats" end),
      do: {:error, :invalid_max_heartbeats},
      else: {:ok, opts}
  end

  defp run_live(opts) do
    case DisclosurePrompt.prompt() do
      :ok ->
        max_heartbeats =
          case validate_max_heartbeats(opts[:max_heartbeats]) do
            {:ok, value} -> value
            {:error, reason} -> Mix.raise("Live probe refused: #{reason}")
          end

        start_auth_apps()

        case Arbor.Security.OIDC.authenticate_device_flow() do
          {:ok, principal_id, authority} ->
            try do
              start_live_apps()
              {ids, served} = live_ids(opts)

              Mix.shell().info("Live probe of #{length(ids)} candidate(s). Tier 1 is mechanical;")
              Mix.shell().info("tier 2 is mix arbor.eval.task. A model that cannot tool-call")
              Mix.shell().info("never reaches a proposal and is rejected.")
              Mix.shell().info("")

              result =
                OpenCodeZenLive.run(
                  ids: ids,
                  served: served,
                  max_heartbeats: max_heartbeats,
                  open_session: fn id -> open_probe_session(id, principal_id, authority) end,
                  log: fn line -> Mix.shell().info(line) end
                )

              case result do
                {:ok, _payload} ->
                  Mix.shell().info("")
                  Mix.shell().info(Admission.show(Catalog.load()))

                  Mix.shell().info(
                    "Recording lives in apps/arbor_llm/priv/opencode_zen/admission.json."
                  )

                {:error, reason} ->
                  Mix.shell().error("Live probe failed: #{inspect(reason)}")
                  exit({:shutdown, 1})
              end
            after
              _ = Arbor.Security.close_signing_authority(authority)
            end

          {:error, reason} ->
            Mix.shell().error(
              "Live probe refused: OIDC authentication failed (#{inspect(reason)})."
            )

            exit({:shutdown, 1})
        end

      {:error, :disclosure_not_acknowledged} ->
        Mix.shell().error("Live probe refused: data-disclosure was not acknowledged.")
        exit({:shutdown, 1})
    end
  end

  @doc false
  def validate_max_heartbeats(nil), do: {:ok, 3}

  def validate_max_heartbeats(value) when is_integer(value) and value > 0,
    do: {:ok, value}

  def validate_max_heartbeats(_), do: {:error, "--max-heartbeats must be positive"}

  defp start_auth_apps do
    # Load runtime config (and with it `.env`) the way `app.start` would;
    # without it Security refuses to start with :session_token_secret_missing.
    Mix.Task.run("app.config")
    # Mix prunes OTP application paths no project app declares. The kernel
    # runtime starts :os_mon as a provider, so without this the task dies on
    # a fresh core build with `{~c"no such file or directory", ~c"os_mon.app"}`.
    Mix.ensure_application!(:os_mon)
    {:ok, _} = Application.ensure_all_started(:arbor_security)
    :ok
  end

  defp start_live_apps do
    {:ok, _} = Application.ensure_all_started(:arbor_memory)
    {:ok, _} = Application.ensure_all_started(:arbor_ai)
    {:ok, _} = Application.ensure_all_started(:arbor_orchestrator)
    {:ok, _} = Application.ensure_all_started(:arbor_agent)
    _ = Application.ensure_all_started(:arbor_persistence_eventstore)
    :ok
  end

  defp open_probe_session(id, principal_id, authority) do
    ids = [id]

    with {:ok, payload} <-
           Arbor.Agent.Eval.OpenCodeZenProbeAuthorizer.request_payload(self(), ids),
         {:ok, signed_request} <- Arbor.Security.sign_with_authority(authority, payload) do
      ProbeAuthorization.open(ids, %{
        principal_id: principal_id,
        authority: authority,
        signed_request: signed_request
      })
    end
  end

  defp live_ids(opts) do
    case opts[:model] do
      id when is_binary(id) and id != "" ->
        {[id], nil}

      _ ->
        # Discover from the relay, NOT from the local admission file. Sourcing
        # candidates from the file this probe writes made discovery circular:
        # it could only ever re-probe what was already recorded, which is how a
        # catalog of models the relay does not serve survived unchallenged.
        case Catalog.discover() do
          {:ok, [_ | _] = ids} ->
            {ids, ids}

          {:ok, []} ->
            Mix.raise("OpenCode Zen returned no free-tier candidates.")

          {:error, reason} ->
            Mix.raise("Could not discover OpenCode Zen candidates: #{inspect(reason)}")
        end
    end
  end

  @doc false
  def derive_from_recorded do
    catalog = Catalog.load()
    {Admission.admitted_ids(catalog), Admission.rejected(catalog)}
  end

  @doc false
  def record_from_eval(id, response, trial) do
    OpenCodeZenAdmission.record(
      id,
      OpenCodeZenAdmission.tier1_from_response(response),
      OpenCodeZenAdmission.tier2_from_trial(trial)
    )
  end
end
