# Authentication

ProtoRune supports app-password sessions and OAuth sessions. Use an app password for scripts and services. Use OAuth when an application acts on behalf of a user.

## App passwords

Create an app password in Bluesky under Settings, Privacy and Security, App Passwords. Save it when it is shown. Do not use the account password.

~~~elixir
{:ok, session} = ProtoRune.login("you.bsky.social", "your-app-password")
~~~

ProtoRune.login/3 accepts an optional service URL:

~~~elixir
{:ok, session} =
  ProtoRune.login("alice.bsky.social", "app-password",
    service: "https://custom-pds.example.com"
  )
~~~

Read session details through ProtoRune.Session rather than accessing fields on the session struct:

~~~elixir
ProtoRune.Session.did(session)
ProtoRune.Session.handle(session)
ProtoRune.Session.service_url(session)
~~~

Refresh a session when needed:

~~~elixir
{:ok, fresh_session} = ProtoRune.refresh_session(session)
~~~

ProtoRune.XRPC also refreshes an expired token and retries a request when its ProtoRune.Client has an :on_update callback.

## Session persistence and refresh

ProtoRune.SessionManager refreshes a session for a long-running application. Persistence is optional. Implement ProtoRune.Session.Store with get/2, put/3, and delete/2, then pass the module and its options to the manager.

- get/2 returns {:ok, session}, :not_found, or {:error, reason}.
- put/3 stores the refreshed session and returns :ok or {:error, reason}.
- delete/2 removes the session and returns :ok or {:error, reason}.

The host application chooses the storage format and protects stored credentials.

~~~elixir
{ProtoRune.SessionManager,
 session: session,
 store: {MyApp.SessionStore, account: "primary"},
 on_update: &MyApp.SessionCache.put/1,
 on_delete: &MyApp.SessionCache.delete/1}
~~~

on_update receives the new session after a successful refresh. on_delete receives the session DID when the manager deletes a session, including on logout or an invalid OAuth grant. The configured store is also updated or deleted by the manager.

A registry can make managers addressable by DID:

~~~elixir
children = [
  {Registry, keys: :unique, name: MyApp.SessionRegistry},
  {ProtoRune.SessionManager,
   session: session,
   registry: MyApp.SessionRegistry,
   store: {MyApp.SessionStore, account: "primary"}}
]

{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

manager = {:via, Registry, {MyApp.SessionRegistry, ProtoRune.Session.did(session)}}
current_session = ProtoRune.SessionManager.session(manager)
:ok = ProtoRune.SessionManager.logout(manager)
~~~

## OAuth

OAuth is intended for applications acting on behalf of users. ProtoRune implements the public-client authorization code flow with PAR, PKCE, and DPoP.

The application must serve a client metadata document at its client_id URL. See the [AT Protocol OAuth specification](https://atproto.com/specs/oauth) for the required fields.

### Authorization flow

~~~elixir
alias ProtoRune.Atproto.OAuth
alias ProtoRune.Atproto.OAuth.Client, as: OAuthClient

{:ok, client} =
  OAuthClient.new(
    client_id: "https://myapp.example.com/oauth/client-metadata.json",
    redirect_uri: "https://myapp.example.com/oauth/callback"
  )

{:ok, authorization_url, pending} =
  OAuth.authorization_url(client, "alice.bsky.social")

# Redirect the user to authorization_url and keep pending in server-side storage.

{:ok, session} =
  OAuth.exchange_code(client, pending, conn.query_params)
~~~

The pending value and OAuth session contain private DPoP key material. Keep them in server-side storage and do not expose them to the browser. To reuse the key after a restart, persist client.dpop_key securely and provide it as dpop_key: when creating the client again.

An OAuth session can make the same XRPC calls as an app-password session:

~~~elixir
{:ok, profile} =
  ProtoRune.XRPC.get(session, "app.bsky.actor.getProfile",
    params: %{"actor" => "alice.bsky.social"}
  )
~~~

Pass the OAuth client when refreshing an OAuth session:

~~~elixir
{:ok, fresh_session} = ProtoRune.refresh_session(session, client: client)
~~~

Revoke the session on logout:

~~~elixir
{:ok, :revoked} = OAuth.revoke(session, client_id: client.client_id)
~~~

OAuth revocation follows RFC 7009. A successful response means the token is no longer available, including when the token was already unknown. The server may return {:error, :revocation_not_supported} when it has no revocation endpoint.

Only public OAuth clients are supported.
