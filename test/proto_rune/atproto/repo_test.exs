defmodule ProtoRune.Atproto.RepoTest do
  use ProtoRune.TestCase, async: true

  alias ProtoRune.Atproto.Repo

  @session %ProtoRune.Atproto.Session{
    access_jwt: "token123",
    refresh_jwt: "refresh123",
    did: "did:plc:test",
    handle: "alice.test",
    service_url: "https://pds.test/xrpc"
  }

  defp stub_json(test_pid, body) do
    fake_http(fn method, url, opts ->
      send(test_pid, {:request, method, url, opts})
      {:ok, %{status: 200, body: body}}
    end)
  end

  defp auth_header(opts) do
    case List.keyfind(Keyword.get(opts, :headers, []), "authorization", 0) do
      {"authorization", value} -> value
      nil -> nil
    end
  end

  describe "create_record" do
    test "custom string NSID passes through unvalidated and sends the NSID in the body" do
      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/com.example.thing/abc",
          "cid" => "bafy123"
        })

      record = %{"$type" => "com.example.thing", "anything" => "goes"}

      assert {:ok, %{"uri" => "at://did:plc:test/com.example.thing/abc", "cid" => "bafy123"}} =
               Repo.create_record(
                 @session,
                 %{
                   repo: "did:plc:test",
                   collection: "com.example.thing",
                   record: record
                 },
                 http: http
               )

      assert_received {:request, :post, url, opts}
      assert url =~ "com.atproto.repo.createRecord"
      assert auth_header(opts) == "Bearer token123"

      body = Keyword.fetch!(opts, :json)
      assert body["collection"] == "com.example.thing"
      assert body["repo"] == "did:plc:test"
      assert body["record"] == %{"$type" => "com.example.thing", "anything" => "goes"}
    end

    test "string keys are accepted and string record keys pass through unchanged" do
      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/app.bsky.feed.post/abc",
          "cid" => "bafy123"
        })

      record = %{"nested_value" => %{"arbitrary" => [true, 42]}}

      assert {:ok, _} =
               Repo.create_record(
                 @session,
                 %{
                   "repo" => "did:plc:test",
                   "collection" => "app.bsky.feed.post",
                   "record" => record
                 },
                 http: http
               )

      assert_received {:request, :post, _url, opts}
      body = Keyword.fetch!(opts, :json)
      assert body["collection"] == "app.bsky.feed.post"
      assert body["record"] == record
      assert is_binary(JSON.encode!(body))
    end

    test "accepts keyword params and camelizes atom record keys" do
      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/com.example.thing/abc",
          "cid" => "bafy123"
        })

      assert {:ok, _} =
               Repo.create_record(
                 @session,
                 [
                   repo: "did:plc:test",
                   collection: "com.example.thing",
                   record: %{custom_flag: true}
                 ],
                 http: http
               )

      assert_received {:request, :post, _url, opts}
      assert Keyword.fetch!(opts, :json)["record"] == %{"customFlag" => true}
    end

    test "invalid params are rejected before making a request" do
      http = stub_json(self(), %{})

      invalid_params = [
        %{repo: "did:plc:test", collection: :post, record: %{}},
        %{collection: "com.example.thing", record: %{}},
        %{repo: "did:plc:test", collection: "com.example.thing", record: []},
        %{repo: "did:plc:test", collection: "com.example.thing", record: %{}, validate: "false"},
        %{
          repo: "did:plc:test",
          collection: "com.example.thing",
          record: %{},
          rkey: "1234567890123456"
        }
      ]

      for params <- invalid_params do
        assert {:error, {:invalid_params, _reason}} =
                 Repo.create_record(@session, params, http: http)
      end

      refute_received {:request, _, _, _}
    end

    test "optional params keep the same camelized wire keys" do
      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/app.bsky.feed.post/abc",
          "cid" => "bafy123"
        })

      record = %{"$type": "app.bsky.feed.post", text: "hello"}

      assert {:ok, _} =
               Repo.create_record(
                 @session,
                 %{
                   repo: "did:plc:test",
                   collection: "app.bsky.feed.post",
                   rkey: "abc",
                   validate: false,
                   swap_commit: "bafyrei123",
                   record: record
                 },
                 http: http
               )

      assert_received {:request, :post, _url, opts}
      body = Keyword.fetch!(opts, :json)
      assert body["rkey"] == "abc"
      assert body["validate"] == false
      assert body["swapCommit"] == "bafyrei123"
    end

    test "accepts a Client struct" do
      client = %ProtoRune.Client{service: "https://pds.test", session: @session}

      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/com.example.thing/abc",
          "cid" => "bafy123"
        })

      assert {:ok, _} =
               Repo.create_record(
                 client,
                 %{repo: "did:plc:test", collection: "com.example.thing", record: %{}},
                 http: http
               )

      assert_received {:request, :post, url, opts}
      assert url =~ "com.atproto.repo.createRecord"
      assert auth_header(opts) == "Bearer token123"
    end
  end

  describe "put_record" do
    test "custom string NSID passes through unvalidated and sends the NSID in the body" do
      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/com.example.thing/self",
          "cid" => "bafy123"
        })

      record = %{"$type" => "com.example.thing", "anything" => "goes"}

      assert {:ok, %{"uri" => "at://did:plc:test/com.example.thing/self", "cid" => "bafy123"}} =
               Repo.put_record(
                 @session,
                 %{
                   repo: "did:plc:test",
                   collection: "com.example.thing",
                   rkey: "self",
                   record: record
                 },
                 http: http
               )

      assert_received {:request, :post, url, opts}
      assert url =~ "com.atproto.repo.putRecord"
      assert auth_header(opts) == "Bearer token123"

      body = Keyword.fetch!(opts, :json)
      assert body["collection"] == "com.example.thing"
      assert body["rkey"] == "self"
      assert body["record"] == %{"$type" => "com.example.thing", "anything" => "goes"}
    end

    test "string keys are accepted" do
      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/com.example.thing/self",
          "cid" => "bafy123"
        })

      record = %{"arbitrary" => %{"nested" => [1, true]}}

      assert {:ok, _} =
               Repo.put_record(
                 @session,
                 %{
                   "repo" => "did:plc:test",
                   "collection" => "com.example.thing",
                   "rkey" => "self",
                   "record" => record
                 },
                 http: http
               )

      assert_received {:request, :post, _url, opts}
      body = Keyword.fetch!(opts, :json)
      assert body["record"] == record
      assert is_binary(JSON.encode!(body))
    end

    test "invalid params are rejected before making a request" do
      http = stub_json(self(), %{})

      invalid_params = [
        %{repo: "did:plc:test", collection: :post, rkey: "abc", record: %{}},
        %{collection: "com.example.thing", rkey: "abc", record: %{}},
        %{repo: "did:plc:test", collection: "com.example.thing", record: %{}},
        %{repo: "did:plc:test", collection: "com.example.thing", rkey: "abc", record: []},
        %{
          repo: "did:plc:test",
          collection: "com.example.thing",
          rkey: "abc",
          record: %{},
          validate: 1
        }
      ]

      for params <- invalid_params do
        assert {:error, {:invalid_params, _reason}} =
                 Repo.put_record(@session, params, http: http)
      end

      refute_received {:request, _, _, _}
    end

    test "swap params keep the same camelized wire keys" do
      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/app.bsky.feed.post/abc",
          "cid" => "bafy456"
        })

      record = %{"$type": "app.bsky.feed.post", text: "updated"}

      assert {:ok, _} =
               Repo.put_record(
                 @session,
                 %{
                   repo: "did:plc:test",
                   collection: "app.bsky.feed.post",
                   rkey: "abc",
                   record: record,
                   swap_record: "bafy123",
                   swap_commit: "bafyrei123"
                 },
                 http: http
               )

      assert_received {:request, :post, _url, opts}
      body = Keyword.fetch!(opts, :json)
      assert body["swapRecord"] == "bafy123"
      assert body["swapCommit"] == "bafyrei123"
    end

    test "accepts a Client struct" do
      client = %ProtoRune.Client{service: "https://pds.test", session: @session}

      http =
        stub_json(self(), %{
          "uri" => "at://did:plc:test/com.example.thing/self",
          "cid" => "bafy123"
        })

      assert {:ok, _} =
               Repo.put_record(
                 client,
                 %{
                   repo: "did:plc:test",
                   collection: "com.example.thing",
                   rkey: "self",
                   record: %{}
                 },
                 http: http
               )

      assert_received {:request, :post, url, opts}
      assert url =~ "com.atproto.repo.putRecord"
      assert auth_header(opts) == "Bearer token123"
    end
  end

  describe "get_record" do
    test "with session sends the Bearer token" do
      http = stub_json(self(), %{"uri" => "at://did:plc:test/app.bsky.feed.post/abc"})

      assert {:ok, %{"uri" => "at://did:plc:test/app.bsky.feed.post/abc"}} =
               Repo.get_record(
                 @session,
                 %{repo: "did:plc:test", collection: "app.bsky.feed.post", rkey: "abc"},
                 http: http
               )

      assert_received {:request, :get, url, opts}
      assert url =~ "com.atproto.repo.getRecord"
      assert auth_header(opts) == "Bearer token123"
    end

    test "without session sends no authorization header" do
      http = stub_json(self(), %{"uri" => "at://did:plc:test/app.bsky.feed.post/abc"})

      assert {:ok, %{"uri" => "at://did:plc:test/app.bsky.feed.post/abc"}} =
               Repo.get_record(
                 nil,
                 %{repo: "did:plc:test", collection: "app.bsky.feed.post", rkey: "abc"},
                 http: http
               )

      assert_received {:request, :get, url, opts}
      assert url =~ "com.atproto.repo.getRecord"
      assert auth_header(opts) == nil
    end

    test "accepts a Client struct" do
      client = %ProtoRune.Client{service: "https://pds.test", session: @session}
      http = stub_json(self(), %{"uri" => "at://did:plc:test/app.bsky.feed.post/abc"})

      assert {:ok, _} =
               Repo.get_record(
                 client,
                 %{repo: "did:plc:test", collection: "app.bsky.feed.post", rkey: "abc"},
                 http: http
               )

      assert_received {:request, :get, url, opts}
      assert url =~ "com.atproto.repo.getRecord"
      assert auth_header(opts) == "Bearer token123"
    end
  end

  describe "delete_record" do
    test "accepts a Client struct" do
      client = %ProtoRune.Client{service: "https://pds.test", session: @session}
      http = stub_json(self(), %{})

      assert {:ok, _} =
               Repo.delete_record(
                 client,
                 %{repo: "did:plc:test", collection: "app.bsky.feed.post", rkey: "abc"},
                 http: http
               )

      assert_received {:request, :post, url, opts}
      assert url =~ "com.atproto.repo.deleteRecord"
      assert auth_header(opts) == "Bearer token123"
    end
  end

  describe "list_records" do
    test "with session sends the Bearer token" do
      http = stub_json(self(), %{"records" => []})

      assert {:ok, %{"records" => []}} =
               Repo.list_records(
                 @session,
                 %{repo: "did:plc:test", collection: "app.bsky.feed.post"},
                 http: http
               )

      assert_received {:request, :get, _url, opts}
      assert auth_header(opts) == "Bearer token123"
    end

    test "without session sends no authorization header" do
      http = stub_json(self(), %{"records" => []})

      assert {:ok, %{"records" => []}} =
               Repo.list_records(nil, %{repo: "did:plc:test", collection: "app.bsky.feed.post"},
                 http: http
               )

      assert_received {:request, :get, _url, opts}
      assert auth_header(opts) == nil
    end
  end
end
