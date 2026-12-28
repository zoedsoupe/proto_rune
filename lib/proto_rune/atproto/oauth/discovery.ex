defmodule ProtoRune.Atproto.OAuth.Discovery do
  @moduledoc """
  Resolves ATProto accounts, PDS services, and OAuth authorization servers.

  See the [authorization-server metadata rules](https://atproto.com/specs/oauth#authorization-server-metadata)
  and the [ATProto OAuth specification](https://atproto.com/specs/oauth).

  ## Invariants and wire format

  A handle is resolved to a DID before the DID document is used to locate
  the PDS service. The PDS protected-resource document identifies the
  authorization-server issuer. Its metadata must identify the requested
  issuer and include `issuer`, `authorization_endpoint`, `token_endpoint`,
  and `pushed_authorization_request_endpoint`. Optional revocation metadata
  is exposed when present.

  ## Boundaries and failures

  Network fetches use `ProtoRune.HTTPClient.SSRF`; the discovery layer also
  checks DID and issuer relationships and required metadata fields. It
  returns `{:error, reason}` for invalid identifiers, missing or malformed
  metadata, issuer or DID mismatches, and HTTP or transport failures. It does
  not perform an authorization grant or validate tokens.

  ## Example

      {:ok, metadata} =
        ProtoRune.Atproto.OAuth.Discovery.authorization_server_metadata(issuer, http_opts)
  """

  alias ProtoRune.Atproto.Identity
  alias ProtoRune.Atproto.OAuth.Session
  alias ProtoRune.HTTPClient.SSRF

  @type error :: {:error, term()}

  @required_metadata_fields [
    "issuer",
    "authorization_endpoint",
    "token_endpoint",
    "pushed_authorization_request_endpoint"
  ]

  @doc """
  Resolves an account handle or DID to its DID and optional handle.

  Returns `{:ok, did, handle_or_nil}` or an error. `opts` is forwarded to
  direct handle resolution unchanged.
  """
  @spec resolve_account(String.t()) :: {:ok, String.t(), String.t() | nil} | error()
  @spec resolve_account(String.t(), keyword()) :: {:ok, String.t(), String.t() | nil} | error()
  def resolve_account(identifier, opts \\ [])

  def resolve_account(identifier, opts) when is_binary(identifier) and is_list(opts) do
    cond do
      Identity.valid_did?(identifier) ->
        {:ok, identifier, nil}

      Identity.valid_handle?(identifier) ->
        case Identity.resolve_handle(identifier, opts) do
          {:ok, did} -> {:ok, did, identifier}
          {:error, reason} -> {:error, reason}
        end

      true ->
        {:error, :invalid_identifier}
    end
  end

  @doc """
  Resolves a DID document to its PDS URL and verifies the document id.
  """
  @spec resolve_pds(String.t(), keyword()) :: {:ok, String.t()} | error()
  def resolve_pds(did, http_opts) when is_binary(did) and is_list(http_opts) do
    with {:ok, document} <- Identity.resolve_did(did, http: http_opts),
         :ok <- verify_did_match(document, did) do
      extract_pds_service(document)
    end
  end

  @doc "Discovers the first authorization server issuer for a PDS."
  @spec protected_resource_issuer(String.t(), keyword()) :: {:ok, String.t()} | error()
  def protected_resource_issuer(pds, http_opts) when is_binary(pds) and is_list(http_opts) do
    url = String.trim_trailing(pds, "/") <> "/.well-known/oauth-protected-resource"

    case fetch_json(url, http_opts) do
      {:ok, %{"authorization_servers" => [issuer | _]}} when is_binary(issuer) -> {:ok, issuer}
      {:ok, _other} -> {:error, :invalid_protected_resource_metadata}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Fetches and validates authorization-server metadata.

  Required endpoint fields must be present and the returned issuer must
  match the requested issuer.
  """
  @spec authorization_server_metadata(String.t(), keyword()) :: {:ok, map()} | error()
  def authorization_server_metadata(issuer, http_opts)
      when is_binary(issuer) and is_list(http_opts) do
    url = String.trim_trailing(issuer, "/") <> "/.well-known/oauth-authorization-server"

    with {:ok, metadata} <- fetch_json(url, http_opts),
         :ok <- require_fields(metadata, @required_metadata_fields),
         :ok <- verify_metadata_issuer(metadata, issuer) do
      {:ok,
       %{
         issuer: metadata["issuer"],
         authorization_endpoint: metadata["authorization_endpoint"],
         token_endpoint: metadata["token_endpoint"],
         par_endpoint: metadata["pushed_authorization_request_endpoint"],
         revocation_endpoint: metadata["revocation_endpoint"]
       }}
    end
  end

  @doc """
  Discovers a session or issuer's revocation endpoint.

  Returns `{:error, :revocation_not_supported}` if the session has no
  issuer or the authorization server does not advertise the endpoint.
  """
  @spec revocation_endpoint(String.t() | Session.t(), keyword()) :: {:ok, String.t()} | error()
  def revocation_endpoint(%Session{issuer: nil}, _http_opts),
    do: {:error, :revocation_not_supported}

  def revocation_endpoint(%Session{issuer: issuer}, http_opts),
    do: revocation_endpoint(issuer, http_opts)

  def revocation_endpoint(issuer, http_opts) when is_binary(issuer) and is_list(http_opts) do
    with {:ok, metadata} <- authorization_server_metadata(issuer, http_opts) do
      case metadata.revocation_endpoint do
        endpoint when is_binary(endpoint) -> {:ok, endpoint}
        _other -> {:error, :revocation_not_supported}
      end
    end
  end

  @doc "Fetches and decodes a JSON document over the guarded HTTP client."
  @spec fetch_json(String.t(), keyword()) :: {:ok, map()} | error()
  def fetch_json(url, http_opts) when is_binary(url) and is_list(http_opts) do
    # Well-known metadata URLs derive from the PDS and issuer strings, so the fetch is guarded.
    case SSRF.get(url, [headers: [{"accept", "application/json"}]] ++ http_opts) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        decode_json_body(body)

      {:ok, %{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_did_match(document, did) do
    if did_document_value(document, "id", :id) == did, do: :ok, else: {:error, :did_mismatch}
  end

  defp extract_pds_service(document) do
    document
    |> did_document_value("service", :service)
    |> List.wrap()
    |> Enum.find(&(did_document_value(&1, "type", :type) == "AtprotoPersonalDataServer"))
    |> case do
      nil ->
        {:error, :pds_not_found}

      service ->
        endpoint =
          did_document_value(service, "serviceEndpoint", :serviceEndpoint) ||
            did_document_value(service, "service_endpoint", :service_endpoint)

        pds_endpoint(endpoint)
    end
  end

  defp did_document_value(document, string_key, atom_key) when is_map(document) do
    Map.get(document, string_key) || Map.get(document, atom_key)
  end

  defp did_document_value(document, _string_key, atom_key) when is_list(document) do
    Keyword.get(document, atom_key)
  end

  defp pds_endpoint(url) when is_binary(url), do: {:ok, url}
  defp pds_endpoint(_other), do: {:error, :pds_not_found}

  defp require_fields(metadata, fields) do
    if Enum.all?(fields, &(is_binary(metadata[&1]) and metadata[&1] != "")) do
      :ok
    else
      {:error, :invalid_authorization_server_metadata}
    end
  end

  defp verify_metadata_issuer(%{"issuer" => found}, expected) do
    if String.trim_trailing(found, "/") == String.trim_trailing(expected, "/") do
      :ok
    else
      {:error, :issuer_mismatch}
    end
  end

  # The HTTP adapter returns raw bodies; JSON decoding happens at the call
  # site, like the XRPC client and the DID resolver do.
  defp decode_json_body(body) when is_map(body), do: {:ok, body}

  defp decode_json_body(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, :invalid_json}
    end
  end
end
