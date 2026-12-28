defmodule ProtoRune.Bot.Poller do
  @moduledoc """
  Opt-in GenServer that polls Bluesky notifications and delivers bot events.

  Add the poller to a supervision tree and provide a client and event handler.
  It does not authenticate or manage credentials; use `update_client/2` when a
  refreshed client or session is available.
  """

  use GenServer

  alias ProtoRune.Atproto
  alias ProtoRune.Bot
  alias ProtoRune.Client
  alias ProtoRune.HTTPClient.Backoff
  alias ProtoRune.XRPC
  alias ProtoRune.XRPC.Error

  @max_backoff to_timeout(minute: 5)

  @type handler :: pid() | (Bot.event() -> term()) | {module(), atom()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case validate_options(opts) do
      {:ok, state, name} ->
        server_opts = if is_nil(name), do: [], else: [name: name]
        GenServer.start_link(__MODULE__, state, server_opts)

      {:error, reason} ->
        {:error, {:invalid_options, reason}}
    end
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      shutdown: 5_000,
      type: :worker
    }
  end

  @doc "Replaces the client or its session without restarting the poller."
  @spec update_client(GenServer.server(), Client.t() | ProtoRune.Session.t()) :: :ok
  def update_client(server, client), do: GenServer.cast(server, {:update_client, client})

  @impl true
  def init(state) do
    {:ok, %{state | name: state.name || self()}, {:continue, :poll}}
  end

  @impl true
  def handle_continue(:poll, state), do: {:noreply, poll(state)}

  @impl true
  def handle_info(:poll, state), do: {:noreply, poll(state)}

  @impl true
  def handle_cast({:update_client, %Client{} = client}, state) do
    {:noreply, %{state | client: client}}
  end

  def handle_cast({:update_client, %{__struct__: module} = session}, state)
      when is_atom(module) do
    if session_module?(module) do
      {:noreply, %{state | client: %{state.client | session: session}}}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:update_client, _client}, state), do: {:noreply, state}

  defp poll(state) do
    metadata = %{poller: state.name}

    :telemetry.span([:proto_rune, :bot, :poll], metadata, fn ->
      next_state = do_poll(state)
      {next_state, metadata}
    end)
  end

  defp do_poll(state) do
    case XRPC.get(state.client, "app.bsky.notification.listNotifications") do
      {:ok, %{"notifications" => notifications}} when is_list(notifications) ->
        handle_notifications(state, notifications)

      {:ok, data} when is_map(data) ->
        handle_notifications(state, Map.get(data, "notifications", []))

      {:error, %Error{reason: :rate_limited, retry_after: retry_after}} ->
        handle_rate_limited(state, retry_after)

      {:error, reason} ->
        deliver_event(state.handler, {:error, %{reason: reason}})
        schedule_poll(state, state.interval * 1_000)
        state

      other ->
        deliver_event(state.handler, {:error, %{reason: {:invalid_response, other}}})
        schedule_poll(state, state.interval * 1_000)
        state
    end
  end

  defp handle_notifications(state, []) do
    schedule_poll(state, state.interval * 1_000)
    %{state | attempt: 0}
  end

  defp handle_notifications(state, notifications) do
    watermark = state.last_seen || state.process_from

    notifications
    |> Enum.filter(&after_watermark?(&1, watermark))
    |> Enum.each(&dispatch_notification(state, &1))

    schedule_poll(state, state.interval * 1_000)

    case newest_indexed_at(notifications) do
      %NaiveDateTime{} = last_seen -> %{state | last_seen: last_seen, attempt: 0}
      nil -> %{state | attempt: 0}
    end
  end

  defp after_watermark?(%{"indexedAt" => value}, watermark) when is_binary(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, indexed_at} -> NaiveDateTime.after?(indexed_at, watermark)
      {:error, _reason} -> false
    end
  end

  defp after_watermark?(_notification, _watermark), do: false

  # Notification lists are returned newest-first, so the first valid timestamp
  # is the watermark for the next cycle.
  defp newest_indexed_at(notifications) do
    Enum.find_value(notifications, fn
      %{"indexedAt" => value} when is_binary(value) ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, indexed_at} -> indexed_at
          {:error, _reason} -> nil
        end

      _notification ->
        nil
    end)
  end

  defp handle_rate_limited(state, retry_after) do
    retry_after = Backoff.parse_retry_after(retry_after)

    delay =
      Backoff.delay(state.attempt + 1,
        base_delay: state.interval * 1_000,
        max_delay: @max_backoff,
        retry_after: retry_after
      )

    attempt = state.attempt + 1

    :telemetry.execute(
      [:proto_rune, :bot, :rate_limited],
      %{count: 1},
      %{poller: state.name, retry_in: delay, attempt: attempt}
    )

    schedule_poll(state, delay)
    %{state | attempt: attempt}
  end

  defp dispatch_notification(state, %{"reason" => "mention", "uri" => uri}) do
    dispatch_thread(state, :mention, uri, & &1)
  end

  defp dispatch_notification(state, %{"reason" => "reply", "uri" => uri}) do
    dispatch_thread(state, :reply, uri, & &1)
  end

  defp dispatch_notification(state, %{"reason" => "quote", "uri" => uri}) do
    dispatch_thread(state, :quote, uri, & &1)
  end

  defp dispatch_notification(state, %{"reason" => "repost"} = notification) do
    uri = notification["reasonSubject"]

    dispatch_thread(state, :repost, uri, fn post ->
      %{user: notification["author"], post: post, uri: notification["uri"]}
    end)
  end

  defp dispatch_notification(state, %{"reason" => "like"} = notification) do
    reason_subject = notification["reasonSubject"]

    with {:ok, {_repo, "app.bsky.feed.post", _rkey}} <- Atproto.parse_at_uri(reason_subject) do
      dispatch_thread(state, :like, reason_subject, fn subject ->
        %{uri: notification["uri"], user: notification["author"], subject: subject}
      end)
    end
  end

  defp dispatch_notification(state, %{"reason" => "follow"} = notification) do
    deliver_event(state.handler, {
      :follow,
      %{user: notification["author"], uri: notification["uri"]}
    })
  end

  defp dispatch_notification(_state, _notification), do: :ok

  defp dispatch_thread(state, event_type, uri, payload_fun) do
    case XRPC.get(state.client, "app.bsky.feed.getPostThread", params: %{"uri" => uri}) do
      {:ok, data} ->
        deliver_event(state.handler, {event_type, payload_fun.(data)})

      {:error, reason} ->
        deliver_event(state.handler, {:error, %{reason: reason}})
    end
  end

  defp deliver_event(pid, event) when is_pid(pid), do: send(pid, {:bot_event, event})
  defp deliver_event(fun, event) when is_function(fun, 1), do: fun.(event)
  defp deliver_event({module, function}, event), do: apply(module, function, [event])

  defp schedule_poll(_state, delay), do: Process.send_after(self(), :poll, delay)

  defp validate_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, client} <- required_client(opts),
           {:ok, handler} <- required_handler(opts),
           {:ok, interval} <- validate_interval(Keyword.get(opts, :interval, 30)),
           {:ok, process_from} <-
             validate_process_from(Keyword.get(opts, :process_from, NaiveDateTime.utc_now())),
           {:ok, name} <- validate_name(Keyword.get(opts, :name)) do
        state = %{
          client: client,
          handler: handler,
          interval: interval,
          process_from: process_from,
          last_seen: nil,
          attempt: 0,
          name: name
        }

        {:ok, state, name}
      end
    else
      {:error, :expected_keyword_list}
    end
  end

  defp validate_options(_opts), do: {:error, :expected_keyword_list}

  defp required_client(opts) do
    case Keyword.fetch(opts, :client) do
      {:ok, client} -> normalize_client(client)
      :error -> {:error, :client_required}
    end
  end

  defp normalize_client(%Client{} = client), do: {:ok, client}

  defp normalize_client(%{__struct__: module} = session) when is_atom(module) do
    if session_module?(module) do
      {:ok, Client.new(session)}
    else
      {:error, :invalid_client}
    end
  end

  defp normalize_client(_client), do: {:error, :invalid_client}

  defp session_module?(module) do
    function_exported?(module, :service_url, 1) and
      function_exported?(module, :authorization_headers, 3)
  end

  defp required_handler(opts) do
    case Keyword.fetch(opts, :handler) do
      {:ok, handler} -> validate_handler(handler)
      :error -> {:error, :handler_required}
    end
  end

  defp validate_handler(handler) when is_pid(handler), do: {:ok, handler}
  defp validate_handler(handler) when is_function(handler, 1), do: {:ok, handler}

  defp validate_handler({module, function}) when is_atom(module) and is_atom(function) do
    if function_exported?(module, function, 1) do
      {:ok, {module, function}}
    else
      {:error, :invalid_handler}
    end
  end

  defp validate_handler(_handler), do: {:error, :invalid_handler}

  defp validate_interval(interval) when is_integer(interval) and interval > 0, do: {:ok, interval}

  defp validate_interval(_interval), do: {:error, :invalid_interval}

  defp validate_process_from(%NaiveDateTime{} = process_from), do: {:ok, process_from}
  defp validate_process_from(_process_from), do: {:error, :invalid_process_from}

  defp validate_name(nil), do: {:ok, nil}
  defp validate_name(name) when is_atom(name), do: {:ok, name}
  defp validate_name({:global, _name} = name), do: {:ok, name}

  defp validate_name({:via, module, _name} = name) when is_atom(module) do
    callbacks = [register_name: 2, whereis_name: 1, unregister_name: 1, send: 2]

    if Enum.all?(callbacks, fn {function, arity} ->
         function_exported?(module, function, arity)
       end) do
      {:ok, name}
    else
      {:error, :invalid_name}
    end
  end

  defp validate_name(_name), do: {:error, :invalid_name}
end
