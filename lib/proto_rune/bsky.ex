defmodule ProtoRune.Bsky do
  @moduledoc """
  High-level Bluesky API helpers.

  Provides ergonomic wrappers around repository operations and XRPC calls
  for common Bluesky tasks. This module covers the most common verbs; the
  other XRPC endpoints can be called through `ProtoRune.XRPC.get/3` and
  `ProtoRune.XRPC.post/3`.

  ## Examples

      # Post
      {:ok, post} = Bsky.post(session, "Hello!")

      # Post with a video
      {:ok, post} = Bsky.post(session, "cat video",
        video: {File.read!("cat.mp4"), "video/mp4", "a cat on a piano"}
      )

      # Like
      {:ok, like} = Bsky.like(session, post_uri, post_cid)

      # Follow
      {:ok, follow} = Bsky.follow(session, "alice.bsky.social")

      # Get profile
      {:ok, profile} = Bsky.get_profile(session, "bob.bsky.social")

      # Endpoint without a helper
      {:ok, feed} =
        ProtoRune.XRPC.get(session, "app.bsky.feed.getAuthorFeed",
          params: %{"actor" => "bob.bsky.social"}
        )
  """

  alias ProtoRune.Atproto.Identity
  alias ProtoRune.Atproto.Repo
  alias ProtoRune.Bsky.FeedGen
  alias ProtoRune.Bsky.Post
  alias ProtoRune.Client
  alias ProtoRune.Session
  alias ProtoRune.XRPC
  alias ProtoRune.XRPC.Error

  @type session :: Client.t() | Session.t()

  defdelegate post(target, text), to: Post
  defdelegate post(target, text, opts), to: Post
  defdelegate reply(target, text, reply_to), to: Post
  defdelegate reply(target, text, reply_to, opts), to: Post
  defdelegate delete_post(target, post_uri), to: Post
  defdelegate get_post_thread(target, uri), to: Post
  defdelegate get_post_thread(target, uri, opts), to: Post
  defdelegate search_posts(target, query), to: Post
  defdelegate search_posts(target, query, opts), to: Post

  @doc """
  Likes a post.

  ## Examples

      {:ok, like} = Bsky.like(session, post.uri, post.cid)
  """
  @spec like(session(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def like(session, uri, cid, opts \\ []) when is_binary(uri) and is_binary(cid) do
    record = %{
      "$type": "app.bsky.feed.like",
      subject: %{uri: uri, cid: cid},
      created_at: DateTime.to_iso8601(DateTime.utc_now())
    }

    Repo.create_record(
      session,
      %{
        repo: actor_did(session),
        collection: "app.bsky.feed.like",
        record: record
      },
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  Unlikes a post by deleting the like record.

  ## Examples

      {:ok, _} = Bsky.unlike(session, like.uri)
  """
  @spec unlike(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def unlike(session, like_uri) when is_binary(like_uri) do
    delete_record(session, like_uri)
  end

  @doc """
  Reposts a post.

  ## Examples

      {:ok, repost} = Bsky.repost(session, post.uri, post.cid)
  """
  @spec repost(session(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def repost(session, uri, cid, opts \\ []) when is_binary(uri) and is_binary(cid) do
    record = %{
      "$type": "app.bsky.feed.repost",
      subject: %{uri: uri, cid: cid},
      created_at: DateTime.to_iso8601(DateTime.utc_now())
    }

    Repo.create_record(
      session,
      %{
        repo: actor_did(session),
        collection: "app.bsky.feed.repost",
        record: record
      },
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  Follows an actor.

  ## Examples

      {:ok, follow} = Bsky.follow(session, "alice.bsky.social")
      {:ok, follow} = Bsky.follow(session, "did:plc:abc123")
  """
  @spec follow(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def follow(session, actor) when is_binary(actor) do
    with {:ok, did} <- resolve_actor(actor) do
      record = %{
        "$type": "app.bsky.graph.follow",
        subject: did,
        created_at: DateTime.to_iso8601(DateTime.utc_now())
      }

      Repo.create_record(session, %{
        repo: actor_did(session),
        collection: "app.bsky.graph.follow",
        record: record
      })
    end
  end

  @doc """
  Unfollows an actor by deleting the follow record.

  ## Examples

      {:ok, _} = Bsky.unfollow(session, follow.uri)
  """
  @spec unfollow(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def unfollow(session, follow_uri) when is_binary(follow_uri) do
    delete_record(session, follow_uri)
  end

  @doc """
  Gets an actor's profile.

  ## Examples

      {:ok, profile} = Bsky.get_profile(session, "alice.bsky.social")
  """
  @spec get_profile(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_profile(session, actor) when is_binary(actor) do
    XRPC.get(session, "app.bsky.actor.getProfile", params: %{"actor" => actor})
  end

  @doc """
  Gets the authenticated user's timeline.

  ## Options

  - `:limit` - Number of posts (default: 50, max: 100)
  - `:cursor` - Pagination cursor

  ## Examples

      {:ok, %{"feed" => posts, "cursor" => cursor}} = Bsky.get_timeline(session)
      {:ok, %{"feed" => more}} = Bsky.get_timeline(session, cursor: cursor)
  """
  @spec get_timeline(session(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_timeline(session, opts \\ []) do
    params = %{"limit" => Keyword.get(opts, :limit, 50)}

    params =
      case Keyword.get(opts, :cursor) do
        nil -> params
        cursor -> Map.put(params, "cursor", cursor)
      end

    XRPC.get(session, "app.bsky.feed.getTimeline",
      params: params,
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  Gets multiple posts by their AT-URIs.

  ## Examples

      uris = ["at://did:plc:xyz/app.bsky.feed.post/123", "at://..."]
      {:ok, posts} = Bsky.get_posts(session, uris)
  """
  @spec get_posts(session(), [String.t()]) :: {:ok, map()} | {:error, term()}
  def get_posts(session, uris) when is_list(uris) do
    XRPC.get(session, "app.bsky.feed.getPosts", params: %{"uris" => uris})
  end

  @doc """
  Gets multiple actor profiles.

  ## Examples

      {:ok, profiles} = Bsky.get_profiles(session, ["alice.bsky.social", "bob.bsky.social"])
  """
  @spec get_profiles(session(), [String.t()]) :: {:ok, map()} | {:error, term()}
  def get_profiles(session, actors) when is_list(actors) do
    XRPC.get(session, "app.bsky.actor.getProfiles", params: %{"actors" => actors})
  end

  @doc """
  Updates the authenticated user's profile.

  Fetches the current `app.bsky.actor.profile` record, merges the given
  changes, and writes it back, so fields not mentioned are preserved.

  ## Options

  - `:display_name` - New display name
  - `:description` - New profile description (bio)
  - `:avatar` - `{data, content_type}` tuple with the raw image bytes and
    its MIME type. The data is uploaded as a blob and linked in the record.

  ## Examples

      {:ok, _} = Bsky.update_profile(session, display_name: "Alice")

      {:ok, _} =
        Bsky.update_profile(session,
          display_name: "Alice",
          description: "Posting about Elixir",
          avatar: {File.read!("avatar.png"), "image/png"}
        )
  """
  @spec update_profile(session(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_profile(session, updates) when is_list(updates) do
    http = Keyword.get(updates, :http, [])

    with {:ok, current} <- current_profile(session, http),
         {:ok, avatar} <- maybe_upload_avatar(session, Keyword.get(updates, :avatar), http) do
      record =
        current
        |> maybe_update("displayName", Keyword.get(updates, :display_name))
        |> maybe_update("description", Keyword.get(updates, :description))
        |> maybe_update("avatar", avatar)
        |> Map.put("$type", "app.bsky.actor.profile")

      Repo.put_record(
        session,
        %{
          repo: actor_did(session),
          collection: "app.bsky.actor.profile",
          rkey: "self",
          record: record
        },
        http: http
      )
    end
  end

  @doc """
  Searches for actors (profiles) matching a query.

  ## Options

  - `:limit` - Number of actors (default: 25, max: 100)
  - `:cursor` - Pagination cursor

  ## Examples

      {:ok, %{"actors" => actors}} = Bsky.search_actors(session, "alice")
  """
  @spec search_actors(session(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def search_actors(session, query, opts \\ []) when is_binary(query) do
    params =
      opts
      |> Keyword.take([:limit, :cursor])
      |> Map.new()
      |> Map.put(:q, query)
      |> Map.put_new(:limit, 25)

    XRPC.get(session, "app.bsky.actor.searchActors",
      params: wire_params(params),
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  Blocks an actor.

  ## Examples

      {:ok, block} = Bsky.block(session, "spammer.bsky.social")
      {:ok, block} = Bsky.block(session, "did:plc:xyz123")
  """
  @spec block(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def block(session, actor) when is_binary(actor) do
    with {:ok, did} <- resolve_actor(actor) do
      record = %{
        "$type": "app.bsky.graph.block",
        subject: did,
        created_at: DateTime.to_iso8601(DateTime.utc_now())
      }

      Repo.create_record(session, %{
        repo: actor_did(session),
        collection: "app.bsky.graph.block",
        record: record
      })
    end
  end

  @doc """
  Unblocks an actor by deleting the block record.

  ## Examples

      {:ok, _} = Bsky.unblock(session, block.uri)
  """
  @spec unblock(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def unblock(session, block_uri) when is_binary(block_uri) do
    delete_record(session, block_uri)
  end

  @doc """
  Mutes an actor (client-side muting via XRPC).

  ## Examples

      {:ok, _} = Bsky.mute(session, "noisy.bsky.social")
  """
  @spec mute(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def mute(session, actor) when is_binary(actor) do
    XRPC.post(session, "app.bsky.graph.muteActor", json: %{"actor" => actor})
  end

  @doc """
  Unmutes an actor.

  ## Examples

      {:ok, _} = Bsky.unmute(session, "noisy.bsky.social")
  """
  @spec unmute(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def unmute(session, actor) when is_binary(actor) do
    XRPC.post(session, "app.bsky.graph.unmuteActor", json: %{"actor" => actor})
  end

  @doc """
  Deletes any record owned by the session's account by its AT-URI.

  The typed `unlike/2`, `unfollow/2`, `unblock/2`, `delete_post/2` and
  `unrepost/2` helpers all delegate here.

  ## Examples

      {:ok, _} = Bsky.delete_record(session, "at://did:plc:xyz/app.bsky.feed.post/3k...")
  """
  @spec delete_record(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete_record(session, uri) when is_binary(uri) do
    with {:ok, {repo, collection, rkey}} <- parse_at_uri(uri) do
      Repo.delete_record(session, %{
        repo: repo,
        collection: collection,
        rkey: rkey
      })
    end
  end

  @doc """
  Unrepost by deleting the repost record.

  ## Examples

      {:ok, _} = Bsky.unrepost(session, repost.uri)
  """
  @spec unrepost(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def unrepost(session, repost_uri) when is_binary(repost_uri) do
    delete_record(session, repost_uri)
  end

  @doc """
  Lists notifications for the authenticated user.

  ## Options

  - `:limit` - Number of notifications (default: 50)
  - `:cursor` - Pagination cursor
  - `:seen_at` - Only return notifications after this timestamp

  ## Examples

      {:ok, %{"notifications" => notifs, "cursor" => cursor}} = Bsky.list_notifications(session)
  """
  @spec list_notifications(session(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_notifications(session, opts \\ []) do
    params = %{"limit" => Keyword.get(opts, :limit, 50)}

    params =
      case Keyword.get(opts, :cursor) do
        nil -> params
        cursor -> Map.put(params, "cursor", cursor)
      end

    params =
      case Keyword.get(opts, :seen_at) do
        nil -> params
        seen_at -> Map.put(params, "seenAt", seen_at)
      end

    XRPC.get(session, "app.bsky.notification.listNotifications",
      params: params,
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  Publishes an `app.bsky.feed.generator` record, pointing the network at
  a feed service.

  `did` is the DID of the service serving `getFeedSkeleton`; see
  `ProtoRune.Bsky.FeedGen` for the serving-side helpers and the record
  options.

  ## Examples

      {:ok, feed} = Bsky.publish_feed(session, "did:web:feeds.example.com",
        display_name: "Elixir",
        description: "All things Elixir",
        accepts_interactions: true
      )
  """
  @spec publish_feed(session(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def publish_feed(session, did, opts) when is_binary(did) do
    params = %{
      repo: actor_did(session),
      collection: "app.bsky.feed.generator",
      record: FeedGen.generator_record(did, opts)
    }

    params =
      case Keyword.get(opts, :rkey) do
        nil -> params
        rkey -> Map.put(params, :rkey, rkey)
      end

    Repo.create_record(session, params)
  end

  @doc """
  Gets the count of unread notifications.

  ## Examples

      {:ok, %{"count" => unread}} = Bsky.get_unread_count(session)
  """
  @spec get_unread_count(session()) :: {:ok, map()} | {:error, term()}
  def get_unread_count(session) do
    XRPC.get(session, "app.bsky.notification.getUnreadCount")
  end

  @doc """
  Marks notifications as seen up to a given timestamp.

  ## Examples

      :ok = Bsky.update_seen(session, DateTime.utc_now())
  """
  @spec update_seen(session(), DateTime.t()) :: {:ok, map()} | {:error, term()}
  def update_seen(session, seen_at) do
    XRPC.post(session, "app.bsky.notification.updateSeen",
      json: %{
        "seenAt" => DateTime.to_iso8601(seen_at)
      }
    )
  end

  defp resolve_actor("did:" <> _ = did), do: {:ok, did}

  defp resolve_actor(handle) do
    Identity.resolve_handle(handle)
  end

  # A missing profile record means the account has no profile yet, so the
  # update starts from an empty record.
  defp current_profile(session, http) do
    case Repo.get_record(
           session,
           %{
             repo: actor_did(session),
             collection: "app.bsky.actor.profile",
             rkey: "self"
           },
           http: http
         ) do
      {:ok, %{"value" => value}} ->
        {:ok, value}

      {:error, %Error{reason: reason}} when reason in [:not_found, :record_not_found] ->
        {:ok, %{}}

      {:error, _} = error ->
        error
    end
  end

  defp maybe_upload_avatar(_session, nil, _http), do: {:ok, nil}

  defp maybe_upload_avatar(session, {data, content_type}, http) do
    with {:ok, %{"blob" => blob}} <- Repo.upload_blob(session, data, content_type, http: http) do
      {:ok, blob}
    end
  end

  defp maybe_update(record, _key, nil), do: record
  defp maybe_update(record, key, value), do: Map.put(record, key, value)

  defp parse_at_uri(uri), do: ProtoRune.Atproto.parse_at_uri(uri)

  defp wire_params(params) do
    Map.new(params, fn {key, value} -> {to_string(key), value} end)
  end

  defp actor_did(%Client{session: session}), do: Session.did(session)
  defp actor_did(session), do: Session.did(session)
end
