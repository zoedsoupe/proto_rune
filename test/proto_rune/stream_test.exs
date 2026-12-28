defmodule ProtoRune.StreamTest do
  use ExUnit.Case, async: false

  alias ProtoRune.Stream
  alias ProtoRune.Stream.Event

  @fixtures_dir Path.expand("../fixtures/firehose", __DIR__)

  defmodule FakeTransport do
    @moduledoc false

    @behaviour ProtoRune.Stream.Transport

    @impl true
    def connect(url, opts) do
      test_pid = Keyword.fetch!(opts, :test_pid)

      if fail_connect?(opts) do
        send(test_pid, :connect_failed)
        {:error, :econnrefused}
      else
        send(test_pid, {:connected, url})
        {:ok, %{test_pid: test_pid}}
      end
    end

    @impl true
    def stream(state, {:fake_binary, data}), do: {:ok, state, [{:binary, data}]}
    def stream(state, {:fake_text, data}), do: {:ok, state, [{:text, data}]}
    def stream(state, :fake_close), do: {:ok, state, [:closed]}
    def stream(state, :fake_error), do: {:error, state, :boom}
    def stream(_state, _message), do: :unknown

    @impl true
    def close(_state), do: :ok

    defp fail_connect?(opts) do
      case Keyword.get(opts, :fail_once) do
        nil -> false
        counter -> :atomics.add_get(counter, 1, 1) == 1
      end
    end
  end

  defmodule MFAHandler do
    @moduledoc false
    def deliver(event), do: send(:stream_mfa_consumer, {:mfa_event, event})
  end

  @commit """
  {
    "did": "did:plc:hoyoz2vqz74upepwfqoxcooz",
    "time_us": 1725516133891108,
    "kind": "commit",
    "commit": {
      "rev": "3l3qo2vutsw2b",
      "operation": "create",
      "collection": "place.quintal.feed.prosa",
      "rkey": "3l3qo2vutsw2b",
      "record": {"$type": "place.quintal.feed.prosa", "texto": "quintal na janela"},
      "cid": "bafyreidfayvfuwqa7qlnopdijqnbxs35ujtl4q3xnglbg5qdt5edv74zxq"
    }
  }
  """

  @identity """
  {
    "did": "did:plc:hoyoz2vqz74upepwfqoxcooz",
    "time_us": 1725516135231968,
    "kind": "identity",
    "identity": {"did": "did:plc:hoyoz2vqz74upepwfqoxcooz"}
  }
  """

  defp start_stream(opts \\ []) do
    [
      protocol: :firehose,
      handler: self(),
      transport: FakeTransport,
      transport_opts: [test_pid: self()],
      backoff_initial: 10,
      backoff_max: 50
    ]
    |> Keyword.merge(opts)
    |> Stream.start_link()
  end

  defp firehose_frame(name) do
    {:fake_binary, @fixtures_dir |> Path.join(name) |> File.read!()}
  end

  test "returns invalid_options errors for missing and invalid options without raising" do
    assert {:error, {:invalid_options, _}} = Stream.start_link([])
    assert {:error, {:invalid_options, _}} = Stream.start_link(protocol: :firehose)

    assert {:error, {:invalid_options, _}} =
             Stream.start_link(protocol: :invalid, handler: self())

    assert {:error, {:invalid_options, _}} =
             Stream.start_link(protocol: :firehose, handler: self(), cursor: -1)

    assert {:error, {:invalid_options, _}} =
             Stream.start_link(protocol: :jetstream, handler: "bad")
  end

  test "supports map options and uses name as the child spec id" do
    assert %{id: :named_stream} =
             Stream.child_spec(%{protocol: :firehose, handler: self(), name: :named_stream})

    pid =
      start_supervised!(
        {Stream,
         %{
           protocol: :firehose,
           handler: self(),
           name: :named_stream,
           transport: FakeTransport,
           transport_opts: [test_pid: self()],
           backoff_initial: 10,
           backoff_max: 50
         }}
      )

    assert_receive {:connected, _url}
    assert Process.alive?(pid)
  end

  test "uses the firehose relay endpoint and cursor query parameter" do
    {:ok, _pid} = start_stream(cursor: 32_625_482_169)

    assert_receive {:connected, url}
    assert url == "wss://bsky.network/xrpc/com.atproto.sync.subscribeRepos?cursor=32625482169"
  end

  test "delivers firehose events with the unified pid tag and invokes on_cursor" do
    test_pid = self()

    {:ok, pid} =
      start_stream(on_cursor: fn cursor -> send(test_pid, {:cursor_seen, cursor}) end)

    assert_receive {:connected, _url}
    assert Stream.cursor(pid) == nil

    send(pid, firehose_frame("frame_00.bin"))

    assert_receive {:stream, %Event{source: :firehose, type: :commit, cursor: cursor}}
    assert cursor == 32_625_482_169
    assert_receive {:cursor_seen, ^cursor}
    assert Stream.cursor(pid) == cursor
  end

  test "delivers events to function and MFA handlers" do
    test_pid = self()

    {:ok, pid} =
      start_stream(handler: fn event -> send(test_pid, {:function_event, event}) end)

    assert_receive {:connected, _url}
    send(pid, firehose_frame("frame_identity.bin"))

    assert_receive {:function_event,
                    %Event{
                      source: :firehose,
                      type: :identity,
                      did: "did:plc:hoyoz2vqz74upepwfqoxcooz"
                    }}

    Process.register(self(), :stream_mfa_consumer)
    {:ok, mfa_pid} = start_stream(handler: {MFAHandler, :deliver})
    assert_receive {:connected, _url}
    send(mfa_pid, firehose_frame("frame_delete.bin"))

    assert_receive {:mfa_event,
                    %Event{source: :firehose, type: :commit, ops: [%{action: :delete}]}}
  end

  test "connects to Jetstream with filters and delivers a unified event" do
    {:ok, pid} =
      start_stream(
        protocol: :jetstream,
        wanted_collections: ["place.quintal.feed.prosa", "place.quintal.graph.follow"],
        wanted_dids: ["did:plc:hoyoz2vqz74upepwfqoxcooz"]
      )

    assert_receive {:connected, url}
    assert url =~ "wss://jetstream2.us-east.bsky.network/subscribe?"
    assert url =~ "wantedCollections=place.quintal.feed.prosa"
    assert url =~ "wantedCollections=place.quintal.graph.follow"
    assert url =~ "wantedDids=did%3Aplc%3Ahoyoz2vqz74upepwfqoxcooz"

    send(pid, {:fake_text, @commit})

    assert_receive {:stream,
                    %Event{
                      source: :jetstream,
                      type: :commit,
                      did: "did:plc:hoyoz2vqz74upepwfqoxcooz",
                      cursor: cursor,
                      ops: [
                        %{
                          action: :create,
                          path: "place.quintal.feed.prosa/3l3qo2vutsw2b",
                          cid: "bafyreidfayvfuwqa7qlnopdijqnbxs35ujtl4q3xnglbg5qdt5edv74zxq",
                          record: %{"texto" => "quintal na janela"}
                        }
                      ]
                    }}

    assert cursor == 1_725_516_133_891_108
    assert Stream.cursor(pid) == cursor
  end

  test "tracks Jetstream cursors through on_cursor" do
    test_pid = self()

    {:ok, pid} =
      start_stream(
        protocol: :jetstream,
        on_cursor: fn cursor -> send(test_pid, {:cursor_seen, cursor}) end
      )

    assert_receive {:connected, _url}
    send(pid, {:fake_text, @identity})

    assert_receive {:stream, %Event{source: :jetstream, type: :identity, cursor: cursor}}
    assert_receive {:cursor_seen, ^cursor}
    assert Stream.cursor(pid) == cursor
  end

  test "ignores unknown messages and undecodable frames" do
    {:ok, pid} = start_stream(protocol: :jetstream)
    assert_receive {:connected, _url}

    send(pid, :some_random_message)
    send(pid, {:fake_text, "not json"})
    send(pid, {:fake_text, ~s({"kind":"commit"})})

    refute_receive {:stream, _event}
    assert Process.alive?(pid)
  end

  test "reconnects and resumes from the last cursor" do
    {:ok, pid} = start_stream()
    assert_receive {:connected, _url}
    send(pid, firehose_frame("frame_00.bin"))
    assert_receive {:stream, %Event{cursor: cursor}}
    send(pid, :fake_close)

    assert_receive {:connected, url}
    assert url =~ "cursor=#{cursor}"
    assert Process.alive?(pid)
  end

  test "Jetstream reconnects and resumes from its time_us cursor" do
    {:ok, pid} = start_stream(protocol: :jetstream)
    assert_receive {:connected, _url}
    send(pid, {:fake_text, @identity})
    assert_receive {:stream, %Event{cursor: cursor}}
    send(pid, :fake_close)

    assert_receive {:connected, url}
    assert url =~ "cursor=#{cursor}"
    assert Process.alive?(pid)
  end

  test "retries after initial connect failure and transport errors" do
    counter = :atomics.new(1, signed: false)
    {:ok, pid} = start_stream(transport_opts: [test_pid: self(), fail_once: counter])
    assert_receive :connect_failed
    assert_receive {:connected, _url}

    send(pid, :fake_error)
    assert_receive {:connected, _url}
    assert Process.alive?(pid)
  end

  test "stops with stream_disconnected when auto_reconnect is false" do
    Process.flag(:trap_exit, true)
    {:ok, pid} = start_stream(auto_reconnect: false)
    assert_receive {:connected, _url}

    send(pid, :fake_close)

    assert_receive {:EXIT, ^pid, {:stream_disconnected, :closed}}, 1_000
  end
end
