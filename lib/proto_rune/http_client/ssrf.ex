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

  ## Address handling

  * A host name is resolved for both `A` and `AAAA` records (literal v4 and
    v6 hosts are classified directly), and the checked addresses are handed
    to the adapter as `:resolved_addresses`. A pinned adapter, such as
    `ProtoRune.HTTPClient.Adapters.PinnedMint`, connects to those exact
    addresses, so a name whose answer changes between the check and the
    connection cannot redirect the socket elsewhere.
  * The unpinned `:httpc` and Finch adapters ignore `:resolved_addresses`
    and resolve the name again themselves. Use the pinned adapter when the
    no-TOCTOU guarantee matters.
  * SSRF itself does not cap the response size; the pinned adapter enforces
    its `:max_body_bytes` limit.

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
  alias ProtoRune.HTTPClient.Address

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
    # Fresh validation only: never trust addresses supplied by the caller.
    opts = Keyword.delete(opts, :resolved_addresses)
    {refuse, opts} = Keyword.pop(opts, :refuse_private_addresses)
    uri = URI.parse(url)

    with {:ok, refuse} <- guard_enabled(refuse, opts),
         :ok <- check_scheme(uri),
         {:ok, addresses} <- resolve_addresses(uri.host, refuse, opts) do
      follow(uri, put_addresses(opts, addresses), refuse, @max_redirects)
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
         {:ok, addresses} <- resolve_addresses(target.host, refuse, opts) do
      follow(target, put_addresses(opts, addresses), refuse, hops - 1)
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

  # The guard is off: keep the caller's options untouched and let the adapter
  # do whatever it normally does.
  defp resolve_addresses(_host, false, _opts), do: {:ok, nil}

  defp resolve_addresses(host, true, opts) do
    Address.resolve(host, Keyword.put(opts, :refuse_private_addresses, true))
  end

  defp put_addresses(opts, nil), do: opts
  defp put_addresses(opts, addresses), do: Keyword.put(opts, :resolved_addresses, addresses)
end
