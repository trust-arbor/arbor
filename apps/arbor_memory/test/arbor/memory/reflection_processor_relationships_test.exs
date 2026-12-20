defmodule Arbor.Memory.ReflectionProcessorRelationshipsTest do
  use Arbor.Persistence.DatabaseCase, async: false

  alias Arbor.Memory.{ReflectionProcessor, Relationship, Relationships}

  @moduletag :database

  setup do
    agent_id = "test_agent_#{:rand.uniform(100_000)}"
    {:ok, agent_id: agent_id}
  end

  describe "process_relationships/2" do
    test "creates new relationship", %{agent_id: agent_id} do
      ReflectionProcessor.process_relationships(agent_id, [
        %{
          "name" => "TestPerson",
          "dynamic" => "Collaborative partnership",
          "observation" => "Worked together on tests",
          "tone" => "joy"
        }
      ])

      {:ok, rel} = Relationships.get_relationship_by_name(agent_id, "TestPerson")
      assert %Relationship{} = rel
      assert rel.name == "TestPerson"
      assert rel.relationship_dynamic == "Collaborative partnership"

      assert [%{summary: "Worked together on tests", emotional_markers: [:joy]}] =
               rel.key_moments
    end

    test "updates existing relationship", %{agent_id: agent_id} do
      rel = Relationship.new("ExistingPerson")
      {:ok, _} = Relationships.save_relationship(agent_id, rel)

      ReflectionProcessor.process_relationships(agent_id, [
        %{
          "name" => "ExistingPerson",
          "dynamic" => "Updated dynamic",
          "observation" => "New observation"
        }
      ])

      {:ok, updated} = Relationships.get_relationship_by_name(agent_id, "ExistingPerson")
      assert updated.name == "ExistingPerson"
      assert updated.relationship_dynamic == "Updated dynamic"
      assert [%{summary: "New observation"}] = updated.key_moments
    end
  end
end
