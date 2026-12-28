defmodule ProtoRune.HTTPClient.Adapters.Httpc do
  @moduledoc """
  The `HTTPClient.Adapter` implementation backed by Erlang's `:httpc` client.

  ## Option mapping

    * `:json` - encoded with `JSON.encode!/1` and sent with
      `content-type: application/json`
    * `:form` - encoded with `URI.encode_query/1` and sent with
      `content-type: application/x-www-form-urlencoded`
    * `:body` - sent as-is, using the `content-type` from `:headers` or
      `application/octet-stream` when it is absent
    * `:headers` - list of `{name, value}` tuples converted to charlists for
      `:httpc`
    * `:timeout` - mapped to the `:httpc` request timeout, defaulting to
      15 seconds

  HTTPS requests verify peer certificates and match the hostname. Requests
  use `autoredirect: false`, so redirect responses are returned to the caller
  rather than followed automatically.
  """

  @behaviour ProtoRune.HTTPClient.Adapter

  @doc """
  Issues a request through `:httpc`.

  The `:json`, `:form`, `:body`, `:headers`, and `:timeout` options are mapped
  as described in the module documentation. HTTPS connections verify the
  peer certificate and hostname, and automatic redirects are disabled.
  """
  @impl true
  def request(method, url, opts \\ []) do
    {headers, opts} = Keyword.pop(opts, :headers, [])
    {timeout, opts} = Keyword.pop(opts, :timeout, 15_000)

    {body, content_type, headers} = build_body(opts, headers)
    headers = set_accept_encoding(headers)

    charlist_headers =
      Enum.map(headers, fn {key, value} ->
        {String.to_charlist(to_string(key)), String.to_charlist(to_string(value))}
      end)

    request =
      if method in [:get, :head, :delete] and is_nil(body) do
        {String.to_charlist(url), charlist_headers}
      else
        {String.to_charlist(url), charlist_headers, content_type || ~c"application/octet-stream",
         body || ""}
      end

    http_opts = [timeout: timeout, autoredirect: false]
    http_opts = if URI.parse(url).scheme == "https", do: tls_options(http_opts), else: http_opts

    case :httpc.request(method, request, http_opts, body_format: :binary) do
      {:ok, {{_http_ver, status, _reason}, resp_headers, resp_body}} ->
        resp_headers =
          Enum.map(resp_headers, fn {key, value} -> {to_string(key), to_string(value)} end)

        {:ok, %{status: status, headers: resp_headers, body: IO.iodata_to_binary(resp_body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_body(opts, headers) do
    cond do
      json = Keyword.get(opts, :json) ->
        {
          JSON.encode!(json),
          ~c"application/json",
          put_header(headers, "content-type", "application/json")
        }

      form = Keyword.get(opts, :form) ->
        {
          URI.encode_query(form),
          ~c"application/x-www-form-urlencoded",
          put_header(headers, "content-type", "application/x-www-form-urlencoded")
        }

      body = Keyword.get(opts, :body) ->
        content_type = get_header(headers, "content-type", ~c"application/octet-stream")
        {body, String.to_charlist(to_string(content_type)), headers}

      true ->
        {nil, nil, headers}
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

  defp get_header(headers, name, default) do
    case Enum.find(headers, fn {key, _value} -> String.downcase(to_string(key)) == name end) do
      {_key, value} -> value
      nil -> default
    end
  end

  defp tls_options(http_opts) do
    Keyword.put(http_opts, :ssl,
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    )
  end
end
