defmodule Arbor.Memory.RelationshipsTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Memory.{Relationship, Relationships}

  @retired_root [
    get_relationship: 2,
    get_relationship_by_name: 2,
    get_primary_relationship: 1,
    save_relationship: 2,
    add_moment: 3,
    add_moment: 4,
    list_relationships: 1,
    list_relationships: 2
  ]

  test "generic relationship operations have no root or SessionOps aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)
    assert Code.ensure_loaded?(Arbor.Memory.SessionOps)
    assert Code.ensure_loaded?(Relationships)

    for {function, arity} <- @retired_root do
      refute function_exported?(Arbor.Memory, function, arity)
      refute function_exported?(Arbor.Memory.SessionOps, function, arity)
    end

    for {function, arity} <- [
          get_relationship_by_name: 2,
          save_relationship: 2,
          add_moment: 4,
          list_relationships: 2
        ] do
      assert function_exported?(Relationships, function, arity)
    end
  end

  test "compiled reflection integration imports the relationship owner" do
    consumer = Arbor.Memory.ReflectionProcessor.Integrations
    Code.ensure_loaded!(consumer)
    beam_path = :code.which(consumer)
    assert is_list(beam_path), "no BEAM for #{inspect(consumer)}"

    assert {:ok, {^consumer, [{:imports, imports}]}} =
             :beam_lib.chunks(beam_path, [:imports])

    for {function, arity} <- @retired_root do
      refute {Arbor.Memory, function, arity} in imports
      refute {Arbor.Memory.SessionOps, function, arity} in imports
    end

    assert {Relationships, :get_relationship_by_name, 2} in imports
    assert {Relationships, :save_relationship, 2} in imports
    assert {Relationships, :add_moment, 4} in imports
  end

  test "constructs the existing stored relationship value with the same options" do
    relationship =
      Relationships.new("Alex",
        preferred_name: "Al",
        relationship_dynamic: "colleague",
        salience: 0.8
      )

    assert %Relationship{} = relationship
    assert relationship.name == "Alex"
    assert relationship.preferred_name == "Al"
    assert relationship.relationship_dynamic == "colleague"
    assert relationship.salience == 0.8
    assert is_binary(relationship.id)
    assert %DateTime{} = relationship.first_encountered
  end

  test "full and brief summaries preserve the stored value's formatting" do
    relationship =
      Relationships.new("Alex",
        preferred_name: "Al",
        relationship_dynamic: "colleague"
      )

    assert Relationships.summarize(relationship) == Relationship.summarize(relationship)

    assert Relationships.summarize(relationship, :brief) ==
             Relationship.summarize(relationship, :brief)

    assert Relationships.summarize(relationship) =~ "## Primary Collaborator: Al"
    assert Relationships.summarize(relationship, :brief) == "Al. colleague"
  end
end
