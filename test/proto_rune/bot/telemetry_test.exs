defmodule ProtoRune.Bot.TelemetryTest do
  use ExUnit.Case, async: true

  alias ProtoRune.Bot.Consumer
  alias ProtoRune.Bot.Poller
  alias ProtoRune.Client

  @event_span [:proto_rune, :bot, :event]
  @poll_span [:proto_rune, :bot, :poll]
  @rate_limited [:proto_rune, :bot, :rate_limited]
  @event_start @event_span ++ [:start]
  @event_stop @event_span ++ [:stop]
  @poll_start @poll_span ++ [:start]
  @poll_stop @poll_span ++ [:stop]

  defmodule TestBot do
    @moduledoc false
    @behaviour ProtoRune.Bot

    @impl true
    def init(_opts), do: {:ok, 0}

    @impl true
    def handle_event({_event_type, _payload}, state), do: {:ok, state + 1}
  end

  @session %ProtoRune.Atproto.Session{
    access_jwt: "test-token",
    refresh_jwt: "test-refresh",
    did: "did:plc:test",
    handle: "bot.test"
  }

  setup do
    test_pid = self()
    handler_id = "bot-telemetry-#{System.unique_integer([:positive])}"

    events = [
      @event_start,
      @event_stop,
      @event_span ++ [:exception],
      @poll_start,
      @poll_stop,
      @poll_span ++ [:exception],
      @rate_limited
    ]

    :telemetry.attach_many(
      handler_id,
      events,
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok
  end

  test "consumer event handling emits the event span" do
    consumer_name = String.to_atom("telemetry_consumer_#{System.unique_integer([:positive])}")
    consumer = start_supervised!({Consumer, bot: TestBot, name: consumer_name})

    assert {:ok, 1} = Consumer.handle_event(consumer, {:mention, %{}})

    assert_receive {:telemetry, @event_start, %{system_time: _}, %{bot: TestBot, event: :mention}}

    assert_receive {:telemetry, @event_stop, %{duration: duration},
                    %{bot: TestBot, event: :mention}}

    assert is_integer(duration)
  end

  test "polling emits a poll span" do
    name = String.to_atom("telemetry_poller_#{System.unique_integer([:positive])}")

    client =
      Client.new(@session,
        handler: fn _request, _opts -> success(%{"notifications" => []}) end
      )

    start_supervised!(
      {Poller,
       client: client,
       handler: self(),
       name: name,
       interval: 60,
       process_from: ~N[2024-01-01 00:00:00]}
    )

    assert_receive {:telemetry, @poll_start, %{system_time: _}, %{poller: ^name}}
    assert_receive {:telemetry, @poll_stop, %{duration: duration}, %{poller: ^name}}
    assert is_integer(duration)
  end

  test "rate limited polls emit the Retry-After backoff" do
    name = String.to_atom("rate_limited_poller_#{System.unique_integer([:positive])}")

    client =
      Client.new(@session,
        handler: fn _request, _opts ->
          {:ok, %{status: 429, headers: %{"retry-after" => ["30"]}, body: %{}}}
        end
      )

    start_supervised!(
      {Poller,
       client: client,
       handler: self(),
       name: name,
       interval: 1,
       process_from: ~N[2024-01-01 00:00:00]}
    )

    assert_receive {:telemetry, @rate_limited, %{count: 1},
                    %{poller: ^name, retry_in: 30_000, attempt: 1}}
  end

  defp success(body), do: {:ok, %{status: 200, headers: %{}, body: body}}
end
