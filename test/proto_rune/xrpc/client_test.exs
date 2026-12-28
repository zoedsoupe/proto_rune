defmodule ProtoRune.ClientTest.ModuleHandler do
  @moduledoc false
  @behaviour ProtoRune.Client.Handler

  @impl true
  def call(%{method: :get, url: url}, []) do
    {:ok, %{status: 200, body: JSON.encode!(%{"handled_by" => "module", "url" => url})}}
  end
end

defmodule ProtoRune.ClientTest do
  use ProtoRune.TestCase, async: true

  alias ProtoRune.Client
  alias ProtoRune.XRPC
  alias ProtoRune.XRPC.Error

  describe "Client" do
    test "normalizes service URLs and uses the default for nil" do
      assert Client.new("https://pds.test/xrpc/").service == "https://pds.test"
      assert Client.new("https://pds.test///").service == "https://pds.test"
      assert Client.normalize_service(nil) == "https://bsky.social"

      session = %ProtoRune.Atproto.Session{service_url: nil}
      assert Client.new(session).service == "https://bsky.social"
    end

    test "builds an XRPC URL" do
      client = Client.new("https://pds.test/")

      assert Client.xrpc_url(client, "app.bsky.actor.getProfile") ==
               "https://pds.test/xrpc/app.bsky.actor.getProfile"
    end

    test "with_proxy sends the atproto-proxy header" do
      test_pid = self()

      handler = fn request, _opts ->
        send(test_pid, {:request, request})
        {:ok, %{status: 200, body: "{}"}}
      end

      client =
        "https://pds.test"
        |> Client.new(handler: handler)
        |> Client.with_proxy("did:web:proxy.test#bsky_app_view")

      assert {:ok, %{}} = XRPC.get(client, "app.bsky.actor.getProfile")
      assert_received {:request, %{headers: headers}}
      assert Map.new(headers)["atproto-proxy"] == "did:web:proxy.test#bsky_app_view"
    end

    test "accepts a custom handler function with arity two" do
      test_pid = self()

      handler = fn request, opts ->
        send(test_pid, {:handled, request, opts})
        {:ok, %{status: 200, body: "{\"ok\":true}"}}
      end

      client = Client.new("https://pds.test", handler: handler)

      assert {:ok, %{"ok" => true}} = XRPC.get(client, "app.bsky.actor.getProfile")

      assert_received {:handled,
                       %{method: :get, url: "https://pds.test/xrpc/app.bsky.actor.getProfile"},
                       []}
    end

    test "accepts a module implementing Client.Handler" do
      client = Client.new("https://pds.test", handler: ProtoRune.ClientTest.ModuleHandler)

      assert {:ok, %{"handled_by" => "module", "url" => url}} =
               XRPC.get(client, "app.bsky.actor.getProfile")

      assert url == "https://pds.test/xrpc/app.bsky.actor.getProfile"
    end
  end

  describe "XRPC.get/3 and XRPC.post/3 response modes" do
    for response_mode <- [:auto, :json, :binary] do
      test "GET supports #{response_mode} responses" do
        response_mode = unquote(response_mode)
        body = JSON.encode!(%{"displayName" => "Alice", "handle" => "alice.test"})

        client =
          Client.new("https://pds.test",
            handler: fn _request, _opts ->
              {:ok,
               %{
                 status: 200,
                 body: body,
                 headers: [{"content-type", "application/json; charset=utf-8"}]
               }}
            end
          )

        result = XRPC.get(client, "app.bsky.actor.getProfile", response: response_mode)
        assert_get_mode(response_mode, result, body)
      end

      test "POST supports #{response_mode} responses" do
        response_mode = unquote(response_mode)

        body =
          JSON.encode!(%{"uri" => "at://did:plc:test/app.bsky.feed.post/abc", "cid" => "bafy123"})

        test_pid = self()

        client =
          Client.new("https://pds.test",
            handler: fn request, _opts ->
              send(test_pid, {:request, request})

              {:ok,
               %{
                 status: 201,
                 body: body,
                 headers: [{"content-type", "application/json"}]
               }}
            end
          )

        result =
          XRPC.post(client, "com.atproto.repo.createRecord",
            json: %{"record" => %{"text" => "hello"}},
            response: response_mode
          )

        assert_post_mode(response_mode, result, body)

        assert_received {:request, %{method: :post, body: %{"record" => %{"text" => "hello"}}}}
      end
    end
  end

  test "query list values are encoded as repeated keys" do
    test_pid = self()

    client =
      Client.new("https://pds.test",
        handler: fn request, _opts ->
          send(test_pid, {:request, request})
          {:ok, %{status: 200, body: "{}"}}
        end
      )

    assert {:ok, %{}} =
             XRPC.get(client, "app.bsky.actor.getProfiles", params: %{actors: ["a", "b"]})

    assert_received {:request, %{url: url}}
    assert URI.parse(url).query == "actors=a&actors=b"
  end

  test "all 2xx statuses are accepted, including an empty 204 response" do
    for status <- 200..299 do
      body = if status == 204, do: "", else: "{\"ok\":true}"

      client =
        Client.new("https://pds.test",
          handler: fn _request, _opts -> {:ok, %{status: status, body: body}} end
        )

      assert {:ok, result} = XRPC.get(client, "app.bsky.actor.getProfile")
      assert result == if(status == 204, do: %{}, else: %{"ok" => true})
    end
  end

  describe "XRPC error paths" do
    test "decodes a JSON error body even for a binary request" do
      client =
        Client.new("https://pds.test",
          handler: fn _request, _opts ->
            {:ok,
             %{
               status: 400,
               body: JSON.encode!(%{"error" => "InvalidRequest", "message" => "bad request"})
             }}
          end
        )

      assert {:error, %Error{http_status: 400, message: "bad request"}} =
               XRPC.get(client, "com.atproto.sync.getRepo", response: :binary)
    end

    test "uses status-derived errors for non-2xx responses and redirects" do
      for status <- [302, 400, 500] do
        client =
          Client.new("https://pds.test",
            handler: fn _request, _opts -> {:ok, %{status: status, body: "not-json"}} end
          )

        assert {:error, %Error{http_status: ^status, reason: :unknown, message: nil}} =
                 XRPC.get(client, "app.bsky.actor.getProfile")
      end
    end

    test "preserves the status-derived error for a malformed error body" do
      client =
        Client.new("https://pds.test",
          handler: fn _request, _opts -> {:ok, %{status: 404, body: "<html>no</html>"}} end
        )

      assert {:error, %Error{reason: :not_found, message: nil, http_status: 404}} =
               XRPC.get(client, "app.bsky.actor.getProfile")
    end

    test "returns an XRPC error for malformed success JSON" do
      client =
        Client.new("https://pds.test",
          handler: fn _request, _opts -> {:ok, %{status: 200, body: "{\"handle\":"}} end
        )

      assert {:error,
              %Error{
                reason: :invalid_response,
                message: "Response body is not valid JSON",
                http_status: 200
              }} = XRPC.get(client, "app.bsky.actor.getProfile", response: :json)
    end
  end

  defp assert_get_mode(:binary, result, body) do
    assert {:ok, %{content_type: "application/json", body: ^body}} = result
  end

  defp assert_get_mode(_mode, result, _body) do
    assert {:ok, %{"displayName" => "Alice", "handle" => "alice.test"} = decoded} = result
    refute Map.has_key?(decoded, :displayName)
    refute Map.has_key?(decoded, :handle)
  end

  defp assert_post_mode(:binary, result, body) do
    assert {:ok, %{content_type: "application/json", body: ^body}} = result
  end

  defp assert_post_mode(_mode, result, _body) do
    assert {:ok, %{"uri" => "at://did:plc:test/app.bsky.feed.post/abc", "cid" => "bafy123"}} =
             result
  end
end
