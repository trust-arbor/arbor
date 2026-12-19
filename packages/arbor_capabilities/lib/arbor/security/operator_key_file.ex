defmodule Arbor.Security.OperatorKeyFile do
  @moduledoc """
  Public parser and writer for caller-held `.arbor.key` files.

  Parsing accepts `agent_` and `human_` principal IDs and returns private
  key material to the caller. Keep it in the caller's process and never log
  it. Writing creates a mode-0600 file and refuses to overwrite an existing
  file. The file format and validation belong to the private
  `Arbor.Security.KeyFile` implementation.
  """

  alias Arbor.Security.KeyFile

  @typedoc "Caller-held material from a private `.arbor.key` file."
  @type key_file_material :: %{agent_id: String.t(), private_key: binary()}

  @doc "Parse bounded caller-supplied operator key-file contents."
  @spec parse(binary()) :: {:ok, key_file_material()} | {:error, term()}
  defdelegate parse(contents), to: KeyFile

  @doc "Write a new mode-0600 `.arbor.key` file without overwriting an existing file."
  @spec write(Path.t(), key_file_material()) :: {:ok, String.t()} | {:error, term()}
  defdelegate write(path, key_material), to: KeyFile
end
