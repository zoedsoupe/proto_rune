defmodule ProtoRune.HTTPClient.Address do
  @moduledoc """
  Resolves a host to the addresses a guarded request may connect to, and
  classifies those addresses for private-address refusal.

  This is the single place that turns a URL host into a concrete address
  list. A literal IPv4 or IPv6 host resolves to itself; a name is resolved,
  by default, through DNS for both `A` and `AAAA` records and deduplicated.
  The guarded GET path and the pinned adapter both call `resolve/2`, so the
  addresses checked are exactly the addresses handed to the connection.

  With `refuse_private_addresses: true`, an answer is refused when *any*
  address is not public. A mixed answer reaches something private, so it is
  rejected as a whole.

  ## Options

    * `:dns_resolver` - `fn host -> {:ok, addresses} | {:error, reason}`
      used instead of the built-in DNS lookup. When absent, both `A` and
      `AAAA` records are queried and concatenated.
    * `:refuse_private_addresses` - when `true`, reject a result with any
      non-public address (default `false`).
  """

  @type address :: :inet.ip_address()
  @type resolve_error :: :nxdomain | :forbidden_address

  @doc """
  Resolves `host` to a non-empty list of IP addresses.

  A literal IPv4 or IPv6 host answers a singleton list without a lookup.
  A name answers every address the resolver returns. Returns
  `{:error, :nxdomain}` when nothing resolves and
  `{:error, :forbidden_address}` when `refuse_private_addresses: true` and
  any address is non-public.
  """
  @spec resolve(String.t() | nil, keyword()) :: {:ok, [address()]} | {:error, resolve_error()}
  def resolve(host, opts \\ [])

  def resolve(host, _opts) when host in [nil, ""], do: {:error, :nxdomain}

  def resolve(host, opts) when is_binary(host) do
    name = String.trim(host, "[]")

    case :inet.parse_address(String.to_charlist(name)) do
      {:ok, address} -> classify({:ok, [address]}, opts)
      {:error, _} -> name |> resolve_hostname(opts) |> classify(opts)
    end
  end

  defp resolve_hostname(host, opts) do
    case Keyword.get(opts, :dns_resolver) do
      resolver when is_function(resolver, 1) -> from_resolver(resolver.(host))
      _none -> from_lookup(host)
    end
  end

  defp from_resolver({:ok, addresses} = result) when is_list(addresses), do: result
  defp from_resolver({:error, :forbidden_address}), do: {:error, :forbidden_address}
  defp from_resolver({:error, _reason}), do: {:error, :nxdomain}

  # Query both families so an AAAA-only host resolves instead of looking
  # unreachable, then merge so a dual-stack name yields one address list.
  defp from_lookup(host) do
    name = String.to_charlist(host)

    addresses =
      lookup(name, :a) ++ lookup(name, :aaaa)

    case Enum.uniq(addresses) do
      [] -> {:error, :nxdomain}
      addresses -> {:ok, addresses}
    end
  end

  defp lookup(name, family) do
    :inet_res.lookup(name, :in, family)
  end

  defp classify({:error, _reason} = error, _opts), do: error

  defp classify({:ok, []}, _opts), do: {:error, :nxdomain}

  defp classify({:ok, addresses}, opts) do
    addresses = Enum.uniq(addresses)

    if Keyword.get(opts, :refuse_private_addresses) == true and
         not Enum.all?(addresses, &public?/1) do
      {:error, :forbidden_address}
    else
      {:ok, addresses}
    end
  end

  defp public?({0, _, _, _}), do: false
  defp public?({10, _, _, _}), do: false
  defp public?({100, a, _, _}) when a in 64..127, do: false
  defp public?({127, _, _, _}), do: false
  defp public?({169, 254, _, _}), do: false
  defp public?({172, a, _, _}) when a in 16..31, do: false
  defp public?({192, 0, 0, _}), do: false
  defp public?({192, 0, 2, _}), do: false
  defp public?({192, 168, _, _}), do: false
  defp public?({198, 18, _, _}), do: false
  defp public?({198, 51, 100, _}), do: false
  defp public?({203, 0, 113, _}), do: false
  defp public?({224, _, _, _}), do: false
  defp public?({240, _, _, _}), do: false
  defp public?({255, 255, 255, 255}), do: false
  defp public?({_, _, _, _}), do: true

  defp public?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public?({0, 0, 0, 0, 0, 0, 0, 1}), do: false

  # v4-mapped and v4-compatible v6 answers are the v4 they name
  defp public?({0, 0, 0, 0, 0, w, a, b}) when w in [0, 0xFFFF] do
    public?({div(a, 0x100), rem(a, 0x100), div(b, 0x100), rem(b, 0x100)})
  end

  defp public?({0xFE80, _, _, _, _, _, _, _}), do: false
  defp public?({w, _, _, _, _, _, _, _}) when w in 0xFC00..0xFDFF, do: false
  defp public?({w, _, _, _, _, _, _, _}) when w in 0xFF00..0xFFFF, do: false
  defp public?({0x2001, 0xDB8, _, _, _, _, _, _}), do: false
  defp public?({_, _, _, _, _, _, _, _}), do: true
end
