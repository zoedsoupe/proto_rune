defmodule ProtoRune do
  @moduledoc "README.md"
             |> File.read!()
             |> String.split("<!-- MDOC !-->")
             |> Enum.fetch!(1)

  alias ProtoRune.Atproto.Identity
  alias ProtoRune.Atproto.Session, as: AtprotoSession
  alias ProtoRune.Session

  require Identity

  @external_resource "README.md"
  @type session :: Session.t()
  @type user_identifier :: String.t()
  @type user_password :: String.t()
  @type handle :: String.t()
  @type did :: String.t()
  @type error :: {:error, term()}

  @doc "Returns the child specification for a named ProtoRune instance."
  defdelegate child_spec(opts), to: ProtoRune.Supervisor

  @doc """
  Starts a named ProtoRune instance for use in an OTP supervision tree.

  ## Options

  - `:name` (required) - Atom identifying the instance (passed as `instance:` to requests).
  - `:finch` - `false` (default, uses `:httpc`), `true`, keyword Finch pool options, or an existing Finch pool atom.
  - `:adapter` - Custom `ProtoRune.HTTPClient.Adapter` module.
  - `:rate_limit` - Rate limiter configuration map or keyword list.
  - `:retry` - Retry policy options.
  - `:refuse_private_addresses` - Enable or disable SSRF private-address checks.
  """
  defdelegate start_link(opts \\ []), to: ProtoRune.Supervisor

  @doc """
  Authenticates with AT Protocol and creates a session.

  ## Parameters

  - `identifier` - Handle (e.g., "alice.bsky.social") or email
  - `password` - App password (NOT your main account password)
  - `opts` - Optional keyword list:
    - `:service` or `:service_url` - Service URL (default: "https://bsky.social")

  ## Returns

  - `{:ok, session}` - Session with access tokens and DID
  - `{:error, reason}` - Authentication failed

  ## Examples

      {:ok, session} = ProtoRune.login("alice.bsky.social", "abcd-1234-efgh-5678")

      {:ok, session} = ProtoRune.login(
        "alice.bsky.social",
        "abcd-1234-efgh-5678",
        service: "https://custom-pds.example.com"
      )
  """
  @spec login(user_identifier(), user_password(), keyword()) :: {:ok, session()} | error()
  def login(identifier, password, opts \\ [])
      when is_binary(identifier) and is_binary(password) do
    base_url =
      AtprotoSession.normalize_service_url(
        Keyword.get(opts, :service_url) || Keyword.get(opts, :service, "https://bsky.social")
      )

    with {:ok, data} <-
           ProtoRune.XRPC.post(
             base_url,
             "com.atproto.server.createSession",
             json: %{identifier: identifier, password: password},
             http: Keyword.get(opts, :http, []),
             instance: Keyword.get(opts, :instance),
             handler: Keyword.get(opts, :handler),
             proxy: Keyword.get(opts, :proxy)
           ),
         {:ok, session} <- AtprotoSession.parse(data) do
      {:ok, %{session | service_url: session.service_url || base_url}}
    end
  end

  @doc """
  Refreshes an expired session using the refresh token.

  Works for both session types. OAuth sessions store their `client_id`
  directly and do not require the `:client` option. Pass `:client` only when
  overriding client metadata:

      {:ok, fresh_session} = ProtoRune.refresh_session(session)

      {:ok, fresh_session} = ProtoRune.refresh_session(oauth_session)
      {:ok, fresh_session} = ProtoRune.refresh_session(oauth_session, client: client)
  """
  @spec refresh_session(session(), keyword()) :: {:ok, session()} | error()
  def refresh_session(session, opts \\ []) do
    Session.refresh(session, opts)
  end

  @doc """
  Gets current session information.

  ## Examples

      {:ok, info} = ProtoRune.get_session(session)
  """
  @spec get_session(session()) :: {:ok, map()} | error()
  def get_session(session) do
    ProtoRune.XRPC.get(session, "com.atproto.server.getSession")
  end

  @doc """
  Resolves a handle to a DID (Decentralized Identifier).

  Results are cached for 1 hour when `ProtoRune.Atproto.Identity.Cache`
  is included in the host application's supervision tree.

  Resolution options are forwarded to DNS and HTTPS discovery:

  - `:dns_lookup` - `fn name, inet_opts -> records end`, defaulting to
    `:inet_res.lookup/4`
  - `:http` - options forwarded to the guarded HTTPS fetch
  - `:timeout` and `:retry_count` - resolution timeouts and retries

  ## Examples

      {:ok, did} = ProtoRune.resolve_handle("alice.bsky.social")
      # => {:ok, "did:plc:abc123xyz"}

      {:ok, did} =
        ProtoRune.resolve_handle("alice.bsky.social",
          http: [refuse_private_addresses: true]
        )
  """
  @spec resolve_handle(handle()) :: {:ok, did()} | error()
  @spec resolve_handle(handle(), keyword()) :: {:ok, did()} | error()
  defdelegate resolve_handle(handle), to: Identity
  defdelegate resolve_handle(handle, opts), to: Identity

  @doc """
  Resolves a DID to its DID document.

  Results are cached for 24 hours when `ProtoRune.Atproto.Identity.Cache`
  is included in the host application's supervision tree.

  ## Examples

      {:ok, doc} = ProtoRune.resolve_did("did:plc:abc123xyz")
  """
  @spec resolve_did(did()) :: {:ok, map()} | error()
  defdelegate resolve_did(did), to: Identity

  @doc """
  Validates that a handle correctly maps to its DID.

  `opts` is forwarded to both direct handle resolution and DID document
  resolution.

  ## Examples

      {:ok, doc} = ProtoRune.validate_identity("alice.bsky.social")

      {:ok, doc} =
        ProtoRune.validate_identity("alice.bsky.social",
          http: [refuse_private_addresses: true]
        )
  """
  @spec validate_identity(handle()) :: {:ok, map()} | error()
  @spec validate_identity(handle(), keyword()) :: {:ok, map()} | error()
  defdelegate validate_identity(handle), to: Identity
  defdelegate validate_identity(handle, opts), to: Identity

  @doc """
  Posts a text message to Bluesky.

  ## Examples

      {:ok, post} = ProtoRune.post(session, "Hello Bluesky!")

      {:ok, post} = ProtoRune.post(session, "Hello!", langs: ["en"])
  """
  @spec post(session(), String.t(), keyword()) :: {:ok, map()} | error()
  def post(session, text, opts \\ []) when is_binary(text) do
    ProtoRune.Bsky.post(session, text, opts)
  end

  @doc """
  Lazily paginates a cursor-based endpoint into a stream of items.

  See `ProtoRune.XRPC.paginate/3`.

  ## Examples

      fetch = fn params -> ProtoRune.XRPC.get(session, "app.bsky.feed.getAuthorFeed", params: params) end

      fetch
      |> ProtoRune.paginate(%{actor: "alice.bsky.social"}, :feed)
      |> Stream.take(100)
      |> Enum.to_list()
  """
  @spec paginate((map() -> {:ok, map()} | error()), map(), atom()) :: Enumerable.t()
  defdelegate paginate(fetch_fun, params \\ %{}, items_key), to: ProtoRune.XRPC

  @doc """
  Guard to check if a value is a valid DID format.
  """
  defguard is_did(term) when Identity.is_did(term)

  @doc """
  Guard to check if a value is a valid handle format.
  """
  defguard is_handle(term) when Identity.is_handle(term)

  @doc """
  Validates DID syntax (does not resolve or verify).
  """
  @spec valid_did?(term()) :: boolean()
  defdelegate valid_did?(did), to: Identity

  @doc """
  Validates handle syntax (does not resolve or verify).
  """
  @spec valid_handle?(term()) :: boolean()
  defdelegate valid_handle?(handle), to: Identity
end
