defmodule Arbor.RepoGuards.RuntimePortAssertions do
  alias Arbor.Actions.Runtime.Config, as: RuntimeConfig

  @moduledoc false
  import ExUnit.Assertions

  def assert_runtime_port(module, role, facade, expected) do
    assert {:ok, ^facade} = RuntimeConfig.module(role)

    {:ok, {^module, [abstract_code: {:raw_abstract_v1, forms}]}} =
      :beam_lib.chunks(:code.which(module), [:abstract_code])

    assert Enum.any?(forms, &compiled_config_forwarder?/1)
    calls = provider_calls(forms)

    assert MapSet.subset?(MapSet.new(expected), MapSet.new(Map.get(calls, role, []))),
           "#{inspect(module)} does not call the selected #{role} public port: #{inspect(calls)}"
  end

  # Verify the private helper forwards exactly its argument to immutable Config.
  # A similarly named helper that reads runtime env cannot satisfy the guard.
  defp compiled_config_forwarder?(
         {:function, _, :provider!, 1,
          [
            {:clause, _, [{:var, _, role}], [],
             [
               {:call, _,
                {:remote, _, {:atom, _, Arbor.Actions.Runtime.Config}, {:atom, _, :module!}},
                [{:var, _, role}]}
             ]}
          ]}
       ),
       do: true

  defp compiled_config_forwarder?(_), do: false

  def provider_calls(forms) do
    forms
    |> Enum.flat_map(fn
      {:function, _, _, _, clauses} -> Enum.flat_map(clauses, &clause_calls/1)
      _ -> []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp clause_calls(clause) do
    nodes = flatten(clause)

    bindings =
      for {:match, _, {:var, _, variable}, expression} <- nodes,
          role = literal_provider_role(expression),
          not is_nil(role),
          do: {variable, role}

    case_bindings =
      for {:case, _, expression, clauses} <- nodes,
          role = literal_provider_role(expression),
          not is_nil(role),
          {:clause, _, [{:var, _, variable}], _, _} <- clauses,
          do: {variable, role}

    assignments =
      Enum.reduce(bindings ++ case_bindings, %{}, fn {variable, role}, acc ->
        Map.update(acc, variable, MapSet.new([role]), &MapSet.put(&1, role))
      end)

    for {:call, _, {:remote, _, target, {:atom, _, name}}, arguments} <- nodes,
        role = target_role(target, assignments),
        not is_nil(role),
        do: {role, {name, length(arguments)}}
  end

  defp target_role({:var, _, variable}, assignments) do
    case Map.get(assignments, variable, MapSet.new()) |> MapSet.to_list() do
      [role] -> role
      _ -> nil
    end
  end

  defp target_role(expression, _assignments), do: literal_provider_role(expression)

  defp literal_provider_role({:call, _, {:atom, _, :provider!}, [{:atom, _, role}]}), do: role
  defp literal_provider_role(_), do: nil

  defp flatten(tuple) when is_tuple(tuple), do: [tuple | flatten(Tuple.to_list(tuple))]
  defp flatten(list) when is_list(list), do: Enum.flat_map(list, &flatten/1)
  defp flatten(_), do: []
end
