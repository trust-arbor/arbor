ExUnit.start(autorun: false)
import ExUnit.Assertions

[root, config_source] = System.argv()

defmodule UriInventoryFixture.Resources do
  alias Arbor.Contracts.ActionRuntime.Resources

  for {name, arity} <- Resources.behaviour_info(:callbacks), name != :capability_uri_prefixes do
    args = Macro.generate_arguments(arity, __MODULE__)
    defdelegate unquote(name)(unquote_splicing(args)), to: Arbor.Actions.Host.Resources
  end

  # A valid configured host may supply prefixes as data without loading Catalog.
  def capability_uri_prefixes, do: []
end

config = Arbor.Actions.Runtime.Config
providers = config.snapshot_providers!()

Application.put_env(
  :arbor_action_runtime,
  :providers,
  Map.put(providers, :resources, UriInventoryFixture.Resources)
)

Application.put_env(:arbor_action_runtime, :host_applications, config.host_applications!())

Application.put_env(:arbor_action_runtime, :topics, %{
  action: config.topic!(:action),
  security: config.topic!(:security)
})

core_path =
  :code.which(Arbor.Actions) |> List.to_string() |> Path.dirname() |> String.to_charlist()

true = :code.del_path(core_path)
:code.purge(config)
:code.delete(config)

try do
  Code.compile_file(config_source)
after
  true = :code.add_patha(core_path)
end

# Provider validation can load host modules, so require a genuinely cold Catalog immediately before the public scan.
:code.purge(Arbor.Actions.Catalog)
:code.delete(Arbor.Actions.Catalog)
assert Code.ensure_loaded?(Arbor.Actions)
assert :code.is_loaded(Arbor.Actions.Catalog) == false

rows = Arbor.Actions.Security.UriInventory.build(root)
row = Enum.find(rows, &(&1.namespace == "fs"))
assert row.action_backed, "cold catalogue omitted action-backed namespace"
assert match?({:file, _}, :code.is_loaded(Arbor.Actions.Catalog))
IO.puts("URI_INVENTORY_COLD_PROBE_OK")
