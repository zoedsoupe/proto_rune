defmodule ProtoRune.Bot do
  @moduledoc """
  Behaviour and event dispatch helpers for bots.

  Bots implement `handle_event/2` and may implement `init/1` to provide
  initial state. Use `ProtoRune.Bot.Consumer` to run a bot and
  `ProtoRune.Bot.Poller` to receive notification events.
  """

  @type event_type ::
          :mention
          | :reply
          | :quote
          | :like
          | :repost
          | :follow
          | :stream
          | :error
          | atom()
  @type event :: {event_type(), term()}

  @callback init(opts :: term()) :: {:ok, state :: term()} | {:error, term()}
  @callback handle_event(event :: event(), state :: term()) ::
              {:ok, new_state :: term()} | :ok | {:error, term()}

  @optional_callbacks init: 1

  @doc "Initializes a bot, using `nil` when it does not define `init/1`."
  @spec init_bot(module(), term()) :: {:ok, term()} | {:error, term()}
  def init_bot(module, opts \\ []) do
    if function_exported?(module, :init, 1) do
      module.init(opts)
    else
      {:ok, nil}
    end
  end

  @doc "Dispatches an event and instruments the callback with telemetry."
  @spec dispatch(module(), event(), term()) :: {:ok, term()} | {:error, term()}
  def dispatch(module, {event_type, _payload} = event, state) do
    :telemetry.span([:proto_rune, :bot, :event], %{bot: module, event: event_type}, fn ->
      result =
        case module.handle_event(event, state) do
          :ok -> {:ok, state}
          {:ok, new_state} -> {:ok, new_state}
          {:error, reason} -> {:error, reason}
        end

      {result, %{bot: module, event: event_type}}
    end)
  end
end
