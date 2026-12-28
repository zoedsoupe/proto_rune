defmodule ProtoRune.Client do
  @moduledoc """
  Client configuration and request dispatch for XRPC calls.
  """

  @default_service "https://bsky.social"

  defstruct service: @default_service,
            session: nil,
            on_update: nil,
            refresh_opts: [],
            handler: nil,
            proxy: nil,
            instance: nil,
            http_opts: []

  @type handler ::
          (ProtoRune.Client.Handler.request(), keyword() -> {:ok, map()} | {:error, term()})
          | module()
          | nil

  @type t :: %__MODULE__{
          service: String.t(),
          session: ProtoRune.Session.t() | nil,
          on_update: (ProtoRune.Session.t() -> any()) | nil,
          refresh_opts: keyword(),
          handler: handler(),
          proxy: String.t() | nil,
          instance: atom() | nil,
          http_opts: keyword()
        }

  def new(service_or_session \\ @default_service, opts \\ [])

  def new(%__MODULE__{} = client, opts) do
    %{
      client
      | service: normalize_service(Keyword.get(opts, :service, client.service)),
        session: Keyword.get(opts, :session, client.session),
        on_update: Keyword.get(opts, :on_update, client.on_update),
        refresh_opts: Keyword.get(opts, :refresh_opts, client.refresh_opts),
        handler: Keyword.get(opts, :handler, client.handler),
        proxy: Keyword.get(opts, :proxy, client.proxy),
        instance: Keyword.get(opts, :instance, client.instance),
        http_opts: Keyword.merge(client.http_opts, Keyword.get(opts, :http_opts, []))
    }
  end

  def new(nil, opts) do
    service = Keyword.get(opts, :service, @default_service)
    new_client(service, nil, opts)
  end

  def new(service, opts) when is_binary(service) do
    new_client(Keyword.get(opts, :service) || service, nil, opts)
  end

  def new(%_{} = session, opts) do
    service =
      Keyword.get(opts, :service) || ProtoRune.Session.service_url(session) || @default_service

    new_client(service, session, opts)
  end

  defp new_client(service, session, opts) do
    %__MODULE__{
      service: normalize_service(service),
      session: session,
      on_update: Keyword.get(opts, :on_update),
      refresh_opts: Keyword.get(opts, :refresh_opts, []),
      handler: Keyword.get(opts, :handler),
      proxy: Keyword.get(opts, :proxy),
      instance: Keyword.get(opts, :instance),
      http_opts: Keyword.get(opts, :http_opts, [])
    }
  end

  def normalize_service(service) when is_binary(service) do
    service
    |> String.trim_trailing("/")
    |> String.replace_suffix("/xrpc", "")
    |> String.trim_trailing("/")
  end

  def normalize_service(nil), do: @default_service

  def with_proxy(%__MODULE__{} = client, proxy) when is_binary(proxy) or is_nil(proxy) do
    %{client | proxy: proxy}
  end

  def xrpc_url(%__MODULE__{service: service}, nsid) when is_binary(nsid) do
    "#{service}/xrpc/#{nsid}"
  end

  def request(%__MODULE__{} = client, request_map) when is_map(request_map) do
    http_opts = Keyword.merge(client.http_opts, Map.get(request_map, :http_opts, []))

    http_opts =
      if client.instance do
        Keyword.put_new(http_opts, :instance, client.instance)
      else
        http_opts
      end

    request_map = Map.put(request_map, :http_opts, http_opts)

    case client.handler do
      handler when is_function(handler, 2) ->
        handler.(request_map, [])

      nil ->
        http_client_request(request_map)

      handler when is_atom(handler) ->
        handler.call(request_map, [])
    end
  end

  defp http_client_request(%{method: :get, url: url, headers: headers, http_opts: http_opts}) do
    ProtoRune.HTTPClient.request(:get, url, [headers: headers] ++ http_opts)
  end

  defp http_client_request(%{
         method: :post,
         raw_body?: true,
         url: url,
         body: body,
         headers: headers,
         http_opts: http_opts
       }) do
    ProtoRune.HTTPClient.request(:post, url, [body: body, headers: headers] ++ http_opts)
  end

  defp http_client_request(%{
         method: :post,
         body: nil,
         url: url,
         headers: headers,
         http_opts: http_opts
       }) do
    ProtoRune.HTTPClient.request(:post, url, [headers: headers] ++ http_opts)
  end

  defp http_client_request(%{
         method: :post,
         body: body,
         url: url,
         headers: headers,
         http_opts: http_opts
       }) do
    ProtoRune.HTTPClient.request(:post, url, [json: body, headers: headers] ++ http_opts)
  end
end
