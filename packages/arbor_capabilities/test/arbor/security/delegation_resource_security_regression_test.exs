defmodule Arbor.Security.DelegationResourceSecurityRegressionTest do
  @moduledoc """
  Security regression tests: a delegation can hand over part of a resource, and
  a caller that asks for part of it does not hand over all of it.

  `Capability.delegate/3` copied the parent's resource URI and ignored any
  other. The holder of `arbor://fs/read/root/**` could not give a worker
  `arbor://fs/read/root/sub/**`: the worker got the whole tree. For the same
  reason `Security.delegate_to_agent/3` and `SubagentIsolation` handed over
  more than the resources their caller listed. Closed pull request 53 proposed
  the contract half of this fix.

  A deeper root must not become a way up, either. `FileGuard` counts
  `max_depth` from the root of the capability it checks, so a child with a
  deeper root and the parent's number reached files the parent excludes. The
  system authority admitted such a child when it was assembled by hand.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.{Capability, Identity}
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.{FileGuard, SubagentIsolation, SystemAuthority}
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.TestCapabilityMutation

  @tree "arbor://fs/read/delegation-resource"
  @part @tree <> "/sub/**"
  @in_part @tree <> "/sub/note.txt"
  @beside_part @tree <> "/other/note.txt"

  @narrower [@tree <> "/sub/note.txt", @part, @tree <> "/sub/*", @tree, @tree <> "/**"]

  # Wider than the parent, beside it, another operation, a path that climbs
  # out, and values that are no capability URI at all.
  @outside [
    "arbor://fs/read/**",
    "arbor://**",
    "arbor://fs/read/delegation-resource-sibling/**",
    "arbor://fs/write/delegation-resource/sub/**",
    @tree <> "/../secrets/**",
    "/delegation-resource/sub",
    "",
    :all
  ]

  setup do
    [holder, worker, second] =
      for name <- ["holder", "worker", "second"] do
        {:ok, identity} = Identity.generate(name: "delegation-resource-#{name}")
        :ok = Registry.register_fixture(identity)
        identity
      end

    on_exit(fn ->
      for %{agent_id: principal} <- [holder, worker, second] do
        TestCapabilityMutation.revoke_all(principal)
        Security.deregister_identity_fixture(principal)
      end
    end)

    ctx = %{holder: holder, worker: worker, second: second, authority: open_authority!(holder)}
    Map.put(ctx, :parent, grant!(ctx, @tree <> "/**"))
  end

  describe "Capability.delegate/3" do
    test "security regression: the child gets the narrower resource it was asked for", ctx do
      for uri <- @narrower do
        assert {:ok, child} =
                 Capability.delegate(ctx.parent, ctx.worker.agent_id, resource_uri: uri)

        assert child.resource_uri == uri
      end
    end

    test "security regression: a resource outside the parent's is refused", ctx do
      for uri <- @outside do
        assert {:error, :widens_envelope} =
                 Capability.delegate(ctx.parent, ctx.worker.agent_id, resource_uri: uri),
               "#{inspect(uri)} was not refused"
      end
    end

    test "a child that names no resource inherits the parent's", ctx do
      for opts <- [[], [resource_uri: nil]] do
        assert {:ok, child} = Capability.delegate(ctx.parent, ctx.worker.agent_id, opts)
        assert child.resource_uri == ctx.parent.resource_uri
      end
    end
  end

  describe "Security.delegate/3" do
    test "security regression: the delegate gets the part it was given and nothing beside it",
         ctx do
      assert {:ok, child} =
               Security.delegate(ctx.parent.id, ctx.worker.agent_id,
                 actor_authority: ctx.authority,
                 resource_uri: @part
               )

      assert {:ok, ^child} = TestCapabilityMutation.get_capability(child.id)
      assert allowed?(ctx.worker, @in_part)
      refute allowed?(ctx.worker, @beside_part)

      # The holder keeps everything.
      assert allowed?(ctx.holder, @beside_part)
    end

    test "security regression: a second delegation cannot climb back up the tree", ctx do
      {:ok, child} =
        Security.delegate(ctx.parent.id, ctx.worker.agent_id,
          actor_authority: ctx.authority,
          resource_uri: @part
        )

      worker_authority = open_authority!(ctx.worker)

      # Inside the first parent, but outside what the worker was given.
      for uri <- [@tree <> "/other/**", @tree <> "/**"] do
        assert {:error, :widens_envelope} =
                 Security.delegate(child.id, ctx.second.agent_id,
                   actor_authority: worker_authority,
                   resource_uri: uri
                 )
      end

      assert {:ok, _grandchild} =
               Security.delegate(child.id, ctx.second.agent_id,
                 actor_authority: worker_authority,
                 resource_uri: @tree <> "/sub/deeper/**"
               )

      assert allowed?(ctx.second, @tree <> "/sub/deeper/note.txt")
      refute allowed?(ctx.second, @in_part)
    end
  end

  describe "a caller that lists resources" do
    test "security regression: delegate_to_agent/3 hands over the listed part only", ctx do
      assert {:ok, [child]} =
               Security.delegate_to_agent(ctx.holder.agent_id, ctx.worker.agent_id,
                 actor_authority: ctx.authority,
                 resources: [@part]
               )

      assert child.resource_uri == @part
      assert allowed?(ctx.worker, @in_part)
      refute allowed?(ctx.worker, @beside_part)
    end

    test "security regression: a subagent gets the listed resources only", ctx do
      assert {:ok, isolation} =
               SubagentIsolation.create_isolation(
                 actor_authority: ctx.authority,
                 parent_id: ctx.holder.agent_id,
                 worker_id: ctx.worker.agent_id,
                 resource_uris: [@part],
                 max_uses: 5
               )

      assert [%{resource_uri: @part}] = isolation.capabilities
      in_task = [task_id: isolation.task_id]
      assert allowed?(ctx.worker, @in_part, in_task)
      refute allowed?(ctx.worker, @beside_part, in_task)
    end

    # The store finds the holder's `/*` for the text `/**`, because `**` is one
    # segment. It still covers less, so nothing is handed over.
    test "security regression: a pattern wider than the holder's is not delegated", ctx do
      listed = "arbor://fs/read/delegation-resource-flat/**"
      grant!(ctx, "arbor://fs/read/delegation-resource-flat/*")

      assert {:ok, []} =
               Security.delegate_to_agent(ctx.holder.agent_id, ctx.worker.agent_id,
                 actor_authority: ctx.authority,
                 resources: [listed]
               )
    end
  end

  # Capability.delegate/3 is not the last word: a caller can assemble the child
  # itself and sign a correct delegation record for it.
  describe "a child assembled by hand" do
    test "is admitted for part of the parent's resource and no other", ctx do
      for uri <- @narrower do
        assert {:ok, _child, _receipt} = admit(ctx, hand_built(ctx, ctx.parent, uri))
      end

      # A resource that is no string cannot even be signed.
      for uri <- @outside, is_binary(uri) do
        assert {:error, :capability_mutation_unauthorized} =
                 admit(ctx, hand_built(ctx, ctx.parent, uri)),
               "#{inspect(uri)} was not refused"
      end
    end

    test "cannot change its resource after the delegator signed it", ctx do
      child = hand_built(ctx, ctx.parent, @part)

      assert {:error, :capability_mutation_unauthorized} =
               admit(ctx, %{child | resource_uri: @tree <> "/other/**"})
    end

    test "security regression: cannot keep the parent's max_depth below a deeper root", ctx do
      for key <- [:max_depth, "max_depth"] do
        parent = grant!(ctx, @tree <> "/**", %{key => 2})

        for {part, left} <- [{"/sub/**", 1}, {"/sub/*", 1}, {"/sub/note.txt", 0}] do
          assert {:error, :capability_mutation_unauthorized} =
                   admit(ctx, hand_built(ctx, parent, @tree <> part, %{key => left + 1})),
                 "#{part} was admitted with #{inspect(key)} #{left + 1}"

          assert {:ok, _child, _receipt} =
                   admit(ctx, hand_built(ctx, parent, @tree <> part, %{key => left}))
        end
      end
    end
  end

  describe "max_depth below a deeper root" do
    setup ctx do
      root = Path.join(System.tmp_dir!(), "delegation-resource-#{ctx.holder.agent_id}")

      files =
        for path <- ["top.txt", "sub/note.txt", "sub/deeper/note.txt", "other/note.txt"] do
          file = Path.join(root, path)
          File.mkdir_p!(Path.dirname(file))
          File.write!(file, "")
          file
        end

      on_exit(fn -> File.rm_rf!(root) end)
      %{files: files, root_uri: FileGuard.resource_uri(:read, root)}
    end

    # FileGuard lets an exact directory or a `/*` cover the whole tree below it,
    # so those need the lower number as much as a `/**` does.
    test "security regression: the delegate reads no file its holder cannot", ctx do
      for depth <- 0..3,
          part <- ["/**", "/sub/**", "/sub/*", "/sub", "/sub/note.txt", "/sub/deeper/**"] do
        {worker, _child} = delegate_part!(ctx, part, depth)

        assert readable(worker, ctx.files) -- readable(ctx.holder.agent_id, ctx.files) == [],
               "#{part} under max_depth #{depth}"
      end
    end

    test "the delegate reads every file of its part that its holder can", ctx do
      for depth <- 0..3, part <- ["/**", "/sub/**", "/sub/deeper/**"] do
        {worker, child} = delegate_part!(ctx, part, depth)

        in_part =
          Enum.filter(ctx.files, fn file ->
            Capability.grants_access?(child, FileGuard.resource_uri(:read, file))
          end)

        assert readable(worker, ctx.files) == readable(ctx.holder.agent_id, in_part),
               "#{part} under max_depth #{depth}"
      end
    end

    test "asking for more depth than is left is refused", ctx do
      parent = grant!(ctx, ctx.root_uri <> "/**", %{max_depth: 3})

      delegate = fn depth ->
        Security.delegate(parent.id, ctx.worker.agent_id,
          actor_authority: ctx.authority,
          resource_uri: ctx.root_uri <> "/sub/**",
          constraints: %{max_depth: depth}
        )
      end

      assert {:error, :widens_envelope} = delegate.(3)
      assert {:ok, %{constraints: %{max_depth: 2}}} = delegate.(2)
      assert {:ok, %{constraints: %{max_depth: 0}}} = delegate.(0)
    end

    # `arbor://fs/**` starts at the same directory as `arbor://fs/read/**`.
    test "naming an operation uses up no level", ctx do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/**",
          principal_id: ctx.holder.agent_id,
          delegation_depth: 1,
          constraints: %{max_depth: 3}
        )

      for {uri, left} <- [{"arbor://fs/read/**", 3}, {"arbor://fs/read/srv/data/**", 1}] do
        assert {:ok, child} =
                 Capability.delegate(parent, ctx.worker.agent_id, resource_uri: uri)

        assert child.constraints == %{max_depth: left}
      end
    end
  end

  # Hands `part` of the tree to a fresh agent, from a holder limited to `depth`.
  defp delegate_part!(ctx, part, depth) do
    parent = grant!(ctx, ctx.root_uri <> "/**", %{max_depth: depth})
    worker = "agent_depth_#{System.unique_integer([:positive])}"
    on_exit(fn -> TestCapabilityMutation.revoke_all(worker) end)

    {:ok, child} =
      Security.delegate(parent.id, worker,
        actor_authority: ctx.authority,
        resource_uri: ctx.root_uri <> part
      )

    assert child.resource_uri == ctx.root_uri <> part
    {worker, child}
  end

  defp grant!(ctx, uri, constraints \\ %{}) do
    {:ok, capability} =
      Security.grant_fixture(
        principal: ctx.holder.agent_id,
        resource: uri,
        delegation_depth: 3,
        constraints: constraints
      )

    capability
  end

  defp hand_built(ctx, parent, uri, constraints \\ %{}) do
    {:ok, child} =
      Capability.new(
        resource_uri: parent.resource_uri,
        principal_id: ctx.worker.agent_id,
        parent_capability_id: parent.id,
        delegation_depth: parent.delegation_depth - 1,
        constraints: constraints,
        metadata: %{"granter_id" => ctx.holder.agent_id}
      )

    child = %{child | resource_uri: uri}
    link = Signer.sign_delegation(parent, child, ctx.holder.private_key)
    %{child | delegation_chain: [link]}
  end

  defp admit(ctx, child),
    do: SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, child)

  defp allowed?(%{agent_id: principal}, uri, scope \\ []) do
    opts = [verify_identity: false] ++ scope
    match?({:ok, _}, Security.authorize(principal, uri, nil, opts))
  end

  defp readable(principal, files),
    do: Enum.filter(files, &match?({:ok, _}, FileGuard.authorize(principal, &1, :read)))

  defp open_authority!(identity) do
    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(identity.agent_id, identity.private_key,
        purpose: :delegation_resource_security_regression
      )

    {:ok, authority} = Security.open_ephemeral_signing_authority(proof, identity.private_key)
    authority
  end
end
