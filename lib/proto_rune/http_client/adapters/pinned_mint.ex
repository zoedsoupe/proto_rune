defmodule ProtoRune.HTTPClient.Adapters.PinnedMint do
  @moduledoc """
  The `ProtoRune.HTTPClient.Adapter` implementation backed by `Mint`.

  Unlike a connection-pool adapter, each request opens its own connection,
  resolves the destination hostname through `ProtoRune.HTTPClient.Address`,
  and pins the socket to one validated IP address.  The original hostname is
  still passed to Mint as `:hostname`, so TLS SNI, certificate hostname
  verification, and the HTTP `Host` header all use the name from the URL.

  When `:resolved_addresses` is present (for example, supplied by
  `ProtoRune.HTTPClient.SSRF`), those checked addresses are used directly and
  no DNS lookup is performed. If a connection attempt fails, the remaining
  validated addresses are tried in order.

  With `refuse_private_addresses: true`, only HTTPS URLs are accepted and the
  destination must already have passed the SSRF address checks. Without that
  option, HTTP is also supported for local development.

  ## Options

    * `:json` / `:form` / `:body` - request body encodings matching the Finch
      adapter. JSON and form bodies get the corresponding content type unless
      one was supplied in `:headers`.
    * `:headers` - a list of `{name, value}` request headers
    * `:timeout` - receive timeout in milliseconds (default: `15_000`)
    * `:max_body_bytes` - optional positive response body limit. A declared
      `content-length` above the limit or accumulated data above it returns
      `{:error, :response_too_large}` immediately.
    * `:mint` - the Mint-compatible module to use (default: `Mint.HTTP`);
      useful as a test seam
    * `:dns_resolver` and `:refuse_private_addresses` - passed through to
      `ProtoRune.HTTPClient.Address.resolve/2`
    * `:resolved_addresses` - pre-validated IP tuples to connect to without
      resolving again

  HTTPS connections use `verify_peer`, the public CA certificate store, and
  the standard HTTPS hostname match function. IPv6 destinations add
  `inet6: true` to the transport options.

  The connection is always closed when the request finishes, including on
  timeout, transport failure, and response-size rejection.
  """

  @behaviour ProtoRune.HTTPClient.Adapter

  alias ProtoRune.HTTPClient.Address

  @default_timeout 15_000

  @impl true
  def request(method, url, opts \\ []) do
    with {:ok, target} <- parse_target(url, opts),
         {:ok, addresses} <- resolve_addresses(target.host, opts) do
      {headers, opts} = Keyword.pop(opts, :headers, [])
      {body, headers} = build_body(opts, headers)
      headers = headers |> set_accept_encoding() |> normalize_headers()
      timeout = Keyword.get(opts, :timeout, @default_timeout)
      max_body_bytes = max_body_bytes(opts)
      mint = Keyword.get(opts, :mint) || Mint.HTTP
      method = method |> to_string() |> String.upcase()

      with {:ok, conn} <- connect(mint, target, addresses),
           {result, conn} <-
             perform(mint, conn, method, target.path, headers, body, timeout, max_body_bytes) do
        close(mint, conn)
        result
      end
    end
  end

  defp parse_target(url, opts) when is_binary(url) do
    uri = URI.parse(url)
    strict? = Keyword.get(opts, :refuse_private_addresses) == true

    with {:ok, scheme} <- scheme(uri, strict?),
         {:ok, host} <- host(uri) do
      {:ok,
       %{
         scheme: scheme,
         host: host,
         port: uri.port || default_port(scheme),
         path: request_path(uri)
       }}
    end
  rescue
    _exception -> {:error, :invalid_url}
  end

  defp parse_target(_url, _opts), do: {:error, :invalid_url}

  defp scheme(%URI{scheme: "https"}, _strict?), do: {:ok, :https}
  defp scheme(%URI{scheme: "http"}, true), do: {:error, :insecure_scheme}
  defp scheme(%URI{scheme: "http"}, _strict?), do: {:ok, :http}
  defp scheme(_uri, _strict?), do: {:error, :insecure_scheme}

  defp host(%URI{host: host}) when is_binary(host) and host != "", do: {:ok, host}
  defp host(_uri), do: {:error, :invalid_url}

  defp default_port(:https), do: 443
  defp default_port(:http), do: 80

  defp request_path(%URI{path: path, query: query}) do
    path = if path in [nil, ""], do: "/", else: path
    if query in [nil, ""], do: path, else: path <> "?" <> query
  end

  # SSRF resolves and validates once, then passes the resulting tuples along.
  defp resolve_addresses(host, opts) do
    case Keyword.fetch(opts, :resolved_addresses) do
      {:ok, addresses} when is_list(addresses) -> {:ok, addresses}
      {:ok, _other} -> {:error, :nxdomain}
      :error -> Address.resolve(host, opts)
    end
  end

  defp build_body(opts, headers) do
    cond do
      json = Keyword.get(opts, :json) ->
        headers = put_header(headers, "content-type", "application/json")
        {JSON.encode!(json), headers}

      form = Keyword.get(opts, :form) ->
        headers = put_header(headers, "content-type", "application/x-www-form-urlencoded")
        {URI.encode_query(form), headers}

      body = Keyword.get(opts, :body) ->
        {body, headers}

      true ->
        {nil, headers}
    end
  end

  defp put_header(headers, name, value) do
    if has_header?(headers, name), do: headers, else: headers ++ [{name, value}]
  end

  defp set_accept_encoding(headers) do
    if has_header?(headers, "accept-encoding"),
      do: headers,
      else: [{"accept-encoding", "identity"} | headers]
  end

  defp has_header?(headers, name) do
    Enum.any?(headers, fn {key, _value} -> String.downcase(to_string(key)) == name end)
  end

  defp normalize_headers(headers) do
    Enum.map(headers, fn {name, value} -> {to_string(name), to_string(value)} end)
  end

  defp max_body_bytes(opts) do
    case Keyword.get(opts, :max_body_bytes) do
      limit when is_integer(limit) and limit > 0 -> limit
      _other -> nil
    end
  end

  defp connect(mint, target, addresses) do
    connect(mint, target, addresses, nil)
  end

  defp connect(_mint, _target, [], reason), do: {:error, reason || :nxdomain}

  defp connect(mint, target, [address | rest], _last_reason) do
    with {:ok, conn_opts} <- connection_opts(target.scheme, target.host, address) do
      case mint.connect(target.scheme, address, target.port, conn_opts) do
        {:ok, conn} -> {:ok, conn}
        {:error, reason} -> connect(mint, target, rest, transport_reason(reason))
      end
    end
  end

  defp connection_opts(scheme, host, address) do
    transport_opts =
      if ipv6?(address) do
        [inet6: true]
      else
        []
      end

    with {:ok, transport_opts} <- tls_opts(scheme, transport_opts) do
      {:ok, [hostname: host, transport_opts: transport_opts]}
    end
  end

  defp tls_opts(:http, transport_opts), do: {:ok, transport_opts}

  defp tls_opts(:https, transport_opts) do
    cacerts = :public_key.cacerts_get()

    {:ok,
     [
       verify: :verify_peer,
       cacerts: cacerts,
       customize_hostname_check: [
         match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
       ]
     ] ++ transport_opts}
  rescue
    _exception -> {:error, :cacerts_unavailable}
  end

  defp ipv6?(address) when is_tuple(address), do: tuple_size(address) == 8
  defp ipv6?(_address), do: false

  defp perform(mint, conn, method, path, headers, body, timeout, max_body_bytes) do
    case mint.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        await_response(mint, conn, ref, timeout, max_body_bytes)

      {:error, conn, reason} ->
        {{:error, transport_reason(reason)}, conn}

      {:error, reason} ->
        {{:error, transport_reason(reason)}, conn}
    end
  end

  defp await_response(mint, conn, ref, timeout, max_body_bytes) do
    receive do
      message ->
        case mint.stream(conn, message) do
          {:ok, conn, responses} ->
            handle_responses(mint, conn, ref, timeout, max_body_bytes, responses, initial_acc())

          {:error, conn, reason, _responses} ->
            {{:error, transport_reason(reason)}, conn}

          :unknown ->
            await_response(mint, conn, ref, timeout, max_body_bytes)
        end
    after
      timeout -> {{:error, :timeout}, conn}
    end
  end

  defp initial_acc do
    %{status: nil, headers: [], body: [], body_size: 0}
  end

  defp handle_responses(mint, conn, ref, timeout, max_body_bytes, responses, acc) do
    case collect_responses(responses, ref, max_body_bytes, acc) do
      {:continue, acc} ->
        await_response(mint, conn, ref, timeout, max_body_bytes, acc)

      {:done, acc} ->
        {{:ok, response(acc)}, conn}

      {:error, reason} ->
        {{:error, reason}, conn}
    end
  end

  defp await_response(mint, conn, ref, timeout, max_body_bytes, acc) do
    receive do
      message ->
        case mint.stream(conn, message) do
          {:ok, conn, responses} ->
            handle_responses(mint, conn, ref, timeout, max_body_bytes, responses, acc)

          {:error, conn, reason, _responses} ->
            {{:error, transport_reason(reason)}, conn}

          :unknown ->
            await_response(mint, conn, ref, timeout, max_body_bytes, acc)
        end
    after
      timeout -> {{:error, :timeout}, conn}
    end
  end

  defp collect_responses([], _ref, _max_body_bytes, acc), do: {:continue, acc}

  defp collect_responses([{:status, ref, status} | rest], ref, max, acc),
    do: collect_responses(rest, ref, max, %{acc | status: status})

  defp collect_responses([{:headers, ref, headers} | rest], ref, max, acc) do
    if declared_too_large?(headers, max) do
      {:error, :response_too_large}
    else
      collect_responses(rest, ref, max, %{acc | headers: headers})
    end
  end

  defp collect_responses([{:data, ref, data} | rest], ref, max, acc) do
    body_size = acc.body_size + byte_size(data)

    if over_limit?(body_size, max) do
      {:error, :response_too_large}
    else
      acc = %{acc | body: [data | acc.body], body_size: body_size}
      collect_responses(rest, ref, max, acc)
    end
  end

  defp collect_responses([{:done, ref} | _rest], ref, _max, acc), do: {:done, acc}

  defp collect_responses([_other | rest], ref, max, acc),
    do: collect_responses(rest, ref, max, acc)

  defp declared_too_large?(_headers, nil), do: false

  defp declared_too_large?(headers, max) do
    case response_header(headers, "content-length") do
      nil ->
        false

      value ->
        case Integer.parse(value) do
          {length, _rest} -> length > max
          :error -> false
        end
    end
  end

  defp response_header(headers, name) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: to_string(value)
    end)
  end

  defp over_limit?(_size, nil), do: false
  defp over_limit?(size, max), do: size > max

  defp response(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: acc.body |> Enum.reverse() |> IO.iodata_to_binary()
    }
  end

  defp transport_reason(%Mint.TransportError{reason: reason}), do: reason
  defp transport_reason(reason), do: reason

  # The connection is per-request; cleanup failures do not replace the result.
  defp close(mint, conn) do
    _ = mint.close(conn)
    :ok
  rescue
    _exception -> :ok
  catch
    _kind, _reason -> :ok
  end
end
