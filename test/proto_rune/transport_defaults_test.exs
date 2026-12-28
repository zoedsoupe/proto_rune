defmodule ProtoRune.TransportDefaultsTest do
  use ExUnit.Case, async: true

  alias ProtoRune.Stream
  alias ProtoRune.Stream.Transport.Mint

  defmodule SpecFakeTransport do
    @moduledoc false
    @behaviour ProtoRune.Stream.Transport

    @impl true
    def connect(_url, opts) do
      send(Keyword.fetch!(opts, :test_pid), :connected)
      {:ok, %{}}
    end

    @impl true
    def stream(_state, _message), do: :unknown

    @impl true
    def close(_state), do: :ok
  end

  test "both protocols default to Mint transport" do
    for {protocol, name} <- [firehose: :firehose_default, jetstream: :jetstream_default] do
      pid =
        start_supervised!(
          {Stream,
           protocol: protocol,
           name: name,
           handler: self(),
           relay: "ws://127.0.0.1:1",
           backoff_initial: 50}
        )

      assert :sys.get_state(pid).transport == Mint
    end
  end

  test "the unified stream is a supervision-tree entry point" do
    opts = [protocol: :firehose, handler: self()]

    assert %{
             id: Stream,
             start: {Stream, :start_link, [^opts]}
           } = Stream.child_spec(opts)
  end

  test "firehose and Jetstream streams start under a supervisor" do
    transport_opts = [test_pid: self()]
    handler = self()

    children = [
      {Stream,
       protocol: :firehose,
       name: :firehose_stream,
       handler: handler,
       transport: SpecFakeTransport,
       transport_opts: transport_opts},
      {Stream,
       protocol: :jetstream,
       name: :jetstream_stream,
       handler: handler,
       transport: SpecFakeTransport,
       transport_opts: transport_opts}
    ]

    assert {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
    assert_receive :connected
    assert_receive :connected
    assert Process.alive?(sup)
    assert Mint == Mint
  end
end
