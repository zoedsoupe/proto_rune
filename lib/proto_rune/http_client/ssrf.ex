defmodule ProtoRune.HTTPClient.SSRF do
  @moduledoc """
  Guarded GET for URLs a stranger chose, plus the one redirect walker the
  identity fetches use.

  `DIDResolver`, `HandleResolver` and the OAuth metadata fetches request
  URLs derived from stranger-controlled identifiers (handles, DIDs, PDS
  and issuer URLs). A client that fetches any host a stranger names will
  fetch the cloud metadata address or a database on the same network. This
  module is the choke point for those fetches:

    * the scheme must be `https`, and a redirect may not downgrade it
    * the host is resolved before the request and every address it answers
      is refused when it lands anywhere private, loopback, link-local or
      otherwise unroutable
    * a redirect is followed explicitly, up to `@max_redirects` hops, and
      each hop's target is re-checked (Finch follows no redirects on its
      own, so nothing here happens implicitly)

  The address guard is off by default so a localhost PDS keeps working. Turn
  it on per call, through the `:http` options, or configure a supervised
  ProtoRune instance and pass its name:

      Identity.resolve_did(did, http: [refuse_private_addresses: true])
      Identity.resolve_did(did, http: [instance: MyApp.ProtoRune])

  ## Known gaps

  * The lookup asks for A records only, so a host that publishes only an
    AAAA answer resolves to nothing here and is refused as unreachable.
    Literal IP hosts (v4 and v6) are classified directly instead.
  * The name is resolved twice, once here and once when Finch opens the
    connection, so a name whose answer changes between the two checks an
    address here and connects somewhere else. Pinning the connection to
    the checked address closes it and is not done: Finch does not expose
    the resolved address to the TLS layer.
  * There is no cap on the response size here; the fetches read bodies
    that are DID documents, and `ProtoRune.HTTPClient` bounds nothing.

  See the [ATProto OAuth SSRF guidance](https://atproto.com/specs/oauth#ssrf).

  ## Invariants and failures

  URL-derived fetches must use HTTPS, and every redirect target must also be
  HTTPS and pass the same address check. When `refuse_private_addresses` is
  enabled, private, loopback, link-local, and other unroutable addresses are
  refused before a request is made. The option is off by default, so callers
  handling untrusted identifiers must enable it where the deployment
  requires private-address refusal.

  `get/2` returns `{:error, reason}` for an invalid scheme, refused address,
  invalid redirect, excess redirects, or transport failure. HTTP status
  codes, including non-2xx responses, remain in a successful response for
  the caller to interpret.

  ## Example

      {:ok, response} =
        ProtoRune.HTTPClient.SSRF.get(url, refuse_private_addresses: true)
  """

  alias ProtoRune.HTTPClient

  @max_redirects 3

  @doc """
  GETs `url` under the guard and answers the raw response.

  Answers `{:ok, %{status: status, headers: headers, body: body}}` or
  `{:error, reason}`; a non-2xx status is a successful answer, the caller
  decides what it means. Redirects are followed up to `@max_redirects`
  hops. `opts` are the `ProtoRune.HTTPClient.request/3` options plus
  `:refuse_private_addresses` (see the module documentation).
  """
  # The body is `term()`, matching the adapter contract (Finch answers binaries, stubs decoded maps).
  @spec get(String.t(), keyword()) ::
          {:ok, %{status: pos_integer(), headers: [{String.t(), String.t()}], body: term()}}
          | {:error, term()}
  def get(url, opts \\ []) when is_binary(url) do
    {refuse, opts} = Keyword.pop(opts, :refuse_private_addresses)
    uri = URI.parse(url)

    with {:ok, refuse} <- guard_enabled(refuse, opts),
         :ok <- check_scheme(uri),
         :ok <- check_address(uri.host, refuse) do
      follow(uri, opts, refuse, @max_redirects)
    end
  end

  defp guard_enabled(nil, opts) do
    case Keyword.get(opts, :instance) do
      nil ->
        {:ok, false}

      instance ->
        with {:ok, config} <- ProtoRune.Instance.fetch(instance) do
          {:ok, config.refuse_private_addresses == true}
        end
    end
  end

  defp guard_enabled(override, _opts), do: {:ok, override == true}

  # A redirect is a second attacker-chosen URL: no skipping the address check, no scheme downgrade.
  defp follow(uri, opts, refuse, hops) do
    case HTTPClient.request(:get, URI.to_string(uri), opts) do
      {:ok, %{status: status} = resp} when status in 300..399 ->
        redirect(resp, opts, refuse, hops)

      other ->
        other
    end
  end

  defp redirect(_resp, _opts, _refuse, 0), do: {:error, :too_many_redirects}

  defp redirect(resp, opts, refuse, hops) do
    status = resp.status
    location = HTTPClient.get_header(resp.headers, "location")

    with {:ok, target} <- absolute_https(location, status),
         :ok <- check_address(target.host, refuse) do
      follow(target, opts, refuse, hops - 1)
    end
  end

  defp absolute_https(location, status) when not is_binary(location) or location == "",
    do: {:error, {:bad_redirect, status}}

  defp absolute_https(location, status) do
    case URI.parse(location) do
      %URI{scheme: "https", host: host} = uri when host not in [nil, ""] ->
        {:ok, uri}

      %URI{scheme: "http"} ->
        {:error, :insecure_redirect}

      _uri ->
        {:error, {:bad_redirect, status}}
    end
  end

  defp check_scheme(%URI{scheme: "https"}), do: :ok
  defp check_scheme(_uri), do: {:error, :insecure_scheme}

  defp check_address(_host, false), do: :ok
  defp check_address(host, true) when host in [nil, ""], do: {:error, :nxdomain}

  defp check_address(host, true) when is_binary(host) do
    name = String.trim(host, "[]")

    case :inet.parse_address(String.to_charlist(name)) do
      {:ok, address} -> classify(address)
      {:error, _} -> resolve_and_classify(host)
    end
  end

  defp classify(address) do
    if public?(address), do: :ok, else: {:error, :forbidden_address}
  end

  # Every resolved address must be public: a mixed answer reaches something private.
  defp resolve_and_classify(host) do
    case :inet_res.lookup(String.to_charlist(host), :in, :a) do
      [] -> {:error, :nxdomain}
      addresses -> if Enum.all?(addresses, &public?/1), do: :ok, else: {:error, :forbidden_address}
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
  defp public?({_, _, _, _}), do: true

  defp public?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public?({0, 0, 0, 0, 0, 0, 0, 1}), do: false

  # v4-mapped and v4-compatible v6 answers are the v4 they name
  defp public?({0, 0, 0, 0, 0, w, a, b}) when w in [0, 0xFFFF] do
    public?({div(a, 0x100), rem(a, 0x100), div(b, 0x100), rem(b, 0x100)})
  end

  defp public?({0xFE80, _, _, _, _, _, _, _}), do: false
  defp public?({w, _, _, _, _, _, _, _}) when w in 0xFC00..0xFDFF, do: false
  defp public?({0x2001, 0xDB8, _, _, _, _, _, _}), do: false
  defp public?({_, _, _, _, _, _, _, _}), do: true
end
