defmodule Arbor.Gateway.CommittedDevKey do
  @moduledoc """
  Keeps the API key committed in `config/dev.exs` on local development nodes.

  The literal `arbor-dev-key` is public, so anyone who tries published keys
  against exposed gateways has it. It is admitted only when the Mix env is
  `:dev` and the gateway is configured to bind a loopback address. Configured
  anywhere else, `Arbor.Gateway.Application` refuses to start and
  `Arbor.Gateway.Auth` answers 503. Every other key is admitted as it is.

  The check goes by configuration, and does not look at the listening socket:

    * The Mix env is that of the running Mix. A node without a running Mix,
      such as a release, counts as not-dev.
    * The bind address is `:arbor_gateway, :bind_ip`. A reverse proxy or a
      tunnel that exposes a loopback gateway is not visible here.
  """

  @committed_dev_key "arbor-dev-key"

  @doc """
  Check that a gateway API key may be used on this node.

  Only the committed development key can be refused. The error message is for
  the operator's log: it names the Mix env or the bind address, so it must not
  be sent to a client.

  Options:

    * `:api_key` - the key to check (default: `configured_key/0`)
    * `:env` - the Mix env (default: that of the running Mix, or `:prod`)
    * `:bind_ip` - the listener address (default: `:arbor_gateway, :bind_ip`)
  """
  @spec admit(keyword()) :: :ok | {:error, String.t()}
  def admit(opts \\ []) when is_list(opts) do
    if committed?(Keyword.get_lazy(opts, :api_key, &configured_key/0)) do
      admit_committed_key(
        Keyword.get_lazy(opts, :env, &mix_env/0),
        Keyword.get_lazy(opts, :bind_ip, &configured_bind_ip/0)
      )
    else
      :ok
    end
  end

  @doc """
  The API key this gateway is configured with, or `nil`.

  The environment comes first: the literal committed in `config/dev.exs` must
  never shadow an operator-set `ARBOR_GATEWAY_API_KEY` (2026-10-11
  cross-library review F-019). A blank key counts as none, because an empty
  header would match it.
  """
  @spec configured_key() :: String.t() | nil
  def configured_key do
    Enum.find(
      [System.get_env("ARBOR_GATEWAY_API_KEY"), Application.get_env(:arbor_gateway, :api_key)],
      &(is_binary(&1) and String.trim(&1) != "")
    )
  end

  defp admit_committed_key(env, bind_ip) do
    cond do
      env != :dev ->
        {:error,
         "The committed development API key (#{@committed_dev_key}) is not allowed when MIX_ENV " <>
           "is #{inspect(env)} (only :dev, on a loopback bind). " <>
           "Set a unique ARBOR_GATEWAY_API_KEY."}

      not loopback?(bind_ip) ->
        {:error,
         "The committed development API key (#{@committed_dev_key}) is not allowed when the " <>
           "gateway binds a non-loopback address (#{inspect(bind_ip)}). " <>
           "Bind 127.0.0.1 or set a unique ARBOR_GATEWAY_API_KEY."}

      true ->
        :ok
    end
  end

  defp committed?(key), do: is_binary(key) and String.trim(key) == @committed_dev_key

  # The gateway binds an IP tuple. Anything else is not known to be loopback.
  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_bind_ip), do: false

  defp configured_bind_ip, do: Application.get_env(:arbor_gateway, :bind_ip, {127, 0, 0, 1})

  # A release has no Mix. Where Mix can be loaded but was never started,
  # Mix.env/0 raises. Neither is a development node.
  defp mix_env do
    if Code.ensure_loaded?(Mix), do: Mix.env(), else: :prod
  rescue
    ArgumentError -> :prod
  end
end
