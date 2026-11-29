defmodule ProtoRune.Instance do
  @moduledoc false

  use GenServer

  defstruct [
    :name,
    :adapter,
    :finch,
    :rate_limiter,
    :task_supervisor,
    :retry,
    :rate_limit,
    :refuse_private_addresses
  ]

  @type t :: %__MODULE__{
          name: atom(),
          adapter: module(),
          finch: atom() | nil,
          rate_limiter: atom(),
          task_supervisor: atom(),
          retry: keyword() | nil,
          rate_limit: keyword() | nil,
          refuse_private_addresses: boolean()
        }

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    config = Keyword.fetch!(opts, :config)
    table = table_name(name)

    GenServer.start_link(__MODULE__, {table, config}, name: table)
  end

  def table_name(name), do: Module.concat(name, Config)

  def fetch(name) when is_atom(name) do
    case :ets.lookup(table_name(name), :config) do
      [{:config, config}] -> {:ok, config}
      [] -> {:error, :not_started}
    end
  rescue
    ArgumentError -> {:error, :not_started}
  end

  @impl true
  def init({table, config}) do
    :ets.new(table, [:named_table, :protected, :set, {:read_concurrency, true}])
    :ets.insert(table, {:config, config})
    {:ok, %{table: table}}
  end
end
