defmodule ProtoRune.HTTPClient.Adapters.PinnedMintTest do
  use ProtoRune.TestCase, async: true

  alias ProtoRune.FakeMint
  alias ProtoRune.HTTPClient.Adapters.PinnedMint
  alias ProtoRune.HTTPClient.SSRF
  alias ProtoRune.StubServer

  @public_ip {93, 184, 216, 34}
  @public_ipv6 {0x2606, 0x2800, 0x220, 1, 0x248, 0x1893, 0x25C8, 0x1946}

  defp request_opts(responses, extra \\ []) do
    {:ok, mint} = FakeMint.start(responses)

    [
      mint: FakeMint,
      dns_resolver: fn _host -> {:ok, [@public_ip]} end,
      refuse_private_addresses: true,
      timeout: 100
    ]
    |> Keyword.merge(extra)
    |> Keyword.put(:fake_mint_agent, mint)
  end

  test "pins the socket to the exact validated IPv4 address" do
    ref = make_ref()

    opts =
      request_opts([
        [{:status, ref, 200}],
        [{:headers, ref, []}],
        [{:data, ref, "ok"}],
        [{:done, ref}]
      ])

    assert {:ok, %{status: 200, body: "ok"}} =
             PinnedMint.request(:get, "https://alice.test/doc", opts)

    assert_received {:fake_mint_connect, :https, @public_ip, 443, connect_opts}
    assert connect_opts[:hostname] == "alice.test"
    assert connect_opts[:transport_opts][:verify] == :verify_peer
    assert_received {:fake_mint_request, "GET", "/doc", _headers, nil}
  end

  test "supports IPv6-only hostname resolution" do
    ref = make_ref()

    opts =
      request_opts(
        [
          [{:status, ref, 200}],
          [{:headers, ref, []}],
          [{:data, ref, "v6"}],
          [{:done, ref}]
        ],
        dns_resolver: fn _host -> {:ok, [@public_ipv6]} end
      )

    assert {:ok, %{status: 200, body: "v6"}} =
             PinnedMint.request(:get, "https://alice.test/doc", opts)

    assert_received {:fake_mint_connect, :https, @public_ipv6, 443, connect_opts}
    assert connect_opts[:transport_opts][:inet6] == true
  end

  test "refuses a mixed public and private DNS answer before connecting" do
    opts =
      request_opts([], dns_resolver: fn _host -> {:ok, [@public_ip, {127, 0, 0, 1}]} end)

    assert {:error, :forbidden_address} = PinnedMint.request(:get, "https://alice.test/doc", opts)
    refute_received {:fake_mint_connect, _, _, _, _}
  end

  test "does not resolve again between address validation and connection" do
    ref = make_ref()
    test_pid = self()

    resolver = fn _host ->
      send(test_pid, :resolved)
      {:ok, [@public_ip]}
    end

    opts =
      request_opts(
        [
          [{:status, ref, 200}],
          [{:headers, ref, []}],
          [{:done, ref}]
        ],
        dns_resolver: resolver
      )

    assert {:ok, %{status: 200}} = PinnedMint.request(:get, "https://alice.test/doc", opts)
    assert_received :resolved
    refute_received :resolved
    assert_received {:fake_mint_connect, :https, @public_ip, 443, _}
  end

  test "aborts and closes the connection when streamed body exceeds the cap" do
    ref = make_ref()

    opts =
      request_opts(
        [
          [{:status, ref, 200}],
          [{:headers, ref, []}],
          [{:data, ref, "123"}],
          [{:data, ref, "456"}]
        ],
        max_body_bytes: 5
      )

    assert {:error, :response_too_large} =
             PinnedMint.request(:get, "https://alice.test/doc", opts)

    assert_received :fake_mint_closed
  end

  test "rejects an oversized declared response without trusting content-length alone" do
    ref = make_ref()

    opts =
      request_opts(
        [
          [{:status, ref, 200}],
          [{:headers, ref, [{"content-length", "6"}]}],
          [{:data, ref, "123456"}]
        ],
        max_body_bytes: 5
      )

    assert {:error, :response_too_large} =
             PinnedMint.request(:get, "https://alice.test/doc", opts)

    assert_received :fake_mint_closed
  end

  test "refuses insecure URLs in strict mode before DNS resolution" do
    test_pid = self()

    opts =
      request_opts([],
        dns_resolver: fn _host ->
          send(test_pid, :unexpected_dns)
          {:ok, [@public_ip]}
        end
      )

    assert {:error, :insecure_scheme} = PinnedMint.request(:get, "http://alice.test/doc", opts)
    refute_received :unexpected_dns
  end

  test "SSRF hands its validated addresses to the pinned adapter without a second lookup" do
    ref = make_ref()
    test_pid = self()

    resolver = fn _host ->
      send(test_pid, :ssrf_resolved)
      {:ok, [@public_ip]}
    end

    opts =
      request_opts(
        [
          [{:status, ref, 200}],
          [{:headers, ref, []}],
          [{:data, ref, "guarded"}],
          [{:done, ref}]
        ],
        dns_resolver: resolver,
        adapter: PinnedMint,
        retry: false
      )

    assert {:ok, %{status: 200, body: "guarded"}} = SSRF.get("https://alice.test/doc", opts)
    assert_received :ssrf_resolved
    refute_received :ssrf_resolved
    assert_received {:fake_mint_connect, :https, @public_ip, 443, _}
  end

  test "performs a real Mint request in non-strict local-development mode" do
    {:ok, server} = StubServer.open()

    StubServer.expect_once(server, "POST", "/json", fn request ->
      assert request.query == %{"source" => "test"}
      assert request.headers["content-type"] == ["application/json"]
      assert JSON.decode!(request.body) == %{"hello" => "world"}
      {200, [{"content-type", "application/json"}], ~s|{"ok":true}|}
    end)

    assert {:ok, %{status: 200, body: ~s|{"ok":true}|}} =
             PinnedMint.request(:post, server.url <> "/json?source=test",
               json: %{hello: "world"},
               dns_resolver: fn "localhost" -> {:ok, [{127, 0, 0, 1}]} end
             )
  end
end
