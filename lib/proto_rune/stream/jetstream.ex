defmodule ProtoRune.Stream.Jetstream do
  @moduledoc """
  Decodes Jetstream JSON messages into unified stream events and builds
  Jetstream subscription URLs.
  """

  alias ProtoRune.Stream.Event

  @subscribe_path "/subscribe"

  @event_types %{"commit" => :commit, "identity" => :identity, "account" => :account}
  @operations %{"create" => :create, "update" => :update, "delete" => :delete}

  @doc """
  Decodes a JSON text frame into a unified stream event.
  """
  @spec decode(binary()) :: {:ok, Event.t()} | {:error, term()}
  def decode(binary) when is_binary(binary) do
    with {:ok, message} <- JSON.decode(binary) do
      from_message(message)
    end
  end

  @doc """
  Builds a unified stream event from a JSON-decoded Jetstream message.
  """
  @spec from_message(map()) :: {:ok, Event.t()} | {:error, atom()}
  def from_message(%{"kind" => kind} = message) do
    build(Map.get(@event_types, kind, :unknown), message)
  end

  def from_message(_other), do: {:error, :invalid_message}

  @doc """
  Builds a Jetstream subscribe URL. Options accept wanted_collections,
  wanted_dids, and cursor.
  """
  @spec subscribe_url(String.t(), keyword() | map()) :: String.t()
  def subscribe_url(relay, opts) when is_binary(relay) and is_list(opts) do
    relay
    |> base_url()
    |> append_params(subscribe_params(opts))
  end

  def subscribe_url(relay, opts) when is_binary(relay) and is_map(opts) do
    relay
    |> base_url()
    |> append_params(
      subscribe_params(
        Map.get(opts, :wanted_collections, Map.get(opts, "wantedCollections", [])),
        Map.get(opts, :wanted_dids, Map.get(opts, "wantedDids", [])),
        Map.get(opts, :cursor)
      )
    )
  end

  defp base_url(relay), do: String.trim_trailing(relay, "/") <> @subscribe_path

  defp subscribe_params(opts) when is_list(opts) do
    subscribe_params(
      Keyword.get(opts, :wanted_collections, Keyword.get(opts, :wantedCollections, [])),
      Keyword.get(opts, :wanted_dids, Keyword.get(opts, :wantedDids, [])),
      Keyword.get(opts, :cursor)
    )
  end

  defp subscribe_params(wanted_collections, wanted_dids, cursor) do
    Enum.map(wanted_collections, &{"wantedCollections", &1}) ++
      Enum.map(wanted_dids, &{"wantedDids", &1}) ++
      if(is_integer(cursor), do: [{"cursor", Integer.to_string(cursor)}], else: [])
  end

  defp append_params(relay, []), do: relay
  defp append_params(relay, params), do: relay <> "?" <> URI.encode_query(params)

  defp build(:commit, %{"commit" => commit} = message) when is_map(commit) do
    op = Map.get(@operations, commit["operation"])

    {:ok,
     %Event{
       source: :jetstream,
       type: :commit,
       cursor: message["time_us"],
       did: message["did"],
       rev: commit["rev"],
       ops: [
         %{
           action: op,
           path: "#{commit["collection"]}/#{commit["rkey"]}",
           cid: commit["cid"],
           record: commit["record"]
         }
       ],
       payload: message
     }}
  end

  defp build(:commit, _message), do: {:error, :invalid_commit}

  defp build(type, message) do
    {:ok,
     %Event{
       source: :jetstream,
       type: type,
       cursor: message["time_us"],
       did: message["did"],
       payload: message
     }}
  end
end
