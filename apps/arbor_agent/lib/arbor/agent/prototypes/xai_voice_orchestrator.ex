defmodule Arbor.Agent.Prototypes.XaiVoiceOrchestrator do
  @moduledoc """
  PROTOTYPE (text-driven, no audio yet): proves the xAI Voice Agent orchestration loop end to end.

  Connects to xAI's realtime WebSocket (`wss://api.x.ai/v1/realtime`) authenticated with our
  subscription OAuth token (`Arbor.LLM.OAuth`), declares a `delegate_to_agent` **function** tool,
  sends a TEXT prompt, and drives the tool loop:

      response.function_call_arguments.done  →  launch a CLI agent (Codex/Claude) via ACP
                                             →  conversation.item.create (function_call_output)
                                             →  response.create  →  final spoken/text answer

  So the voice-agent "brain" decides to delegate, Arbor launches a real CLI agent over ACP
  (`Arbor.AI.acp_*` — the verified path), runs the task, and feeds the result back. Audio I/O
  (mic capture / speaker playback) is deliberately OUT of scope — a separate, orthogonal layer.

      iex> Arbor.Agent.Prototypes.XaiVoiceOrchestrator.demo(
      ...>   "Ask the codex agent to write a one-line Elixir hello world, then tell me what it wrote."
      ...> )
      {:ok, %{text: "...", delegations: [%{provider: "codex", task: "...", output: "..."}]}}

  Text output is requested via `modalities: ["text"]`; we also accumulate audio-transcript deltas as
  a fallback, so we capture the answer regardless of the server's chosen modality.
  """

  require Logger

  alias Arbor.Contracts.Security.TrustRule
  alias Arbor.LLM.OAuth

  @host "api.x.ai"
  @port 443
  @path "/v1/realtime?model=grok-voice-latest"
  @recv_timeout 90_000
  @acp_timeout 180_000
  @tool_name "delegate_to_agent"

  @spec demo(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def demo(prompt, opts \\ []) do
    with {:ok, actor_authority} <- require_actor_authority(opts),
         {:ok, token} <- OAuth.access_token(:xai),
         {:ok, delegate_id} <- mint_delegate_agent(actor_authority),
         {:ok, sock} <- connect(token) do
      try do
        sock
        |> send_json(session_update())
        |> send_json(user_text(prompt))
        |> send_json(%{"type" => "response.create"})
        |> loop(new_acc(delegate_id))
      after
        Arbor.Agent.Manager.stop_agent(delegate_id)
      end
    end
  end

  @doc """
  Audio round-trip (testable without a live mic): send PCM16 16kHz mono `audio` as the user's turn,
  drive the same delegate loop, and return the input transcript, the response transcript, the
  response AUDIO (PCM16 24kHz), and the delegations. `converse_audio_file/1` reads the PCM from a
  file and writes the response audio to `<path>.out.pcm`
  (play with `ffplay -f s16le -ar 24000 -ac 1 -nodisp -autoexit <file>`).
  """
  @spec converse_audio(binary(), keyword()) :: {:ok, map()} | {:error, term()}
  def converse_audio(audio, opts \\ []) when is_binary(audio) do
    with {:ok, actor_authority} <- require_actor_authority(opts),
         {:ok, token} <- OAuth.access_token(:xai),
         {:ok, delegate_id} <- mint_delegate_agent(actor_authority),
         {:ok, sock} <- connect(token) do
      try do
        sock
        |> send_json(audio_session_update())
        |> send_audio(audio)
        |> loop(new_acc(delegate_id))
      after
        Arbor.Agent.Manager.stop_agent(delegate_id)
      end
    end
  end

  @spec converse_audio_file(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def converse_audio_file(pcm_path, opts \\ []) do
    with {:ok, _actor_authority} <- require_actor_authority(opts),
         {:ok, audio} <- File.read(pcm_path),
         {:ok, result} <- converse_audio(audio, opts) do
      out = pcm_path <> ".out.pcm"
      File.write(out, result.audio)
      {:ok, Map.put(result, :audio_path, out)}
    end
  end

  @doc """
  LIVE turn (talk → hear): record `seconds` from the Mac mic, run the audio round-trip, and play the
  spoken response through the speakers. Turn-based (fixed record window) — the simplest live cut;
  continuous/server-VAD duplex is a later iteration.

  Requires `ffmpeg`/`ffplay` (Homebrew) and MICROPHONE PERMISSION for the terminal running Arbor
  (macOS prompts once; grant it in System Settings → Privacy → Microphone). If the default input
  device is wrong, pass `device:` — list devices with
  `ffmpeg -f avfoundation -list_devices true -i ""`.

      iex> Arbor.Agent.Prototypes.XaiVoiceOrchestrator.converse_from_mic(6)
  """
  @spec converse_from_mic(pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def converse_from_mic(seconds \\ 6, opts \\ []) do
    with {:ok, _actor_authority} <- require_actor_authority(opts),
         {:ok, mic} <- private_mic_capture_path() do
      try do
        device = opts[:device] || ":default"

        Logger.info("[VoiceOrch] recording #{seconds}s from mic (#{device})…")

        {_, rc} =
          System.cmd(
            "ffmpeg",
            [
              "-y",
              "-loglevel",
              "error",
              "-f",
              "avfoundation",
              "-i",
              device,
              "-ar",
              "16000",
              "-ac",
              "1",
              "-t",
              to_string(seconds),
              "-f",
              "s16le",
              mic
            ],
            stderr_to_stdout: true
          )

        cond do
          rc != 0 ->
            {:error, {:mic_record_failed, rc}}

          true ->
            case converse_audio_file(mic, opts) do
              {:ok, r} ->
                play_audio(r.audio_path)
                {:ok, r}

              err ->
                err
            end
        end
      after
        _ = File.rm(mic)
      end
    end
  end

  defp private_mic_capture_path do
    dir = Path.join(arbor_data_home(), "tmp")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, %File.Stat{type: :directory, uid: uid, mode: mode}} <-
           File.lstat(dir, time: :posix),
         {:ok, euid} <- mic_capture_euid(),
         true <- uid == euid and Bitwise.band(mode, 0o022) == 0 do
      exclusive_mic_capture_file(dir)
    else
      _ -> {:error, :insecure_mic_capture_dir}
    end
  end

  defp exclusive_mic_capture_file(dir) do
    name =
      "arbor_mic_in-" <>
        Base.encode16(:crypto.strong_rand_bytes(16), case: :lower) <> ".pcm"

    path = Path.join(dir, name)

    case :file.open(String.to_charlist(path), [:write, :binary, :raw, :exclusive]) do
      {:ok, io} ->
        _ = :file.close(io)
        _ = File.chmod(path, 0o600)
        {:ok, path}

      {:error, reason} ->
        {:error, {:mic_capture_path_failed, reason}}
    end
  end

  defp arbor_data_home do
    case System.get_env("ARBOR_HOME") do
      home when is_binary(home) and home != "" -> Path.expand(home)
      _ -> Path.expand("~/.arbor")
    end
  end

  defp mic_capture_euid do
    probe =
      Path.join(
        System.tmp_dir!(),
        ".arbor-euid-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      )

    case :file.open(String.to_charlist(probe), [:write, :binary, :raw, :exclusive]) do
      {:ok, io} ->
        _ = :file.close(io)

        try do
          case File.lstat(probe, time: :posix) do
            {:ok, %File.Stat{uid: uid}} when is_integer(uid) -> {:ok, uid}
            _other -> :error
          end
        after
          _ = File.rm(probe)
        end

      {:error, _reason} ->
        :error
    end
  end

  defp play_audio(pcm_path) do
    System.cmd(
      "ffplay",
      [
        "-nodisp",
        "-autoexit",
        "-loglevel",
        "error",
        "-f",
        "s16le",
        "-ar",
        "24000",
        "-ac",
        "1",
        pcm_path
      ],
      stderr_to_stdout: true
    )

    :ok
  rescue
    _ -> :ok
  end

  defp new_acc(delegate_id) do
    %{
      text: "",
      input_transcript: "",
      audio: <<>>,
      delegations: [],
      delegate_id: delegate_id,
      pending_tool: false
    }
  end

  # ── realtime protocol messages ──

  defp session_update do
    %{"type" => "session.update", "session" => Map.put(base_session(), "modalities", ["text"])}
  end

  # Audio in (PCM16 16kHz) + audio out (PCM16 24kHz) + input transcription. Nested `audio` schema
  # per xAI docs; `turn_detection: nil` = manual (we commit the buffer + trigger the response).
  defp audio_session_update do
    audio = %{
      "input" => %{
        "format" => %{"type" => "audio/pcm", "rate" => 16_000},
        "transcription" => %{}
      },
      "output" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}, "voice" => "ara"}
    }

    %{"type" => "session.update", "session" => Map.put(base_session(), "audio", audio)}
  end

  defp base_session do
    %{
      "turn_detection" => nil,
      "instructions" =>
        "You are Arbor's voice front desk. When the user asks to have a coding or engineering " <>
          "task done, call the delegate_to_agent tool with a `provider` (\"codex\" or \"claude\") " <>
          "and a clear `task`. After the tool returns, tell the user what the agent produced in " <>
          "one or two sentences.",
      "tools" => [
        %{
          "type" => "function",
          "name" => @tool_name,
          "description" =>
            "Delegate a coding/engineering task to a CLI agent (Codex or Claude Code) over ACP. " <>
              "Returns the agent's result text.",
          "parameters" => %{
            "type" => "object",
            "properties" => %{
              "provider" => %{
                "type" => "string",
                "enum" => ["codex", "claude"],
                "description" => "Which CLI agent to launch"
              },
              "task" => %{"type" => "string", "description" => "The task/prompt for the agent"}
            },
            "required" => ["provider", "task"]
          }
        }
      ]
    }
  end

  # Send a user audio turn: append the PCM (base64) then commit + request a response.
  defp send_audio(sock, pcm) do
    sock
    |> send_json(%{
      "type" => "input_audio_buffer.append",
      "audio" => Base.encode64(pcm)
    })
    |> send_json(%{"type" => "input_audio_buffer.commit"})
    |> send_json(%{"type" => "response.create"})
  end

  defp user_text(text) do
    %{
      "type" => "conversation.item.create",
      "item" => %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => text}]
      }
    }
  end

  defp function_output(call_id, output) do
    %{
      "type" => "conversation.item.create",
      "item" => %{"type" => "function_call_output", "call_id" => call_id, "output" => output}
    }
  end

  # ── event loop ──

  defp loop(sock, acc) do
    case recv_event(sock) do
      {:ok, sock, %{"type" => type} = event} ->
        handle(type, event, sock, acc)

      {:error, reason} ->
        {:error, {:recv, reason, %{text: acc.text, delegations: acc.delegations}}}
    end
  end

  # The model wants to delegate → run the CLI agent via ACP, feed the result back, ask for more.
  defp handle("response.function_call_arguments.done", event, sock, acc) do
    args = decode_json(event["arguments"])
    provider = args["provider"] || "codex"
    task = args["task"] || ""
    Logger.info("[VoiceOrch] delegate → #{provider}: #{String.slice(task, 0, 80)}")
    output = run_acp(provider, task, acc.delegate_id)

    acc = %{
      acc
      | delegations: acc.delegations ++ [%{provider: provider, task: task, output: output}],
        pending_tool: true
    }

    sock
    |> send_json(function_output(event["call_id"], output))
    |> send_json(%{"type" => "response.create"})
    |> loop(acc)
  end

  # Text (or the transcript of spoken audio) — accumulate either.
  defp handle(type, event, sock, acc)
       when type in ["response.output_text.delta", "response.output_audio_transcript.delta"] do
    loop(sock, %{acc | text: acc.text <> (event["delta"] || "")})
  end

  # Spoken response audio (PCM16 24kHz) — accumulate the decoded bytes.
  defp handle("response.output_audio.delta", event, sock, acc) do
    chunk =
      case Base.decode64(event["delta"] || "") do
        {:ok, b} -> b
        _ -> <<>>
      end

    loop(sock, %{acc | audio: acc.audio <> chunk})
  end

  # What the user said (STT of the input audio).
  defp handle("conversation.item.input_audio_transcription.completed", event, sock, acc) do
    loop(sock, %{acc | input_transcript: acc.input_transcript <> (event["transcript"] || "")})
  end

  # A response completed. If it was the tool-call response, keep going for the follow-up answer;
  # otherwise this is the final answer — return.
  defp handle("response.done", _event, sock, %{pending_tool: true} = acc) do
    loop(sock, %{acc | pending_tool: false})
  end

  defp handle("response.done", _event, _sock, acc) do
    {:ok,
     %{
       text: String.trim(acc.text),
       input_transcript: String.trim(acc.input_transcript),
       audio: acc.audio,
       delegations: acc.delegations
     }}
  end

  defp handle("error", event, _sock, acc) do
    {:error, {:server_error, event["error"], %{text: acc.text, delegations: acc.delegations}}}
  end

  defp handle(_type, _event, sock, acc), do: loop(sock, acc)

  # ── the tool: launch a CLI agent via ACP (the verified path) ──

  defp run_acp(provider, task, delegate_id) do
    cwd = File.cwd!()

    with {:ok, session} <-
           Arbor.AI.acp_start_session(acp_provider(provider),
             timeout: @acp_timeout,
             agent_id: delegate_id,
             cwd: cwd
           ),
         {:ok, _created} <- Arbor.AI.acp_create_session(session, cwd: cwd),
         {:ok, response} <- Arbor.AI.acp_send_message(session, task, timeout: @acp_timeout) do
      Arbor.AI.acp_close_session(session)
      response[:text] || response["text"] || "(agent returned no text)"
    else
      {:error, reason} -> "[delegation failed: #{inspect(reason)}]"
    end
  end

  # acp_start_session expects an atom provider (:codex/:claude/:grok), matching @native_providers.
  defp acp_provider("claude"), do: :claude
  defp acp_provider("grok"), do: :grok
  defp acp_provider(_), do: :codex

  # ── minimal ACP-capable delegate identity (for AcpSession.Handler authorization) ──

  defp mint_delegate_agent(actor_authority) when not is_nil(actor_authority) do
    name = "voice-delegate-#{System.unique_integer([:positive, :monotonic])}"

    model_config = %{
      id: "gpt-5.4-mini",
      provider: :openai_oauth,
      runtime: :arbor,
      module: Arbor.Agent.APIAgent,
      start_opts: []
    }

    start_opts = [
      template: "researcher",
      display_name: name,
      model_config: model_config,
      tools: [],
      actor_authority: actor_authority
    ]

    case Arbor.Agent.Manager.start_or_resume(Arbor.Agent.APIAgent, name, start_opts) do
      {:ok, agent_id, _pid} ->
        case grant_acp_caps(agent_id, actor_authority) do
          :ok ->
            {:ok, agent_id}

          {:error, reason} ->
            _ = Arbor.Agent.Lifecycle.destroy(agent_id, actor_authority: actor_authority)
            {:error, {:delegate_capability_grant_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:delegate_agent_create_failed, reason}}
    end
  end

  defp mint_delegate_agent(_actor_authority),
    do: {:error, :capability_mutation_unauthorized}

  # The delegate may read and change files with the CLI's own tools, each by its exact
  # address. Commands, web access and subagents are not granted. The trust rules name the
  # same addresses, because the profile blocks what it has no rule for.
  @doc false
  @spec grant_acp_caps(String.t(), term()) :: :ok | {:error, term()}
  def grant_acp_caps(agent_id, actor_authority) do
    cwd = String.trim_leading(File.cwd!(), "/")

    resources =
      Arbor.AI.acp_tool_uris(:read) ++
        Arbor.AI.acp_tool_uris(:edit) ++
        Enum.map(~w(read list write), &"arbor://fs/#{&1}/#{cwd}/**")

    granted_rules = Map.new(resources, &{TrustRule.canonicalize(&1), :allow})

    with :ok <- grant_each_capability(agent_id, resources, actor_authority),
         {:ok, profile} <- Arbor.Trust.ensure_trust_profile(agent_id),
         rules = Map.merge(profile.rules || %{}, granted_rules),
         {:ok, _profile} <-
           Arbor.Trust.ensure_trust_profile(agent_id, baseline: :allow, rules: rules) do
      :ok
    end
  end

  defp grant_each_capability(agent_id, resources, actor_authority) do
    Enum.reduce_while(resources, :ok, fn resource, :ok ->
      case Arbor.Security.grant(
             principal: agent_id,
             resource: resource,
             actor_authority: actor_authority
           ) do
        {:ok, _capability} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp require_actor_authority(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.fetch(opts, :actor_authority) do
        {:ok, authority} when not is_nil(authority) -> {:ok, authority}
        _ -> {:error, :capability_mutation_unauthorized}
      end
    else
      {:error, :capability_mutation_unauthorized}
    end
  end

  defp require_actor_authority(_opts), do: {:error, :capability_mutation_unauthorized}

  # ── Mint WebSocket plumbing ──

  defp connect(token) do
    with {:ok, conn} <- Mint.HTTP.connect(:https, @host, @port, protocols: [:http1]),
         {:ok, conn, ref} <-
           Mint.WebSocket.upgrade(:wss, conn, @path, [{"authorization", "Bearer " <> token}]),
         {:ok, conn, status, headers} <- await_upgrade(conn, ref, nil, nil),
         {:ok, conn, ws} <- Mint.WebSocket.new(conn, ref, status, headers) do
      {:ok, %{conn: conn, ref: ref, ws: ws, pending: []}}
    end
  end

  defp await_upgrade(conn, ref, status, headers) do
    receive do
      msg ->
        case Mint.WebSocket.stream(conn, msg) do
          {:ok, conn, resps} ->
            status =
              Enum.find_value(resps, status, fn
                {:status, ^ref, s} -> s
                _ -> nil
              end)

            headers =
              Enum.find_value(resps, headers, fn
                {:headers, ^ref, h} -> h
                _ -> nil
              end)

            if Enum.any?(resps, &match?({:done, ^ref}, &1)),
              do: {:ok, conn, status, headers},
              else: await_upgrade(conn, ref, status, headers)

          {:error, _conn, reason, _} ->
            {:error, {:upgrade_failed, reason}}
        end
    after
      @recv_timeout -> {:error, :upgrade_timeout}
    end
  end

  defp send_json(sock, msg) do
    {:ok, ws, data} = Mint.WebSocket.encode(sock.ws, {:text, Jason.encode!(msg)})
    {:ok, conn} = Mint.WebSocket.stream_request_body(sock.conn, sock.ref, data)
    %{sock | ws: ws, conn: conn}
  end

  # Return the next decoded JSON event, buffering extra events that arrived in the same batch.
  defp recv_event(%{pending: [event | rest]} = sock), do: {:ok, %{sock | pending: rest}, event}

  defp recv_event(sock) do
    receive do
      msg ->
        case Mint.WebSocket.stream(sock.conn, msg) do
          {:ok, conn, resps} ->
            sock = %{sock | conn: conn}
            data = for {:data, r, d} <- resps, r == sock.ref, into: <<>>, do: d

            if data == <<>> do
              recv_event(sock)
            else
              {:ok, ws, frames} = Mint.WebSocket.decode(sock.ws, data)
              events = for {:text, p} <- frames, {:ok, m} <- [Jason.decode(p)], is_map(m), do: m

              case events do
                [] -> recv_event(%{sock | ws: ws})
                [first | rest] -> {:ok, %{sock | ws: ws, pending: rest}, first}
              end
            end

          {:error, _conn, reason, _} ->
            {:error, reason}
        end
    after
      @recv_timeout -> {:error, :recv_timeout}
    end
  end

  defp decode_json(bin) when is_binary(bin) do
    case Jason.decode(bin) do
      {:ok, m} when is_map(m) -> m
      _ -> %{}
    end
  end

  defp decode_json(_), do: %{}
end
