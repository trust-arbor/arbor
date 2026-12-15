defmodule Arbor.LLM.OpenCodeZen.CatalogPublicSurfaceTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.LLM.OpenCodeZen
  alias Arbor.LLM.OpenCodeZen.{Admission, Catalog}

  setup do
    previous_path = Application.fetch_env(:arbor_llm, :opencode_zen_admission_path)
    previous_req = Req.default_options()

    path =
      Path.join(
        System.tmp_dir!(),
        "opencode-zen-catalog-#{System.unique_integer([:positive])}.json"
      )

    Application.put_env(:arbor_llm, :opencode_zen_admission_path, path)
    Req.Test.set_req_test_to_shared()
    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)

    on_exit(fn ->
      Req.default_options(previous_req)

      case previous_path do
        {:ok, value} -> Application.put_env(:arbor_llm, :opencode_zen_admission_path, value)
        :error -> Application.delete_env(:arbor_llm, :opencode_zen_admission_path)
      end

      File.rm(path)
    end)

    {:ok, path: path}
  end

  test "load/0 rereads recorded evidence; an unreadable file is empty for display and closed for dispatch",
       %{path: path} do
    first = payload("first-free")
    second = payload("second-free")

    File.write!(path, JSON.encode!(first))
    assert Catalog.load() == Admission.new(first)

    File.write!(path, JSON.encode!(second))
    assert Admission.admitted_ids(Catalog.load()) == ["second-free"]

    File.write!(path, "not json")
    assert Catalog.load() == Admission.new(%{})

    assert OpenCodeZen.admit_model("second-free") ==
             {:error, :opencode_zen_admission_unreadable}
  end

  test "persist/1 writes admission evidence that load/0 rereads", %{path: path} do
    recorded = payload("newly-admitted-free")

    assert Catalog.persist(recorded) == :ok
    assert File.read!(path) == JSON.encode!(recorded) <> "\n"
    assert Catalog.load() == Admission.new(recorded)
  end

  test "persist/1 preserves the unreadable-write error", %{path: path} do
    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)

    assert Catalog.persist(payload("unwritable-free")) ==
             {:error, :opencode_zen_admission_unreadable}
  end

  test "discover/0 reads the relay rather than local evidence and keeps honest request headers",
       %{path: path} do
    File.write!(path, JSON.encode!(payload("local-only-free")))
    observer = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(observer, {:relay_catalog_request, conn.request_path, conn.req_headers})

      Req.Test.json(conn, %{
        "data" => [
          %{"id" => "z-free"},
          %{"id" => "paid"},
          %{"id" => "big-pickle"},
          %{"id" => "a-free"}
        ]
      })
    end)

    assert Catalog.discover() == {:ok, ["a-free", "big-pickle", "z-free"]}
    assert_receive {:relay_catalog_request, "/zen/v1/models", headers}
    assert {"authorization", ""} in headers
    assert {"x-title", "Arbor"} in headers

    assert Enum.any?(headers, fn {key, value} ->
             key == "user-agent" and String.starts_with?(value, "Arbor/")
           end)
  end

  defp payload(id) do
    %{
      "version" => 1,
      "models" => [
        %{
          "id" => id,
          "evidence" => %{"tier1" => %{"passed" => true}}
        }
      ]
    }
  end
end
