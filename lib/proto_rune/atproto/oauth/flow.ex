defmodule ProtoRune.Atproto.OAuth.Flow do
  @moduledoc """
  ATProto OAuth authorization, token exchange, refresh, and revocation operations.

  See the [ATProto OAuth specification](https://atproto.com/specs/oauth).

  ## Invariants and wire format

  `authorization_url/3` resolves the account and server metadata, sends a
  pushed authorization request, and returns the browser URL with the client
  id and `request_uri`. Its pending map retains the state, PKCE verifier,
  DPoP key and nonce, issuer, service URL, and token endpoint needed to
  complete the same transaction. Code exchange checks state and issuer and
  uses DPoP-bound token requests. Refresh and revocation use the session's
  DPoP key and token endpoint metadata.

  ## Boundaries and failures

  This module coordinates discovery and HTTP requests but does not own
  browser navigation or persistence of pending state and sessions. Operations
  return `{:error, reason}` for discovery, state or issuer mismatch, missing
  authorization data, HTTP, token parsing, and DPoP nonce failures. The
  caller must protect pending state and session key material.

  ## Example

      {:ok, authorization_url, pending} =
        ProtoRune.Atproto.OAuth.Flow.authorization_url(client, "alice.example")
  """

  alias ProtoRune.Atproto.OAuth.Client
  alias ProtoRune.Atproto.OAuth.Discovery
  alias ProtoRune.Atproto.OAuth.DPoP
  alias ProtoRune.Atproto.OAuth.PKCE
  alias ProtoRune.Atproto.OAuth.Session
  alias ProtoRune.HTTPClient

  @type pending :: %{
          did: String.t(),
          handle: String.t() | nil,
          service_url: String.t(),
          issuer: String.t(),
          state: String.t(),
          code_verifier: String.t(),
          dpop_key: DPoP.private_key(),
          dpop_jwk: DPoP.jwk(),
          dpop_nonce: String.t() | nil,
          token_endpoint: String.t()
        }
  @type error :: {:error, term()}

  @doc "Starts the authorization flow and returns the URL to send the user to."
  @spec authorization_url(Client.t(), String.t(), keyword()) ::
          {:ok, String.t(), pending()} | error()
  def authorization_url(%Client{} = client, identifier, opts \\ []) when is_binary(identifier) do
    http = Keyword.get(opts, :http, [])

    with {:ok, did, handle} <- Discovery.resolve_account(identifier),
         {:ok, pds} <- Discovery.resolve_pds(did, http),
         {:ok, issuer} <- Discovery.protected_resource_issuer(pds, http),
         {:ok, metadata} <- Discovery.authorization_server_metadata(issuer, http),
         {:ok, par} <- push_authorization_request(client, metadata, identifier, opts) do
      query =
        URI.encode_query(%{"client_id" => client.client_id, "request_uri" => par.request_uri})

      pending = %{
        did: did,
        handle: handle,
        service_url: pds,
        issuer: metadata.issuer,
        state: par.state,
        code_verifier: par.code_verifier,
        dpop_key: client.dpop_key,
        dpop_jwk: client.dpop_jwk,
        dpop_nonce: par.nonce,
        token_endpoint: metadata.token_endpoint
      }

      {:ok, metadata.authorization_endpoint <> "?" <> query, pending}
    end
  end

  @doc "Exchanges an authorization code for a DPoP-bound OAuth session."
  @spec exchange_code(Client.t(), pending(), map(), keyword()) :: {:ok, Session.t()} | error()
  def exchange_code(%Client{} = client, pending, params, opts \\ [])
      when is_map(pending) and is_map(params) do
    with :ok <- verify_state(pending, params),
         :ok <- verify_issuer(pending, params),
         {:ok, code} <- fetch_code(params),
         {:ok, data, nonce} <-
           exchange_request(client, pending, code, Keyword.get(opts, :http, [])) do
      Session.parse(data, %{
        handle: pending.handle,
        service_url: pending.service_url,
        issuer: pending.issuer,
        token_endpoint: pending.token_endpoint,
        client_id: client.client_id,
        dpop_key: client.dpop_key,
        dpop_jwk: client.dpop_jwk,
        dpop_nonce: nonce
      })
    end
  end

  @doc "Refreshes an OAuth session using its refresh token."
  @spec refresh(Session.t(), keyword()) :: {:ok, Session.t()} | error()
  def refresh(first, second \\ [])

  def refresh(%Session{} = session, opts) do
    with {:ok, client_id} <- resolve_client_id(opts, session.client_id) do
      refresh_with_client_id(client_id, session, opts)
    end
  end

  def refresh(%Client{} = client, %Session{} = session) do
    refresh(client, session, [])
  end

  @doc "Refreshes an OAuth session using the supplied OAuth client."
  @spec refresh(Client.t(), Session.t(), keyword()) :: {:ok, Session.t()} | error()
  def refresh(%Client{} = client, %Session{} = session, opts) do
    refresh_with_client_id(client.client_id, session, opts)
  end

  defp refresh_with_client_id(_client_id, %Session{refresh_token: nil}, _opts),
    do: {:error, :missing_refresh_token}

  defp refresh_with_client_id(client_id, %Session{} = session, opts) do
    form = %{
      "grant_type" => "refresh_token",
      "refresh_token" => session.refresh_token,
      "client_id" => client_id
    }

    # The DPoP proof and the refreshed session use the session's key,
    # not the client's: the grant is bound (via the access token's
    # cnf.jkt) to the key the session was issued with, and a host that
    # restored a persisted session may hold a Client built with a
    # fresh key.
    with {:ok, data, nonce} <-
           dpop_post(
             session.token_endpoint,
             form,
             session,
             session.dpop_nonce,
             true,
             nil,
             Keyword.get(opts, :http, [])
           ),
         {:ok, fresh} <-
           Session.parse(data, %{
             handle: session.handle,
             service_url: session.service_url,
             issuer: session.issuer,
             token_endpoint: session.token_endpoint,
             client_id: client_id,
             dpop_key: session.dpop_key,
             dpop_jwk: session.dpop_jwk,
             dpop_nonce: nonce
           }) do
      {:ok, %{fresh | refresh_token: fresh.refresh_token || session.refresh_token}}
    end
  end

  @doc "Revokes the session's refresh token at the authorization server."
  @spec revoke(Session.t(), keyword()) :: {:ok, :revoked} | error()
  def revoke(%Session{refresh_token: nil}, _opts), do: {:error, :missing_refresh_token}

  def revoke(%Session{} = session, opts) do
    http = Keyword.get(opts, :http, [])

    with {:ok, client_id} <- resolve_revoke_client_id(opts, session.client_id),
         {:ok, endpoint} <- Discovery.revocation_endpoint(session, http) do
      form = %{"token" => session.refresh_token, "client_id" => client_id}

      case dpop_post(
             endpoint,
             form,
             session,
             session.dpop_nonce,
             true,
             session.access_token,
             http
           ) do
        {:ok, _body, _nonce} -> {:ok, :revoked}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp resolve_client_id(opts, session_client_id) do
    client_id =
      case Keyword.get(opts, :client) do
        %Client{client_id: client_id} -> client_id
        _other -> Keyword.get(opts, :client_id) || session_client_id
      end

    if is_binary(client_id) and client_id != "" do
      {:ok, client_id}
    else
      {:error, :missing_oauth_client}
    end
  end

  defp resolve_revoke_client_id(opts, session_client_id) do
    case resolve_client_id(opts, session_client_id) do
      {:error, :missing_oauth_client} -> {:error, :missing_client_id}
      result -> result
    end
  end

  defp push_authorization_request(client, metadata, identifier, opts) do
    state = Keyword.get(opts, :state) || random_state()
    {verifier, challenge} = PKCE.generate()

    form = %{
      "response_type" => "code",
      "client_id" => client.client_id,
      "redirect_uri" => client.redirect_uri,
      "scope" => client.scope,
      "state" => state,
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "login_hint" => identifier
    }

    case dpop_post(
           metadata.par_endpoint,
           form,
           client,
           Keyword.get(opts, :dpop_nonce),
           true,
           nil,
           Keyword.get(opts, :http, [])
         ) do
      {:ok, %{"request_uri" => request_uri}, nonce} ->
        {:ok, %{request_uri: request_uri, state: state, code_verifier: verifier, nonce: nonce}}

      {:ok, _other, _nonce} ->
        {:error, :invalid_par_response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp exchange_request(client, pending, code, http) do
    form = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => client.redirect_uri,
      "client_id" => client.client_id,
      "code_verifier" => pending.code_verifier
    }

    dpop_post(pending.token_endpoint, form, client, pending.dpop_nonce, true, nil, http)
  end

  # Performs a form POST with a DPoP proof and retries once when the
  # server demands a nonce. `keys` carries the DPoP key material.
  defp dpop_post(url, form, keys, nonce, allow_retry, access_token, http) do
    proof =
      DPoP.proof(keys.dpop_key, keys.dpop_jwk, :post, url,
        nonce: nonce,
        access_token: access_token
      )

    headers = [{"dpop", proof}, {"accept", "application/json"}]

    :post
    |> HTTPClient.request(url, [form: form, headers: headers] ++ http)
    |> handle_dpop_response(url, form, keys, nonce, allow_retry, access_token, http)
  end

  defp handle_dpop_response(
         {:ok, %{status: status, body: body} = response},
         url,
         form,
         keys,
         nonce,
         retry?,
         access_token,
         http
       )
       when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} when is_map(decoded) ->
        handle_dpop_response(
          {:ok, %{response | body: decoded}},
          url,
          form,
          keys,
          nonce,
          retry?,
          access_token,
          http
        )

      _ when status in 200..299 ->
        {:ok, body, get_header(response.headers, "dpop-nonce") || nonce}

      _ ->
        {:error, {:oauth_error, status, body}}
    end
  end

  defp handle_dpop_response(
         {:ok, %{status: status, body: body, headers: response_headers}},
         _url,
         _form,
         _keys,
         nonce,
         _retry?,
         _access_token,
         _http
       )
       when status in 200..299 do
    {:ok, body, get_header(response_headers, "dpop-nonce") || nonce}
  end

  defp handle_dpop_response(
         {:ok,
          %{
            status: status,
            body: %{"error" => "use_dpop_nonce"} = body,
            headers: response_headers
          }},
         url,
         form,
         keys,
         _nonce,
         true,
         access_token,
         http
       )
       when status in [400, 401] do
    case get_header(response_headers, "dpop-nonce") do
      nil -> {:error, {:oauth_error, status, body}}
      new_nonce -> dpop_post(url, form, keys, new_nonce, false, access_token, http)
    end
  end

  defp handle_dpop_response(
         {:ok, %{status: status, body: body}},
         _url,
         _form,
         _keys,
         _nonce,
         _retry?,
         _access_token,
         _http
       ) do
    {:error, {:oauth_error, status, body}}
  end

  defp handle_dpop_response(
         {:error, reason},
         _url,
         _form,
         _keys,
         _nonce,
         _retry?,
         _access_token,
         _http
       ) do
    {:error, reason}
  end

  # Callback params accept both string and atom keys.
  defp verify_state(pending, params) do
    if get_param(params, "state") == pending.state do
      :ok
    else
      {:error, :state_mismatch}
    end
  end

  defp verify_issuer(pending, params) do
    case get_param(params, "iss") do
      nil -> :ok
      issuer when issuer == pending.issuer -> :ok
      _other -> {:error, :issuer_mismatch}
    end
  end

  defp fetch_code(params) do
    case get_param(params, "code") do
      code when is_binary(code) -> {:ok, code}
      _other -> {:error, :missing_code}
    end
  end

  defp get_param(params, key) when is_map(params) do
    Map.get(params, key) || Map.get(params, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(params, key)
  end

  defp get_header(headers, name), do: HTTPClient.get_header(headers, name)

  defp random_state do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end
end
