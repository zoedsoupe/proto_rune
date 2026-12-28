defmodule ProtoRune.HTTPClient.Adapters.FinchTest do
  @moduledoc """
  Feature-parity tests for the Finch adapter against a real HTTP server
  (`ProtoRune.StubServer`), exercising a per-test Finch pool end to end.
  """

  use ProtoRune.TestCase, async: true

  alias ProtoRune.HTTPClient
  alias ProtoRune.HTTPClient.Adapters.Finch, as: FinchAdapter
  alias ProtoRune.StubServer

  setup do
    {:ok, server} = StubServer.open()
    pool_name = String.to_atom("finch_test_#{System.unique_integer([:positive])}")
    start_supervised!({Finch, name: pool_name})

    {:ok, server: server, url: server.url, pool_name: pool_name}
  end

  test "sends json: bodies with the application/json content type", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    StubServer.expect_once(server, "POST", "/json", fn req ->
      assert ["application/json"] = req.headers["content-type"]
      assert JSON.decode!(req.body) == %{"hello" => "world"}
      {200, [{"content-type", "application/json"}], ~s|{"ok":true}|}
    end)

    assert {:ok, %{status: 200, body: ~s|{"ok":true}|}} =
             FinchAdapter.request(:post, url <> "/json",
               json: %{hello: "world"},
               finch: pool_name
             )
  end

  test "sends form: bodies urlencoded with the form content type", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    form = %{"grant_type" => "authorization_code", "code" => "abc 123"}

    StubServer.expect_once(server, "POST", "/token", fn req ->
      assert ["application/x-www-form-urlencoded"] = req.headers["content-type"]
      assert req.body == URI.encode_query(form)
      {200, [], "ok"}
    end)

    assert {:ok, %{status: 200}} =
             FinchAdapter.request(:post, url <> "/token", form: form, finch: pool_name)
  end

  test "sends raw body: with the caller's content type", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    StubServer.expect_once(server, "POST", "/blob", fn req ->
      assert ["image/png"] = req.headers["content-type"]
      assert req.body == <<1, 2, 3>>
      {200, [], "ok"}
    end)

    assert {:ok, %{status: 200}} =
             FinchAdapter.request(:post, url <> "/blob",
               body: <<1, 2, 3>>,
               headers: [{"content-type", "image/png"}],
               finch: pool_name
             )
  end

  test "passes headers: through and asks for identity encoding", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    StubServer.expect_once(server, "GET", "/xrpc/test", fn req ->
      assert ["identity"] = req.headers["accept-encoding"]
      assert ["value"] = req.headers["x-custom"]
      {200, [], "ok"}
    end)

    assert {:ok, %{status: 200}} =
             FinchAdapter.request(:get, url <> "/xrpc/test",
               headers: [{"x-custom", "value"}],
               finch: pool_name
             )
  end

  test "honors a caller-provided accept-encoding over identity", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    StubServer.expect_once(server, "GET", "/xrpc/test", fn req ->
      assert ["gzip"] = req.headers["accept-encoding"]
      {200, [], "ok"}
    end)

    assert {:ok, %{status: 200}} =
             FinchAdapter.request(:get, url <> "/xrpc/test",
               headers: [{"accept-encoding", "gzip"}],
               finch: pool_name
             )
  end

  test "returns response headers as a list of tuples and raw bodies", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    StubServer.expect_once(server, "GET", "/xrpc/test", fn _req ->
      {200, [{"content-type", "application/json"}], ~s|{"a":1}|}
    end)

    {:ok, %{status: 200, headers: headers, body: body}} =
      FinchAdapter.request(:get, url <> "/xrpc/test", finch: pool_name)

    assert is_list(headers)
    assert {"content-type", value} = List.keyfind(headers, "content-type", 0)
    assert String.starts_with?(value, "application/json")
    assert body == ~s|{"a":1}|

    assert HTTPClient.get_header(headers, "content-type") == value
  end

  test "returns a timeout error when the server never responds", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    StubServer.hang(server, "GET", "/xrpc/test")

    assert {:error, %{reason: :timeout}} =
             FinchAdapter.request(:get, url <> "/xrpc/test", timeout: 200, finch: pool_name)
  end

  test "connection errors are {:error, reason} without raising", %{
    server: server,
    url: url,
    pool_name: pool_name
  } do
    StubServer.down(server)

    assert {:error, _reason} = FinchAdapter.request(:get, url <> "/xrpc/test", finch: pool_name)
  end

  test "requires a Finch pool", %{url: url} do
    assert {:error, :missing_finch_pool} = FinchAdapter.request(:get, url <> "/xrpc/test", [])
  end
end
