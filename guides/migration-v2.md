# Migrating from 1.x to 2.x

ProtoRune 2.x drops global application state, the runtime Lexicon/DSL layer, and `peri`, replacing them with a leaner client, stdlib `:httpc` defaults, unified streams, and a plain bot behaviour.

## 1. OTP & HTTP Transport

Global `config :proto_rune, ...` and `ProtoRune.Application` were removed.

- **Stateless default:** calls work out of the box using stdlib `:httpc` with no supervisor.
- **Optional Finch & supervision:** add `{:finch, "~> 0.24"}` and supervise a named instance:

```elixir
children = [
  {ProtoRune, name: MyApp.Bsky, finch: true}
]

client = ProtoRune.Client.new(session, instance: MyApp.Bsky)
```

Pass `finch: MyApp.Finch` to reuse an existing Finch pool.

## 2. `ProtoRune.Client` & `ProtoRune.XRPC`

- Replace `XRPC.query/3` and `XRPC.procedure/3` with `ProtoRune.XRPC.get/3` and `ProtoRune.XRPC.post/3`.
- Responses are now **plain string-keyed maps** (atom-keyed snake_case conversion via `ProtoRune.Case` was removed).
- All `2xx` responses (including `204`) now succeed.

```elixir
# 1.x
{:ok, %{feed: posts}} = ProtoRune.Bsky.Feed.get_timeline(session, limit: 20)

# 2.x
client = ProtoRune.Client.new(session)
{:ok, %{"feed" => posts}} =
  ProtoRune.XRPC.get(client, "app.bsky.feed.getTimeline", params: [limit: 20])
```

## 3. Removed Lexicon Engine, DSL Macros & `peri`

- Removed `ProtoRune.Lexicon`, `priv/lexicons/`, `XRPC.DSL` (`defquery`/`defprocedure`), `peri`, and the generated endpoint modules (`Atproto.Server`, `Atproto.Admin`, `Bsky.Actor`, `Bsky.Feed`, `Bsky.Graph`, `Bsky.Notification`, `Bsky.Labeler`, `Bsky.Chat.*`).
- Remove `:peri` from your `.formatter.exs` `import_deps` if you had it only for ProtoRune.
- Use `ProtoRune.XRPC.get/3` / `post/3` for raw endpoints, or `ProtoRune.Bsky` (`post/2`, `reply/3`, `like/2`, `repost/2`, `follow/2`, `get_timeline/2`, `update_profile/2`) for high-level Bluesky workflows.

## 4. Sessions, OAuth & Persistence

- `ProtoRune.Security` and the built-in DETS token store were removed. Persist sessions using `on_update`/`on_delete` callbacks or by implementing `ProtoRune.Session.Store`.
- `ProtoRune.Atproto.OAuth.Session` now stores `client_id`; `refresh/2` and `revoke/2` no longer require passing `client:`.
- `ProtoRune.SessionManager` now uses `restart: :transient` and returns `{:error, reason}` on invalid options instead of raising.

## 5. Unified Event Streams

`ProtoRune.Firehose` and `ProtoRune.Jetstream` were merged into `ProtoRune.Stream`, emitting `%ProtoRune.Stream.Event{}` and supporting `on_cursor:` for cursor persistence:

```elixir
# 1.x
{ProtoRune.Jetstream, collections: ["app.bsky.feed.post"], consumer: MyConsumer}

# 2.x
{ProtoRune.Stream,
 protocol: :jetstream,
 collections: ["app.bsky.feed.post"],
 on_event: &MyConsumer.handle_event/1,
 on_cursor: &MyCursorStore.save/1}
```

## 6. Bot Behaviour

`use ProtoRune.Bot` and the built-in bot supervisor were removed. Implement the `ProtoRune.Bot` `@behaviour` directly and supervise `ProtoRune.Bot.Poller` or `ProtoRune.Stream` + `ProtoRune.Bot.Consumer` in your own supervision tree.

```elixir
defmodule MyBot do
  @behaviour ProtoRune.Bot

  @impl true
  def handle_event({:mention, %{record: %{"text" => text}}}, state) do
    IO.puts("Mentioned: #{text}")
    {:ok, state}
  end

  def handle_event({:error, %{reason: reason}}, state) do
    IO.inspect(reason, label: "bot error")
    {:ok, state}
  end

  def handle_event(_event, state), do: {:ok, state}
end
```
