defmodule ProtoRune.HTTPClient.Adapters.HttpcTest do
  use ProtoRune.TestCase, async: true

  alias ProtoRune.HTTPClient.Adapters.Httpc, as: HttpcAdapter
  alias ProtoRune.StubServer

  setup do
    {:ok, server} = StubServer.open()
    {:ok, server: server, url: server.url}
  end

  test "sends GET requests with custom headers and identity encoding by default", %{
    server: server,
    url: url
  } do
    StubServer.expect_once(server, "GET", "/xrpc/test", fn req ->
      assert ["identity"] = req.headers["accept-encoding"]
      assert ["value"] = req.headers["x-custom"]
      {200, [], "ok"}
    end)

    assert {:ok, %{status: 200, body: "ok"}} =
             HttpcAdapter.request(:get, url <> "/xrpc/test", headers: [{"x-custom", "value"}])
  end

  test "sends json: bodies with the application/json content type", %{server: server, url: url} do
    StubServer.expect_once(server, "POST", "/json", fn req ->
      assert ["application/json"] = req.headers["content-type"]
      assert JSON.decode!(req.body) == %{"hello" => "world"}
      {200, [{"content-type", "application/json"}], ~s|{"ok":true}|}
    end)

    assert {:ok, %{status: 200, body: ~s|{"ok":true}|}} =
             HttpcAdapter.request(:post, url <> "/json", json: %{hello: "world"})
  end

  test "sends form: bodies urlencoded with the form content type", %{server: server, url: url} do
    form = %{"grant_type" => "authorization_code", "code" => "abc 123"}

    StubServer.expect_once(server, "POST", "/token", fn req ->
      assert ["application/x-www-form-urlencoded"] = req.headers["content-type"]
      assert req.body == URI.encode_query(form)
      {200, [], "ok"}
    end)

    assert {:ok, %{status: 200}} = HttpcAdapter.request(:post, url <> "/token", form: form)
  end

  test "sends raw body: with the caller's content type", %{server: server, url: url} do
    StubServer.expect_once(server, "POST", "/blob", fn req ->
      assert ["image/png"] = req.headers["content-type"]
      assert req.body == <<1, 2, 3>>
      {200, [], "ok"}
    end)

    assert {:ok, %{status: 200}} =
             HttpcAdapter.request(:post, url <> "/blob",
               body: <<1, 2, 3>>,
               headers: [{"Content-Type", "image/png"}]
             )
  end

  test "does not follow redirects", %{server: server, url: url} do
    StubServer.expect_once(server, "GET", "/redirect", fn _req ->
      {302, [{"location", url <> "/destination"}], "redirect"}
    end)

    assert {:ok, %{status: 302, body: "redirect"}} =
             HttpcAdapter.request(:get, url <> "/redirect")
  end

  test "returns a timeout error when the server never responds", %{server: server, url: url} do
    StubServer.hang(server, "GET", "/xrpc/test")

    assert {:error, :timeout} = HttpcAdapter.request(:get, url <> "/xrpc/test", timeout: 200)
  end
end
