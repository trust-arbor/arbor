defmodule Arbor.Trust.FileRules do
  @moduledoc """
  A rule about a path holds for the file, whatever name the file is reached by.

  `Arbor.Trust.Authority` matches a rule such as `arbor://fs/read/srv/app/secrets`
  by its spelling. The same directory can have more names than one: a link, a
  system alias (`/tmp` is `/private/tmp` on macOS), or other letter case on a
  volume that ignores it. Under another name the rule would not be found.

  `restate/3` looks at the disk and rewrites the path rules in the spelling of the
  file that is asked about. `Arbor.Trust.Policy` evaluates both forms and takes
  the stricter answer, so another name can never loosen a rule.

  A file that is linked into another directory a second time (a hard link) is
  recognized by a rule about the file, not by a rule about a directory.
  """

  alias Arbor.Common.SafePath
  alias Arbor.Trust.ProfileResolver

  @doc """
  Rewrite the path rules of `profile` and of the ceilings in `opts` for `resource_uri`.

  Returns `:none` when there is no rule about a path for this operation, which
  then costs no disk access, or when the path cannot be followed.
  """
  @spec restate(map(), String.t(), keyword()) :: {:ok, map(), String.t(), keyword()} | :none
  def restate(profile, resource_uri, opts) do
    rules = profile.rules || %{}
    ceilings = Keyword.get(opts, :security_ceilings) || %{}
    constraints = Map.get(profile, :model_constraints) || %{}

    prefixes =
      Map.keys(rules) ++ Map.keys(ceilings) ++ for({{_, prefix}, _} <- constraints, do: prefix)

    with {:ok, base, path} <- split(resource_uri),
         true <- Enum.any?(prefixes, &match?({:ok, ^base, _path}, split(&1))),
         {:ok, real} <- SafePath.resolve_real_allow_missing(path) do
      names = Map.new(ancestors(real), &{place(&1), &1})
      restate = &restate_prefix(&1, base, names)

      {:ok,
       Map.merge(profile, %{
         rules: restate_keys(rules, restate),
         model_constraints:
           restate_keys(constraints, fn {class, prefix} -> {class, restate.(prefix)} end)
       }), base <> real, Keyword.put(opts, :security_ceilings, restate_keys(ceilings, restate))}
    else
      _nothing_to_restate -> :none
    end
  end

  defp split("arbor://fs/" <> rest) do
    # A trailing wildcard means nothing in a rule.
    rest = rest |> String.replace_suffix("/**", "") |> String.replace_suffix("/*", "")

    case String.split(rest, "/", parts: 2) do
      [operation, path] when path != "" -> {:ok, "arbor://fs/" <> operation, "/" <> path}
      _no_path -> :none
    end
  end

  defp split(_other), do: :none

  # Two rules can turn out to be about one place.
  defp restate_keys(modes, restate) do
    Enum.reduce(modes, %{}, fn {key, mode}, restated ->
      Map.update(restated, restate.(key), mode, &ProfileResolver.most_restrictive([&1, mode]))
    end)
  end

  defp restate_prefix(prefix, base, names) do
    with {:ok, ^base, path} <- split(prefix),
         {:ok, name} <- Map.fetch(names, place(path)) do
      if name == "/", do: base, else: base <> name
    else
      _another_operation_or_place -> prefix
    end
  end

  defp ancestors("/"), do: ["/"]
  defp ancestors(path), do: [path | ancestors(Path.dirname(path))]

  # What the disk says a path is. A path that does not exist, for example a file
  # about to be created, is its name in the place of its directory. The name is
  # compared without letter case there, because the volume may ignore it.
  defp place(path) do
    case File.stat(path) do
      {:ok, %File.Stat{major_device: device, inode: inode}} when inode != 0 -> {device, inode}
      _unknown when path == "/" -> "/"
      _unknown -> {place(Path.dirname(path)), fold(Path.basename(path))}
    end
  end

  defp fold(name), do: name |> String.normalize(:nfc) |> String.downcase()
end
