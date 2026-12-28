defmodule ProtoRune.Stream do
  @moduledoc """
  Unified client for AT Protocol firehose and Jetstream event streams.
  """

  alias ProtoRune.Stream.Firehose
  alias ProtoRune.Stream.Jetstream
  alias ProtoRune.Stream.Transport.Mint
  alias ProtoRune.StreamClient

  @firehose_relay "wss://bsky.network"
  @jetstream_relay "wss://jetstream2.us-east.bsky.network"

  @type handler :: pid() | (ProtoRune.Stream.Event.t() -> term()) | {module(), atom()}

  @options [
    :protocol,
    :handler,
    :relay,
    :cursor,
    :on_cursor,
    :wanted_collections,
    :wanted_dids,
    :auto_reconnect,
    :backoff_initial,
    :backoff_max,
    :transport,
    :transport_opts,
    :name
  ]

  @doc """
  Starts a unified stream client.
  """
  @spec start_link(keyword() | map()) ::
          {:ok, pid()} | {:error, {:invalid_options, term()}}
  def start_link(opts) do
    with {:ok, data} <- validate_options(opts) do
      config = config(data)
      gen_opts = if is_nil(data.name), do: [], else: [name: data.name]

      case StreamClient.start_link(config, gen_opts) do
        {:ok, pid} -> {:ok, pid}
        {:error, reason} -> {:error, {:invalid_options, reason}}
      end
    end
  rescue
    error -> {:error, {:invalid_options, {:exception, error.__struct__}}}
  catch
    kind, reason -> {:error, {:invalid_options, {kind, reason}}}
  end

  @doc """
  Returns a child spec for the stream client.
  """
  @spec child_spec(keyword() | map()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: option(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @doc """
  Returns the last delivered stream cursor.
  """
  @spec cursor(GenServer.server()) :: non_neg_integer() | nil
  def cursor(server), do: StreamClient.cursor(server)

  defp validate_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      validate_option_map(Map.new(opts))
    else
      {:error, {:invalid_options, :expected_keyword_list_or_map}}
    end
  end

  defp validate_options(opts) when is_map(opts), do: validate_option_map(opts)
  defp validate_options(_opts), do: {:error, {:invalid_options, :expected_keyword_list_or_map}}

  defp validate_option_map(opts) do
    with :ok <- validate_keys(opts),
         {:ok, protocol} <- fetch_protocol(opts),
         {:ok, data} <- merge_defaults(opts, protocol),
         :ok <- validate_values(data) do
      {:ok, data}
    end
  end

  defp validate_keys(opts) do
    case Enum.find(Map.keys(opts), &(&1 not in @options)) do
      nil -> :ok
      key -> {:error, {:invalid_options, {:unknown_option, key}}}
    end
  end

  defp fetch_protocol(opts) do
    case Map.fetch(opts, :protocol) do
      {:ok, protocol} when protocol in [:firehose, :jetstream] -> {:ok, protocol}
      :error -> {:error, {:invalid_options, :missing_protocol}}
      {:ok, protocol} -> {:error, {:invalid_options, {:invalid_protocol, protocol}}}
    end
  end

  defp merge_defaults(opts, protocol) do
    relay = if protocol == :firehose, do: @firehose_relay, else: @jetstream_relay

    {:ok,
     Map.merge(
       %{
         protocol: protocol,
         handler: nil,
         relay: relay,
         cursor: nil,
         on_cursor: nil,
         wanted_collections: [],
         wanted_dids: [],
         auto_reconnect: true,
         backoff_initial: 1_000,
         backoff_max: 30_000,
         transport: Mint,
         transport_opts: [],
         name: nil
       },
       opts
     )}
  end

  defp validate_values(data) do
    validators = [
      {:handler, &valid_handler?/1},
      {:relay, &is_binary/1},
      {:cursor, &valid_cursor?/1},
      {:on_cursor, &valid_callback?/1},
      {:wanted_collections, &valid_string_list?/1},
      {:wanted_dids, &valid_string_list?/1},
      {:auto_reconnect, &is_boolean/1},
      {:backoff_initial, &positive_integer?/1},
      {:backoff_max, &positive_integer?/1},
      {:transport, &valid_module?/1},
      {:transport_opts, &Keyword.keyword?/1},
      {:name, &valid_name?/1}
    ]

    Enum.find_value(validators, :ok, fn {key, valid?} ->
      if !valid?.(Map.fetch!(data, key)), do: invalid(key)
    end)
  end

  defp valid_module?(mod), do: is_atom(mod) and not is_nil(mod)

  defp invalid(option), do: {:error, {:invalid_options, {:invalid_value, option}}}

  defp valid_handler?(handler) when is_pid(handler), do: true
  defp valid_handler?(handler) when is_function(handler, 1), do: true

  defp valid_handler?({nil, _}), do: false
  defp valid_handler?({_, nil}), do: false
  defp valid_handler?({module, function}) when is_atom(module) and is_atom(function), do: true
  defp valid_handler?(_), do: false

  defp valid_callback?(nil), do: true
  defp valid_callback?(callback), do: is_function(callback, 1)

  defp valid_cursor?(nil), do: true
  defp valid_cursor?(cursor), do: is_integer(cursor) and cursor >= 0

  defp valid_string_list?(values) when is_list(values), do: Enum.all?(values, &is_binary/1)
  defp valid_string_list?(_values), do: false

  defp positive_integer?(value), do: is_integer(value) and value > 0

  defp valid_name?(nil), do: true
  defp valid_name?(name) when is_atom(name), do: true
  defp valid_name?({:global, name}) when not is_nil(name), do: true

  defp valid_name?({:via, module, name})
       when is_atom(module) and not is_nil(module) and not is_nil(name),
       do: true

  defp valid_name?(_name), do: false

  defp config(%{protocol: :firehose} = data) do
    %{
      handler: data.handler,
      cursor: data.cursor,
      on_cursor: data.on_cursor,
      auto_reconnect: data.auto_reconnect,
      backoff_initial: data.backoff_initial,
      backoff_max: data.backoff_max,
      transport: data.transport,
      transport_opts: data.transport_opts,
      tag: :stream,
      frame: :binary,
      label: "firehose at #{data.relay}",
      stop_reason: :stream_disconnected,
      url_fun: &Firehose.subscribe_url(data.relay, &1),
      decode_fun: fn frame ->
        case Firehose.decode(frame) do
          {:ok, event} -> {:ok, event, event.cursor}
          {:error, reason} -> {:error, reason}
        end
      end
    }
  end

  defp config(%{protocol: :jetstream} = data) do
    %{
      handler: data.handler,
      cursor: data.cursor,
      on_cursor: data.on_cursor,
      auto_reconnect: data.auto_reconnect,
      backoff_initial: data.backoff_initial,
      backoff_max: data.backoff_max,
      transport: data.transport,
      transport_opts: data.transport_opts,
      tag: :stream,
      frame: :text,
      label: "jetstream at #{data.relay}",
      stop_reason: :stream_disconnected,
      url_fun: fn cursor ->
        Jetstream.subscribe_url(data.relay,
          wanted_collections: data.wanted_collections,
          wanted_dids: data.wanted_dids,
          cursor: cursor
        )
      end,
      decode_fun: fn frame ->
        case Jetstream.decode(frame) do
          {:ok, event} -> {:ok, event, event.cursor}
          {:error, reason} -> {:error, reason}
        end
      end
    }
  end

  defp option(opts, key, default) when is_list(opts) do
    if Keyword.keyword?(opts), do: Keyword.get(opts, key, default), else: default
  end

  defp option(opts, key, default) when is_map(opts), do: Map.get(opts, key, default)
  defp option(_opts, _key, default), do: default
end
