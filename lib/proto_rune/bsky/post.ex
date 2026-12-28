defmodule ProtoRune.Bsky.Post do
  @moduledoc """
  Post creation, replies, deletion, threads, and search for Bluesky.
  """

  alias ProtoRune.Atproto.Repo
  alias ProtoRune.Bsky.Embed
  alias ProtoRune.Client
  alias ProtoRune.Session
  alias ProtoRune.XRPC

  @type target :: Client.t() | Session.t()

  @doc """
  Posts a text message to Bluesky.

  Supports both plain text strings and RichText structs with facets.

  ## Options

  - `:langs` - List of language codes (omitted when not given)
  - `:reply_to` - AT-URI of post to reply to
  - `:created_at` - Timestamp (default: now)
  - `:embed` - An embed map built with `ProtoRune.Bsky.Embed`
  - `:images` - A list of `{data, content_type, alt}` tuples (1 to 4). The
    images are uploaded as blobs and attached as an
    `app.bsky.embed.images` embed. When `:embed` is a quote
    (`Embed.record/2`), the result is a `recordWithMedia` embed.
  - `:video` - A `{data, content_type, alt}` tuple with the raw mp4 bytes
    (content type `"video/mp4"`). The video is uploaded as a blob and
    attached as an `app.bsky.embed.video` embed. Like `:images`, it
    combines with a quote `:embed` into a `recordWithMedia` embed.
    `:images` and `:video` are mutually exclusive. For the dedicated
    upload flow with processing status, see `ProtoRune.Bsky.Video`.
  - `:http` - Options forwarded to `ProtoRune.HTTPClient.request/3`.
  """
  @spec post(target(), String.t() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def post(target, text, opts \\ [])

  def post(target, text, opts) when is_binary(text) do
    build_post(target, %{text: text}, opts)
  end

  def post(target, %{text: text, facets: facets}, opts)
      when is_binary(text) and is_list(facets) do
    build_post(target, %{text: text, facets: facets}, opts)
  end

  @doc """
  Replies to a post.

  The reply is created with the same options as `post/3`, except `reply_to`
  is supplied as an argument.
  """
  @spec reply(target(), String.t() | map(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def reply(target, text, reply_to, opts \\ []) when is_binary(reply_to) do
    post(target, text, Keyword.put(opts, :reply_to, reply_to))
  end

  defp build_post(target, base, opts) do
    http = Keyword.get(opts, :http, [])

    record =
      %{"$type": "app.bsky.feed.post", created_at: format_created_at(opts)}
      |> maybe_put(:langs, Keyword.get(opts, :langs))
      |> Map.merge(base)

    with {:ok, record} <- maybe_put_reply(target, record, opts),
         {:ok, record} <- maybe_put_embed(target, record, opts) do
      Repo.create_record(
        target,
        %{
          repo: actor_did(target),
          collection: "app.bsky.feed.post",
          record: record
        },
        http: http
      )
    end
  end

  defp format_created_at(opts) do
    opts |> Keyword.get(:created_at, DateTime.utc_now()) |> DateTime.to_iso8601()
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_embed(target, record, opts) do
    http = Keyword.get(opts, :http, [])

    with {:ok, media} <- maybe_media_embed(target, opts, http) do
      case {Keyword.get(opts, :embed), media} do
        {nil, nil} ->
          {:ok, record}

        {embed, nil} ->
          {:ok, Map.put(record, :embed, embed)}

        {nil, media} ->
          {:ok, Map.put(record, :embed, media)}

        {%{:"$type" => "app.bsky.embed.record"} = quote, media} ->
          {:ok, Map.put(record, :embed, Embed.record_with_media(quote, media))}

        {_embed, _media} ->
          {:error, :conflicting_embeds}
      end
    end
  end

  # `:images` and `:video` are mutually exclusive media embeds; either
  # one may later combine with a quote embed via recordWithMedia. The
  # conflict is checked before any upload, so a doomed call sends
  # nothing to the PDS.
  defp maybe_media_embed(target, opts, http) do
    images = Keyword.get(opts, :images)
    video = Keyword.get(opts, :video)

    cond do
      images && video -> {:error, :conflicting_embeds}
      images -> maybe_images_embed(target, images, http)
      video -> maybe_video_embed(target, video, http)
      true -> {:ok, nil}
    end
  end

  defp maybe_images_embed(target, images, http) when is_list(images) do
    images
    |> Enum.reduce_while({:ok, []}, fn {data, content_type, alt}, {:ok, acc} ->
      case Repo.upload_blob(target, data, content_type, http: http) do
        {:ok, %{"blob" => blob}} -> {:cont, {:ok, [%{alt: alt, image: blob} | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, uploaded} -> {:ok, Embed.images(Enum.reverse(uploaded))}
      {:error, _} = error -> error
    end
  end

  defp maybe_video_embed(target, {data, content_type, alt}, http)
       when is_binary(data) and is_binary(content_type) do
    with {:ok, %{"blob" => blob}} <- Repo.upload_blob(target, data, content_type, http: http) do
      {:ok, Embed.video(blob, alt: alt)}
    end
  end

  @doc """
  Deletes a post by its AT-URI.
  """
  @spec delete_post(target(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete_post(target, post_uri) when is_binary(post_uri) do
    with {:ok, {repo, collection, rkey}} <- parse_at_uri(post_uri) do
      Repo.delete_record(target, %{repo: repo, collection: collection, rkey: rkey})
    end
  end

  @doc """
  Gets a post thread with context.

  ## Options

  - `:depth` - How many levels of replies to fetch (default: 6)
  - `:parent_height` - How many levels of parent posts to fetch (default: 80)
  """
  @spec get_post_thread(target(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_post_thread(target, uri, opts \\ []) when is_binary(uri) do
    params = %{
      "uri" => uri,
      "depth" => Keyword.get(opts, :depth, 6),
      "parentHeight" => Keyword.get(opts, :parent_height, 80)
    }

    XRPC.get(target, "app.bsky.feed.getPostThread", params: params)
  end

  @doc """
  Searches for posts matching a query.

  ## Options

  - `:sort` - `:top` or `:latest`
  - `:since` - Only posts after this `Date`
  - `:until` - Only posts before this `Date`
  - `:author` - Restrict to posts by this actor (handle or DID)
  - `:lang` - Restrict to this language code
  - `:domain` - Restrict to posts linking to this domain
  - `:url` - Restrict to posts linking to this URL
  - `:mentions` - Restrict to posts mentioning these actors
  - `:tag` - Restrict to posts with these hashtags
  - `:limit` - Number of posts (default: 25, max: 100)
  - `:cursor` - Pagination cursor
  """
  @spec search_posts(target(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def search_posts(target, query, opts \\ []) when is_binary(query) do
    params =
      opts
      |> Keyword.take([
        :sort,
        :since,
        :until,
        :author,
        :lang,
        :domain,
        :url,
        :mentions,
        :tag,
        :limit,
        :cursor
      ])
      |> Map.new()
      |> Map.put(:q, query)
      |> Map.put_new(:limit, 25)

    XRPC.get(target, "app.bsky.feed.searchPosts",
      params: wire_params(params),
      http: Keyword.get(opts, :http, [])
    )
  end

  defp maybe_put_reply(target, record, opts) do
    case Keyword.get(opts, :reply_to) do
      nil ->
        {:ok, record}

      uri ->
        case build_reply(target, uri, Keyword.get(opts, :http, [])) do
          {:ok, reply} -> {:ok, Map.put(record, :reply, reply)}
          {:error, _} = error -> error
        end
    end
  end

  # Fetches the parent post, then builds strong refs from the pure reply_refs/3.
  defp build_reply(target, uri, http) do
    with {:ok, {repo, collection, rkey}} <- parse_at_uri(uri),
         {:ok, %{"cid" => cid, "value" => value}} <-
           Repo.get_record(target, %{repo: repo, collection: collection, rkey: rkey}, http: http) do
      {:ok, reply_refs(uri, cid, value)}
    end
  end

  # Root comes from the parent's own reply.root when the parent is itself a
  # reply, otherwise the parent is the root.
  defp reply_refs(parent_uri, parent_cid, parent_value) do
    parent = %{uri: parent_uri, cid: parent_cid}

    root =
      case parent_value do
        %{"reply" => %{"root" => %{"uri" => uri, "cid" => cid}}} -> %{uri: uri, cid: cid}
        _ -> parent
      end

    %{root: root, parent: parent}
  end

  defp parse_at_uri(uri), do: ProtoRune.Atproto.parse_at_uri(uri)

  defp wire_params(params) do
    Map.new(params, fn {key, value} -> {to_string(key), value} end)
  end

  defp actor_did(%Client{session: session}), do: Session.did(session)
  defp actor_did(session), do: Session.did(session)
end
