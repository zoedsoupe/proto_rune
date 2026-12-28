defmodule ProtoRune.BotTest do
  use ExUnit.Case, async: true

  alias ProtoRune.Bot
  alias ProtoRune.Bot.Consumer
  alias ProtoRune.Bot.Poller
  alias ProtoRune.Client
  alias ProtoRune.XRPC.Error

  defmodule InitBot do
    @moduledoc false
    @behaviour Bot

    @impl true
    def init(opts), do: {:ok, Keyword.get(opts, :initial_state, 0)}

    @impl true
    def handle_event({:ok_result, _payload}, state), do: {:ok, state + 1}
    def handle_event({:error_result, _payload}, _state), do: {:error, :failed}
    def handle_event({_event, _payload}, _state), do: :ok
  end

  defmodule BotWithoutInit do
    @moduledoc false
    @behaviour Bot

    @impl true
    def handle_event({_event, _payload}, state), do: {:ok, state}
  end

  defmodule ConsumerBot do
    @moduledoc false
    @behaviour Bot

    @impl true
    def init(opts), do: {:ok, Keyword.get(opts, :initial_state, 0)}

    @impl true
    def handle_event({event_type, %{test_pid: test_pid}}, state) do
      send(test_pid, {:handled, event_type})
      {:ok, state + 1}
    end

    def handle_event({:fail, _payload}, _state), do: {:error, :failed}
  end

  @session %ProtoRune.Atproto.Session{
    access_jwt: "test-token",
    refresh_jwt: "test-refresh",
    did: "did:plc:test",
    handle: "bot.test"
  }

  @process_from ~N[2024-01-01 00:00:00]

  describe "ProtoRune.Bot" do
    test "initializes bots with or without init/1" do
      assert {:ok, 4} = Bot.init_bot(InitBot, initial_state: 4)
      assert {:ok, nil} = Bot.init_bot(BotWithoutInit)
    end

    test "normalizes callback results from dispatch" do
      assert {:ok, 2} = Bot.dispatch(InitBot, {:ok_result, nil}, 1)
      assert {:ok, 1} = Bot.dispatch(InitBot, {:anything, nil}, 1)
      assert {:error, :failed} = Bot.dispatch(InitBot, {:error_result, nil}, 1)
    end
  end

  describe "ProtoRune.Bot.Consumer" do
    test "handles bot and stream messages and synchronous events" do
      consumer = start_consumer()

      send(consumer, {:bot_event, {:mention, %{test_pid: self()}}})
      assert_receive {:handled, :mention}
      assert eventually(fn -> Consumer.state(consumer) == 1 end)

      send(consumer, {:stream, %{test_pid: self()}})
      assert_receive {:handled, :stream}
      assert eventually(fn -> Consumer.state(consumer) == 2 end)

      assert {:ok, 3} = Consumer.handle_event(consumer, {:reply, %{test_pid: self()}})
      assert_receive {:handled, :reply}
      assert Consumer.state(consumer) == 3
    end

    test "keeps state and reports errors from synchronous dispatch" do
      consumer = start_consumer()

      assert {:error, :failed} = Consumer.handle_event(consumer, {:fail, %{}})
      assert Consumer.state(consumer) == 0
    end

    test "returns invalid options errors for bad configuration" do
      assert {:error, {:invalid_options, _reason}} = Consumer.start_link([])
      assert {:error, {:invalid_options, _reason}} = Consumer.start_link(bot: self())
    end
  end

  describe "ProtoRune.Bot.Poller" do
    test "dispatches each supported notification type" do
      notifications = [
        notification("follow", "2024-01-07T00:00:00"),
        notification(
          "repost",
          "2024-01-06T00:00:00",
          "at://did:plc:test/app.bsky.feed.post/repost"
        ),
        notification("like", "2024-01-05T00:00:00", "at://did:plc:test/app.bsky.feed.post/like"),
        notification("quote", "2024-01-04T00:00:00"),
        notification("reply", "2024-01-03T00:00:00"),
        notification("mention", "2024-01-02T00:00:00")
      ]

      start_poller(self(), fn request ->
        if String.contains?(request.url, "getPostThread") do
          success(%{"thread" => %{}})
        else
          success(%{"notifications" => notifications})
        end
      end)

      event_types = for _ <- 1..6, do: receive_event_type()

      assert Enum.sort(event_types) ==
               Enum.sort([:mention, :reply, :quote, :like, :repost, :follow])
    end

    test "wraps listNotifications errors in a reason map" do
      start_poller(self(), fn _request -> error(500, %{"error" => "ServerError"}) end)

      assert_receive {:bot_event, {:error, %{reason: %Error{http_status: 500}}}}
    end

    test "wraps getPostThread errors in a reason map" do
      notifications = [notification("mention", "2024-01-02T00:00:00")]

      start_poller(self(), fn request ->
        if String.contains?(request.url, "getPostThread") do
          error(500, %{"error" => "ServerError"})
        else
          success(%{"notifications" => notifications})
        end
      end)

      assert_receive {:bot_event, {:error, %{reason: %Error{http_status: 500}}}}
    end

    test "uses Retry-After for rate-limit backoff" do
      test_pid = self()

      client =
        Client.new(@session,
          handler: fn _request, _opts ->
            send(test_pid, :poll_requested)
            {:ok, %{status: 429, headers: %{"retry-after" => ["30"]}, body: %{}}}
          end
        )

      start_supervised!(
        {Poller, client: client, handler: self(), interval: 1, process_from: @process_from}
      )

      assert_receive :poll_requested
      refute_receive :poll_requested, 100
      refute_receive {:bot_event, _event}, 0
    end

    test "returns invalid options errors for bad configuration" do
      assert {:error, {:invalid_options, _reason}} = Poller.start_link([])
      assert {:error, {:invalid_options, _reason}} = Poller.start_link(client: @session)

      assert {:error, {:invalid_options, _reason}} =
               Poller.start_link(client: :invalid, handler: self())
    end

    test "child specs use the configured name as id" do
      spec = Poller.child_spec(name: :poller, client: @session, handler: self())
      assert spec.id == :poller
    end
  end

  defp start_consumer do
    start_supervised!({Consumer, bot: ConsumerBot, init_opts: [initial_state: 0]})
  end

  defp start_poller(handler, response_fun) do
    client =
      Client.new(@session,
        handler: fn request, _opts -> response_fun.(request) end
      )

    start_supervised!(
      {Poller, client: client, handler: handler, interval: 60, process_from: @process_from}
    )
  end

  defp notification(reason, indexed_at, reason_subject \\ nil) do
    %{
      "reason" => reason,
      "uri" => "at://did:plc:test/app.bsky.feed.post/#{reason}",
      "reasonSubject" => reason_subject,
      "author" => %{"handle" => "author.test"},
      "indexedAt" => indexed_at
    }
  end

  defp receive_event_type do
    assert_receive {:bot_event, {event_type, _payload}}, 1_000
    event_type
  end

  defp success(body), do: {:ok, %{status: 200, headers: %{}, body: body}}
  defp error(status, body), do: {:ok, %{status: status, headers: %{}, body: body}}

  defp eventually(fun, attempts \\ 20)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(5)
      eventually(fun, attempts - 1)
    end
  end
end
