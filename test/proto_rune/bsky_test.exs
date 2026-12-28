defmodule ProtoRune.BskyTest do
  use ProtoRune.TestCase, async: true

  alias ProtoRune.Bsky
  alias ProtoRune.Bsky.Post
  alias ProtoRune.Bsky.Video
  alias ProtoRune.Client
  alias ProtoRune.XRPC.Error

  @session %ProtoRune.Atproto.Session{
    access_jwt: "token123",
    refresh_jwt: "refresh123",
    did: "did:plc:test",
    handle: "alice.test",
    service_url: "https://pds.test/xrpc"
  }

  defp ok(body), do: {:ok, %{status: 200, body: body}}

  describe "Client support" do
    test "Bsky.post accepts a Client" do
      client = Client.new(@session)

      http =
        fake_http(fn :post, url, opts ->
          send(self(), {:request, url, opts})
          ok(%{"uri" => "at://did:plc:test/app.bsky.feed.post/1", "cid" => "cid1"})
        end)

      assert {:ok, %{"cid" => "cid1"}} = Bsky.post(client, "hello", http: http)

      assert_received {:request, url, opts}
      assert url =~ "com.atproto.repo.createRecord"
      assert opts[:json]["repo"] == @session.did
    end

    test "Bsky.Post.post accepts a Client" do
      client = Client.new(@session)

      http =
        fake_http(fn :post, url, opts ->
          send(self(), {:request, url, opts})
          ok(%{"uri" => "at://did:plc:test/app.bsky.feed.post/2", "cid" => "cid2"})
        end)

      assert {:ok, %{"cid" => "cid2"}} = Post.post(client, "hello", http: http)

      assert_received {:request, url, opts}
      assert url =~ "com.atproto.repo.createRecord"
      assert opts[:json]["repo"] == @session.did
    end

    test "Bsky.get_timeline accepts a Client" do
      client = Client.new(@session)

      http =
        fake_http(fn :get, url, opts ->
          send(self(), {:request, url, opts})
          ok(%{"feed" => []})
        end)

      assert {:ok, %{"feed" => []}} = Bsky.get_timeline(client, http: http)

      assert_received {:request, url, opts}
      assert url =~ "app.bsky.feed.getTimeline"
      assert {"authorization", "Bearer token123"} in opts[:headers]
    end

    test "Bsky.Video.upload_video accepts a Client" do
      client = Client.new(@session)

      http =
        fake_http(fn :post, url, opts ->
          send(self(), {:request, url, opts})
          ok(%{"jobStatus" => %{"jobId" => "job1"}})
        end)

      assert {:ok, %{"jobStatus" => %{"jobId" => "job1"}}} =
               Video.upload_video(client, <<1, 2, 3>>, "video/mp4", http: http)

      assert_received {:request, url, opts}
      assert url =~ "video.bsky.app/xrpc/app.bsky.video.uploadVideo"
      assert url =~ "did=did%3Aplc%3Atest"
      assert opts[:body] == <<1, 2, 3>>
    end
  end

  describe "search_posts/3" do
    test "searches posts with a plain query" do
      http =
        fake_http(fn :get, url, opts ->
          send(self(), {:request, url, opts})

          ok(%{
            "posts" => [%{"uri" => "at://did:plc:x/app.bsky.feed.post/1", "cid" => "cid1"}],
            "cursor" => "next-page"
          })
        end)

      assert {:ok,
              %{
                "posts" => [%{"uri" => "at://did:plc:x/app.bsky.feed.post/1"}],
                "cursor" => "next-page"
              }} =
               Bsky.search_posts(@session, "elixir lang", http: http)

      assert_received {:request, url, opts}
      assert url =~ "app.bsky.feed.searchPosts"
      assert url =~ "q=elixir+lang"
      assert url =~ "limit=25"
      assert {"authorization", "Bearer token123"} in opts[:headers]
    end

    test "forwards search options" do
      http =
        fake_http(fn :get, url, _opts ->
          send(self(), {:request, url})
          ok(%{"posts" => []})
        end)

      assert {:ok, %{"posts" => []}} =
               Bsky.search_posts(@session, "elixir",
                 sort: :latest,
                 author: "alice.bsky.social",
                 limit: 10,
                 http: http
               )

      assert_received {:request, url}
      assert url =~ "sort=latest"
      assert url =~ "author=alice.bsky.social"
      assert url =~ "limit=10"
    end

    test "propagates request errors" do
      http =
        fake_http(fn :get, _url, _opts ->
          {:ok,
           %{
             status: 400,
             body: %{"error" => "BadQueryString", "message" => "bad query"}
           }}
        end)

      assert {:error, %Error{reason: :bad_query_string}} =
               Bsky.search_posts(@session, "nope", http: http)
    end
  end

  describe "search_actors/3" do
    test "searches actors with a plain query" do
      http =
        fake_http(fn :get, url, _opts ->
          send(self(), {:request, url})

          ok(%{
            "actors" => [%{"did" => "did:plc:alice", "handle" => "alice.bsky.social"}],
            "cursor" => "next-page"
          })
        end)

      assert {:ok, %{"actors" => [%{"handle" => "alice.bsky.social"}], "cursor" => "next-page"}} =
               Bsky.search_actors(@session, "alice", http: http)

      assert_received {:request, url}
      assert url =~ "app.bsky.actor.searchActors"
      assert url =~ "q=alice"
      assert url =~ "limit=25"
    end

    test "forwards pagination options" do
      http =
        fake_http(fn :get, url, _opts ->
          send(self(), {:request, url})
          ok(%{"actors" => []})
        end)

      assert {:ok, %{"actors" => []}} =
               Bsky.search_actors(@session, "alice", limit: 5, cursor: "abc", http: http)

      assert_received {:request, url}
      assert url =~ "limit=5"
      assert url =~ "cursor=abc"
    end
  end

  describe "update_profile/2" do
    test "merges changes into the existing profile record" do
      http =
        fake_http(fn
          :get, url, _opts ->
            send(self(), {:request, :get, url})

            ok(%{
              "uri" => "at://did:plc:test/app.bsky.actor.profile/self",
              "cid" => "cid1",
              "value" => %{
                "$type" => "app.bsky.actor.profile",
                "displayName" => "Old Name",
                "description" => "old bio"
              }
            })

          :post, url, opts ->
            send(self(), {:request, :post, url, opts})
            ok(%{"uri" => "at://did:plc:test/app.bsky.actor.profile/self", "cid" => "cid2"})
        end)

      assert {:ok, %{"cid" => "cid2"}} =
               Bsky.update_profile(@session, display_name: "New Name", http: http)

      assert_received {:request, :get, get_url}
      assert get_url =~ "com.atproto.repo.getRecord"
      assert get_url =~ "collection=app.bsky.actor.profile"
      assert get_url =~ "rkey=self"

      assert_received {:request, :post, post_url, opts}
      assert post_url =~ "com.atproto.repo.putRecord"

      body = opts[:json]
      assert body["repo"] == "did:plc:test"
      assert body["collection"] == "app.bsky.actor.profile"
      assert body["rkey"] == "self"
      assert body["record"]["$type"] == "app.bsky.actor.profile"
      assert body["record"]["displayName"] == "New Name"
      assert body["record"]["description"] == "old bio"
    end

    test "uploads the avatar blob before writing the record" do
      http =
        fake_http(fn
          :get, _url, _opts ->
            ok(%{
              "uri" => "at://did:plc:test/app.bsky.actor.profile/self",
              "cid" => "cid1",
              "value" => %{"$type" => "app.bsky.actor.profile", "displayName" => "Alice"}
            })

          :post, url, opts ->
            send(self(), {:request, :post, url, opts})

            if url =~ "uploadBlob" do
              ok(%{
                "blob" => %{
                  "$type" => "blob",
                  "ref" => %{"$link" => "bafkreid"},
                  "mimeType" => "image/png",
                  "size" => 3
                }
              })
            else
              ok(%{"uri" => "at://did:plc:test/app.bsky.actor.profile/self", "cid" => "cid2"})
            end
        end)

      assert {:ok, %{"cid" => "cid2"}} =
               Bsky.update_profile(@session, avatar: {<<1, 2, 3>>, "image/png"}, http: http)

      assert_received {:request, :post, upload_url, upload_opts}
      assert upload_url =~ "com.atproto.repo.uploadBlob"
      assert upload_opts[:body] == <<1, 2, 3>>
      assert {"content-type", "image/png"} in upload_opts[:headers]
      assert {"authorization", "Bearer token123"} in upload_opts[:headers]

      assert_received {:request, :post, put_url, put_opts}
      assert put_url =~ "com.atproto.repo.putRecord"
      assert put_opts[:json]["record"]["avatar"]["ref"]["$link"] == "bafkreid"
      assert put_opts[:json]["record"]["avatar"]["mimeType"] == "image/png"
    end

    test "starts from an empty record when no profile exists yet" do
      http =
        fake_http(fn
          :get, _url, _opts ->
            {:ok,
             %{
               status: 400,
               body: %{"error" => "RecordNotFound", "message" => "could not find record"}
             }}

          :post, url, opts ->
            send(self(), {:request, :post, url, opts})
            ok(%{"uri" => "at://did:plc:test/app.bsky.actor.profile/self", "cid" => "cid1"})
        end)

      assert {:ok, %{"cid" => "cid1"}} =
               Bsky.update_profile(@session, description: "hello", http: http)

      assert_received {:request, :post, _url, opts}
      assert opts[:json]["record"]["$type"] == "app.bsky.actor.profile"
      assert opts[:json]["record"]["description"] == "hello"
      refute Map.has_key?(opts[:json]["record"], "displayName")
    end

    test "propagates errors from fetching the current profile" do
      http =
        fake_http(fn :get, _url, _opts ->
          {:ok,
           %{
             status: 401,
             body: %{"error" => "ExpiredToken", "message" => "token expired"}
           }}
        end)

      assert {:error, %Error{reason: :expired_token}} =
               Bsky.update_profile(@session, display_name: "New Name", http: http)
    end
  end
end
