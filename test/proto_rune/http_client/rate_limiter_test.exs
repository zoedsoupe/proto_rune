defmodule ProtoRune.HTTPClient.RateLimiterTest do
  use ExUnit.Case, async: false

  alias ProtoRune.HTTPClient.RateLimiter

  setup do
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    table = String.to_atom("rate_limiter_test_#{System.unique_integer([:positive])}")
    start_supervised!({RateLimiter, name: table})

    now_fun = fn -> Agent.get(clock, & &1) end
    sleep_fun = fn ms -> Agent.update(clock, &(&1 + ms)) end

    {:ok,
     key: {:test, make_ref()}, table: table, clock: clock, now_fun: now_fun, sleep_fun: sleep_fun}
  end

  test "allows requests under the limit", %{
    key: key,
    table: table,
    now_fun: now_fun,
    sleep_fun: sleep_fun
  } do
    for _ <- 1..5 do
      assert :ok =
               RateLimiter.await_turn(key,
                 requests_per_minute: 5,
                 table: table,
                 now_fun: now_fun,
                 sleep_fun: sleep_fun
               )
    end
  end

  test "sleeps until the next window once the limit is reached", %{
    key: key,
    table: table,
    clock: clock,
    now_fun: now_fun,
    sleep_fun: sleep_fun
  } do
    opts = [requests_per_minute: 3, table: table, now_fun: now_fun, sleep_fun: sleep_fun]

    for _ <- 1..3, do: RateLimiter.await_turn(key, opts)

    assert Agent.get(clock, & &1) == 0

    assert :ok = RateLimiter.await_turn(key, opts)
    assert Agent.get(clock, & &1) == 60_000
  end

  test "tracks keys independently", %{table: table, now_fun: now_fun, sleep_fun: sleep_fun} do
    opts = [requests_per_minute: 1, table: table, now_fun: now_fun, sleep_fun: sleep_fun]

    assert :ok = RateLimiter.await_turn({:test, make_ref()}, opts)
    assert :ok = RateLimiter.await_turn({:test, make_ref()}, opts)
  end

  test "does not track when disabled", %{key: key} do
    assert :ok = RateLimiter.await_turn(key, requests_per_minute: nil)
    assert :ok = RateLimiter.await_turn(key, requests_per_minute: false)
  end

  test "returns an error when the rate limiter table is not started", %{key: key} do
    table = String.to_atom("unstarted_rate_limiter_#{System.unique_integer([:positive])}")

    assert {:error, :rate_limiter_not_started} =
             RateLimiter.await_turn(key, requests_per_minute: 1, table: table)
  end
end
