defmodule Arbor.Contracts.Security.CapabilityEnvelopeTest do
  @moduledoc """
  Tests for capability envelope enforcement (Phase 1 of the scheduler-privesc
  redesign).

  Envelope enforcement closes a latent gap in the capability system: prior
  to this work, `Capability.delegate/3` merged parent + child constraints
  via `Map.merge` with the child overriding, which let a delegator silently
  widen attenuation. A child cap could be constructed with
  `constraints: %{rate_limit: 1_000_000}` when the parent allowed only 100/sec.

  These tests assert the subset semantics that envelope enforcement now
  guarantees, plus the building blocks (URI subsetting, constraint subsetting)
  reused by the per-pipeline `.caps.json` loader.

  Surfaced 2026-06-05 by the scheduler-privesc-via-dot-authorship inbox item
  and the audit of existing signing infrastructure (delta-from-hardcoded-to-
  signed work).
  """

  use ExUnit.Case, async: true
  @moduletag :fast

  alias Arbor.Contracts.Security.Capability

  # The @doc examples of constraints_subset?/2 state the subset rule; run them.
  doctest Capability, only: [constraints_subset?: 2]

  describe "uri_subset?/2" do
    test "concrete child under wildcard parent" do
      assert Capability.uri_subset?(
               "arbor://fs/write/X",
               "arbor://fs/write/**"
             )
    end

    test "wildcard child under wider wildcard parent" do
      assert Capability.uri_subset?(
               "arbor://fs/write/X/Y/**",
               "arbor://fs/write/X/**"
             )
    end

    test "concrete child equal to concrete parent" do
      assert Capability.uri_subset?(
               "arbor://fs/write/X",
               "arbor://fs/write/X"
             )
    end

    test "security regression: concrete parent does NOT cover a child path" do
      # C8 made concrete capability authorization exact-only. The envelope
      # subset check must follow the same rule, or a delegator/issuer with a
      # concrete parent can mint a child-path capability the parent could not
      # itself use.
      refute Capability.uri_subset?(
               "arbor://fs/write/X/Y",
               "arbor://fs/write/X"
             )
    end

    test "wider wildcard child NOT subset of narrower wildcard parent" do
      refute Capability.uri_subset?(
               "arbor://fs/write/**",
               "arbor://fs/write/X/**"
             )
    end

    test "different operation NOT subset" do
      refute Capability.uri_subset?(
               "arbor://fs/write/X",
               "arbor://fs/read/X"
             )
    end

    test "different resource type NOT subset" do
      refute Capability.uri_subset?(
               "arbor://shell/exec/git",
               "arbor://fs/write/git"
             )
    end

    test "deep child under one-level parent (/*) NOT subset" do
      # parent /X/* allows exactly one level; child /X/Y/Z reaches deeper.
      refute Capability.uri_subset?(
               "arbor://fs/write/X/Y/**",
               "arbor://fs/write/X/*"
             )
    end

    test "non-binary inputs return false" do
      refute Capability.uri_subset?(nil, "arbor://fs/write/X")
      refute Capability.uri_subset?("arbor://fs/write/X", nil)
      refute Capability.uri_subset?(:atom, "arbor://fs/write/X")
    end
  end

  describe "new/1 resource URI validation" do
    test "security regression: rejects traversal-like capability URI segments" do
      assert {:error, {:invalid_resource_uri, "arbor://fs/write/reports/../secrets"}} =
               Capability.new(
                 resource_uri: "arbor://fs/write/reports/../secrets",
                 principal_id: "agent_parent"
               )
    end

    test "canonical parser accepts trailing slash resource URIs" do
      assert {:ok, cap} =
               Capability.new(
                 resource_uri: "arbor://fs/write/reports/",
                 principal_id: "agent_parent"
               )

      assert Capability.grants_access?(cap, "arbor://fs/write/reports")
    end
  end

  describe "constraints_subset?/2" do
    test "child with tighter rate_limit is subset" do
      assert Capability.constraints_subset?(%{rate_limit: 50}, %{rate_limit: 100})
    end

    test "child with equal rate_limit is subset" do
      assert Capability.constraints_subset?(%{rate_limit: 100}, %{rate_limit: 100})
    end

    test "child with looser rate_limit is NOT subset" do
      refute Capability.constraints_subset?(%{rate_limit: 200}, %{rate_limit: 100})
    end

    test "child adding a new key that parent doesn't constrain IS subset" do
      # Parent imposes no limit → child adding a limit is restriction
      assert Capability.constraints_subset?(%{max_size: 1024}, %{})

      # The child keeps what the parent requires and adds a limit of its own.
      assert Capability.constraints_subset?(
               %{rate_limit: 50, requires_approval: true},
               %{requires_approval: true}
             )
    end

    test "child=true subset of parent=false for :requires_approval" do
      # Child=true is tighter (forces approval that parent didn't require)
      assert Capability.constraints_subset?(
               %{requires_approval: true},
               %{requires_approval: false}
             )
    end

    test "child=false NOT subset of parent=true for :requires_approval" do
      # Removing the approval requirement widens the cap
      refute Capability.constraints_subset?(
               %{requires_approval: false},
               %{requires_approval: true}
             )
    end

    test "equal values for unknown keys are subset" do
      assert Capability.constraints_subset?(
               %{taint_policy: :strict},
               %{taint_policy: :strict}
             )
    end

    test "different opaque values are NOT subset (conservative)" do
      refute Capability.constraints_subset?(
               %{taint_policy: :lax},
               %{taint_policy: :strict}
             )
    end

    test "security regression: empty child is NOT a subset of a parent that carries a limit" do
      # This test used to assert the opposite ("empty child is subset of any
      # parent"), which pinned the omitted-key hole as intended behaviour.
      refute Capability.constraints_subset?(%{}, %{rate_limit: 100})
      assert Capability.constraints_subset?(%{}, %{})
    end

    test "non-map inputs return false" do
      refute Capability.constraints_subset?(nil, %{})
      refute Capability.constraints_subset?(%{}, nil)
    end
  end

  describe "security regression: a child cannot shed a parent constraint by omitting it" do
    # constraints_subset?/2 used to walk only the CHILD's keys, so a constraint
    # the parent carried and the child left out was never examined. Every
    # enforcer reads an absent constraint as "no limit", so `%{}` passed as a
    # subset of `%{rate_limit: 1}`. delegate/3 hid this by merging the parent's
    # constraints into the child first. The callers that compare a child built
    # some other way did not: SystemAuthority's delegation admission, enrolled
    # issuers, and the scheduler's .caps.json loader.
    #
    # Every test named "security regression" here fails without the fix.

    test "security regression: omitted rate_limit is not a subset" do
      refute Capability.constraints_subset?(%{}, %{rate_limit: 100})
      # Another limit does not stand in for the one that was dropped.
      refute Capability.constraints_subset?(%{max_size: 1}, %{rate_limit: 100})

      assert Capability.constraints_subset?(%{rate_limit: 100}, %{rate_limit: 100})
      assert Capability.constraints_subset?(%{rate_limit: 1}, %{rate_limit: 100})
    end

    test "security regression: omitted requires_approval: true is not a subset" do
      refute Capability.constraints_subset?(%{}, %{requires_approval: true})
      refute Capability.constraints_subset?(%{rate_limit: 50}, %{requires_approval: true})
      # The approval gates honour the string key as well.
      refute Capability.constraints_subset?(%{}, %{"requires_approval" => true})

      assert Capability.constraints_subset?(
               %{requires_approval: true},
               %{requires_approval: true}
             )
    end

    test "security regression: omitted allowed_paths is not a subset" do
      paths = ["arbor://fs/read/docs"]

      refute Capability.constraints_subset?(%{}, %{allowed_paths: paths})
      # An empty list denies every path, so it is a limit as well.
      refute Capability.constraints_subset?(%{}, %{allowed_paths: []})

      assert Capability.constraints_subset?(%{allowed_paths: paths}, %{allowed_paths: paths})
    end

    test "security regression: omitted time_window is not a subset" do
      window = %{start_hour: 9, end_hour: 17}

      refute Capability.constraints_subset?(%{}, %{time_window: window})
      assert Capability.constraints_subset?(%{time_window: window}, %{time_window: window})
    end

    test "security regression: omitted FileGuard constraints are not a subset" do
      refute Capability.constraints_subset?(%{}, %{patterns: ["*.md"]})
      refute Capability.constraints_subset?(%{}, %{exclude: ["*.secret"]})
      refute Capability.constraints_subset?(%{}, %{max_depth: 2})
      # Depth zero is a limit too: the capability's own root and nothing below.
      refute Capability.constraints_subset?(%{}, %{max_depth: 0})

      # FileGuard reads the string keys as well. `exclude` and `max_depth` have
      # string keys once the capability store's serializer has restored them.
      refute Capability.constraints_subset?(%{}, %{"patterns" => ["*.md"]})
      refute Capability.constraints_subset?(%{}, %{"exclude" => ["*.secret"]})
      refute Capability.constraints_subset?(%{}, %{"max_depth" => 2})

      assert Capability.constraints_subset?(%{max_depth: 1}, %{max_depth: 2})
      refute Capability.constraints_subset?(%{max_depth: 3}, %{max_depth: 2})
    end

    test "security regression: an omitted constraint with no ordering rule is not a subset" do
      refute Capability.constraints_subset?(%{}, %{taint_policy: :strict})
      refute Capability.constraints_subset?(%{}, %{max_size: 1024})
      refute Capability.constraints_subset?(%{}, %{"custom" => "value"})
      # No enforcer says what nil means for a constraint it does not know.
      refute Capability.constraints_subset?(%{}, %{custom: nil})
      # A key that is neither an atom nor a string is kept as it is.
      refute Capability.constraints_subset?(%{}, %{42 => :opaque})

      assert Capability.constraints_subset?(%{custom: nil}, %{custom: nil})
      assert Capability.constraints_subset?(%{42 => :opaque}, %{42 => :opaque})
    end

    test "security regression: a limit moved to a string key does not count" do
      # Constraint.enforce/3 reads atom keys only, so a string-keyed rate_limit
      # is not enforced at all.
      refute Capability.constraints_subset?(%{"rate_limit" => 100}, %{rate_limit: 100})
      refute Capability.constraints_subset?(%{"rate_limit" => 1}, %{rate_limit: 100})
      assert Capability.constraints_subset?(%{rate_limit: 100}, %{rate_limit: 100})
    end

    test "security regression: only the values the enforcers ignore may be omitted" do
      # Each refusal is paired with the no-op value of the same constraint.
      refute Capability.constraints_subset?(%{}, %{requires_approval: true})
      assert Capability.constraints_subset?(%{}, %{requires_approval: false})
      assert Capability.constraints_subset?(%{}, %{requires_approval: nil})
      assert Capability.constraints_subset?(%{}, %{"requires_approval" => false})

      refute Capability.constraints_subset?(%{}, %{rate_limit: 1})
      assert Capability.constraints_subset?(%{}, %{rate_limit: nil})

      refute Capability.constraints_subset?(%{}, %{time_window: %{start_hour: 0, end_hour: 24}})
      assert Capability.constraints_subset?(%{}, %{time_window: nil})

      refute Capability.constraints_subset?(%{}, %{allowed_paths: []})
      assert Capability.constraints_subset?(%{}, %{allowed_paths: nil})

      refute Capability.constraints_subset?(%{}, %{patterns: ["*"]})
      assert Capability.constraints_subset?(%{}, %{patterns: []})
      assert Capability.constraints_subset?(%{}, %{patterns: nil})

      refute Capability.constraints_subset?(%{}, %{exclude: ["*"]})
      assert Capability.constraints_subset?(%{}, %{exclude: []})
      assert Capability.constraints_subset?(%{}, %{exclude: nil})

      refute Capability.constraints_subset?(%{}, %{max_depth: 0})
      assert Capability.constraints_subset?(%{}, %{max_depth: nil})

      # All of them at once, as an honest parent might carry them.
      assert Capability.constraints_subset?(%{}, %{
               requires_approval: false,
               rate_limit: nil,
               time_window: nil,
               allowed_paths: nil,
               patterns: [],
               exclude: [],
               max_depth: nil
             })
    end

    test "security regression: keys only the child has are still allowed when they restrict" do
      # Paired with the refusal, so this test fails without the fix as well.
      refute Capability.constraints_subset?(%{rate_limit: 50}, %{requires_approval: true})

      assert Capability.constraints_subset?(%{rate_limit: 50}, %{})
      assert Capability.constraints_subset?(%{rate_limit: 50}, %{requires_approval: false})

      assert Capability.constraints_subset?(
               %{rate_limit: 50, requires_approval: true, max_depth: 1, custom: "x"},
               %{requires_approval: true}
             )
    end

    test "a parent no-op value does not stop the child adding a limit" do
      assert Capability.constraints_subset?(%{rate_limit: 5}, %{rate_limit: nil})
      assert Capability.constraints_subset?(%{patterns: ["*.md"]}, %{patterns: []})
      assert Capability.constraints_subset?(%{requires_approval: true}, %{requires_approval: nil})
    end

    test "security regression: a caps-file style capability that omits the envelope's limits is outside it" do
      {:ok, envelope} =
        Capability.new(
          resource_uri: "arbor://fs/write/reports/**",
          principal_id: "agent_issuer",
          constraints: %{rate_limit: 5, requires_approval: true}
        )

      # Arbor.Scheduler.CapsFile builds its transient capability from the
      # descriptor alone: the envelope's constraints are never merged in.
      declared = fn constraints ->
        {:ok, cap} =
          Capability.new(
            resource_uri: "arbor://fs/write/reports/daily",
            principal_id: "agent_issuer_pending_run",
            constraints: constraints
          )

        cap
      end

      refute Capability.envelope_subset?(declared.(%{}), envelope)
      refute Capability.envelope_subset?(declared.(%{"rate_limit" => 5}), envelope)
      refute Capability.envelope_subset?(declared.(%{"requires_approval" => true}), envelope)

      assert Capability.envelope_subset?(
               declared.(%{"rate_limit" => 5, "requires_approval" => true}),
               envelope
             )

      assert Capability.envelope_subset?(
               declared.(%{rate_limit: 1, requires_approval: true}),
               envelope
             )
    end
  end

  describe "security regression: a second key spelling cannot shadow a parent limit" do
    # FileGuard reads `constraints[:exclude] || constraints["exclude"]`, and the
    # same for `patterns` and `max_depth`. `[]` is truthy, so a child that keeps
    # the parent's string-keyed limit and adds an atom-keyed twin is read
    # through the twin. Checking only that the parent's own key is still there
    # would let that child through.

    test "security regression: an atom-keyed twin cannot empty a string-keyed exclude" do
      parent = %{"exclude" => ["*.secret"]}

      refute Capability.constraints_subset?(%{"exclude" => ["*.secret"], exclude: []}, parent)

      refute Capability.constraints_subset?(
               %{"exclude" => ["*.secret"], exclude: ["*.tmp"]},
               parent
             )

      assert Capability.constraints_subset?(
               %{"exclude" => ["*.secret"], exclude: ["*.secret"]},
               parent
             )
    end

    test "security regression: an atom-keyed twin cannot raise a string-keyed max_depth" do
      parent = %{"max_depth" => 1}

      refute Capability.constraints_subset?(%{"max_depth" => 1, max_depth: 100}, parent)
      # Tightening through the other spelling is still attenuation.
      assert Capability.constraints_subset?(%{"max_depth" => 1, max_depth: 0}, parent)

      # A parent no-op under the atom key does not free that key in the child.
      refute Capability.constraints_subset?(
               %{"max_depth" => 1, max_depth: 100},
               %{"max_depth" => 1, max_depth: nil}
             )
    end

    test "security regression: an atom-keyed twin cannot widen string-keyed patterns" do
      parent = %{"patterns" => ["*.md"]}

      refute Capability.constraints_subset?(%{"patterns" => ["*.md"], patterns: []}, parent)
      refute Capability.constraints_subset?(%{"patterns" => ["*.md"], patterns: ["*"]}, parent)
    end

    test "security regression: a string-keyed twin cannot outgrow an atom-keyed limit" do
      # Either spelling may be the one a reader, or the store's serializer, keeps.
      refute Capability.constraints_subset?(
               %{"rate_limit" => 500, rate_limit: 5},
               %{rate_limit: 5}
             )

      refute Capability.constraints_subset?(%{"max_depth" => nil, max_depth: 1}, %{max_depth: 1})
    end

    test "a capability that carries both spellings is still a subset of itself" do
      both = %{"max_depth" => 1, "exclude" => ["*.secret"], max_depth: 5, exclude: []}
      assert Capability.constraints_subset?(both, both)
    end
  end

  describe "a limit the parent carries under a string key" do
    # The capability store's serializer gives back string keys for the
    # constraints it does not know (`exclude`, `max_depth`, `taint_policy`,
    # ...), while new/1, and so delegate/3, moves the constraints it knows to
    # their atom keys. Every enforcer reads the atom key, so the atom spelling
    # carries a string-keyed limit. Without this an honest delegation of a
    # restored capability would be refused.

    test "may be carried under the atom key instead" do
      assert Capability.constraints_subset?(
               %{taint_policy: :strict},
               %{"taint_policy" => :strict}
             )

      assert Capability.constraints_subset?(
               %{exclude: ["*.secret"]},
               %{"exclude" => ["*.secret"]}
             )

      assert Capability.constraints_subset?(%{max_depth: 2}, %{"max_depth" => 2})
      assert Capability.constraints_subset?(%{max_depth: 1}, %{"max_depth" => 2})
    end

    test "security regression: the atom-keyed stand-in must be at least as strict" do
      refute Capability.constraints_subset?(%{max_depth: 3}, %{"max_depth" => 2})
      refute Capability.constraints_subset?(%{exclude: []}, %{"exclude" => ["*.secret"]})
      refute Capability.constraints_subset?(%{exclude: nil}, %{"exclude" => ["*.secret"]})

      refute Capability.constraints_subset?(
               %{taint_policy: :permissive},
               %{"taint_policy" => :strict}
             )

      # It has to respect the limit under each of the parent's spellings.
      both = %{"max_depth" => 1, max_depth: 5}
      refute Capability.constraints_subset?(%{max_depth: 5}, both)
      assert Capability.constraints_subset?(%{max_depth: 1}, both)
    end

    test "security regression: an unrelated atom key does not stand in for it" do
      refute Capability.constraints_subset?(%{max_size: 2}, %{"max_depth" => 2})
      refute Capability.constraints_subset?(%{rate_limit: 2}, %{"exclude" => ["*.secret"]})
    end
  end

  describe "security regression: a child cannot add an authority-granting constraint" do
    # `constraints.egress` is not a limit. Arbor.Security.EgressGate lets a
    # capability whose `egress` entry covers the request turn an egress `:ask`
    # into `:allow`, and Arbor.Security.authorize_egress/3 consults every
    # capability the principal holds. A key only the child has is therefore not
    # always a restriction: this one widens what its holder may do.

    test "security regression: child-only egress is not a subset" do
      refute Capability.constraints_subset?(%{egress: %{max_tier: :external_provider}}, %{})
      refute Capability.constraints_subset?(%{"egress" => %{"max_tier" => "external_peer"}}, %{})

      refute Capability.constraints_subset?(
               %{egress: %{max_tier: :external_provider}, rate_limit: 1},
               %{rate_limit: 1}
             )
    end

    test "security regression: a twin-spelled egress cannot replace the parent's grant" do
      parent = %{"egress" => %{"max_tier" => "on_premises"}}

      refute Capability.constraints_subset?(
               %{"egress" => %{"max_tier" => "on_premises"}, egress: %{max_tier: :external_peer}},
               parent
             )
    end

    test "security regression: a key that only storage turns into a name cannot be added" do
      # No enforcer reads these keys, but the capability store writes every
      # constraint key back as a string: each is an `egress` grant after a
      # restart.
      for key <- [~c"egress", ["egr", "ess"], URI.parse("egress")] do
        assert to_string(key) == "egress"
        hidden = %{key => %{max_tier: :external_provider}}

        refute Capability.constraints_subset?(hidden, %{})
        refute Capability.constraints_subset?(Map.put(hidden, :rate_limit, 1), %{rate_limit: 1})
      end

      # A parent that already has such a key may hand it on unchanged.
      parent = %{~c"note" => "kept"}
      assert Capability.constraints_subset?(parent, parent)
    end

    test "security regression: a child cannot loosen the taint policy its parent has by default" do
      # taint_policy/1 reads an absent constraint as :permissive, which blocks
      # untrusted control parameters. :audit_only only logs them.
      refute Capability.constraints_subset?(%{taint_policy: :audit_only}, %{})
      refute Capability.constraints_subset?(%{"taint_policy" => "audit_only"}, %{})
      refute Capability.constraints_subset?(%{taint_policy: :unknown}, %{})

      assert Capability.constraints_subset?(%{taint_policy: :permissive}, %{})
      assert Capability.constraints_subset?(%{taint_policy: :strict}, %{})

      # A parent that has it already may hand it on, in either spelling.
      assert Capability.constraints_subset?(
               %{taint_policy: :audit_only},
               %{"taint_policy" => :audit_only}
             )
    end

    test "a child may keep or drop the parent's egress grant, never change it" do
      grant = %{max_tier: :external_provider, destinations: ["api.example.com"]}

      assert Capability.constraints_subset?(%{egress: grant}, %{egress: grant})
      assert Capability.constraints_subset?(%{}, %{egress: grant})

      refute Capability.constraints_subset?(%{egress: %{max_tier: :external_peer}}, %{
               egress: grant
             })
    end
  end

  describe "envelope_subset?/2 (combo)" do
    test "subset URI + subset constraints" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/write/X/**",
          principal_id: "agent_parent",
          constraints: %{rate_limit: 100}
        )

      {:ok, child} =
        Capability.new(
          resource_uri: "arbor://fs/write/X/Y",
          principal_id: "agent_child",
          constraints: %{rate_limit: 50}
        )

      assert Capability.envelope_subset?(child, parent)
    end

    test "URI widens — NOT subset" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/write/X/**",
          principal_id: "agent_parent",
          constraints: %{rate_limit: 100}
        )

      {:ok, child} =
        Capability.new(
          resource_uri: "arbor://fs/write/**",
          principal_id: "agent_child",
          constraints: %{rate_limit: 50}
        )

      refute Capability.envelope_subset?(child, parent)
    end

    test "constraints widen — NOT subset" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/write/X/**",
          principal_id: "agent_parent",
          constraints: %{rate_limit: 100}
        )

      {:ok, child} =
        Capability.new(
          resource_uri: "arbor://fs/write/X/Y",
          principal_id: "agent_child",
          constraints: %{rate_limit: 1_000_000}
        )

      refute Capability.envelope_subset?(child, parent)
    end

    test "security regression: concrete parent URI does not envelope child path" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/write/X",
          principal_id: "agent_parent",
          constraints: %{}
        )

      {:ok, child} =
        Capability.new(
          resource_uri: "arbor://fs/write/X/Y",
          principal_id: "agent_child",
          constraints: %{}
        )

      refute Capability.envelope_subset?(child, parent)
    end
  end

  describe "regression: delegate/3 rejects widening (envelope enforcement)" do
    # Pre-fix, `delegate/3` did `Map.merge(parent.constraints, opts[:constraints])`
    # with opts overriding parent — a delegator could quietly expand
    # rate_limit, max_uses, or any other constraint while still producing a
    # valid-looking signed delegation. The bug was structural: the
    # cryptographic signature chain validated successfully even though the
    # child cap claimed MORE than the parent granted.
    #
    # These tests fail on HEAD~1 (delegate returned {:ok, widened_cap}) and
    # pass on HEAD (delegate returns {:error, :widens_envelope}).

    test "rejects widening rate_limit" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://api/call/openai",
          principal_id: "agent_parent",
          constraints: %{rate_limit: 100}
        )

      result = Capability.delegate(parent, "agent_child", constraints: %{rate_limit: 1000})

      assert {:error, :widens_envelope} = result,
             "delegate/3 must reject attempts to widen parent constraints. " <>
               "Pre-fix this returned {:ok, _} with a silently-expanded rate_limit, " <>
               "leaving the delegation signature valid but the cap envelope broken."
    end

    test "rejects removing requires_approval" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://shell/exec/git",
          principal_id: "agent_parent",
          constraints: %{requires_approval: true}
        )

      result =
        Capability.delegate(parent, "agent_child", constraints: %{requires_approval: false})

      assert {:error, :widens_envelope} = result
    end

    test "allows tightening rate_limit" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://api/call/openai",
          principal_id: "agent_parent",
          constraints: %{rate_limit: 100}
        )

      assert {:ok, child} =
               Capability.delegate(parent, "agent_child", constraints: %{rate_limit: 50})

      assert child.constraints.rate_limit == 50
    end

    test "allows adding a NEW restriction parent didn't impose" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/write/reports/**",
          principal_id: "agent_parent",
          constraints: %{}
        )

      assert {:ok, child} =
               Capability.delegate(parent, "agent_child", constraints: %{rate_limit: 10})

      assert child.constraints.rate_limit == 10
    end

    test "allows no-constraint delegation (inherits parent)" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://api/call/openai",
          principal_id: "agent_parent",
          constraints: %{rate_limit: 100}
        )

      assert {:ok, child} = Capability.delegate(parent, "agent_child")
      assert child.constraints.rate_limit == 100
    end

    test "security regression: rejects adding an egress grant the parent lacks" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/read/docs/**",
          principal_id: "agent_parent",
          constraints: %{rate_limit: 10}
        )

      assert {:error, :widens_envelope} =
               Capability.delegate(parent, "agent_child",
                 constraints: %{egress: %{max_tier: :external_provider}}
               )
    end

    test "security regression: rejects shadowing a string-keyed FileGuard limit" do
      # Capability.new/1 atomizes only the keys Constraint.enforce/3 reads, so
      # a JSON-borne or restored parent holds FileGuard keys as strings.
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/read/docs/**",
          principal_id: "agent_parent",
          constraints: %{"exclude" => ["*.secret"], "max_depth" => 1}
        )

      assert {:error, :widens_envelope} =
               Capability.delegate(parent, "agent_child", constraints: %{exclude: []})

      assert {:error, :widens_envelope} =
               Capability.delegate(parent, "agent_child", constraints: %{max_depth: 50})

      assert {:ok, child} =
               Capability.delegate(parent, "agent_child", constraints: %{max_depth: 0})

      assert child.constraints == %{"exclude" => ["*.secret"], "max_depth" => 1, max_depth: 0}
    end

    test "still delegates a capability whose constraints were restored with string keys" do
      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/read/docs/**",
          principal_id: "agent_parent",
          constraints: %{taint_policy: :strict, max_depth: 2}
        )

      # What the capability store's serializer gives back after a restart: it
      # knows neither of these keys, so both come back as strings.
      restored = %{parent | constraints: %{"taint_policy" => :strict, "max_depth" => 2}}

      assert {:ok, child} = Capability.delegate(restored, "agent_child")

      # new/1 moved taint_policy back to its atom key; max_depth is not one of
      # the keys it knows.
      assert child.constraints == %{"max_depth" => 2, taint_policy: :strict}

      # This is the comparison SystemAuthority makes before it admits the child.
      assert Capability.envelope_subset?(child, restored)
    end

    test "still inherits every kind of parent constraint, and lets the child tighten" do
      constraints = %{
        :rate_limit => 10,
        :requires_approval => false,
        :time_window => %{start_hour: 9, end_hour: 17},
        :allowed_paths => nil,
        :patterns => ["*.md"],
        :exclude => [],
        :max_depth => 3,
        :taint_policy => :strict,
        :egress => %{max_tier: :on_premises},
        "custom" => %{"nested" => [1, 2]}
      }

      {:ok, parent} =
        Capability.new(
          resource_uri: "arbor://fs/read/docs/**",
          principal_id: "agent_parent",
          constraints: constraints
        )

      assert {:ok, child} = Capability.delegate(parent, "agent_child")
      assert child.constraints == parent.constraints

      assert {:ok, tighter} =
               Capability.delegate(parent, "agent_child",
                 constraints: %{
                   rate_limit: 1,
                   requires_approval: true,
                   max_depth: 0,
                   exclude: ["*.secret"],
                   allowed_paths: ["arbor://fs/read/docs/public"]
                 }
               )

      assert tighter.constraints.rate_limit == 1
      assert tighter.constraints.requires_approval == true
      assert tighter.constraints.max_depth == 0
      assert tighter.constraints.exclude == ["*.secret"]
      assert tighter.constraints.allowed_paths == ["arbor://fs/read/docs/public"]
      assert tighter.constraints.patterns == ["*.md"]
    end
  end
end
