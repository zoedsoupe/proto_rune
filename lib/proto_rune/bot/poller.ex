defmodule ProtoRune.Bot.Poller do
  @moduledoc """
  A GenServer module that handles periodic polling of notifications for a bot, and dispatches
  these notifications to the appropriate handler functions within the bot.

  The `Poller` connects to the ATProto or Bluesky notification systems and periodically polls
  for new notifications, processes them, and dispatches them as events to the bot server. It
  handles various types of notifications including replies, mentions, likes, reposts, and follows.

  ## Features

  - Periodic polling of notifications based on a customizable interval.
  - Supports exponential backoff in case of rate limiting or errors.
  - Handles session refresh when required.
  - Dispatches notifications like replies, mentions, quotes, likes, reposts, and follows to the bot.
  - Extensible to handle other types of notifications and custom behavior.

  ## Options

  - `:name` (required) - The name of the GenServer instance.
  - `:interval` (required) - The polling interval in seconds for checking new notifications.
  - `:process_from` - Start processing notifications from this date/time (default: now).
    Notifications indexed strictly after it are dispatched on the first poll.
  - `:last_seen` - The last seen date of notifications.
  - `:attempt` - Number of polling attempts, used for backoff.
  - `:server_pid` (required) - The server process that handles events from the poller.
  - `:session` (required) - The session information used to authenticate API requests.

  Only the first page of notifications is fetched per cycle. If more than one
  page of new notifications accumulates between polls, older pages are missed;
  size `:interval` so the bot is polled more often than notifications arrive.

  ## Functions

  - `start_link/1`: Starts the `Poller` process with the given options.

  Each cycle fetches the latest notifications and dispatches the ones newer
  than the watermark to the bot server; on rate limits the poller backs off
  exponentially before the next poll.

  ## Example

  You can start the poller like this:

  ```elixir
  ProtoRune.Bot.Poller.start_link([
    name: :my_bot_poller,
    interval: 30,
    session: my_session,
    server_pid: self()
  ])
  ```

  The poller will then periodically fetch notifications and dispatch them to the bot server based on the event type.

  ## Backoff Strategy

  The poller implements an exponential backoff strategy when rate-limited or in case of errors.
  The backoff starts with the defined `interval` and increases exponentially with each failed attempt,
  up to a maximum of 5 minutes. A successful poll resets the attempt count.

  ## Internal State

  The `State` struct is used to keep track of:
  - `name`: The name of the poller process.
  - `interval`: The polling interval in seconds.
  - `process_from`: The timestamp the first poll starts processing from.
  - `last_seen`: The last notification timestamp.
  - `attempt`: The number of consecutive rate-limited attempts.
  - `session`: The current session for API requests.
  - `server_pid`: The PID of the server handling the notifications.

  ## Telemetry

  The poller emits the following `:telemetry` events (see the `ProtoRune.Bot`
  moduledoc for the full list of bot events):

  - `[:proto_rune, :bot, :poll, :start]` / `[:proto_rune, :bot, :poll, :stop]` /
    `[:proto_rune, :bot, :poll, :exception]` - wrap each polling cycle via
    `:telemetry.span/3`. Metadata includes `:poller` (the poller process name).
  - `[:proto_rune, :bot, :rate_limited]` - emitted when a poll hits an API rate
    limit, with measurement `%{count: 1}` and metadata `:poller`, `:retry_in`
    (milliseconds until the next poll) and `:attempt` (consecutive rate-limited
    attempts).
  """

  use GenServer

  alias ProtoRune.Atproto
  alias ProtoRune.Bot.Poller.State
  alias ProtoRune.HTTPClient.Backoff
  alias ProtoRune.XRPC

  require Logger

  @type option ::
          {:name, atom}
          | {:interval, integer}
          | {:process_from, NaiveDateTime.t()}
          | {:last_seen, Date.t()}
          | {:attempt, integer}
          | {:server_pid, pid}
          | {:session, ProtoRune.Session.t()}
  @type kwargs :: nonempty_list(option)

  @spec start_link(kwargs) :: GenServer.on_start()
  def start_link(opts) do
    name = Access.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    {:ok, state} = State.new(opts)
    {:ok, state, {:continue, :poll}}
  end

  @impl true
  def handle_continue(:poll, %State{} = state) do
    {:ok, state} = poll_notifications(state)
    {:noreply, state}
  end

  @impl true
  def handle_info(:poll, %State{} = state) do
    {:ok, state} = poll_notifications(state)
    {:noreply, state}
  end

  def handle_info({:refresh_session, session}, %State{} = state) do
    {:noreply, %{state | session: session}}
  end

  @impl true
  def format_status(%{log: log, state: state}) do
    %{log: log, state: Map.take(state, [:name, :interval, :process_from, :last_seen, :attempt])}
  end

  def format_status(key), do: key

  @spec poll_notifications(State.t()) :: {:ok, State.t()}
  defp poll_notifications(%State{} = state) do
    metadata = %{poller: state.name}

    :telemetry.span([:proto_rune, :bot, :poll], metadata, fn ->
      {do_poll(state), metadata}
    end)
  end

  defp do_poll(%State{} = state) do
    case XRPC.get(state.session, "app.bsky.notification.listNotifications", http: state.http) do
      {:ok, data} -> handle_notifications(state, data)
      {:error, %XRPC.Error{reason: :rate_limited, retry_after: retry_after}} -> handle_rate_limited(state, retry_after)
      {:error, reason} -> handle_error(state, reason)
    end
  end

  # Each cycle outcome schedules the next poll exactly once; rate limits inside handle_rate_limited/2.
  defp handle_notifications(%State{} = state, %{"notifications" => []}) do
    schedule_polling(state)
    {:ok, %{state | attempt: 0}}
  end

  defp handle_notifications(%State{} = state, data) do
    last_seen = state.last_seen || state.process_from

    data["notifications"]
    |> Enum.filter(&after_last_seen?(&1, last_seen))
    |> Enum.each(fn notification ->
      Task.start(fn ->
        dispatch_notification(state, notification)
      end)
    end)

    schedule_polling(state)

    {:ok, %{state | last_seen: newest_indexed_at(data), attempt: 0}}
  end

  # Notifications arrive newest-first; the first one marks the new watermark.
  defp newest_indexed_at(data) do
    {:ok, indexed_at} = NaiveDateTime.from_iso8601(List.first(data["notifications"])["indexedAt"])
    indexed_at
  end

  defp after_last_seen?(notification, last_seen) do
    case NaiveDateTime.from_iso8601(notification["indexedAt"]) do
      {:ok, indexed_at} -> NaiveDateTime.after?(indexed_at, last_seen)
      _other -> false
    end
  end

  defp handle_rate_limited(%State{} = state, retry_after) do
    interval = retry_interval(retry_after) || backoff(state)

    :telemetry.execute(
      [:proto_rune, :bot, :rate_limited],
      %{count: 1},
      %{poller: state.name, retry_in: interval, attempt: state.attempt + 1}
    )

    Process.send_after(self(), :poll, interval)
    {:ok, %{state | attempt: state.attempt + 1}}
  end

  # The `Retry-After` header value holds seconds; plain integers are
  # already milliseconds.
  defp retry_interval(nil), do: nil
  defp retry_interval(ms) when is_integer(ms) and ms > 0, do: ms

  defp retry_interval(seconds) when is_binary(seconds) do
    case Integer.parse(seconds) do
      {secs, ""} -> to_timeout(second: secs)
      _invalid -> nil
    end
  end

  defp handle_error(%State{server_pid: pid} = state, reason) do
    send(pid, {:handle_event, :error, %{reason: reason}})
    schedule_polling(state)
    {:ok, state}
  end

  defp dispatch_notification(%State{} = state, %{"reason" => "reply", "uri" => uri}) do
    # credo:disable-for-next-line Credo.Check.Design.TagTODO
    # TODO ignore replies that aren't to the bot
    case XRPC.get(state.session, "app.bsky.feed.getPostThread",
           params: %{"uri" => uri},
           http: state.http
         ) do
      {:ok, data} -> send(state.server_pid, {:handle_event, :reply, data})
      {:error, reason} -> send(state.server_pid, {:handle_event, :error, reason})
    end
  end

  defp dispatch_notification(%State{} = state, %{"reason" => "quote", "uri" => uri}) do
    case XRPC.get(state.session, "app.bsky.feed.getPostThread",
           params: %{"uri" => uri},
           http: state.http
         ) do
      {:ok, data} -> send(state.server_pid, {:handle_event, :quote, data})
      {:error, reason} -> send(state.server_pid, {:handle_event, :error, reason})
    end
  end

  defp dispatch_notification(%State{} = state, %{"reason" => "mention", "uri" => uri}) do
    case XRPC.get(state.session, "app.bsky.feed.getPostThread",
           params: %{"uri" => uri},
           http: state.http
         ) do
      {:ok, data} -> send(state.server_pid, {:handle_event, :mention, data})
      {:error, reason} -> send(state.server_pid, {:handle_event, :error, reason})
    end
  end

  defp dispatch_notification(%State{} = state, %{"reason" => "repost"} = notf) do
    case XRPC.get(state.session, "app.bsky.feed.getPostThread",
           params: %{"uri" => notf["reasonSubject"]},
           http: state.http
         ) do
      {:ok, data} ->
        send(
          state.server_pid,
          {:handle_event, :repost, %{user: notf["author"], post: data, uri: notf["uri"]}}
        )

      {:error, reason} ->
        send(state.server_pid, {:handle_event, :error, reason})
    end
  end

  defp dispatch_notification(%State{} = state, %{"reason" => "like"} = notf) do
    reason_subject = notf["reasonSubject"]

    with {:ok, {_repo, collection, _rkey}} <- Atproto.parse_at_uri(reason_subject),
         true <- collection == "app.bsky.feed.post" do
      case XRPC.get(state.session, "app.bsky.feed.getPostThread",
             params: %{"uri" => reason_subject},
             http: state.http
           ) do
        {:ok, data} ->
          send(
            state.server_pid,
            {:handle_event, :like, %{uri: notf["uri"], user: notf["author"], subject: data}}
          )

        {:error, reason} ->
          send(state.server_pid, {:handle_event, :error, reason})
      end
    end
  end

  defp dispatch_notification(%State{} = state, %{"reason" => "follow"} = notf) do
    send(state.server_pid, {:handle_event, :follow, %{user: notf["author"], uri: notf["uri"]}})
  end

  defp dispatch_notification(_state, %{"reason" => reason}) do
    Logger.warning("[#{__MODULE__}] ==> Unhandled notification reason: #{inspect(reason)}")
  end

  @max_backoff to_timeout(minute: 5)

  # implement exponential backoff
  defp backoff(%State{interval: interval, attempt: attempt}) do
    Backoff.delay(attempt + 1, base_delay: to_timeout(second: interval), max_delay: @max_backoff)
  end

  defp schedule_polling(%State{interval: interval}) do
    Process.send_after(self(), :poll, to_timeout(second: interval))
  end
end
