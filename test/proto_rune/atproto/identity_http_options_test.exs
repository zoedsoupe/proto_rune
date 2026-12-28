defmodule ProtoRune.Atproto.IdentityHttpOptionsTest do
  use ProtoRune.TestCase, async: true

  alias ProtoRune.Atproto.Identity
  alias ProtoRune.Atproto.OAuth.Discovery

  @did "did:plc:abc123"
  @handle "alice.test"

  defp no_dns do
    [dns_lookup: fn _name, _opts -> [] end]
  end

  defp did_document do
    %{
      "id" => @did,
      "alsoKnownAs" => ["at://#{@handle}"],
      "service" => [
        %{
          "id" => "#atproto_pds",
          "type" => "AtprotoPersonalDataServer",
          "serviceEndpoint" => "https://pds.test"
        }
      ]
    }
  end

  test "resolve_handle/2 forwards HTTP options through HTTPS fallback" do
    test_pid = self()

    http =
      fake_http(fn :get, "https://alice.test/.well-known/atproto-did", opts ->
        send(test_pid, {:handle_http_opts, opts})

        {:ok,
         %{
           status: 200,
           headers: [{"content-type", "text/plain"}],
           body: @did
         }}
      end)

    assert {:ok, @did} =
             Identity.resolve_handle(
               @handle,
               Keyword.put(no_dns(), :http, [max_body_bytes: 2048] ++ http)
             )

    assert_received {:handle_http_opts, opts}
    assert opts[:max_body_bytes] == 2048
  end

  test "validate_identity/2 uses the same HTTP options for handle and DID resolution" do
    test_pid = self()

    http =
      fake_http(fn :get, url, opts ->
        send(test_pid, {:validated_request, url, opts})

        case url do
          "https://alice.test/.well-known/atproto-did" ->
            {:ok,
             %{
               status: 200,
               headers: [{"content-type", "text/plain"}],
               body: @did
             }}

          "https://plc.directory/" <> @did ->
            {:ok, %{status: 200, headers: [], body: JSON.encode!(did_document())}}
        end
      end)

    resolver = fn _host -> {:ok, [{93, 184, 216, 34}]} end

    http_opts =
      [max_body_bytes: 2048, refuse_private_addresses: true, dns_resolver: resolver] ++ http

    opts = Keyword.put(no_dns(), :http, http_opts)
    assert {:ok, doc} = Identity.validate_identity(@handle, opts)
    assert doc["id"] == @did

    assert_received {:validated_request, "https://alice.test/.well-known/atproto-did",
                     handle_opts}

    assert_received {:validated_request, "https://plc.directory/" <> @did, did_opts}

    for request_opts <- [handle_opts, did_opts] do
      assert request_opts[:max_body_bytes] == 2048
      assert request_opts[:resolved_addresses] == [{93, 184, 216, 34}]
    end
  end

  test "OAuth account discovery forwards options during handle resolution" do
    test_pid = self()

    http =
      fake_http(fn :get, "https://alice.test/.well-known/atproto-did", opts ->
        send(test_pid, {:discovery_http_opts, opts})

        {:ok,
         %{
           status: 200,
           headers: [{"content-type", "text/plain"}],
           body: @did
         }}
      end)

    assert {:ok, @did, @handle} =
             Discovery.resolve_account(
               @handle,
               Keyword.put(no_dns(), :http, [max_body_bytes: 2048] ++ http)
             )

    assert_received {:discovery_http_opts, opts}
    assert opts[:max_body_bytes] == 2048
  end

  test "top-level delegates accept identity HTTP options" do
    http =
      fake_http(fn :get, _url, _opts ->
        {:ok,
         %{
           status: 200,
           headers: [{"content-type", "text/plain"}],
           body: @did
         }}
      end)

    assert {:ok, @did} = ProtoRune.resolve_handle(@handle, Keyword.put(no_dns(), :http, http))
  end
end
