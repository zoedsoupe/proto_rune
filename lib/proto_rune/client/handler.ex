defmodule ProtoRune.Client.Handler do
  @moduledoc """
  Behaviour for handling ProtoRune client requests.
  """

  @type request :: %{
          method: :get | :post,
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary() | map() | nil,
          raw_body?: boolean(),
          http_opts: keyword()
        }

  @callback call(request(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
end
