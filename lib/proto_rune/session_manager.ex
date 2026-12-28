defmodule ProtoRune.SessionManager do
  @moduledoc """
  A GenServer that keeps a `ProtoRune.Session` fresh for long-running applications.

  Works with app-password and OAuth sessions through the `ProtoRune.Session`
  behaviour. Add it to the host application's supervision tree:

      {ProtoRune.SessionManager, session: session}

  OAuth sessions also need their client in `:refresh_opts`. Persistence is
  optional and supplied by the host application through a
  `ProtoRune.Session.Store` implementation. The manager refreshes tokens in a
  monitored task, so session reads remain available while HTTP refreshes run.

  Refreshes are scheduled at `:refresh_fraction` of the remaining token
  lifetime (default `0.75`). If `expires_at` is missing, a 30 minute
  lifetime is assumed.
  """

  use GenServer, restart: :transient

  alias ProtoRune.Atproto.OAuth
  alias ProtoRune.Atproto.OAuth.Session, as: OAuthSession
  alias ProtoRune.Atproto.Session, as: AppPasswordSession
  alias ProtoRune.Session

  require Logger

  @default_refresh_fraction 0.75
  @default_lifetime_ms to_timeout(minute: 30)
  @allowed_options [
    :session,
    :refresh_opts,
    :on_update,
    :on_delete,
    :store,
    :instance,
    :task_supervisor,
    :registry,
    :refresh_fraction
  ]

  @typedoc "A reference to a manager: a pid, a registered name or a via tuple."
  @type server :: GenServer.server()

  @doc "Starts a session manager. See the moduledoc for accepted options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    with :ok <- validate_options(opts),
         {:ok, session} <- fetch_session(opts) do
      name =
        case Keyword.get(opts, :registry) do
          nil -> []
          registry -> [name: {:via, Registry, {registry, Session.did(session)}}]
        end

      GenServer.start_link(__MODULE__, opts, name)
    end
  end

  @doc "Returns the session currently held by `server`."
  @spec session(server()) :: Session.t()
  def session(server), do: get_session(server)

  @doc "Returns the current session without waiting for an in-flight refresh."
  @spec get_session(server()) :: Session.t()
  def get_session(server), do: GenServer.call(server, :session)

  @doc "Requests a refresh, joining an in-flight refresh when one exists."
  @spec refresh(server()) :: {:ok, Session.t()} | {:error, term()}
  def refresh(server), do: GenServer.call(server, :refresh)

  @doc """
  Revokes the session's credentials on a best-effort basis, deletes it from
  the configured store and stops the manager with reason `:normal`.
  """
  @spec logout(server()) :: :ok
  def logout(server), do: GenServer.call(server, :logout)

  @impl true
  def init(opts) do
    session = Keyword.fetch!(opts, :session)
    store = Keyword.get(opts, :store)

    state = %{
      session: restore_session(store, session),
      refresh_opts: Keyword.get(opts, :refresh_opts, []),
      store: store,
      on_update: Keyword.get(opts, :on_update),
      on_delete: Keyword.get(opts, :on_delete),
      instance: Keyword.get(opts, :instance),
      task_supervisor: Keyword.get(opts, :task_supervisor),
      refresh_fraction: Keyword.get(opts, :refresh_fraction, @default_refresh_fraction),
      refresh_task: nil,
      refresh_waiters: [],
      refresh_timer: nil
    }

    {:ok, schedule_refresh(state)}
  end

  @impl true
  def handle_call(:session, _from, state), do: {:reply, state.session, state}

  def handle_call(:refresh, from, state) do
    {:noreply, request_refresh(state, from)}
  end

  def handle_call(:logout, _from, state) do
    revoke(state.session, state.refresh_opts)
    delete_session(state)
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    {:noreply, request_refresh(%{state | refresh_timer: nil}, nil)}
  end

  def handle_info({ref, result}, %{refresh_task: {_pid, ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish_refresh(result, state)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{refresh_task: {_task_pid, ref}} = state) do
    reply_waiters(state.refresh_waiters, {:error, {:refresh_crashed, reason}})
    {:stop, {:refresh_failed, reason}, %{state | refresh_task: nil, refresh_waiters: []}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cancel_refresh_timer(state.refresh_timer)
    :ok
  end

  @impl true
  def format_status({:state, state}) do
    {:state,
     %{
       did: Session.did(state.session),
       refresh_fraction: state.refresh_fraction,
       refresh_task: state.refresh_task
     }}
  end

  def format_status(key), do: key

  defp validate_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with :ok <- validate_known_options(opts) do
        validate_values(opts)
      end
    else
      {:error, {:invalid_option, :options, opts}}
    end
  end

  defp validate_options(opts), do: {:error, {:invalid_option, :options, opts}}

  defp validate_known_options(opts) do
    case Enum.find(opts, fn {key, _value} -> key not in @allowed_options end) do
      nil -> :ok
      {key, value} -> {:error, {:invalid_option, key, value}}
    end
  end

  defp validate_values(opts) do
    Enum.reduce_while(opts, :ok, fn {key, value}, :ok ->
      if valid_option?(key, value) do
        {:cont, :ok}
      else
        {:halt, {:error, {:invalid_option, key, value}}}
      end
    end)
  end

  defp valid_option?(:session, value), do: valid_session?(value)
  defp valid_option?(:refresh_opts, value), do: is_list(value) and Keyword.keyword?(value)
  defp valid_option?(:on_update, nil), do: true
  defp valid_option?(:on_update, value), do: is_function(value, 1)
  defp valid_option?(:on_delete, nil), do: true
  defp valid_option?(:on_delete, value), do: is_function(value, 1)
  defp valid_option?(:store, nil), do: true

  defp valid_option?(:store, {module, store_opts})
       when is_atom(module) and module not in [nil, false, true] and is_list(store_opts) do
    Keyword.keyword?(store_opts) and
      Code.ensure_loaded?(module) and
      function_exported?(module, :get, 2) and
      function_exported?(module, :put, 3) and
      function_exported?(module, :delete, 2)
  end

  defp valid_option?(:instance, nil), do: true
  defp valid_option?(:instance, value), do: is_atom(value) and value not in [false, true]
  defp valid_option?(:task_supervisor, nil), do: true

  defp valid_option?(:task_supervisor, value) do
    is_pid(value) or (is_atom(value) and value not in [false, true])
  end

  defp valid_option?(:registry, nil), do: true
  defp valid_option?(:registry, value), do: is_atom(value) and value not in [false, true]

  defp valid_option?(:refresh_fraction, value) do
    is_number(value) and value >= 0 and value <= 1
  end

  defp valid_option?(_key, _value), do: false

  defp valid_session?(%{__struct__: module}) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :did, 1) and
      function_exported?(module, :handle, 1) and function_exported?(module, :service_url, 1) and
      function_exported?(module, :authorization_headers, 3) and
      function_exported?(module, :refresh, 2)
  end

  defp valid_session?(_session), do: false

  defp fetch_session(opts) do
    case Keyword.fetch(opts, :session) do
      {:ok, session} -> {:ok, session}
      :error -> {:error, :missing_session}
    end
  end

  defp request_refresh(%{refresh_task: {_pid, _ref}} = state, from) do
    case from do
      nil -> state
      _ -> %{state | refresh_waiters: add_waiter(state.refresh_waiters, from)}
    end
  end

  defp request_refresh(state, from) do
    state = cancel_scheduled_refresh(state)
    waiters = if from, do: [from], else: []
    {pid, ref} = start_refresh_task(state)
    %{state | refresh_task: {pid, ref}, refresh_waiters: waiters}
  end

  defp add_waiter(waiters, from) do
    if from in waiters, do: waiters, else: waiters ++ [from]
  end

  defp start_refresh_task(state) do
    case available_task_supervisor(state) do
      nil ->
        start_monitored_refresh(state)

      task_supervisor ->
        try do
          task = Task.Supervisor.async_nolink(task_supervisor, fn -> run_refresh(state) end)
          {task.pid, task.ref}
        rescue
          _error -> start_monitored_refresh(state)
        catch
          :exit, _reason -> start_monitored_refresh(state)
        end
    end
  end

  defp available_task_supervisor(state) do
    explicit = state.task_supervisor
    instance = state.instance

    cond do
      explicit && task_supervisor_running?(explicit) ->
        explicit

      instance ->
        task_supervisor = ProtoRune.Supervisor.task_supervisor_name(instance)
        if task_supervisor_running?(task_supervisor), do: task_supervisor

      true ->
        nil
    end
  end

  defp task_supervisor_running?(pid) when is_pid(pid), do: Process.alive?(pid)

  defp task_supervisor_running?(name) when is_atom(name) do
    name != nil and Process.whereis(name) != nil
  end

  defp start_monitored_refresh(state) do
    owner = self()
    session = state.session
    refresh_opts = state.refresh_opts

    pid =
      spawn(fn ->
        receive do
          {:start_refresh, ref} ->
            result = run_refresh(session, refresh_opts)
            send(owner, {ref, result})
        end
      end)

    ref = Process.monitor(pid)
    send(pid, {:start_refresh, ref})
    {pid, ref}
  end

  defp run_refresh(%{session: session, refresh_opts: refresh_opts}) do
    run_refresh(session, refresh_opts)
  end

  defp run_refresh(session, refresh_opts) do
    metadata = %{did: Session.did(session)}

    :telemetry.span([:proto_rune, :session, :refresh], metadata, fn ->
      case Session.refresh(session, refresh_opts) do
        {:ok, fresh} -> {{:ok, fresh}, metadata}
        {:error, reason} -> {{:error, reason}, Map.put(metadata, :error, reason)}
      end
    end)
  end

  defp finish_refresh({:ok, fresh}, state) do
    next_state = %{state | session: fresh, refresh_task: nil, refresh_waiters: []}
    persist(fresh, next_state.store)
    invoke(next_state.on_update, fresh)
    next_state = schedule_refresh(next_state)
    reply_waiters(state.refresh_waiters, {:ok, fresh})
    {:noreply, next_state}
  end

  defp finish_refresh(
         {:error, {:oauth_error, _status, %{"error" => "invalid_grant"}} = reason},
         state
       ) do
    delete_session(state)
    reply_waiters(state.refresh_waiters, {:error, reason})
    {:stop, :normal, %{state | refresh_task: nil, refresh_waiters: []}}
  end

  defp finish_refresh({:error, reason}, state) do
    reply_waiters(state.refresh_waiters, {:error, reason})
    {:stop, {:refresh_failed, reason}, %{state | refresh_task: nil, refresh_waiters: []}}
  end

  defp reply_waiters(waiters, reply) do
    Enum.each(waiters, &GenServer.reply(&1, reply))
  end

  defp restore_session(nil, session), do: session

  defp restore_session({module, store_opts}, session) do
    did = Session.did(session)

    case module.get(did, store_opts) do
      {:ok, stored} ->
        newer_session(stored, session)

      :not_found ->
        session

      {:error, reason} ->
        Logger.warning(
          "[#{__MODULE__}] ==> Could not load the stored session for #{did}: #{inspect(reason)}"
        )

        session

      other ->
        Logger.warning("[#{__MODULE__}] ==> Invalid store response for #{did}: #{inspect(other)}")
        session
    end
  end

  defp newer_session(stored, boot) do
    stored_at = Map.get(stored, :expires_at)
    boot_at = Map.get(boot, :expires_at)

    if is_integer(boot_at) and (not is_integer(stored_at) or boot_at > stored_at) do
      boot
    else
      stored
    end
  end

  defp persist(_session, nil), do: :ok

  defp persist(session, {module, store_opts}) do
    case module.put(Session.did(session), session, store_opts) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[#{__MODULE__}] ==> Could not persist the refreshed session for #{Session.did(session)}: #{inspect(reason)}"
        )

      other ->
        Logger.warning(
          "[#{__MODULE__}] ==> Invalid store response while persisting #{Session.did(session)}: #{inspect(other)}"
        )
    end
  end

  defp delete_session(state) do
    case state.store do
      nil ->
        :ok

      {module, store_opts} ->
        case module.delete(Session.did(state.session), store_opts) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[#{__MODULE__}] ==> Could not delete the stored session: #{inspect(reason)}"
            )

          other ->
            Logger.warning(
              "[#{__MODULE__}] ==> Invalid store response while deleting session: #{inspect(other)}"
            )
        end
    end

    invoke(state.on_delete, Session.did(state.session))
    :ok
  end

  defp invoke(nil, _value), do: :ok
  defp invoke(callback, value), do: callback.(value)

  defp revoke(%OAuthSession{} = session, refresh_opts) do
    client = Keyword.get(refresh_opts, :client)

    revoke_with(session, fn ->
      OAuth.revoke(session,
        client_id: client && client.client_id,
        http: Keyword.get(refresh_opts, :http, [])
      )
    end)
  end

  defp revoke(%AppPasswordSession{} = session, refresh_opts) do
    revoke_with(session, fn ->
      ProtoRune.XRPC.post(
        Session.service_url(session),
        "com.atproto.server.deleteSession",
        headers: [{"authorization", "Bearer #{session.refresh_jwt}"}],
        http: Keyword.get(refresh_opts, :http, [])
      )
    end)
  end

  defp revoke(session, _refresh_opts) do
    Logger.warning(
      "[#{__MODULE__}] ==> No revocation known for #{inspect(session.__struct__)}, skipping"
    )

    :ok
  end

  defp revoke_with(session, fun) do
    metadata = %{did: Session.did(session)}

    :telemetry.span([:proto_rune, :session, :revoke], metadata, fn ->
      case fun.() do
        {:ok, _result} ->
          {:ok, metadata}

        {:error, reason} ->
          Logger.warning(
            "[#{__MODULE__}] ==> Revocation failed for #{Session.did(session)}: #{inspect(reason)}"
          )

          {{:error, reason}, Map.put(metadata, :error, reason)}
      end
    end)

    :ok
  end

  defp cancel_scheduled_refresh(state) do
    cancel_refresh_timer(state.refresh_timer)
    %{state | refresh_timer: nil}
  end

  defp cancel_refresh_timer(nil), do: :ok
  defp cancel_refresh_timer(timer), do: Process.cancel_timer(timer)

  defp schedule_refresh(state) do
    timer = Process.send_after(self(), :refresh, refresh_in(state))
    %{state | refresh_timer: timer}
  end

  defp refresh_in(%{refresh_fraction: fraction, session: session}) do
    case Map.get(session, :expires_at) do
      nil ->
        round(@default_lifetime_ms * fraction)

      expires_at ->
        remaining_ms = max(expires_at - System.system_time(:second), 0) * 1_000
        round(remaining_ms * fraction)
    end
  end
end
