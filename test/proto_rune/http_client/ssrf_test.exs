defmodule ProtoRune.HTTPClient.SSRFTest do
  @moduledoc """
  Tests for the opt-in private-address guard and the explicit redirect
  walker, against the fake adapter (no DNS, no live sockets): literal IP
  hosts classify without a lookup, so every case here is deterministic.
  """

  use ProtoRune.TestCase, async: true

  alias ProtoRune.HTTPClient.SSRF

  @ok {:ok, %{status: 200, headers: [], body: "x"}}

  defp router(routes) do
    fake_http(fn :get, url, _opts ->
      case Map.fetch(routes, url) do
        {:ok, response} -> response
        :error -> raise "unexpected request: #{url}"
      end
    end)
  end

  describe "address guard" do
    test "is off by default: a private host is fetched" do
      http = router(%{"https://127.0.0.1/doc" => @ok})

      assert {:ok, %{status: 200}} = SSRF.get("https://127.0.0.1/doc", http)
    end

    test "refuses loopback, private and link-local hosts when enabled per call" do
      for host <- [
            "127.0.0.1",
            "10.0.0.5",
            "192.168.1.1",
            "172.16.0.9",
            "169.254.169.254",
            "100.64.0.1",
            "0.0.0.0",
            "224.0.0.1",
            "255.255.255.255"
          ] do
        http = fake_http(fn _m, _url, _opts -> flunk("request issued for #{host}") end)

        assert {:error, :forbidden_address} =
                 SSRF.get("https://#{host}/doc", [refuse_private_addresses: true] ++ http),
               "#{host} is not refused"
      end
    end

    test "classifies literal ipv6 hosts" do
      for host <- [
            "[::1]",
            "[fe80::1]",
            "[fc00::1]",
            "[fd12::1]",
            "[ff02::1]",
            "[::ffff:127.0.0.1]"
          ] do
        http = fake_http(fn _m, _url, _opts -> flunk("request issued for #{host}") end)

        assert {:error, :forbidden_address} =
                 SSRF.get("https://#{host}/doc", [refuse_private_addresses: true] ++ http),
               "#{host} is not refused"
      end
    end

    test "fetches public hosts when enabled" do
      http = router(%{"https://93.184.216.34/doc" => @ok})

      assert {:ok, %{status: 200}} =
               SSRF.get("https://93.184.216.34/doc", [refuse_private_addresses: true] ++ http)
    end

    test "is enabled through a supervised instance" do
      instance = Module.concat(__MODULE__, GuardInstance)
      start_supervised!({ProtoRune, name: instance, refuse_private_addresses: true})
      http = fake_http(fn _m, _url, _opts -> flunk("request issued") end)

      assert {:error, :forbidden_address} =
               SSRF.get("https://127.0.0.1/doc", [{:instance, instance} | http])
    end

    test "a per-call false overrides the instance config" do
      instance = Module.concat(__MODULE__, OverrideInstance)
      start_supervised!({ProtoRune, name: instance, refuse_private_addresses: true})
      http = router(%{"https://127.0.0.1/doc" => @ok})

      assert {:ok, %{status: 200}} =
               SSRF.get(
                 "https://127.0.0.1/doc",
                 [instance: instance, refuse_private_addresses: false] ++ http
               )
    end
  end

  describe "scheme check" do
    test "refuses non-https urls" do
      assert {:error, :insecure_scheme} =
               SSRF.get("http://93.184.216.34/doc", fake_http(fn _m, _u, _o -> @ok end))
    end
  end

  describe "redirect walker" do
    test "follows absolute https redirects within the hop budget" do
      http =
        router(%{
          "https://93.184.216.34/doc" =>
            {:ok,
             %{status: 302, headers: [{"location", "https://93.184.216.34/moved"}], body: ""}},
          "https://93.184.216.34/moved" => @ok
        })

      assert {:ok, %{status: 200}} =
               SSRF.get("https://93.184.216.34/doc", [refuse_private_addresses: true] ++ http)
    end

    test "re-checks each hop's address" do
      http =
        router(%{
          "https://93.184.216.34/doc" =>
            {:ok, %{status: 301, headers: [{"location", "https://127.0.0.1/secret"}], body: ""}}
        })

      assert {:error, :forbidden_address} =
               SSRF.get("https://93.184.216.34/doc", [refuse_private_addresses: true] ++ http)
    end

    test "refuses a scheme downgrade" do
      http =
        router(%{
          "https://93.184.216.34/doc" =>
            {:ok, %{status: 302, headers: [{"location", "http://93.184.216.34/moved"}], body: ""}}
        })

      assert {:error, :insecure_redirect} = SSRF.get("https://93.184.216.34/doc", http)
    end

    test "refuses relative and missing locations" do
      for location <- [nil, "/moved"] do
        headers = if location, do: [{"location", location}], else: []

        http =
          router(%{
            "https://93.184.216.34/doc" => {:ok, %{status: 302, headers: headers, body: ""}}
          })

        assert {:error, {:bad_redirect, 302}} = SSRF.get("https://93.184.216.34/doc", http)
      end
    end

    test "stops at the hop budget" do
      redirect =
        {:ok, %{status: 302, headers: [{"location", "https://93.184.216.34/doc"}], body: ""}}

      http = router(%{"https://93.184.216.34/doc" => redirect})

      assert {:error, :too_many_redirects} = SSRF.get("https://93.184.216.34/doc", http)
    end
  end

  describe "hostname resolution" do
    test "resolves both A and AAAA records and passes the checked addresses to the adapter" do
      test_pid = self()
      ipv4 = {93, 184, 216, 34}
      ipv6 = {0x2606, 0x2800, 0x220, 1, 0x248, 0x1893, 0x25C8, 0x1946}

      resolver = fn host ->
        assert host == "alice.test"
        {:ok, [ipv4, ipv6]}
      end

      http =
        fake_http(fn :get, _url, opts ->
          send(test_pid, {:resolved_addresses, opts[:resolved_addresses]})
          @ok
        end)

      assert {:ok, %{status: 200}} =
               SSRF.get("https://alice.test/doc",
                 refuse_private_addresses: true,
                 dns_resolver: resolver,
                 adapter: ProtoRune.FakeAdapter,
                 handler: http[:handler],
                 retry: false
               )

      assert_received {:resolved_addresses, addresses}
      assert Enum.sort_by(addresses, &:inet.ntoa/1) == Enum.sort_by([ipv4, ipv6], &:inet.ntoa/1)
    end

    test "refuses a hostname when any A or AAAA answer is private" do
      resolver = fn _host -> {:ok, [{93, 184, 216, 34}, {0xFC00, 0, 0, 0, 0, 0, 0, 1}]} end
      http = fake_http(fn _m, _u, _opts -> flunk("request issued") end)

      assert {:error, :forbidden_address} =
               SSRF.get(
                 "https://alice.test/doc",
                 [refuse_private_addresses: true, dns_resolver: resolver] ++ http
               )
    end

    test "returns nxdomain when both address families have no answers" do
      http = fake_http(fn _m, _u, _opts -> flunk("request issued") end)

      assert {:error, :nxdomain} =
               SSRF.get(
                 "https://alice.test/doc",
                 [refuse_private_addresses: true, dns_resolver: fn _ -> {:ok, []} end] ++ http
               )
    end
  end
end
