defmodule Arbor.Web.Endpoint do
  @moduledoc """
  Macro for Phoenix endpoint boilerplate shared across Arbor dashboards.

  Configures LiveView socket, static file serving, session management,
  telemetry, and standard plugs.

  ## Usage

      defmodule MyApp.Endpoint do
        use Arbor.Web.Endpoint, otp_app: :my_app
      end

  ## Options

    * `:otp_app` - The OTP application name (required)
    * `:session_key` - Session cookie key (default: "_arbor_\#{otp_app}_key")
    * `:session_salt` - Session signing salt (default: "arbor_\#{otp_app}")
    * `:encryption_salt` - Session encryption salt
      (default: "arbor_\#{otp_app}_encryption")
    * `:same_site` - SameSite attribute of the session cookie (default: "Lax").
      "Strict" breaks a login that comes back from another site.
    * `:secure` - `true` keeps the session cookie off plain HTTP (default: only
      when the request itself arrived over HTTPS)
    * `:max_age` - Seconds a browser keeps the session cookie (default: until it
      is closed)
    * `:static_from` - Static file source (default: `{otp_app, "priv/static"}`)
    * `:static_only` - Allowed static file patterns (default: standard web assets)
    * `:check_host` - `{module, function, args}` that answers, for each request,
      whether its Host must pass `Arbor.Web.LoopbackHost`. Set it on any surface
      that can run without requiring a login; without it every Host is served.

  ## Session options at runtime

  `:session_options` in the endpoint's own configuration overrides these, under
  the names `Plug.Session` gives them. A release that learns at boot that TLS
  ends in front of it sets:

      config :my_app, MyApp.Endpoint, session_options: [secure: true]
  """

  defmacro __using__(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)

    # `:secure` stays out unless given: Plug sets it by itself on an HTTPS
    # request, and an explicit `false` would turn that off.
    session_options =
      [
        store: :cookie,
        key: Keyword.get(opts, :session_key, "_arbor_#{otp_app}_key"),
        signing_salt: Keyword.get(opts, :session_salt, "arbor_#{otp_app}"),
        encryption_salt: Keyword.get(opts, :encryption_salt, "arbor_#{otp_app}_encryption"),
        same_site: Keyword.get(opts, :same_site, "Lax")
      ] ++ Keyword.take(opts, [:secure, :max_age])

    static_from =
      Keyword.get_lazy(opts, :static_from, fn ->
        {otp_app, "priv/static"}
      end)

    static_only =
      Keyword.get(
        opts,
        :static_only,
        ~w(assets fonts images css js favicon.ico robots.txt arbor_web.css arbor_web.js)
      )

    quote do
      use Phoenix.Endpoint, otp_app: unquote(otp_app)
      @before_compile Arbor.Web.Endpoint
      @arbor_web_check_host unquote(Keyword.get(opts, :check_host))

      # The one definition of the session cookie, for the browser pipeline that
      # writes it and the LiveView socket that reads it.
      @doc false
      def session_options,
        do: Keyword.merge(unquote(session_options), config(:session_options, []))

      # LiveView socket. It carries the session, so a page need not contain what
      # only its LiveView should know, and a `live_socket_id` in it names the
      # socket for a logout to close. LiveView turns away a socket without a
      # valid session cookie and the CSRF token of its page.
      socket("/live", Phoenix.LiveView.Socket,
        websocket: [
          connect_info: [
            :peer_data,
            :x_headers,
            :uri,
            session: {__MODULE__, :session_options, []}
          ]
        ]
      )

      # Dependency clients precede app assets so another static tree cannot
      # shadow the installed server's browser protocol implementation.
      plug(Plug.Static,
        at: "/assets/phoenix",
        from: {:phoenix, "priv/static"},
        gzip: false,
        only: ~w(phoenix.mjs),
        cache_control_for_etags: "public, max-age=0, must-revalidate",
        cache_control_for_vsn_requests: "public, max-age=0, must-revalidate"
      )

      plug(Plug.Static,
        at: "/assets/phoenix_live_view",
        from: {:phoenix_live_view, "priv/static"},
        gzip: false,
        only: ~w(phoenix_live_view.esm.js),
        cache_control_for_etags: "public, max-age=0, must-revalidate",
        cache_control_for_vsn_requests: "public, max-age=0, must-revalidate"
      )

      # Static files
      plug(Plug.Static,
        at: "/",
        from: unquote(static_from),
        gzip: false,
        only: unquote(static_only)
      )

      # Also serve arbor_web shared static assets
      plug(Plug.Static,
        at: "/assets",
        from: {:arbor_web, "priv/static"},
        gzip: false,
        only: ~w(arbor_web.css arbor_web.js)
      )

      # Code reloading in dev (use config check to avoid macro hygiene issues)
      if Application.compile_env(
           unquote(otp_app),
           [__MODULE__, :code_reloader],
           false
         ) do
        plug(Phoenix.CodeReloader)
      end

      plug(Plug.RequestId)
      plug(Plug.Telemetry, event_prefix: [:arbor, :web, :endpoint])

      # Tidewave AI integration (dev only, before body parsing)
      if Code.ensure_loaded?(Tidewave) do
        plug(Tidewave)
      end

      plug(Plug.Parsers,
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Jason
      )

      plug(Plug.MethodOverride)
      plug(Plug.Head)

      plug(:put_arbor_web_session)

      defp put_arbor_web_session(conn, _opts),
        do: Plug.Session.call(conn, Plug.Session.init(session_options()))
    end
  end

  # Phoenix's socket dispatch runs before ordinary endpoint plugs. Wrap its
  # generated call, which every request and socket goes through, so that the Host
  # is checked first and raw proxy headers are inspected before :x_headers
  # filters them.
  @doc false
  defmacro __before_compile__(_env) do
    quote do
      defoverridable call: 2

      def call(conn, opts) do
        case Arbor.Web.Endpoint.admit(conn, @arbor_web_check_host) do
          %{halted: true} = refused -> refused
          conn -> super(conn, opts)
        end
      end
    end
  end

  @doc false
  def admit(conn, check_host) do
    conn = conn |> prepare_voice_connection() |> prepare_socket_host()

    if check_host?(check_host), do: Arbor.Web.LoopbackHost.call(conn, []), else: conn
  end

  defp check_host?(nil), do: false
  defp check_host?({module, function, args}), do: apply(module, function, args)

  # Phoenix compares the Origin of a socket with conn.host. The web server leaves
  # the brackets on an IPv6 address there and URI.parse/1 takes them off the
  # Origin, so the two would never match.
  defp prepare_socket_host(%Plug.Conn{path_info: ["live" | _], host: "[" <> host} = conn),
    do: %{conn | host: String.replace_suffix(host, "]", "")}

  defp prepare_socket_host(conn), do: conn

  @doc false
  def prepare_voice_connection(%Plug.Conn{req_headers: headers} = conn) do
    marker = "x-arbor-voice-direct"

    forwarded? =
      Enum.any?(headers, fn {name, _} ->
        name = String.downcase(name)
        name in ["forwarded", "via", "x-real-ip"] or String.starts_with?(name, "x-forwarded")
      end)

    # Replace every client-supplied copy, including duplicates. This describes
    # the received connection; a proxy stripping all provenance is undetectable.
    headers = Enum.reject(headers, fn {name, _} -> String.downcase(name) == marker end)
    %{conn | req_headers: [{marker, if(forwarded?, do: "false", else: "true")} | headers]}
  end
end
