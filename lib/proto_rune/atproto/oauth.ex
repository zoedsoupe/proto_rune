defmodule ProtoRune.Atproto.OAuth do
  @moduledoc """
  AT Protocol OAuth 2.0 authorization flow.

  Implements the authorization code flow with PAR (Pushed Authorization
  Requests), PKCE and DPoP as described in
  https://atproto.com/specs/oauth.

  Discovery functions are available from
  `ProtoRune.Atproto.OAuth.Discovery`, and flow operations are implemented
  by `ProtoRune.Atproto.OAuth.Flow`.
  """

  alias ProtoRune.Atproto.OAuth.Client
  alias ProtoRune.Atproto.OAuth.DPoP
  alias ProtoRune.Atproto.OAuth.Flow
  alias ProtoRune.Atproto.OAuth.Session

  @typedoc "Flow state produced by authorization_url/3 and consumed by exchange_code/4."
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
  defdelegate authorization_url(client, identifier, opts \\ []), to: Flow

  @doc "Exchanges an authorization code for a DPoP-bound OAuth session."
  @spec exchange_code(Client.t(), pending(), map(), keyword()) :: {:ok, Session.t()} | error()
  defdelegate exchange_code(client, pending, params, opts \\ []), to: Flow

  @doc "Refreshes an OAuth session using its refresh token."
  def refresh(first, second \\ [])

  def refresh(%Session{} = session, opts), do: Flow.refresh(session, opts)
  def refresh(%Client{} = client, %Session{} = session), do: Flow.refresh(client, session, [])

  def refresh(%Client{} = client, %Session{} = session, opts) do
    Flow.refresh(client, session, opts)
  end

  @doc "Revokes an OAuth session's refresh token."
  @spec revoke(Session.t(), keyword()) :: {:ok, :revoked} | error()
  defdelegate revoke(session, opts \\ []), to: Flow
end
