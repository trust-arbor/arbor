defmodule Arbor.Actions.Runtime.PolicySnapshot do
  @moduledoc false

  alias Arbor.Actions.Runtime.Config

  def capture do
    providers = Config.snapshot_providers!()
    core = application_modules!(:arbor_action_runtime)

    unless Config in core and __MODULE__ in core do
      Config.unavailable!()
    end

    provider_apps =
      for provider <- Map.values(providers) do
        case Application.get_application(provider) do
          app when is_atom(app) and not is_nil(app) ->
            unless provider in application_modules!(app), do: Config.unavailable!()
            app

          _ ->
            Config.unavailable!()
        end
      end

    modules =
      (core ++
         Enum.flat_map(Config.host_applications!() ++ provider_apps, &application_modules!/1) ++
         Map.values(providers))
      |> Enum.uniq()
      |> Enum.sort()

    implementations =
      Enum.map(modules, fn module ->
        Code.ensure_loaded!(module)
        {Atom.to_string(module), Base.encode16(module.module_info(:md5), case: :lower)}
      end)

    policy = Map.fetch!(providers, :policy)
    %{default_taint_policy: policy.default_taint_policy(), implementations: implementations}
  end

  defp application_modules!(app) do
    case Application.spec(app, :modules) do
      [_ | _] = modules ->
        if Enum.all?(modules, &(is_atom(&1) and not is_nil(&1))),
          do: modules,
          else: Config.unavailable!()

      _ ->
        Config.unavailable!()
    end
  end
end
