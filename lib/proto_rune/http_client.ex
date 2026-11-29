defmodule ProtoRune.HTTPClient do
  @moduledoc """
  The `HTTPClient` module handles HTTP requests to external services. It provides a simple interface for making GET and POST requests and handling responses.

  ## Rate limiting and retries

  Responses with status 429 are retried with exponential backoff, honoring
  the `Retry-After` header when present.

  Requests can also be throttled per host in one-minute windows: once the
  configured limit is reached, the caller sleeps until the next window.
  Throttling is disabled by default. Configure `:rate_limit` and `:retry`
  per request or on a supervised ProtoRune instance. Per-request settings
  can be disabled with `false`:

      HTTPClient.request(:get, url, retry: [max_attempts: 1])
      HTTPClient.request(:get, url, rate_limit: false)

  The `:adapter` option overrides the adapter for a single request. The
  default adapter is `ProtoRune.HTTPClient.Adapters.Httpc`; Finch is optional
  and can be configured with a supervised `ProtoRune` instance. Pass the
  instance name with `:instance` to use its adapter, retry, rate-limit, and
  SSRF configuration:

      HTTPClient.request(:get, url, adapter: MyApp.HTTPStub)
      HTTPClient.request(:get, url, instance: MyApp.ProtoRune)

  Retry options:

    * `:max_attempts` - total attempts, including the first one (default 3)
    * `:base_delay` - backoff delay for the first retry in ms (default 500)
    * `:max_delay` - ceiling for the backoff delay in ms (default 10_000)
    * `:sleep_fun` - one-arity function used to wait between attempts,
      defaults to `Process.sleep/1`
  """

  alias ProtoRune.HTTPClient.Adapters.Httpc
  alias ProtoRune.HTTPClient.Backoff
  alias ProtoRune.HTTPClient.RateLimiter

  @default_retry [max_attempts: 3, base_delay: 500, max_delay: 10_000]

  def request(method, url, opts \\ []) do
    {instance, opts} = Keyword.pop(opts, :instance)
    {adapter_override, opts} = Keyword.pop(opts, :adapter)
    {retry_opts, opts} = Keyword.pop(opts, :retry, [])
    {rate_limit_opts, opts} = Keyword.pop(opts, :rate_limit, [])

    with {:ok, instance_cfg} <- fetch_instance(instance) do
      adapter =
        adapter_override ||
          (instance_cfg && instance_cfg.adapter) || Httpc

      opts =
        if instance_cfg && instance_cfg.finch && not Keyword.has_key?(opts, :finch) do
          Keyword.put(opts, :finch, instance_cfg.finch)
        else
          opts
        end

      retry = retry_config(instance_cfg, retry_opts)
      rate_limit = rate_limit_config(instance_cfg, rate_limit_opts)

      with :ok <- RateLimiter.await_turn(host_key(url), rate_limit) do
        do_request(method, url, opts, retry, 1, adapter)
      end
    end
  end

  defp fetch_instance(nil), do: {:ok, nil}
  defp fetch_instance(name) when is_atom(name), do: ProtoRune.Instance.fetch(name)

  defp do_request(method, url, opts, retry, attempt, adapter) do
    adapter = adapter || Httpc

    case adapter.request(method, url, opts) do
      {:ok, %{status: 429} = response} = result ->
        if attempt < retry[:max_attempts] do
          delay =
            Backoff.delay(attempt,
              base_delay: retry[:base_delay],
              max_delay: retry[:max_delay],
              retry_after: Backoff.retry_after_ms(response)
            )

          retry[:sleep_fun].(delay)
          do_request(method, url, opts, retry, attempt + 1, adapter)
        else
          result
        end

      other ->
        other
    end
  end

  defp retry_config(instance_cfg, false) do
    retry_config(instance_cfg, max_attempts: 1)
  end

  defp retry_config(instance_cfg, overrides) do
    config = if instance_cfg, do: instance_cfg.retry

    @default_retry
    |> Keyword.merge(config || [])
    |> Keyword.merge(overrides)
    |> Keyword.put_new(:sleep_fun, &Process.sleep/1)
  end

  defp rate_limit_config(instance_cfg, false) do
    rate_limit_config(instance_cfg, requests_per_minute: nil)
  end

  defp rate_limit_config(instance_cfg, overrides) do
    config = if instance_cfg, do: instance_cfg.rate_limit

    rate_limit =
      [requests_per_minute: nil]
      |> Keyword.merge(config || [])
      |> Keyword.merge(overrides)

    if instance_cfg && not Keyword.has_key?(overrides, :table) do
      Keyword.put(rate_limit, :table, instance_cfg.rate_limiter)
    else
      rate_limit
    end
  end

  defp host_key(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) -> host
      _uri -> url
    end
  end

  @doc """
  Reads a header value from a response headers collection,
  case-insensitively.

  Adapters deliver headers either as a list of `{name, value}` tuples
  (Finch) or as a map of downcased names to value lists; both shapes are
  accepted. Returns `nil` when the header is absent.
  """
  @spec get_header(term(), String.t()) :: String.t() | nil
  def get_header(headers, name) when is_list(headers) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  def get_header(headers, name) when is_map(headers) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value |> List.wrap() |> List.first()
    end)
  end

  def get_header(_headers, _name), do: nil
end
