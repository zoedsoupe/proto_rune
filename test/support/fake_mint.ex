defmodule ProtoRune.FakeMint do
  @moduledoc false

  def start(responses, owner \\ self()) do
    Process.put({__MODULE__, owner}, responses)
    {:ok, owner}
  end

  def connect(scheme, address, port, opts) do
    send(self(), {:fake_mint_connect, scheme, address, port, opts})
    {:ok, {:fake_conn, self()}}
  end

  def request({:fake_conn, owner} = conn, method, path, headers, body) do
    send(owner, {:fake_mint_request, method, path, headers, body})
    send(owner, :fake_mint_message)

    ref =
      case Process.get({__MODULE__, owner}) do
        [[response | _] | _] -> elem(response, 1)
        _other -> make_ref()
      end

    {:ok, conn, ref}
  end

  def stream({:fake_conn, owner} = conn, message) do
    if message != :fake_mint_message, do: send(owner, message)

    key = {__MODULE__, owner}
    responses = Process.get(key, [])
    Process.put(key, tl(responses))

    if tl(responses) != [], do: send(owner, :fake_mint_message)

    case List.first(responses) do
      {:error, reason} -> {:error, conn, reason, []}
      responses when is_list(responses) -> {:ok, conn, responses}
    end
  end

  def close({:fake_conn, owner} = conn) do
    send(owner, :fake_mint_closed)
    {:ok, conn}
  end
end
