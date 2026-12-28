defmodule ProtoRune.Stream.Firehose do
  @moduledoc """
  Decodes firehose WebSocket frames into `ProtoRune.Stream.Event` structs.

  Each frame received on `com.atproto.sync.subscribeRepos` is the
  concatenation of two CBOR objects: a header and a message-specific
  payload. Regular messages carry `%{"op" => 1, "t" => "#commit"}`-style
  headers, while `%{"op" => -1}` headers signal error frames.

  See the [ATProto event stream specification](https://atproto.com/specs/event-stream).

  ## Invariants and wire format

  A frame contains exactly the header followed by the payload, each encoded
  as one CBOR item. A commit payload carries sequence and repository data,
  operations, a CAR byte string, and commit links. CAR blocks and tag-42
  links are decoded into the event's typed fields. Non-commit event types
  retain their payload map.

  ## Boundaries and failures

  `decode/1` parses one supplied frame; it does not open a WebSocket, manage
  cursors, verify commit signatures, or validate the MST. Malformed CBOR,
  missing or invalid commit fields, malformed CAR data, and invalid frame
  headers return `{:error, reason}`. A protocol error frame is represented
  as a successful `Event` with `type: :error`.

  ## Example

      {:ok, event} = ProtoRune.Stream.Firehose.decode(frame)
  """

  alias ProtoRune.CAR
  alias ProtoRune.CBOR
  alias ProtoRune.CID
  alias ProtoRune.Stream.Event

  @subscribe_path "/xrpc/com.atproto.sync.subscribeRepos"

  @event_types %{
    "#commit" => :commit,
    "#identity" => :identity,
    "#account" => :account,
    "#handle" => :handle,
    "#migrate" => :migrate,
    "#tombstone" => :tombstone,
    "#info" => :info
  }

  @doc """
  Decodes a binary WebSocket frame into an event.
  """
  @spec decode(binary()) :: {:ok, Event.t()} | {:error, term()}
  def decode(data) when is_binary(data) do
    with {:ok, header, rest} when is_map(header) <- CBOR.decode(data),
         {:ok, payload, _rest} when is_map(payload) <- CBOR.decode(rest) do
      build_event(header, payload)
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :invalid_frame}
    end
  end

  @doc """
  Builds the firehose subscribeRepos URL, optionally resuming from a cursor.
  """
  @spec subscribe_url(String.t(), non_neg_integer() | nil) :: String.t()
  def subscribe_url(relay, cursor) when is_binary(relay) do
    endpoint = String.trim_trailing(relay, "/") <> @subscribe_path
    if is_integer(cursor), do: endpoint <> "?cursor=#{cursor}", else: endpoint
  end

  defp build_event(%{"op" => -1}, payload) do
    {:ok, %Event{source: :firehose, type: :error, payload: payload}}
  end

  defp build_event(%{"op" => 1, "t" => "#commit"}, payload) do
    with {:ok, ops} <- decode_ops(payload["ops"] || []),
         {:ok, blocks} <- decode_blocks(payload["blocks"]),
         {:ok, commit} <- decode_required_link(payload["commit"]),
         {:ok, prev_data} <- decode_link(payload["prevData"]) do
      {:ok,
       %Event{
         source: :firehose,
         type: :commit,
         cursor: payload["seq"],
         did: payload["repo"],
         time: payload["time"],
         rev: payload["rev"],
         commit: commit,
         since: payload["since"],
         prev_data: prev_data,
         ops: ops,
         blocks: blocks,
         payload: payload
       }}
    end
  end

  defp build_event(%{"op" => 1, "t" => type}, payload) do
    {:ok,
     %Event{
       source: :firehose,
       type: Map.get(@event_types, type, :unknown),
       cursor: payload["seq"],
       did: payload["did"] || payload["repo"],
       time: payload["time"],
       payload: payload
     }}
  end

  defp build_event(_header, _payload), do: {:error, :invalid_frame_header}

  defp decode_ops(ops) when is_list(ops) do
    ops
    |> Enum.reduce_while({:ok, []}, fn op, {:ok, acc} ->
      case decode_op(op) do
        {:ok, op} -> {:cont, {:ok, [op | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, ops} -> {:ok, Enum.reverse(ops)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_ops(_ops), do: {:error, :invalid_commit_ops}

  defp decode_op(%{"action" => action, "path" => path} = op) do
    with {:ok, cid} <- decode_link(op["cid"]),
         {:ok, prev} <- decode_link(op["prev"]) do
      {:ok, %{action: decode_action(action), path: path, cid: cid, prev: prev}}
    end
  end

  defp decode_op(_op), do: {:error, :invalid_commit_op}

  defp decode_action("create"), do: :create
  defp decode_action("update"), do: :update
  defp decode_action("delete"), do: :delete
  defp decode_action(action), do: action

  defp decode_link(nil), do: {:ok, nil}
  defp decode_link(link), do: CID.from_link(link)

  defp decode_required_link(nil), do: {:error, :invalid_cid_link}
  defp decode_required_link(link), do: CID.from_link(link)

  defp decode_blocks(nil), do: {:ok, %{}}

  defp decode_blocks(bytes) when is_binary(bytes) do
    with {:ok, car} <- CAR.read(bytes) do
      Enum.reduce_while(car.blocks, {:ok, %{}}, &decode_block/2)
    end
  end

  defp decode_blocks(_other), do: {:error, :invalid_commit_blocks}

  defp decode_block({cid, block}, {:ok, acc}) do
    case CBOR.decode(block) do
      {:ok, record, _rest} ->
        {:cont, {:ok, Map.put(acc, CID.to_string(cid), resolve_links(record))}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  # Turns every DAG-CBOR CID link inside a decoded record into a CID struct.
  defp resolve_links({:tag, 42, _bytes} = link) do
    case CID.from_link(link) do
      {:ok, cid} -> cid
      {:error, _reason} -> link
    end
  end

  defp resolve_links(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {key, resolve_links(value)} end)
  end

  defp resolve_links(list) when is_list(list), do: Enum.map(list, &resolve_links/1)
  defp resolve_links(value), do: value
end
