# Bot Development

ProtoRune.Bot is a behaviour for implementing event handlers. ProtoRune.Bot.Consumer owns the bot state. ProtoRune.Bot.Poller polls notifications and sends events to a handler. A bot does not log in itself. Build a ProtoRune.Client from a session and provide it to the poller.

## Implementing a bot

A bot module implements handle_event/2. The callback receives an event tuple and the current state, then returns the next state.

~~~elixir
defmodule GreeterBot do
  @behaviour ProtoRune.Bot

  require Logger

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def handle_event({:mention, payload}, state) do
    handle = get_in(payload, ["thread", "post", "author", "handle"])
    Logger.info("Mentioned by #{inspect(handle)}")
    {:ok, state}
  end

  @impl true
  def handle_event({_event, _payload}, state), do: {:ok, state}
end
~~~

init/1 is optional. When implemented, it receives init_opts from the Consumer and returns {:ok, state} or {:error, reason}. handle_event/2 may return {:ok, new_state}, :ok, or {:error, reason}.

## Polling notifications

Start a Consumer for the bot and a Poller with an authenticated client. The poller accepts a session or a ProtoRune.Client. Its handler accepts an event tuple.

~~~elixir
alias ProtoRune.Bot.Consumer
alias ProtoRune.Bot.Poller
alias ProtoRune.Client

{:ok, session} =
  ProtoRune.login(
    System.fetch_env!("BSKY_HANDLE"),
    System.fetch_env!("BSKY_APP_PASSWORD")
  )

client = Client.new(session)

children = [
  {Consumer, bot: GreeterBot, name: MyApp.GreeterConsumer},
  {Poller,
   client: client,
   interval: 30,
   process_from: NaiveDateTime.utc_now(),
   name: MyApp.GreeterPoller,
   handler: fn event ->
     Consumer.handle_event(MyApp.GreeterConsumer, event)
   end}
]

{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)
~~~

interval is measured in seconds. process_from sets the notification timestamp before which events are ignored. The poller requests the first notifications page each cycle. Keep the interval short enough for the volume of notifications the account receives. Rate-limited requests use increasing delays capped at five minutes.

## Notification events

The poller emits these events:

| Event | Payload |
|---|---|
| :mention, :reply, :quote | XRPC getPostThread response map |
| :like | Map with uri, user, and subject |
| :repost | Map with uri, user, and post |
| :follow | Map with uri and user |
| :error | Map with reason |

The notification response maps use string keys. The poller adds atom-keyed fields such as uri and user to the wrapper maps for like, repost, and follow events.

## Handling API calls

The Consumer owns bot state, while API credentials belong in a ProtoRune.Client or session used by the handler. One option is to keep the client in the bot state passed to init_opts:

~~~elixir
defmodule ResponderBot do
  @behaviour ProtoRune.Bot

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def handle_event({:mention, payload}, %{client: client} = state) do
    post = get_in(payload, ["thread", "post"])
    parent_uri = post["uri"]
    parent_cid = post["cid"]
    root =
      get_in(post, ["record", "reply", "root"]) ||
        %{"uri" => parent_uri, "cid" => parent_cid}

    result =
      ProtoRune.XRPC.post(client, "com.atproto.repo.createRecord",
        json: %{
          "repo" => ProtoRune.Session.did(client.session),
          "collection" => "app.bsky.feed.post",
          "record" => %{
            "$type" => "app.bsky.feed.post",
            "text" => "Thanks for the mention!",
            "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "reply" => %{
              "root" => root,
              "parent" => %{"uri" => parent_uri, "cid" => parent_cid}
            }
          }
        }
      )

    case result do
      {:ok, _created} -> {:ok, state}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def handle_event({_event, _payload}, state), do: {:ok, state}
end
~~~

Supply the client as Consumer init_opts:

~~~elixir
{ProtoRune.Bot.Consumer,
 bot: ResponderBot,
 init_opts: %{client: client},
 name: MyApp.ResponderConsumer}
~~~

## Streams

ProtoRune.Stream supports firehose and Jetstream events. Select the protocol and provide a handler. Jetstream can filter events by collection and DID. The returned event is a ProtoRune.Stream.Event struct.

~~~elixir
{:ok, stream_pid} =
  ProtoRune.Stream.start_link(
    protocol: :jetstream,
    wanted_collections: ["app.bsky.feed.post"],
    handler: fn event ->
      if ProtoRune.Stream.Event.collection?(event, "app.bsky.feed.post") do
        IO.inspect({event.did, event.type, event.ops})
      end
    end,
    on_cursor: &MyApp.CursorStore.save/1
  )
~~~

Pass a cursor when reconnecting to resume from a saved position. The stream reconnects automatically by default. Firehose uses binary frames. Jetstream uses text frames and supports wanted_collections and wanted_dids filters.

A stream can send events to a Consumer by dispatching them as stream events:

~~~elixir
{:ok, stream_pid} =
  ProtoRune.Stream.start_link(
    protocol: :jetstream,
    wanted_collections: ["app.bsky.feed.post"],
    handler: fn event ->
      ProtoRune.Bot.Consumer.handle_event(MyApp.GreeterConsumer, {:stream, event})
    end
  )
~~~

## Testing handlers

Bot callbacks are plain functions and can be tested with event tuples and string-keyed XRPC response maps:

~~~elixir
payload = %{
  "thread" => %{
    "post" => %{
      "uri" => "at://did:plc:test/app.bsky.feed.post/123",
      "cid" => "bafytest",
      "author" => %{"handle" => "alice.bsky.social"},
      "record" => %{"text" => "Hello"}
    }
  }
}

assert {:ok, state} = GreeterBot.handle_event({:mention, payload}, %{})
~~~
