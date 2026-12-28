defmodule ProtoRune.XRPC do
  @moduledoc """
  Unified runtime entry points for executing XRPC requests.
  """

  alias ProtoRune.Client
  alias ProtoRune.HTTPClient
  alias ProtoRune.Session
  alias ProtoRune.XRPC.Error

  def get(client_or_session, nsid, opts \\ []) do
    client = client_for(client_or_session, opts)
    url = client |> Client.xrpc_url(nsid) |> append_params(Keyword.get(opts, :params))

    execute(client, :get, url, nil, false, opts)
  end

  def post(client_or_session, nsid, opts \\ []) do
    client = client_for(client_or_session, opts)
    url = client |> Client.xrpc_url(nsid) |> append_params(Keyword.get(opts, :params))
    {body, raw_body?, content_type} = post_body(opts)

    execute(client, :post, url, body, raw_body?, opts, content_type)
  end

  defp client_for(client_or_session, opts) do
    client_opts =
      case Keyword.fetch(opts, :base_url) do
        {:ok, base_url} -> Keyword.put(opts, :service, base_url)
        :error -> opts
      end

    Client.new(client_or_session, client_opts)
  end

  defp append_params(url, nil), do: url

  defp append_params(url, params) do
    query =
      params
      |> Enum.flat_map(&query_pairs/1)
      |> URI.encode_query()

    if query == "", do: url, else: url <> "?" <> query
  end

  defp query_pairs({_key, nil}), do: []

  defp query_pairs({key, values}) when is_list(values) do
    Enum.flat_map(values, fn
      nil -> []
      value -> [{to_string(key), to_string(value)}]
    end)
  end

  defp query_pairs({key, value}), do: [{to_string(key), to_string(value)}]

  defp post_body(opts) do
    cond do
      Keyword.has_key?(opts, :body) and is_binary(opts[:body]) ->
        {opts[:body], true, Keyword.get(opts, :content_type)}

      Keyword.has_key?(opts, :json) ->
        {opts[:json], false, nil}

      Keyword.has_key?(opts, :body) ->
        {opts[:body], false, nil}

      true ->
        {nil, false, nil}
    end
  end

  defp execute(client, method, url, body, raw_body?, opts, content_type \\ nil) do
    request_headers = headers_from_opts(opts)
    request_headers = put_content_type(request_headers, content_type)
    request_headers = put_proxy(request_headers, client.proxy)
    method_name = if method == :get, do: "GET", else: "POST"

    with {:ok, auth_headers, session} <- authorization_headers(client.session, method_name, url) do
      headers = Map.merge(request_headers, normalize_headers(auth_headers))

      request_map = %{
        method: method,
        url: url,
        headers: Map.to_list(headers),
        body: body,
        raw_body?: raw_body?,
        http_opts: Keyword.get(opts, :http, [])
      }

      request_map
      |> run_with_nonce_retry(client, headers, session, method_name, url)
      |> refresh_after_unauthorized(request_map, client, request_headers, method_name, url, opts)
      |> parse_http(Keyword.get(opts, :response, :auto))
    end
  end

  defp refresh_after_unauthorized(
         {:ok, %{status: 401} = response} = result,
         request_map,
         client,
         request_headers,
         method,
         url,
         opts
       ) do
    if should_refresh_after_401?(client, response, opts) do
      retry_with_refreshed_session(result, request_map, client, request_headers, method, url)
    else
      result
    end
  end

  defp refresh_after_unauthorized(
         result,
         _request_map,
         _client,
         _request_headers,
         _method,
         _url,
         _opts
       ),
       do: result

  defp should_refresh_after_401?(client, response, opts) do
    not is_nil(client.session) and
      (is_function(client.on_update, 1) or Keyword.get(opts, :auto_refresh, false)) and
      expired_token_error?(response)
  end

  defp retry_with_refreshed_session(result, request_map, client, request_headers, method, url) do
    with {:ok, fresh_session} <- Session.refresh(client.session, client.refresh_opts),
         :ok <- notify_session_update(client.on_update, fresh_session),
         {:ok, auth_headers, refreshed_session} <-
           Session.authorization_headers(fresh_session, method, url) do
      refreshed_client = %{client | session: refreshed_session}
      headers = Map.merge(request_headers, normalize_headers(auth_headers))
      retry_request = %{request_map | headers: Map.to_list(headers)}

      run_with_nonce_retry(
        retry_request,
        refreshed_client,
        headers,
        refreshed_session,
        method,
        url
      )
    else
      _other -> result
    end
  end

  defp notify_session_update(callback, session) when is_function(callback, 1) do
    callback.(session)
    :ok
  end

  defp notify_session_update(_callback, _session), do: :ok

  defp expired_token_error?(response) do
    case decode_error_body(Map.get(response, :body)) do
      %{"error" => error} when error in ["ExpiredToken", "invalid_token"] -> true
      _other -> false
    end
  end

  defp headers_from_opts(opts) do
    opts
    |> Keyword.get(:headers, [])
    |> normalize_headers()
  end

  defp normalize_headers(headers) when is_map(headers) do
    Map.new(headers, fn {key, value} -> {to_string(key), value} end)
  end

  defp normalize_headers(headers) when is_list(headers) do
    Map.new(headers, fn {key, value} -> {to_string(key), value} end)
  end

  defp put_content_type(headers, nil), do: headers

  defp put_content_type(headers, content_type) do
    Map.put(headers, "content-type", content_type)
  end

  defp put_proxy(headers, nil), do: headers
  defp put_proxy(headers, proxy), do: Map.put(headers, "atproto-proxy", proxy)

  defp authorization_headers(nil, _method, _url), do: {:ok, %{}, nil}

  defp authorization_headers(session, method, url) do
    Session.authorization_headers(session, method, url)
  end

  defp run_with_nonce_retry(request_map, client, headers, session, method, url) do
    case Client.request(client, request_map) do
      {:ok, %{status: 401} = response} = result ->
        retry_with_nonce(response, result, request_map, client, headers, session, method, url)

      result ->
        result
    end
  end

  defp retry_with_nonce(response, result, request_map, client, headers, session, method, url) do
    with %{"error" => "use_dpop_nonce"} <- decode_error_body(Map.get(response, :body)),
         nonce when is_binary(nonce) <-
           HTTPClient.get_header(Map.get(response, :headers), "dpop-nonce"),
         %ProtoRune.Atproto.OAuth.Session{} = session <- session,
         session = %{session | dpop_nonce: nonce},
         {:ok, auth_headers, _session} <- Session.authorization_headers(session, method, url) do
      retry_headers =
        headers
        |> Map.merge(normalize_headers(auth_headers))
        |> Map.to_list()

      request_map = %{request_map | headers: retry_headers}
      Client.request(client, request_map)
    else
      _other -> result
    end
  end

  defp decode_error_body(body) when is_map(body), do: body

  defp decode_error_body(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _other -> %{}
    end
  end

  defp decode_error_body(_body), do: %{}

  defp parse_http({:error, error}, _response), do: {:error, error}

  defp parse_http({:ok, %{status: status} = response}, response_type) when status in 200..299 do
    decode_success(response, response_type)
  end

  defp parse_http({:ok, %{status: _status} = response}, _response_type) do
    error_body = decode_error_body(Map.get(response, :body))
    {:error, Error.from(Map.put(response, :body, error_body))}
  end

  defp decode_success(response, :binary) do
    {:ok, %{content_type: content_type(response), body: response.body}}
  end

  defp decode_success(response, :json) do
    case decode_json_body(response.body) do
      {:ok, body} ->
        {:ok, body}

      :error ->
        {:error,
         %Error{
           reason: :invalid_response,
           message: "Response body is not valid JSON",
           http_status: response.status,
           retry_after: nil
         }}
    end
  end

  defp decode_success(response, :auto) do
    case content_type(response) do
      nil -> decode_success(response, :json)
      "application/json" -> decode_success(response, :json)
      _other -> decode_success(response, :binary)
    end
  end

  defp content_type(response) do
    case HTTPClient.get_header(Map.get(response, :headers), "content-type") do
      nil ->
        nil

      value ->
        value
        |> String.split(";", parts: 2)
        |> hd()
        |> String.trim()
        |> String.downcase()
    end
  end

  defp decode_json_body(body) when body in ["", nil], do: {:ok, %{}}

  defp decode_json_body(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> :error
    end
  end

  defp decode_json_body(body), do: {:ok, body}

  def paginate(fetch_fun, params \\ %{}, items_key) do
    Stream.resource(
      fn -> Map.new(params) end,
      fn
        :halt -> {:halt, nil}
        params -> next_page(fetch_fun.(params), params, items_key)
      end,
      fn _acc -> :ok end
    )
  end

  defp next_page({:ok, page}, params, items_key) do
    items = Map.get(page, items_key) || []
    cursor = Map.get(page, "cursor") || Map.get(page, :cursor)
    cursor_key = if is_binary(items_key), do: "cursor", else: :cursor

    case {items, cursor} do
      {[], nil} -> {:halt, params}
      {[], cursor} -> {[], Map.put(params, cursor_key, cursor)}
      {items, nil} -> {items, :halt}
      {items, cursor} -> {items, Map.put(params, cursor_key, cursor)}
    end
  end

  defp next_page({:error, reason}, _params, _items_key) do
    {[{:error, reason}], :halt}
  end

  def base_url(client_or_session, opts \\ []) do
    Client.new(client_or_session, opts).service <> "/xrpc"
  end
end
