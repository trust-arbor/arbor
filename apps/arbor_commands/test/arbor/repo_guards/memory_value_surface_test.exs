defmodule Arbor.RepoGuards.MemoryValueSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @surfaces [
    {Arbor.Memory.WorkingMemory,
     [
       __struct__: 0,
       __struct__: 1,
       new: 1,
       new: 2,
       activate_skill: 2,
       deactivate_skill: 2,
       list_active_skills: 1,
       add_thought: 2,
       add_thought: 3,
       add_concern: 2,
       add_curiosity: 2,
       to_prompt_text: 1
     ]},
    {Arbor.Memory.SelfKnowledge, [__struct__: 0, __struct__: 1, summarize: 1]},
    {Arbor.Memory.ContextWindow,
     [
       __struct__: 0,
       __struct__: 1,
       new: 1,
       new: 2,
       add_entry: 3,
       entry_count: 1,
       should_summarize?: 1,
       to_prompt_text: 1,
       serialize: 1,
       deserialize: 1
     ]},
    {Arbor.Memory.Summarizer, [summarize: 2]}
  ]

  for {module, functions} <- @surfaces do
    test "#{inspect(module)} exports only its observed value surface" do
      module = unquote(module)
      assert Code.ensure_loaded?(module)
      assert Enum.sort(module.__info__(:functions)) == Enum.sort(unquote(Macro.escape(functions)))
    end
  end

  # Captured on bcf64e5cd before splitting any implementation. These terms
  # exercise the existing module identities and every persisted struct field.
  @legacy_structs [
    {Arbor.Memory.WorkingMemory,
     "g3QAAAAUdwRuYW1ldwNuaWx3B3ZlcnNpb25hBHcKc3RhcnRlZF9hdHcDbmlsdwpfX3N0cnVjdF9fdyFFbGl4aXIuQXJib3IuTWVtb3J5LldvcmtpbmdNZW1vcnl3BW1vZGVsdwNuaWx3Cm1heF90b2tlbnN3A25pbHcIYWdlbnRfaWRtAAAAGmFnZW50X2xlZ2FjeV92YWx1ZV9zdXJmYWNldwxhY3RpdmVfZ29hbHNqdw1hY3RpdmVfc2tpbGxzancIY29uY2VybnNqdwljdXJpb3NpdHlqdw9yZWNlbnRfdGhvdWdodHNqdw10aG91Z2h0X2NvdW50YQB3EGVuZ2FnZW1lbnRfbGV2ZWxGP+AAAAAAAAB3DWN1cnJlbnRfaHVtYW53A25pbHcUcmVsYXRpb25zaGlwX2NvbnRleHR3A25pbHcUY3VycmVudF9jb252ZXJzYXRpb253A25pbHcLY29uY2Vybl9pZHNqdw1jdXJpb3NpdHlfaWRzancUbGFzdF9jb25zb2xpZGF0ZWRfYXR3A25pbA=="},
    {Arbor.Memory.SelfKnowledge,
     "g3QAAAAKdwd2ZXJzaW9uYQF3BnZhbHVlc2p3Cl9fc3RydWN0X193IUVsaXhpci5BcmJvci5NZW1vcnkuU2VsZktub3dsZWRnZXcIYWdlbnRfaWRtAAAAGmFnZW50X2xlZ2FjeV92YWx1ZV9zdXJmYWNldwxjYXBhYmlsaXRpZXNqdwtwcmVmZXJlbmNlc2p3EnBlcnNvbmFsaXR5X3RyYWl0c2p3DGFyY2hpdGVjdHVyZXQAAAAAdwpncm93dGhfbG9nancPdmVyc2lvbl9oaXN0b3J5ag=="},
    {Arbor.Memory.ContextWindow,
     "g3QAAAAddwd2ZXJzaW9uYQF3Cl9fc3RydWN0X193IUVsaXhpci5BcmJvci5NZW1vcnkuQ29udGV4dFdpbmRvd3cKbWF4X3Rva2Vuc2IAACcQdwtzZW5zaXRpdml0eXcGcHVibGljdwhhZ2VudF9pZG0AAAAaYWdlbnRfbGVnYWN5X3ZhbHVlX3N1cmZhY2V3CG1vZGVsX2lkdwNuaWx3B2VudHJpZXNqdwttdWx0aV9sYXllcncFZmFsc2V3C2Z1bGxfZGV0YWlsancNZGV0YWlsX3Rva2Vuc2EAdxVzdW1tYXJpemF0aW9uX2VuYWJsZWR3BWZhbHNldxFyZXRyaWV2ZWRfY29udGV4dGp3EHJldHJpZXZlZF90b2tlbnNhAHcOZGlzdGFudF90b2tlbnNhAHcNcmVjZW50X3Rva2Vuc2EAdw5yZWNlbnRfc3VtbWFyeXcDbmlsdw9kaXN0YW50X3N1bW1hcnl3A25pbHcQY2xhcml0eV9ib3VuZGFyeXcDbmlsdxFjb21wcmVzc2lvbl9jb3VudGEAdxNsYXN0X2NvbXByZXNzaW9uX2F0dwNuaWx3EXN1bW1hcnlfdGhyZXNob2xkRj/mZmZmZmZmdxdmYWN0X2V4dHJhY3Rpb25fZW5hYmxlZHcFZmFsc2V3FWZhY3RfZXh0cmFjdGlvbl9tb2RlbHcDbmlsdxhmYWN0X2V4dHJhY3Rpb25fcHJvdmlkZXJ3A25pbHcTbWluX2ZhY3RfY29uZmlkZW5jZUY/5mZmZmZmZncGcmF0aW9zdAAAAAR3C2Z1bGxfZGV0YWlsRj/gAAAAAAAAdwlyZXRyaWV2ZWRGP7mZmZmZmZp3DnJlY2VudF9zdW1tYXJ5Rj/QAAAAAAAAdw9kaXN0YW50X3N1bW1hcnlGP8MzMzMzMzN3F3N1bW1hcml6YXRpb25fYWxnb3JpdGhtdwVwcm9zZXcTc3VtbWFyaXphdGlvbl9tb2RlbHcDbmlsdxZzdW1tYXJpemF0aW9uX3Byb3ZpZGVydwNuaWw="}
  ]

  test "pre-split stored terms retain their struct identities, fields and defaults" do
    for {module, encoded} <- @legacy_structs do
      assert Code.ensure_loaded?(module)
      decoded = encoded |> Base.decode64!() |> :erlang.binary_to_term([:safe])
      assert decoded.__struct__ == module
      assert decoded == struct!(module, agent_id: "agent_legacy_value_surface")
    end
  end

  test "production consumers do not import private value implementations" do
    cores = [
      Arbor.Memory.WorkingMemory.Core,
      Arbor.Memory.SelfKnowledge.Core,
      Arbor.Memory.ContextWindow.Core,
      Arbor.Memory.Summarizer.Core
    ]

    ebin = Application.app_dir(:arbor_memory, "ebin")

    assert {:ok, [{:application, :arbor_memory, options}]} =
             :file.consult(String.to_charlist(Path.join(ebin, "arbor_memory.app")))

    owned = options |> Keyword.fetch!(:modules) |> MapSet.new()
    assert MapSet.member?(owned, Arbor.Memory.WorkingMemory)

    rows =
      Path.wildcard(Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam"))
      |> Enum.flat_map(fn path ->
        {:ok, {caller, [imports: imports, compile_info: info]}} =
          :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

        source = info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()
        relative = Path.relative_to(source, @root)

        if String.match?(relative, ~r{\A(?:apps|packages)/[^/]+/lib/}),
          do: [{caller, imports}],
          else: []
      end)

    assert length(rows) > 100, "missing composed production import tables"

    bypasses =
      for {caller, imports} <- rows,
          not MapSet.member?(owned, caller) or caller == Arbor.Memory.Host.AIProvider,
          {target, _function, _arity} = call <- imports,
          target in cores,
          do: {caller, call}

    assert bypasses == []
  end
end
