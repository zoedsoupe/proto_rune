defmodule ProtoRune.HTTPClient.RateLimiter do
  @moduledoc """
  Tracks outgoing requests per key (usually the target host) in fixed
  one-minute windows and throttles callers once a configurable limit is
  reached.

  Counts are kept in an ETS table owned by this supervised process. When the
  limit for the current window is exceeded, the caller sleeps until the next
  window starts.
  """

  use GenServer

  @window_ms 60_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    if not is_atom(name) or is_nil(name) do
      {:error, :invalid_name}
    else
      GenServer.start_link(__MODULE__, name, name: name)
    end
  end

  @impl true
  def init(table_name) do
    :ets.new(table_name, [:named_table, :public, :set, {:write_concurrency, true}])
    {:ok, %{table: table_name}}
  end

  @doc """
  Registers a request for `key`, sleeping until the next window when the
  per-minute limit for the current window has been reached.

  ## Options

    * `:requests_per_minute` - the limit for `key`. A non-positive or
      non-integer value disables throttling and tracking.
    * `:table` - the named ETS table owned by a started rate limiter,
      defaulting to `ProtoRune.HTTPClient.RateLimiter`.
    * `:now_fun` - zero-arity function returning the current time in
      milliseconds. Defaults to `System.monotonic_time/1`.
    * `:sleep_fun` - one-arity function used to wait, defaults to
      `Process.sleep/1`.

  Returns `:ok` once the request may proceed.
  """
  def await_turn(key, opts \\ []) do
    case Keyword.get(opts, :requests_per_minute) do
      limit when is_integer(limit) and limit > 0 ->
        table = Keyword.get(opts, :table, __MODULE__)

        case :ets.whereis(table) do
          :undefined -> {:error, :rate_limiter_not_started}
          _tid -> throttle(key, limit, table, opts)
        end

      _disabled ->
        :ok
    end
  end

  defp throttle(key, limit, table, opts) do
    now_fun = Keyword.get(opts, :now_fun, fn -> System.monotonic_time(:millisecond) end)
    sleep_fun = Keyword.get(opts, :sleep_fun, &Process.sleep/1)

    now = now_fun.()
    window = div(now, @window_ms)
    bucket = {key, window}

    count = :ets.update_counter(table, bucket, {2, 1}, {bucket, 0})

    if count > limit do
      sleep_fun.((window + 1) * @window_ms - now)
      throttle(key, limit, table, opts)
    else
      prune(table, key, window)
      :ok
    end
  end

  defp prune(table, key, window) do
    :ets.select_delete(table, [{{{key, :"$1"}, :_}, [{:<, :"$1", window - 1}], [true]}])
    :ok
  end
end
