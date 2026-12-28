defmodule ProtoRune.Atproto.Identity do
  @moduledoc """
  Implements AT Protocol identity management operations.

  Provides functionality for:
  - Resolving handles to DIDs
  - Resolving DIDs to DID documents
  - Validating identity chains
  - Verifying signatures
  """

  alias ProtoRune.Atproto.Identity.Cache
  alias ProtoRune.Atproto.Identity.DIDResolver
  alias ProtoRune.Atproto.Identity.HandleResolver
  alias ProtoRune.Atproto.Identity.SigningKey
  alias ProtoRune.Atproto.Session
  alias ProtoRune.Client

  @type service_url :: String.t() | Client.t() | nil

  # Constants for timeouts and retries
  @dns_timeout to_timeout(second: 5)
  @http_timeout to_timeout(second: 10)

  # Guards for checking DID and handle formats (not part of behaviour callbacks)
  defguard is_did(term)
           when is_binary(term) and
                  byte_size(term) > 7 and
                  binary_part(term, 0, 4) == "did:" and
                  binary_part(term, 4, 4) in ["plc:", "web:"]

  # Since handle validation is quite complex for guards alone,
  # we'll do basic structural validation in the guard and leave
  # complete validation for valid_handle?
  defguard is_handle(term)
           # Must have at least one dot
           # Cannot start or end with hyphen
           when is_binary(term) and
                  byte_size(term) > 3 and
                  binary_part(term, 0, 1) != "." and
                  binary_part(term, byte_size(term) - 1, 1) != "." and
                  binary_part(term, 0, 1) != "-" and
                  binary_part(term, byte_size(term) - 1, 1) != "-"

  @doc """
  Performs complete syntactic validation of a handle.

  Validates according to AT Protocol handle specification:
  - Must be at least two segments separated by dots
  - Each segment must be 1-63 chars
  - Segments must start/end with alphanumeric
  - Segments can contain hyphens (not at start/end)
  - Last segment cannot start with a number
  """
  def valid_handle?(term) when is_handle(term) do
    term
    |> String.split(".")
    |> validate_segments()
  end

  def valid_handle?(_), do: false

  defp validate_segments(segments) when length(segments) < 2, do: false

  defp validate_segments(segments) do
    [last | rest] = Enum.reverse(segments)

    case String.first(last) do
      <<char>> when char in ?0..?9 -> false
      _ -> Enum.all?([last | rest], &valid_segment?/1)
    end
  end

  @doc """
  Performs complete syntactic validation of a DID according to AT Protocol specifications.

  A valid DID must:
  - Start with "did:"
  - Have a supported method (plc or web)
  - Contain a valid method-specific identifier
  - Use only allowed characters (a-z, A-Z, 0-9, ., _, :, %, -)
  """
  def valid_did?(term) when is_did(term) do
    case String.split(term, ":", parts: 3) do
      ["did", method, identifier] ->
        valid_method?(method) and valid_identifier?(method, identifier)

      _ ->
        false
    end
  end

  def valid_did?(_), do: false

  defp valid_method?(method) do
    method in ["plc", "web"]
  end

  # Method-specific identifier validation
  defp valid_identifier?("plc", identifier) do
    # PLC identifiers should:
    # - Not be empty
    # - Contain only allowed characters
    # - Not start or end with special characters
    byte_size(identifier) > 0 and
      String.match?(identifier, ~r/^[a-zA-Z0-9][a-zA-Z0-9._:%-]*[a-zA-Z0-9]$/)
  end

  defp valid_identifier?("web", identifier) do
    # Web DID identifiers should:
    # - Be valid domain names
    # - Support percent encoding for colons
    # - Not include paths or query parameters
    String.match?(identifier, ~r/^([a-zA-Z0-9][a-zA-Z0-9-]*\.)+[a-zA-Z]{2,}$/) or
      String.match?(identifier, ~r/^([a-zA-Z0-9][a-zA-Z0-9-]*\.)+[a-zA-Z]{2,}%3A\d+$/)
  end

  defp valid_identifier?(_, _), do: false

  # Validates a single handle segment
  defp valid_segment?(segment) do
    byte_size = byte_size(segment)

    # Length between 1-63
    # Must start with alphanumeric
    # Must end with alphanumeric
    # Can only contain alphanumeric and hyphen
    byte_size in 1..63 and
      String.match?(String.first(segment), ~r/^[a-zA-Z0-9]$/) and
      String.match?(String.last(segment), ~r/^[a-zA-Z0-9]$/) and
      String.match?(segment, ~r/^[a-zA-Z0-9][a-zA-Z0-9-]*[a-zA-Z0-9]$/)
  end

  @doc """
  Resolves a handle to a DID using DNS then HTTPS discovery.

  Accepts the same resolution options as the underlying resolvers:

  - `:dns_lookup` - a `fn name, inet_opts -> records end` used for the TXT
    lookup, defaulting to `:inet_res.lookup/4`
  - `:http` - options forwarded to the guarded HTTPS fetch
  - `:timeout` and `:retry_count` - resolution timeouts and retries
  """
  @spec resolve_handle(String.t()) :: {:ok, String.t()} | {:error, term()}
  @spec resolve_handle(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_handle(handle) when is_handle(handle), do: do_resolve_handle(handle, [])

  def resolve_handle(_), do: {:error, :invalid_format}

  def resolve_handle(handle, opts) when is_handle(handle) and is_list(opts) do
    do_resolve_handle(handle, opts)
  end

  def resolve_handle(pds_url, handle)
      when (is_binary(pds_url) or is_struct(pds_url, Client) or is_nil(pds_url)) and
             is_handle(handle) do
    resolve_handle(pds_url, handle, [])
  end

  def resolve_handle(_, _), do: {:error, :invalid_format}

  @doc """
  Resolves a handle to a DID via the `com.atproto.identity.resolveHandle`
  XRPC endpoint.

  This is the plain wire endpoint: the resolution is performed server-side
  by the given PDS and no session is required. The DNS/HTTPS resolver of
  `resolve_handle/1` stays the default; prefer it unless you specifically
  want the PDS's view of the handle.

  Pass `nil` as `pds_url` to use the default base URL, or the PDS base URL
  (bare or `/xrpc`-suffixed, normalized internally).

  https://docs.bsky.app/docs/api/com-atproto-identity-resolve-handle
  """
  @spec resolve_handle(service_url(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_handle(pds_url, handle, opts)
      when (is_binary(pds_url) or is_struct(pds_url, Client) or is_nil(pds_url)) and
             is_handle(handle) do
    if valid_handle?(handle) do
      pds_url
      |> resolve_handle_target()
      |> ProtoRune.XRPC.get(
        "com.atproto.identity.resolveHandle",
        params: %{handle: handle},
        http: Keyword.get(opts, :http, [])
      )
      |> case do
        {:ok, %{"did" => did}} -> {:ok, did}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_format}
    end
  end

  def resolve_handle(_, _, _), do: {:error, :invalid_format}

  defp do_resolve_handle(handle, opts) do
    if valid_handle?(handle) do
      with {:error, _} <- Cache.get_did(handle),
           {:error, _} <-
             HandleResolver.resolve_dns(handle, Keyword.merge([timeout: @dns_timeout], opts)),
           {:ok, did} <-
             HandleResolver.resolve_https(handle, Keyword.merge([timeout: @http_timeout], opts)) do
        Cache.put_did(handle, did)
        {:ok, did}
      end
    else
      {:error, :invalid_format}
    end
  end

  defp resolve_handle_target(nil), do: "https://bsky.social/xrpc"
  defp resolve_handle_target(%Client{} = client), do: client
  defp resolve_handle_target(url) when is_binary(url), do: Session.normalize_service_url(url)

  def resolve_did(did, opts \\ [])

  def resolve_did(did, opts) when is_did(did) do
    if valid_did?(did) do
      with {:error, _} <- Cache.get_did_doc(did),
           {:ok, doc} <- DIDResolver.resolve(did, opts) do
        Cache.put_did_doc(did, doc)
        {:ok, doc}
      end
    else
      {:error, :invalid_format}
    end
  end

  def resolve_did(_, _), do: {:error, :invalid_format}

  @doc """
  Validates that a handle resolves to a DID whose document binds it.

  `opts` is forwarded unchanged to both direct handle resolution and DID
  document resolution.
  """
  @spec validate_identity(String.t()) :: {:ok, map()} | {:error, term()}
  @spec validate_identity(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def validate_identity(handle) when is_handle(handle), do: validate_identity(handle, [])

  def validate_identity(_), do: {:error, :invalid_format}

  def validate_identity(handle, opts) when is_handle(handle) and is_list(opts) do
    with {:ok, did} <- resolve_handle(handle, opts),
         {:ok, doc} <- resolve_did(did, opts),
         :ok <- verify_handle_binding(doc, handle) do
      {:ok, doc}
    end
  end

  def validate_identity(_, _), do: {:error, :invalid_format}

  def verify_signature(did, message, signature)
      when is_binary(did) and is_binary(message) and is_binary(signature) do
    with {:ok, doc} <- resolve_did(did),
         {:ok, point, curve} <- SigningKey.from_did_doc(doc) do
      if SigningKey.verify(point, curve, message, signature) do
        :ok
      else
        {:error, :invalid_signature}
      end
    end
  end

  def verify_signature(_, _, _), do: {:error, :invalid_format}

  def refresh_handle(handle) when is_binary(handle) do
    Cache.invalidate_handle(handle)
  end

  def refresh_did(did) when is_binary(did) do
    Cache.invalidate_did(did)
  end

  defp verify_handle_binding(doc, handle) do
    also_known_as = Map.get(doc, "alsoKnownAs", Map.get(doc, :also_known_as, [])) || []

    if Enum.any?(also_known_as, &(&1 == "at://#{handle}")) do
      :ok
    else
      {:error, :invalid_binding}
    end
  end
end
