defmodule ProtoRune.SupervisorTest do
  use ProtoRune.TestCase, async: false

  alias ProtoRune.HTTPClient
  alias ProtoRune.Instance

  defp ok_response, do: {:ok, %{status: 200, headers: %{}, body: %{}}}

  test "starts a default instance with the httpc adapter" do
    name = Module.concat(__MODULE__, DefaultInstance)
    start_supervised!({ProtoRune, name: name})

    assert {:ok, config} = Instance.fetch(name)
    assert config.adapter == ProtoRune.HTTPClient.Adapters.Httpc
    assert config.finch == nil
    assert is_pid(Process.whereis(config.task_supervisor))
  end

  test "starts an owned Finch pool when finch is true" do
    name = Module.concat(__MODULE__, OwnedFinchInstance)
    start_supervised!({ProtoRune, name: name, finch: true})

    assert {:ok, config} = Instance.fetch(name)
    assert config.adapter == ProtoRune.HTTPClient.Adapters.Finch
    assert config.finch == Module.concat(name, Finch)
    assert is_pid(Process.whereis(config.finch))
  end

  test "reuses an external Finch pool without starting another pool" do
    name = Module.concat(__MODULE__, ExternalFinchInstance)
    external_pool = Module.concat(__MODULE__, ExternalFinchPool)

    start_supervised!({Finch, name: external_pool})
    start_supervised!({ProtoRune, name: name, finch: external_pool})

    assert {:ok, config} = Instance.fetch(name)
    assert config.adapter == ProtoRune.HTTPClient.Adapters.Finch
    assert config.finch == external_pool
    assert is_pid(Process.whereis(external_pool))
    assert Process.whereis(Module.concat(name, Finch)) == nil
  end

  test "isolates instance configuration and rate limiters" do
    first_name = Module.concat(__MODULE__, FirstInstance)
    second_name = Module.concat(__MODULE__, SecondInstance)
    test_pid = self()

    {:ok, first_clock} = Agent.start_link(fn -> 0 end)
    {:ok, second_clock} = Agent.start_link(fn -> 0 end)

    first_rate_limit = [
      requests_per_minute: 1,
      now_fun: fn -> Agent.get(first_clock, & &1) end,
      sleep_fun: fn ms ->
        send(test_pid, {:slept, :first, ms})
        Agent.update(first_clock, &(&1 + ms))
      end
    ]

    second_rate_limit = [
      requests_per_minute: 1,
      now_fun: fn -> Agent.get(second_clock, & &1) end,
      sleep_fun: fn ms ->
        send(test_pid, {:slept, :second, ms})
        Agent.update(second_clock, &(&1 + ms))
      end
    ]

    start_supervised!(%{
      id: :first_proto_rune_instance,
      start:
        {ProtoRune, :start_link,
         [[name: first_name, retry: [max_attempts: 1], rate_limit: first_rate_limit]]},
      type: :supervisor
    })

    start_supervised!(%{
      id: :second_proto_rune_instance,
      start:
        {ProtoRune, :start_link,
         [[name: second_name, retry: [max_attempts: 4], rate_limit: second_rate_limit]]},
      type: :supervisor
    })

    assert {:ok, first} = Instance.fetch(first_name)
    assert {:ok, second} = Instance.fetch(second_name)
    assert first.retry == [max_attempts: 1]
    assert second.retry == [max_attempts: 4]
    refute first.rate_limiter == second.rate_limiter

    url = "https://example.com/xrpc/test"
    http = fake_http(fn _method, _url, _opts -> ok_response() end)

    assert {:ok, %{status: 200}} = HTTPClient.request(:get, url, [{:instance, first_name} | http])

    assert {:ok, %{status: 200}} =
             HTTPClient.request(:get, url, [{:instance, second_name} | http])

    refute_received {:slept, _, _}

    assert {:ok, %{status: 200}} = HTTPClient.request(:get, url, [{:instance, first_name} | http])
    assert_received {:slept, :first, 60_000}

    assert {:ok, %{status: 200}} =
             HTTPClient.request(:get, url, [{:instance, second_name} | http])

    assert_received {:slept, :second, 60_000}
  end

  test "returns errors for invalid options without raising" do
    assert {:error, {:invalid_option, :name, "must be a non-nil atom"}} = ProtoRune.start_link()

    assert {:error, {:invalid_option, :name, "must be a non-nil atom"}} =
             ProtoRune.start_link(name: "not-an-atom")

    assert {:error,
            {:invalid_option, :finch, "must be false, true, a pool name atom, or a keyword list"}} =
             ProtoRune.start_link(name: Module.concat(__MODULE__, InvalidFinch), finch: "invalid")
  end

  test "removes instance config after its supervisor stops" do
    name = Module.concat(__MODULE__, StoppedInstance)
    start_supervised!({ProtoRune, name: name})

    assert {:ok, _config} = Instance.fetch(name)
    assert :ok = stop_supervised!(ProtoRune.Supervisor)
    assert {:error, :not_started} = Instance.fetch(name)
  end
end
