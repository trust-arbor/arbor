defmodule Arbor.Memory.RelationshipsTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Memory.{Relationship, Relationships}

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
