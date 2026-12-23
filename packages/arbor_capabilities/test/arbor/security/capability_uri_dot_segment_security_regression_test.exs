defmodule Arbor.Security.CapabilityUriDotSegmentSecurityRegressionTest do
  @moduledoc """
  Security regression: a capability URI must not carry a `.` or `..` segment,
  written plainly or in disguise.

  `CapabilityUri.parse/1` treated every segment as an opaque name. The only
  traversal check was an exact `".."` comparison inside the two capability
  matchers, so `..;x`, `%2e%2e` or `%252e%252e` was an ordinary child of a
  wildcard grant, although any consumer that drops `;` parameters or
  percent-decodes turns it into `..`. An exact `.` was accepted everywhere.

  The parser now refuses them, so every caller of it does. The gate is asserted
  through `Arbor.Security.authorize/4` as well as on the parser itself.
  """

  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression

  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Security
  alias Arbor.Security.UriRegistry

  # Each of these is "." or ".." after dropping parameters and decoding escapes,
  # in some order and some number of times.
  @disguised [
    # parameters
    "..;",
    "..;x",
    "..;a=1;b=2",
    ".;",
    # percent-encoding, in either hex case
    "%2e%2e",
    "%2E%2e",
    ".%2e",
    "%2e.",
    "%2e",
    # both, including an encoded semicolon
    "%2E%2E;",
    "%2e%2e;x",
    "%2e%2e%3b",
    "..%3Bx",
    ".%3b",
    # nested encoding, including escapes whose own hex digits are encoded
    "%252e%252e",
    ".%25252e",
    "%252e%252e%253bx",
    "%%32%65%%32%65",
    "%2%65."
  ]

  @legitimate [
    "my..file",
    "..hidden",
    "...",
    ".hidden",
    ".env",
    "version.1.0",
    "file;draft",
    "foo.bar;meta=1",
    "..cache;x",
    # escapes that decode to an ordinary name
    "report%20final",
    "%2ehidden",
    "%2e%2ecache",
    "a%2e%2eb",
    "%25",
    # malformed escapes, and escapes that decode to invalid UTF-8
    "100%",
    "%",
    "%2",
    "%zz",
    "..%",
    ".%zz",
    "%ff%fe",
    # net/http resources hold a whole percent-encoded URL in one segment
    "https%3A%2F%2Fexample.com%2Fdocs%2F..%2Fguide"
  ]

  setup do
    {:ok, agent_id: "agent_dot_segment_#{System.unique_integer([:positive])}"}
  end

  defp grant(agent_id, resource) do
    {:ok, capability} = Security.grant_fixture(principal: agent_id, resource: resource)
    on_exit(fn -> Security.revoke_fixture(capability.id) end)
    capability
  end

  describe "security regression: CapabilityUri.parse/1" do
    test "security regression: disguised dot segments are refused in every position" do
      for segment <- @disguised,
          uri <- [
            "arbor://fs/read/#{segment}",
            "arbor://fs/read/docs/#{segment}/secret",
            "arbor://fs/read/docs/#{segment}/**"
          ] do
        assert {uri, {:error, :traversal_segment}} == {uri, CapabilityUri.parse(uri)}
        refute CapabilityUri.valid?(uri)
      end
    end

    test "security regression: exact dot segments are refused by the parser itself" do
      for uri <- [
            "arbor://fs/read/.",
            "arbor://fs/read/./docs",
            "arbor://fs/read/docs/./**",
            "arbor://fs/read/..",
            "arbor://fs/read/docs/../secret",
            "arbor://fs/read/docs/../**"
          ] do
        assert {uri, {:error, :traversal_segment}} == {uri, CapabilityUri.parse(uri)}
      end
    end

    test "security regression: encoding deeper than the decoder follows is refused, not admitted" do
      # "%2e%2e" with its percent signs re-encoded `depth` times.
      for depth <- 0..40 do
        percent = "%" <> String.duplicate("25", depth)

        assert {depth, {:error, :traversal_segment}} ==
                 {depth, CapabilityUri.parse("arbor://fs/read/#{percent}2e#{percent}2e")}
      end
    end

    @tag timeout: 20_000
    test "security regression: decoding work is bounded for a deeply nested escape" do
      # One level comes off per pass, so an unbounded fixpoint would need
      # 200_000 passes over this segment.
      nested = "%" <> String.duplicate("25", 200_000)

      assert {:error, :traversal_segment} = CapabilityUri.parse("arbor://fs/read/#{nested}2e")
      assert {:ok, _} = CapabilityUri.parse("arbor://fs/read/name#{nested}2e")
    end

    test "legitimate names still parse and stay in the segment list unchanged" do
      for segment <- @legitimate do
        uri = "arbor://fs/read/docs/#{segment}"

        assert {:ok, %CapabilityUri{segments: ["fs", "read", "docs", ^segment]} = parsed} =
                 CapabilityUri.parse(uri)

        assert CapabilityUri.canonical(parsed) == uri
      end
    end
  end

  describe "security regression: callers of the parser" do
    test "security regression: no matcher lets a covering pattern match a disguised segment" do
      for segment <- @disguised do
        uri = "arbor://fs/read/docs/#{segment}/secret"

        for pattern <- ["arbor://fs/read/docs/**", "arbor://fs/**", "arbor://**"] do
          refute CapabilityUri.capability_match?(pattern, uri), "#{pattern} matched #{uri}"
          refute CapabilityUri.capability_subset?(uri, pattern), "#{pattern} contained #{uri}"
          refute CapabilityUri.prefix_match?(pattern, uri), "#{pattern} prefixed #{uri}"
        end
      end
    end

    test "security regression: the registry and the grant path refuse them",
         %{agent_id: agent_id} do
      for segment <- ["." | @disguised] do
        uri = "arbor://fs/read/docs/#{segment}/**"

        assert {:error, {:invalid_uri, :traversal_segment}} = UriRegistry.validate(uri)
        refute UriRegistry.registered?(uri)

        assert {:error, {:invalid_resource_uri, ^uri}} =
                 Security.grant_fixture(principal: agent_id, resource: uri)
      end
    end
  end

  describe "security regression: Security.authorize/4 under a covering wildcard grant" do
    # `memory/read` has no filesystem layer behind the matcher, so the parser is
    # the only thing standing between the grant and the disguised segment there.
    for grant <- ["arbor://fs/read/docs/**", "arbor://fs/**", "arbor://memory/read/**"] do
      test "security regression: #{grant} does not authorize a disguised dot segment",
           %{agent_id: agent_id} do
        grant(agent_id, unquote(grant))

        base =
          if unquote(grant) == "arbor://memory/read/**",
            do: "arbor://memory/read/docs",
            else: "arbor://fs/read/docs"

        # Positive control: the grant is live and covers ordinary children.
        for name <- ["notes.txt", "my..file", "..hidden", "file;draft"] do
          assert {:ok, :authorized} = Security.authorize(agent_id, "#{base}/#{name}")
        end

        for segment <- @disguised, uri <- ["#{base}/#{segment}", "#{base}/#{segment}/secret"] do
          assert {uri, {:error, {:uri_rejected, {:invalid_uri, :traversal_segment}}}} ==
                   {uri, Security.authorize(agent_id, uri)}
        end
      end
    end

    # SafePath already refuses the percent-encoded spellings on this route, but
    # not the parameter ones.
    test "security regression: a file_path that spells a disguised segment is refused",
         %{agent_id: agent_id} do
      grant(agent_id, "arbor://fs/read/docs/**")

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://fs/read", :execute, file_path: "/docs/a.txt")

      for path <- ["/docs/..;x/secret", "/docs/.;"] do
        result = Security.authorize(agent_id, "arbor://fs/read", :execute, file_path: path)

        assert {path, {:error, {:uri_rejected, {:invalid_uri, :traversal_segment}}}} ==
                 {path, result}
      end
    end
  end
end
