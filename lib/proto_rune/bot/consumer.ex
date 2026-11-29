defmodule ProtoRune.Bot.Consumer do
  @moduledoc """
  Opt-in GenServer that owns the state of a `ProtoRune.Bot` implementation.
  """

  use GenServer

  alias ProtoRune.Bot

  require Logger

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case validate_options(opts) do
      {:ok, bot, init_opts, name} ->
        server_opts = if is_nil(name), do: [], else: [name: name]
        GenServer.start_link(__MODULE__, {bot, init_opts}, server_opts)

      {:error, reason} ->
        {:error, {:invalid_options, reason}}
    end
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    bot = Keyword.get(opts, :bot)

    %{
      id: Keyword.get(opts, :name, bot),
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      shutdown: 5_000,
      type: :worker
    }
  end

  @doc "Dispatches an event synchronously to the bot."
  @spec handle_event(GenServer.server(), Bot.event()) :: {:ok, term()} | {:error, term()}
  def handle_event(server, event), do: GenServer.call(server, {:handle_event, event})

  @doc "Returns the bot's current state."
  @spec state(GenServer.server()) :: term()
  def state(server), do: GenServer.call(server, :state)

  @impl true
  def init({bot, init_opts}) do
    case Bot.init_bot(bot, init_opts) do
      {:ok, bot_state} -> {:ok, %{bot: bot, bot_state: bot_state}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_info({:bot_event, event}, state) do
    {:noreply, dispatch_async(event, state)}
  end

  def handle_info({:stream, event}, state) do
    {:noreply, dispatch_async({:stream, event}, state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:handle_event, event}, _from, state) do
    case Bot.dispatch(state.bot, event, state.bot_state) do
      {:ok, new_bot_state} ->
        {:reply, {:ok, new_bot_state}, %{state | bot_state: new_bot_state}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:state, _from, state), do: {:reply, state.bot_state, state}

  defp dispatch_async(event, state) do
    case Bot.dispatch(state.bot, event, state.bot_state) do
      {:ok, new_bot_state} ->
        %{state | bot_state: new_bot_state}

      {:error, reason} ->
        Logger.warning("Bot event dispatch failed: #{inspect(reason)}")
        state
    end
  end

  defp validate_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, bot} <- validate_bot(Keyword.get(opts, :bot)),
           {:ok, name} <- validate_name(Keyword.get(opts, :name)) do
        {:ok, bot, Keyword.get(opts, :init_opts, []), name}
      end
    else
      {:error, :expected_keyword_list}
    end
  end

  defp validate_options(_opts), do: {:error, :expected_keyword_list}

  defp validate_bot(bot) when is_atom(bot) do
    if function_exported?(bot, :handle_event, 2) do
      {:ok, bot}
    else
      {:error, :invalid_bot}
    end
  end

  defp validate_bot(_bot), do: {:error, :bot_required}

  defp validate_name(nil), do: {:ok, nil}
  defp validate_name(name) when is_atom(name), do: {:ok, name}
  defp validate_name({:global, _name} = name), do: {:ok, name}

  defp validate_name({:via, module, _name} = name) when is_atom(module) do
    callbacks = [register_name: 2, whereis_name: 1, unregister_name: 1, send: 2]

    if Enum.all?(callbacks, fn {function, arity} ->
         function_exported?(module, function, arity)
       end) do
      {:ok, name}
    else
      {:error, :invalid_name}
    end
  end

  defp validate_name(_name), do: {:error, :invalid_name}
end
