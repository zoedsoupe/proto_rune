# ProtoRune

[![Hex version](https://img.shields.io/hexpm/v/proto_rune.svg)](https://hex.pm/packages/proto_rune)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/proto_rune)
[![Hex downloads](https://img.shields.io/hexpm/dt/proto_rune.svg)](https://hex.pm/packages/proto_rune)
[![License](https://img.shields.io/hexpm/l/proto_rune.svg)](https://github.com/zoedsoupe/proto_rune/blob/main/LICENSE)

<!-- MDOC !-->

ProtoRune is an Elixir SDK for AT Protocol and Bluesky. It provides explicit clients and sessions, XRPC calls, repository and identity operations, OAuth, event streams, and bot process components.

## Installation

Add ProtoRune to the dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:proto_rune, "~> 2.0.0"} # x-release-please-version
  ]
end
```

Finch is an optional dependency. Add it when using a pooled Finch adapter:

```elixir
{:finch, "~> 0.24"}
```

## Quick start

Simple requests use Erlang's `:httpc` adapter by default. No ProtoRune process or application supervisor is required.

```elixir
{:ok, session} =
  ProtoRune.login("alice.bsky.social", "your-app-password", [])

{:ok, post} = ProtoRune.Bsky.post(session, "Hello from Elixir!")

client = ProtoRune.Client.new(session, [])

{:ok, timeline} =
  ProtoRune.XRPC.get(client, "app.bsky.feed.getTimeline",
    params: %{"limit" => 10}
  )

{:ok, created_record} =
  ProtoRune.XRPC.post(client, "com.atproto.repo.createRecord",
    json: %{
      "repo" => ProtoRune.Session.did(session),
      "collection" => "app.bsky.feed.post",
      "record" => %{
        "$type" => "app.bsky.feed.post",
        "text" => "Posted with XRPC",
        "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }
  )
```

`ProtoRune.login/3` authenticates with an app password. `ProtoRune.Bsky.post/2` is a Bluesky helper. `ProtoRune.Client.new/2` builds a client for direct XRPC calls. `ProtoRune.XRPC.get/3` and `ProtoRune.XRPC.post/3` return decoded JSON as plain maps with string keys, for example `timeline["feed"]`.

## Optional OTP supervision

For pooled HTTP requests or shared process configuration, add a ProtoRune instance to the application's supervision tree:

```elixir
children = [
  {ProtoRune, name: MyApp.Bsky, finch: true}
]
```

With `finch: true`, the instance starts a Finch pool. To use a Finch process started by the application instead, configure `finch: MyApp.Finch` and start that pool in the application's supervision tree. Finch must be included in the application dependencies for either Finch option.

Pass the instance name to requests through a client or request options:

```elixir
client = ProtoRune.Client.new(session, instance: MyApp.Bsky)

{:ok, profile} =
  ProtoRune.XRPC.get(client, "app.bsky.actor.getProfile",
    params: %{"actor" => "alice.bsky.social"}
  )
```

The `instance:` option selects the supervised HTTP configuration. ProtoRune does not require global `Application.get_env/2` configuration for instances.

## Sessions and OAuth

App-password sessions are created with `ProtoRune.login/3`. OAuth uses `ProtoRune.Atproto.OAuth` and an OAuth client with a public client metadata URL and registered redirect URI:

```elixir
{:ok, oauth_client} =
  ProtoRune.Atproto.OAuth.Client.new(
    client_id: "https://myapp.example.com/oauth/client-metadata.json",
    redirect_uri: "https://myapp.example.com/oauth/callback"
  )

{:ok, authorization_url, pending} =
  ProtoRune.Atproto.OAuth.authorization_url(oauth_client, "alice.bsky.social")
```

Redirect the user to `authorization_url`, retain `pending` for the callback, and pass the callback parameters to `ProtoRune.Atproto.OAuth.exchange_code/4` to obtain an OAuth session. OAuth uses PAR, PKCE, and DPoP. OAuth sessions store their `client_id`, so `ProtoRune.refresh_session/2` does not need a `:client` option unless overriding client metadata.

`ProtoRune.SessionManager` can refresh a session and notify the application when a session changes or is deleted:

```elixir
{
  ProtoRune.SessionManager,
  session: session,
  instance: MyApp.Bsky,
  on_update: &MyApp.Sessions.save/1,
  on_delete: &MyApp.Sessions.delete/1
}
```

The callbacks receive the new session and the account DID, respectively. For persistence integrated with the manager, implement the `ProtoRune.Session.Store` behaviour. It defines `get/2`, `put/3`, and `delete/2`; the host application chooses its storage and protection strategy.

## Repository, sync, and identity

`ProtoRune.Atproto.Repo` provides authenticated repository record operations. `ProtoRune.Atproto.Sync` provides public PDS sync calls, including CAR checkout downloads and verification. `ProtoRune.Atproto.Identity` resolves handles and DIDs.

```elixir
did = ProtoRune.Session.did(session)

{:ok, record} =
  ProtoRune.Atproto.Repo.create_record(session, %{
    repo: did,
    collection: "app.bsky.feed.post",
    record: %{
      "$type" => "app.bsky.feed.post",
      "text" => "A repository record",
      "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  })

{:ok, resolved_did} = ProtoRune.Atproto.Identity.resolve_handle("alice.bsky.social")
{:ok, did_document} = ProtoRune.Atproto.Identity.resolve_did(resolved_did)

pds_url = ProtoRune.Session.service_url(session)
{:ok, car} = ProtoRune.Atproto.Sync.get_repo(pds_url, did)
{:ok, checkout} = ProtoRune.Atproto.Sync.verify_checkout(car, did: did)
```

## Rich text

`ProtoRune.RichText` builds text with facets for links, mentions, and hashtags. It calculates facet byte offsets for the resulting post.

```elixir
alias ProtoRune.RichText

{:ok, rich_text} =
  RichText.new()
  |> RichText.text("Read ")
  |> RichText.link("the ProtoRune repository", "https://github.com/zoedsoupe/proto_rune")
  |> RichText.build()

{:ok, post} = ProtoRune.Bsky.post(session, rich_text)
```

## Event streams

`ProtoRune.Stream` connects to either the AT Protocol firehose or Jetstream. The `on_cursor:` callback receives each delivered cursor so the application can persist it and pass it back as `cursor:` when restarting.

```elixir
owner = self()

children = [
  {ProtoRune.Stream,
   protocol: :jetstream,
   wanted_collections: ["app.bsky.feed.post"],
   handler: fn event -> send(owner, {:stream_event, event}) end,
   on_cursor: fn cursor -> send(owner, {:stream_cursor, cursor}) end}
]

{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)
```

Use `protocol: :firehose` for the firehose. Jetstream also accepts `wanted_collections:` and `wanted_dids:` filters.

## Bots

`ProtoRune.Bot` is a behaviour. Implement `handle_event/2` and optionally `init/1`, then compose `ProtoRune.Bot.Consumer` with either `ProtoRune.Bot.Poller` or `ProtoRune.Stream` in the application's own supervisor.

```elixir
defmodule MyApp.GreeterBot do
  @behaviour ProtoRune.Bot

  @impl ProtoRune.Bot
  def init(_opts), do: {:ok, %{}}

  @impl ProtoRune.Bot
  def handle_event({:mention, payload}, state) do
    IO.inspect(payload, label: "mention")
    {:ok, state}
  end

  def handle_event(_event, state), do: {:ok, state}
end

client = ProtoRune.Client.new(session, [])

children = [
  {ProtoRune.Bot.Consumer, bot: MyApp.GreeterBot, name: MyApp.GreeterBot.Consumer},
  {ProtoRune.Bot.Poller,
   client: client,
   handler: fn event ->
     ProtoRune.Bot.Consumer.handle_event(MyApp.GreeterBot.Consumer, event)
   end}
]

{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)
```

To send stream events to the same consumer, use a `ProtoRune.Stream` child with a handler that calls `ProtoRune.Bot.Consumer.handle_event/2` with `{:stream, event}`. The consumer owns the bot state; the application owns the supervision tree and event source.

## Documentation

The [API reference](https://hexdocs.pm/proto_rune) and guides cover [authentication](guides/authentication.md), [posting content](guides/posting-content.md), [bot development](guides/bot-development.md), [repository operations](guides/repository-operations.md), and [XRPC](guides/xrpc.md). The [Bluesky cheatsheet](guides/cheatsheets/bluesky.cheatmd) contains runnable snippets.

Report issues at [github.com/zoedsoupe/proto_rune/issues](https://github.com/zoedsoupe/proto_rune/issues). Contributions are described in [CONTRIBUTING.md](./CONTRIBUTING.md).

<!-- MDOC !-->

## Sponsors

<p align="center">
  <a href="https://github.com/sponsors/zoedsoupe">
    <img src="https://raw.githubusercontent.com/zoedsoupe/zoedsoupe/master/sponsorkit/sponsors.svg" alt="Sponsors" />
  </a>
</p>

## License

MIT. See [LICENSE](LICENSE).
