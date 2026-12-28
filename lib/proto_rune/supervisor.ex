defmodule ProtoRune.Supervisor do
  @moduledoc false

  use Supervisor

  alias ProtoRune.HTTPClient.Adapters.Httpc

  def task_supervisor_name(instance), do: Module.concat(instance, TaskSupervisor)

  def start_link(opts \\ []) do
    with :ok <- validate_options(opts),
         name when is_atom(name) and not is_nil(name) <- Keyword.get(opts, :name),
         {:ok, validated} <- validate_config(name, opts) do
      Supervisor.start_link(__MODULE__, validated, name: name)
    else
      {:error, _reason} = error -> error
      _invalid_name -> {:error, {:invalid_option, :name, "must be a non-nil atom"}}
    end
  end

  defp validate_options(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      :ok
    else
      {:error, {:invalid_option, :name, "must be a non-nil atom"}}
    end
  end

  defp validate_config(name, opts) do
    case Keyword.get(opts, :finch) do
      false ->
        {:ok, config(name, opts, Httpc, nil, nil)}

      nil ->
        {:ok, config(name, opts, Httpc, nil, nil)}

      true ->
        finch_config(name, opts, [])

      finch_opts when is_list(finch_opts) ->
        if Keyword.keyword?(finch_opts),
          do: finch_config(name, opts, finch_opts),
          else: invalid_finch()

      pool_name when is_atom(pool_name) ->
        if Code.ensure_loaded?(Finch) do
          {:ok, config(name, opts, ProtoRune.HTTPClient.Adapters.Finch, pool_name, nil)}
        else
          {:error, :finch_not_loaded}
        end

      _invalid ->
        invalid_finch()
    end
  end

  defp finch_config(name, opts, finch_opts) do
    if Code.ensure_loaded?(Finch) do
      finch_name = Module.concat(name, Finch)
      child_opts = Keyword.put(finch_opts, :name, finch_name)

      {:ok,
       config(
         name,
         opts,
         ProtoRune.HTTPClient.Adapters.Finch,
         finch_name,
         child_opts
       )}
    else
      {:error, :finch_not_loaded}
    end
  end

  defp config(name, opts, default_adapter, finch, finch_child_opts) do
    %{
      name: name,
      adapter: Keyword.get(opts, :adapter, default_adapter),
      finch: finch,
      finch_child_opts: finch_child_opts,
      retry: Keyword.get(opts, :retry),
      rate_limit: Keyword.get(opts, :rate_limit),
      refuse_private_addresses: Keyword.get(opts, :refuse_private_addresses, false)
    }
  end

  defp invalid_finch do
    {:error,
     {:invalid_option, :finch, "must be false, true, a pool name atom, or a keyword list"}}
  end

  @impl true
  def init(validated) do
    name = validated.name
    rate_limiter_name = Module.concat(name, RateLimiter)
    task_supervisor_name = Module.concat(name, TaskSupervisor)

    config = %ProtoRune.Instance{
      name: name,
      adapter: validated.adapter,
      finch: validated.finch,
      rate_limiter: rate_limiter_name,
      task_supervisor: task_supervisor_name,
      retry: validated.retry,
      rate_limit: validated.rate_limit,
      refuse_private_addresses: validated.refuse_private_addresses
    }

    children =
      Enum.reject(
        [
          if(validated.finch_child_opts, do: {Finch, validated.finch_child_opts}),
          {ProtoRune.HTTPClient.RateLimiter, name: rate_limiter_name},
          {Task.Supervisor, name: task_supervisor_name},
          {ProtoRune.Instance, name: name, config: config}
        ],
        &is_nil/1
      )

    Supervisor.init(children, strategy: :one_for_one)
  end
end
