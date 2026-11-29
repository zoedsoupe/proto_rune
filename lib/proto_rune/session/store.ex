defmodule ProtoRune.Session.Store do
  @moduledoc """
  Persistence behaviour for sessions managed by `ProtoRune.SessionManager`.

  Host applications provide an implementation backed by their preferred
  storage system. ProtoRune does not include a persistence or encryption
  implementation.
  """

  @callback get(did :: String.t(), opts :: keyword()) ::
              {:ok, ProtoRune.Session.t()} | :not_found | {:error, term()}

  @callback put(
              did :: String.t(),
              session :: ProtoRune.Session.t(),
              opts :: keyword()
            ) :: :ok | {:error, term()}

  @callback delete(did :: String.t(), opts :: keyword()) :: :ok | {:error, term()}
end
