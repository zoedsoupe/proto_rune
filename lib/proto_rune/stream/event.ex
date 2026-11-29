defmodule ProtoRune.Stream.Event do
  @moduledoc """
  A unified event decoded from either an AT Protocol firehose or Jetstream.
  """

  @typedoc "The stream protocol that delivered the event."
  @type source :: :firehose | :jetstream

  @typedoc "The event kind."
  @type type ::
          :commit
          | :identity
          | :account
          | :handle
          | :migrate
          | :tombstone
          | :info
          | :error
          | :unknown

  @typedoc "A repository operation within a commit event."
  @type op :: %{
          required(:action) => :create | :update | :delete,
          required(:path) => String.t(),
          required(:cid) => ProtoRune.CID.t() | String.t() | nil,
          optional(:prev) => ProtoRune.CID.t() | nil,
          optional(:record) => map() | nil
        }

  @type t :: %__MODULE__{
          source: source() | nil,
          type: type() | nil,
          cursor: non_neg_integer() | nil,
          did: String.t() | nil,
          time: String.t() | nil,
          rev: String.t() | nil,
          commit: ProtoRune.CID.t() | nil,
          since: String.t() | nil,
          prev_data: ProtoRune.CID.t() | nil,
          payload: map() | nil,
          ops: [op()],
          blocks: %{optional(String.t()) => term()}
        }

  defstruct [
    :source,
    :type,
    :cursor,
    :did,
    :time,
    :rev,
    :commit,
    :since,
    :prev_data,
    :payload,
    ops: [],
    blocks: %{}
  ]

  @doc """
  Returns true when any operation belongs to the given collection or a
  collection beneath it. The match is segment-aware.
  """
  @spec collection?(t(), String.t()) :: boolean()
  def collection?(%__MODULE__{type: :commit, ops: ops}, prefix) when is_binary(prefix) do
    Enum.any?(ops, fn %{path: path} ->
      collection = path |> String.split("/", parts: 2) |> hd()
      collection == prefix or String.starts_with?(collection, prefix <> ".")
    end)
  end

  def collection?(%__MODULE__{}, prefix) when is_binary(prefix), do: false
end
