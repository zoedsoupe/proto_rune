defmodule ProtoRune.Atproto.Session do
  @moduledoc """
  An authenticated AT Protocol session.

  Returned by `ProtoRune.login/2` and `ProtoRune.refresh_session/1`.
  Carries the access and refresh JWTs, the account's `handle` and `did`,
  and the `service_url` of the PDS resolved from the DID document, so
  requests are routed to the right server.

  Treat it as an opaque value: pass it as the first argument to any
  function that requires authentication, and refresh it with
  `ProtoRune.refresh_session/1` when the access token expires.
  """

  @behaviour ProtoRune.Session

  @type t :: %__MODULE__{
          access_jwt: String.t(),
          refresh_jwt: String.t(),
          handle: String.t(),
          did: String.t(),
          service_url: String.t() | nil,
          expires_at: integer() | nil,
          active: boolean() | nil,
          email: String.t() | nil,
          email_auth_factor: boolean() | nil,
          email_confirmed: boolean() | nil,
          did_doc: map() | nil,
          status: String.t() | nil
        }

  @fields [
    :access_jwt,
    :refresh_jwt,
    :handle,
    :did,
    :service_url,
    :expires_at,
    :active,
    :email,
    :email_auth_factor,
    :email_confirmed,
    :did_doc,
    :status
  ]

  defstruct @fields

  @impl true
  def did(%__MODULE__{} = session), do: session.did

  @impl true
  def handle(%__MODULE__{} = session), do: session.handle

  @impl true
  def service_url(%__MODULE__{service_url: nil}), do: nil

  def service_url(%__MODULE__{service_url: url}) when is_binary(url),
    do: normalize_service_url(url)

  @impl true
  def authorization_headers(%__MODULE__{} = session, _method, _url) do
    {:ok, %{"authorization" => "Bearer #{session.access_jwt}"}, session}
  end

  @impl true
  def refresh(%__MODULE__{} = session, opts) do
    with {:ok, data} <-
           ProtoRune.XRPC.post(
             service_url(session),
             "com.atproto.server.refreshSession",
             headers: [{"authorization", "Bearer #{session.refresh_jwt}"}],
             http: Keyword.get(opts, :http, [])
           ),
         {:ok, fresh} <- parse(data) do
      {:ok, %{fresh | service_url: fresh.service_url || session.service_url}}
    end
  end

  @doc """
  Parses session data from the server response.

  Extracts the service URL from the DID document if available,
  allowing the session to carry its own service endpoint.

  ## Examples

      {:ok, session} = Session.parse(%{
        access_jwt: "...",
        refresh_jwt: "...",
        did: "did:plc:...",
        handle: "alice.bsky.social"
      })
  """
  def parse(data) when is_map(data) do
    access_jwt = value(data, :access_jwt, "accessJwt")
    did_doc = value(data, :did_doc, "didDoc")

    session_data = %{
      access_jwt: access_jwt,
      refresh_jwt: value(data, :refresh_jwt, "refreshJwt"),
      handle: value(data, :handle, "handle"),
      did: value(data, :did, "did"),
      service_url: extract_service_url(did_doc),
      expires_at: value(data, :expires_at, "expiresAt") || jwt_expiry(access_jwt),
      active: value(data, :active, "active"),
      email: value(data, :email, "email"),
      email_auth_factor: value(data, :email_auth_factor, "emailAuthFactor"),
      email_confirmed: value(data, :email_confirmed, "emailConfirmed"),
      did_doc: did_doc,
      status: value(data, :status, "status")
    }

    {:ok, struct(__MODULE__, session_data)}
  end

  defp value(map, atom_key, wire_key) when is_map(map) do
    snake_key = Atom.to_string(atom_key)

    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, wire_key) -> Map.get(map, wire_key)
      Map.has_key?(map, snake_key) -> Map.get(map, snake_key)
      true -> nil
    end
  end

  defp value(_map, _atom_key, _wire_key), do: nil

  # The access JWT's `exp` claim, as a unix timestamp. The token is not
  # verified here (it came from the PDS that issued it); a malformed token
  # simply yields no expiry.
  defp jwt_expiry(jwt) when is_binary(jwt) do
    with [_, payload, _] <- String.split(jwt, "."),
         {:ok, decoded} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"exp" => exp}} <- JSON.decode(decoded) do
      exp
    else
      _other -> nil
    end
  end

  defp jwt_expiry(_jwt), do: nil

  @doc """
  Normalizes a service URL into an XRPC base URL.

  DID documents list the PDS endpoint without the `/xrpc` path that XRPC
  methods are served under, so it is appended when missing.

      iex> Session.normalize_service_url("https://bsky.social")
      "https://bsky.social/xrpc"

      iex> Session.normalize_service_url("https://bsky.social/xrpc")
      "https://bsky.social/xrpc"
  """
  @spec normalize_service_url(String.t()) :: String.t()
  def normalize_service_url(url) when is_binary(url) do
    url = String.trim_trailing(url, "/")

    if String.ends_with?(url, "/xrpc") do
      url
    else
      url <> "/xrpc"
    end
  end

  defp extract_service_url(did_doc) when is_map(did_doc) do
    with services when is_list(services) <- value(did_doc, :service, "service"),
         %{} = service <-
           Enum.find(services, &(value(&1, :type, "type") == "AtprotoPersonalDataServer")),
         url when is_binary(url) <- value(service, :service_endpoint, "serviceEndpoint") do
      normalize_service_url(url)
    else
      _other -> nil
    end
  end

  defp extract_service_url(_), do: nil
end
