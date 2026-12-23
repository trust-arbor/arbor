defmodule Arbor.Historian.AuthorizeQueryStreamScopeSecurityRegressionTest do
  use ExUnit.Case, async: false

  @moduledoc """
  Security regression coverage for the scope of `Arbor.Historian.authorize_query/3`.

  The gate derived its resource from `:category`, else `:stream`, and then ran a
  query that dropped `:stream` and read the all-agents `global` stream. A caller
  authorized for its own stream, or for one narrow stream, was served `global`.

  The caller's stream, another agent's stream and `global` hold distinguishable
  events here, and every test asserts on the entries that come back (or on the
  refusal), not only on the authorization decision.

  `authorize_causality_chain/4` uses the same gate and is covered here as well.

  Tests named "security regression" fail without the fix. The others pin
  behaviour the fix must keep.
  """

  @moduletag :fast

  alias Arbor.Historian
  alias Arbor.Historian.TestHelpers
  alias Arbor.Persistence.EventLog.ETS, as: PersistenceETS

  @parent "arbor://historian/query"
  @caller "agent_scope_caller"
  @own_stream "agent:agent_scope_caller"
  @other_stream "agent:agent_scope_other"
  @narrow_stream "shell:execution"
  @shared_source "arbor://test/shared"
  @shared_correlation "corr_shared"

  defmodule Grants do
    @moduledoc false
    # The capability authority behind the Authorizer port, reduced to the two
    # rules the facade relies on. One principal holds a list of exact
    # capability URIs.
    #
    #   * An exact capability covers one resource, compared by path segments as
    #     the product matcher (`CapabilityUri.capability_match?/2`) does: a
    #     trailing "/" names the same resource, an inner empty segment names
    #     none.
    #   * The self-scoped rule lets the canonical parent cover a child resource
    #     of the principal itself. It does not look at which child, so the
    #     facade alone decides when a stream is the caller's own.
    @behaviour Arbor.Historian.Contracts.Authorizer

    @impl true
    def authorize(principal, resource, action, opts) do
      observe({:authorize, principal, resource, action, opts})
      decide(held?(principal, resource))
    end

    @impl true
    def authorize_self_scoped(principal, resource, owner, parent, action, opts) do
      observe({:authorize_self_scoped, principal, resource, owner, parent, action, opts})

      decide(
        held?(principal, resource) or
          (principal == owner and child?(parent, resource) and held?(principal, parent))
      )
    end

    defp decide(true), do: {:ok, :authorized}
    defp decide(false), do: {:error, :no_capability}

    defp held?(principal, resource) do
      %{principal: holder, grants: grants} = state()

      case segments(resource) do
        :invalid -> false
        wanted -> principal == holder and Enum.any?(grants, &(segments(&1) == wanted))
      end
    end

    defp child?(parent, resource) do
      case {segments(parent), segments(resource)} do
        {parent_segments, resource_segments}
        when is_list(parent_segments) and is_list(resource_segments) ->
          length(resource_segments) > length(parent_segments) and
            List.starts_with?(resource_segments, parent_segments)

        _ ->
          false
      end
    end

    defp segments("arbor://" <> rest) do
      raw = String.split(rest, "/")
      {body, last} = Enum.split(raw, -1)

      cond do
        "" in body -> :invalid
        last == [""] -> body
        true -> raw
      end
    end

    defp segments(_uri), do: :invalid

    defp observe(call), do: send(state().test, {:authorizer, call})
    defp state, do: Application.fetch_env!(:arbor_historian, :stream_scope_grants)
  end

  defmodule Pending do
    @moduledoc false
    @behaviour Arbor.Historian.Contracts.Authorizer

    @impl true
    def authorize(_principal, _resource, _action, _opts),
      do: {:ok, :pending_approval, "prop_stream_scope"}

    @impl true
    def authorize_self_scoped(_principal, _resource, _owner, _parent, _action, _opts),
      do: {:ok, :pending_approval, "prop_stream_scope"}
  end

  defmodule PendingSecurity do
    @moduledoc false
    # A person has to confirm security entries and nothing else.
    @behaviour Arbor.Historian.Contracts.Authorizer

    @impl true
    def authorize(_principal, "arbor://historian/query/security", _action, _opts),
      do: {:ok, :pending_approval, "prop_security"}

    def authorize(_principal, _resource, _action, _opts), do: {:ok, :authorized}

    @impl true
    def authorize_self_scoped(principal, resource, _owner, _parent, action, opts),
      do: authorize(principal, resource, action, opts)
  end

  setup do
    # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
    ctx = TestHelpers.start_test_historian(:"stream_scope_#{System.unique_integer([:positive])}")

    keys = [:durable_event_log_target, :authorizer, :stream_scope_grants]
    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_historian, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_historian, key, value)
        {key, :error} -> Application.delete_env(:arbor_historian, key)
      end)
    end)

    Application.put_env(:arbor_historian, :durable_event_log_target, %{
      name: ctx.event_log,
      backend: PersistenceETS,
      opts: []
    })

    Application.put_env(:arbor_historian, :authorizer, Grants)

    # What trust policy mints for an agent that discovers the query tool.
    hold([@parent])

    # Every stream has an `agent_started` event with the same source and
    # correlation id, so a filtered scan of the wrong stream still matches.
    for {stream, signal_id, opts} <- [
          {@own_stream, "sig_own_started", shared(type: :agent_started)},
          {@own_stream, "sig_own_done", [type: :task_completed]},
          {@other_stream, "sig_other_started", shared(type: :agent_started)},
          {@other_stream, "sig_other_secret", [category: :security, type: :authorization]},
          {"global", "sig_global_started", shared(type: :agent_started)},
          {"global", "sig_global_secret", [category: :security, type: :authorization]},
          {@narrow_stream, "sig_narrow_started", shared(type: :agent_started)},
          {@narrow_stream, "sig_narrow_done", [type: :task_completed]}
        ] do
      event = TestHelpers.build_event([id: signal_id] ++ opts)
      :ok = TestHelpers.insert_event_into(ctx, stream, event)
    end

    %{ctx: ctx}
  end

  describe "the stream that was authorized is the stream that is read" do
    test "security regression: a capability covering only the caller's own stream returns only that stream" do
      result = Historian.authorize_query(@caller, stream: @own_stream)

      assert served(result) == {:served, ["sig_own_done", "sig_own_started"]}
      assert streams_served(result) == [@own_stream]

      # The gate asked, once, about the stream that was then read.
      assert_received {:authorizer,
                       {:authorize_self_scoped, @caller,
                        "arbor://historian/query/" <> @own_stream, @caller, @parent, :query,
                        _opts}}

      refute_received {:authorizer, _}
    end

    test "security regression: a :type filter scans the authorized stream, not global" do
      result = Historian.authorize_query(@caller, stream: @own_stream, type: :agent_started)

      assert served(result) == {:served, ["sig_own_started"]}
      assert streams_served(result) == [@own_stream]
    end

    test "security regression: every post-filter is applied to the authorized stream only" do
      now = DateTime.utc_now()
      window = [from: DateTime.add(now, -3600, :second), to: DateTime.add(now, 3600, :second)]

      for filter <- [
            [source: @shared_source],
            [correlation_id: @shared_correlation],
            window,
            [type: :agent_started, source: @shared_source, correlation_id: @shared_correlation],
            [type: :agent_started] ++ window,
            [limit: 1],
            [limit: 1, type: :agent_started],
            [from: 0, limit: 5],
            [max_scan: 50, source: @shared_source]
          ] do
        result = Historian.authorize_query(@caller, [stream: @own_stream] ++ filter)

        assert {filter, streams_served(result)} == {filter, [@own_stream]}
      end
    end

    test "security regression: an explicit grant on one narrow stream reads that stream, never global" do
      hold(["arbor://historian/query/" <> @narrow_stream])

      result = Historian.authorize_query(@caller, stream: @narrow_stream)
      assert served(result) == {:served, ["sig_narrow_done", "sig_narrow_started"]}
      assert streams_served(result) == [@narrow_stream]

      filtered = Historian.authorize_query(@caller, stream: @narrow_stream, type: :agent_started)
      assert served(filtered) == {:served, ["sig_narrow_started"]}

      assert_received {:authorizer,
                       {:authorize, @caller, "arbor://historian/query/" <> @narrow_stream, :query,
                        _opts}}

      # The narrow grant is not the minted parent: it opens no agent stream.
      assert Historian.authorize_query(@caller, stream: @own_stream) ==
               {:error, {:unauthorized, :no_capability}}
    end

    test "security regression: a stream named like the default resource is read as that stream" do
      hold(["arbor://historian/query/general"])

      assert served(Historian.authorize_query(@caller, stream: "general")) == {:served, []}

      assert served(Historian.authorize_query(@caller, stream: "general", type: :agent_started)) ==
               {:served, []}
    end

    # Held before the fix as well: reading the named stream must not widen what
    # the minted parent opens.
    test "security gate: the parent alone opens no other agent, global or category scope" do
      for query_opts <- [
            [stream: @other_stream],
            [stream: @other_stream, type: :agent_started],
            [stream: @own_stream <> "x"],
            [stream: @own_stream <> ":x"],
            [stream: String.upcase(@own_stream)],
            [stream: @narrow_stream],
            [stream: "global"],
            [stream: "general"],
            [],
            [type: :agent_started],
            [category: :security],
            [category: :activity]
          ] do
        assert {query_opts, served(Historian.authorize_query(@caller, query_opts))} ==
                 {query_opts, {:error, {:unauthorized, :no_capability}}}
      end
    end

    test "security regression: a category grant reads that category of global and opens no stream" do
      hold(["arbor://historian/query/security"])

      assert served(Historian.authorize_query(@caller, category: :security)) ==
               {:served, ["sig_global_secret"]}

      assert_received {:authorizer,
                       {:authorize, @caller, "arbor://historian/query/security", :query, _opts}}

      for stream <- [@own_stream, @other_stream] do
        assert {stream, served(Historian.authorize_query(@caller, stream: stream))} ==
                 {stream, {:error, {:unauthorized, :no_capability}}}
      end

      # A stream literally named like the category is read as that stream.
      assert served(Historian.authorize_query(@caller, stream: "security")) == {:served, []}
    end

    test "security regression: a category named like the caller's own stream is not self-scoped" do
      # Its resource is spelled like the own-stream resource, but the read is a
      # category of global, so the minted parent must not cover it.
      category = :"agent:agent_scope_caller"
      assert Atom.to_string(category) == @own_stream

      assert served(Historian.authorize_query(@caller, category: category)) ==
               {:error, {:unauthorized, :no_capability}}

      assert_received {:authorizer,
                       {:authorize, @caller, "arbor://historian/query/" <> @own_stream, :query,
                        _opts}}

      refute_received {:authorizer, _}
    end

    test "the general grant still reads global when no scope is named" do
      hold(["arbor://historian/query/general"])

      assert served(Historian.authorize_query(@caller, [])) ==
               {:served, ["sig_global_secret", "sig_global_started"]}

      assert served(Historian.authorize_query(@caller, type: :agent_started)) ==
               {:served, ["sig_global_started"]}
    end

    test "the call's capability scope still reaches the authorizer" do
      assert {:ok, _entries} =
               Historian.authorize_query(@caller, [stream: @own_stream],
                 session_id: "sess_scope",
                 task_id: "task_scope",
                 trace_id: "trace_scope"
               )

      assert_received {:authorizer,
                       {:authorize_self_scoped, @caller, _, @caller, @parent, :query, opts}}

      assert Enum.sort(opts) == [
               session_id: "sess_scope",
               task_id: "task_scope",
               trace_id: "trace_scope",
               verify_identity: false
             ]
    end

    test "a pending approval serves no entries" do
      Application.put_env(:arbor_historian, :authorizer, Pending)

      for query_opts <- [[stream: @own_stream], [category: :security], []] do
        assert Historian.authorize_query(@caller, query_opts) ==
                 {:ok, :pending_approval, "prop_stream_scope"}
      end
    end
  end

  describe "a scope that cannot be authorized as written is refused" do
    test "security regression: stream plus category is refused before any authorization" do
      # Each grant alone would authorize one half of the combined query.
      hold([@parent, "arbor://historian/query/activity"])

      for query_opts <- [
            [stream: @own_stream, category: :activity],
            [category: :activity, stream: @own_stream],
            [stream: @other_stream, category: :activity],
            [stream: @own_stream, category: :activity, type: :agent_started],
            [stream: @own_stream, category: nil],
            [stream: nil, category: :activity]
          ] do
        assert_refused(query_opts, :stream_and_category)
      end

      refute_received {:authorizer, _}
    end

    test "security regression: an empty or nil stream is never the parent resource or the global stream" do
      for stream <- [nil, ""], filter <- [[], [type: :agent_started], [limit: 1]] do
        assert_refused([stream: stream] ++ filter, :invalid_stream)
      end

      refute_received {:authorizer, _}
    end

    test "security regression: a stream id that URI parsing would rename is refused", %{ctx: ctx} do
      # `x/` parses to the resource of `x`, so a grant on the caller's stream
      # would authorize a read of a different stream.
      renamed = @own_stream <> "/"

      :ok =
        TestHelpers.insert_event_into(ctx, renamed, TestHelpers.build_event(id: "sig_renamed"))

      hold([@parent, "arbor://historian/query/" <> @own_stream])

      for stream <- [renamed, "/" <> @own_stream, "agent:a//b", "/", "//"] do
        assert_refused([stream: stream], :invalid_stream)
      end

      refute_received {:authorizer, _}
    end

    test "security regression: a stream that is not a binary is refused before authorization" do
      hold([@parent, "arbor://historian/query/global"])

      for stream <- [:global, ~c"global", ["global"], 42, %{}, {:stream, "global"}] do
        assert_refused([stream: stream], :invalid_stream)
      end

      refute_received {:authorizer, _}
    end

    test "security regression: a nil or empty category is never the parent resource or an unfiltered global read" do
      for category <- [nil, :"", ""], filter <- [[], [type: :agent_started]] do
        assert_refused([category: category] ++ filter, :invalid_category)
      end

      refute_received {:authorizer, _}
    end

    test "security regression: a category that is not a plain atom is refused before authorization" do
      hold([@parent, "arbor://historian/query/security"])

      for category <- ["security", :"security/", :"/security", ~c"security", 7, [:security]] do
        assert_refused([category: category], :invalid_category)
      end

      refute_received {:authorizer, _}
    end

    test "security regression: options that are not a keyword list are refused before authorization" do
      # With this grant an ignored string-keyed stream would be served global.
      hold([@parent, "arbor://historian/query/general"])

      for query_opts <- [
            [{"stream", @own_stream}],
            [{"category", "security"}],
            [{:limit, 5}, {"stream", @own_stream}],
            %{stream: @own_stream},
            %{"stream" => @own_stream},
            [:stream],
            "stream",
            nil
          ] do
        assert_refused(query_opts, :invalid_options)
      end

      refute_received {:authorizer, _}
    end

    test "security regression: duplicate scope keys cannot split the authorization from the read" do
      hold([@parent, "arbor://historian/query/activity"])

      # Authorized for `activity`; the last duplicate used to become the filter.
      categories = [{:category, :activity}, {:category, :security}]

      assert served(Historian.authorize_query(@caller, categories)) ==
               {:served, ["sig_global_started"]}

      assert_received {:authorizer,
                       {:authorize, @caller, "arbor://historian/query/activity", :query, _opts}}

      streams = [{:stream, @own_stream}, {:stream, @other_stream}]
      result = Historian.authorize_query(@caller, streams)

      assert served(result) == {:served, ["sig_own_done", "sig_own_started"]}
      assert streams_served(result) == [@own_stream]
    end
  end

  describe "a causality chain" do
    # `sig_denial` is the only link between `sig_request` and `sig_retry`.
    setup %{ctx: ctx} do
      for {signal_id, opts} <- [
            {"sig_request", []},
            {"sig_denial", [category: :security, type: :authorization, cause_id: "sig_request"]},
            {"sig_retry", [cause_id: "sig_denial"]},
            {"sig_note", [type: :task_completed, cause_id: "sig_request"]}
          ] do
        event = TestHelpers.build_event([id: signal_id] ++ opts)
        :ok = TestHelpers.insert_event_into(ctx, "global", event)
      end

      :ok
    end

    test "needs the grant that a query without a scope needs" do
      hold([@parent, @parent <> "/security", @parent <> "/" <> @own_stream])

      assert chain("sig_request") == {:error, {:unauthorized, :no_capability}}
      assert_received {:authorizer, {:authorize, @caller, @parent <> "/general", :query, _opts}}
      refute_received {:authorizer, _}
    end

    test "is followed as if security entries did not exist, without the grant for them" do
      hold([@parent <> "/general"])

      assert chain("sig_request") == {:served, ["sig_note", "sig_request"]}
      assert chain("sig_retry") == {:served, ["sig_retry"]}
      assert chain("sig_denial") == {:served, ["sig_retry"]}
    end

    test "is complete with the grant for security entries" do
      hold([@parent <> "/general", @parent <> "/security"])

      assert chain("sig_request") ==
               {:served, ["sig_denial", "sig_note", "sig_request", "sig_retry"]}

      assert chain("sig_retry") == {:served, ["sig_denial", "sig_request", "sig_retry"]}
    end

    test "asks about security entries only if it has some" do
      Application.put_env(:arbor_historian, :authorizer, PendingSecurity)

      assert chain("sig_global_started") == {:served, ["sig_global_started"]}
      assert chain("sig_request") == {:ok, :pending_approval, "prop_security"}

      Application.put_env(:arbor_historian, :authorizer, Pending)
      assert chain("sig_request") == {:ok, :pending_approval, "prop_stream_scope"}
    end

    test "passes the scope of the call to both questions" do
      hold([@parent <> "/general", @parent <> "/security"])
      Historian.authorize_causality_chain(@caller, "sig_request", [], session_id: "sess_scope")

      for name <- ["general", "security"] do
        resource = @parent <> "/" <> name
        assert_received {:authorizer, {:authorize, @caller, ^resource, :query, opts}}
        assert opts[:session_id] == "sess_scope"
      end
    end
  end

  describe "the ungated query/1 a trusted host calls" do
    test "security regression: it reads the named stream and never widens an unusable one to global" do
      assert served(Historian.query(stream: @own_stream)) ==
               {:served, ["sig_own_done", "sig_own_started"]}

      assert served(Historian.query(stream: @own_stream, type: :agent_started)) ==
               {:served, ["sig_own_started"]}

      # A trusted host may narrow one stream by category.
      assert served(Historian.query(stream: @other_stream, category: :security)) ==
               {:served, ["sig_other_secret"]}

      for stream <- [nil, "", :global, 42], filter <- [[], [type: :agent_started]] do
        query_opts = [stream: stream] ++ filter

        assert {query_opts, served(Historian.query(query_opts))} ==
                 {query_opts, {:error, {:invalid_query_options, :invalid_stream}}}
      end

      # No stream named: the global stream, as before.
      assert served(Historian.query([])) == {:served, ["sig_global_secret", "sig_global_started"]}
    end
  end

  # Compared with the options attached, so a failure names the input and shows
  # what was served in place of the refusal.
  defp assert_refused(query_opts, reason) do
    assert {query_opts, served(Historian.authorize_query(@caller, query_opts))} ==
             {query_opts, {:error, {:invalid_query_options, reason}}}
  end

  defp chain(signal_id), do: served(Historian.authorize_causality_chain(@caller, signal_id))

  # A successful read reduced to its signal ids; anything else unchanged.
  defp served({:ok, entries}) when is_list(entries), do: {:served, signal_ids(entries)}
  defp served(other), do: other

  defp streams_served({:ok, entries}) when is_list(entries),
    do: entries |> Enum.map(& &1.stream_id) |> Enum.uniq()

  defp streams_served(other), do: other

  defp hold(grants) do
    Application.put_env(:arbor_historian, :stream_scope_grants, %{
      test: self(),
      principal: @caller,
      grants: grants
    })
  end

  defp shared(opts), do: [source: @shared_source, correlation_id: @shared_correlation] ++ opts

  defp signal_ids(entries), do: entries |> Enum.map(& &1.signal_id) |> Enum.sort()
end
