defmodule ProtoRune.Atproto.Repo do
  @moduledoc """
  Low-level `com.atproto.repo` operations.

  Create, read, update, delete, and list records in a repository.
  Write operations require an authenticated `ProtoRune.Atproto.Session`;
  read operations (`get_record`, `list_records`) accept an optional session.

  For common Bluesky actions (posting, liking, reposting) prefer the
  high-level `ProtoRune` API, which wraps these calls with the right
  collections and record schemas.
  """

  alias ProtoRune.Session
  alias ProtoRune.XRPC

  @strong_ref_t %{uri: {:required, :string}, cid: {:required, :string}}

  @like_t %{
    "$type": {:required, :string},
    subject: {:required, @strong_ref_t},
    created_at: :string
  }

  @repost_t %{
    "$type": {:required, :string},
    subject: {:required, @strong_ref_t},
    created_at: :string
  }

  @byte_slice_t %{
    byte_start: {:required, {:integer, {:gte, 0}}},
    byte_end: {:required, {:integer, {:gte, 0}}}
  }
  @link_t %{"$type": {:required, :string}, uri: {:required, :string}}
  @tag_t %{"$type": {:required, :string}, tag: {:required, {:string, {:max, 640}}}}
  @mention_t %{"$type": {:required, :string}, did: {:required, :string}}
  @facet_t %{
    index: {:required, @byte_slice_t},
    features: {:required, {:list, {:oneof, [@link_t, @tag_t, @mention_t]}}}
  }
  @self_label_t %{val: {:required, {:string, {:max, 128}}}}
  @post_t %{
    "$type": {:required, :string},
    text: {:required, {:string, {:max, 300}}},
    reply: %{root: {:required, @strong_ref_t}, parent: {:required, @strong_ref_t}},
    langs: {:list, :string},
    facets: {:list, @facet_t},
    tags: {:list, {:string, {:max, 640}}},
    embed: :any,
    labels: {:list, %{values: {:list, @self_label_t}}},
    created_at: :string
  }

  # Built-in record schemas keyed by full NSID, applied when the collection
  # names a known Bluesky record type.
  @builtin_schemas %{
    "app.bsky.feed.post" => @post_t,
    "app.bsky.feed.like" => @like_t,
    "app.bsky.feed.repost" => @repost_t
  }

  @create_record_t %{
    repo: {:required, :string},
    collection: {:required, :string},
    rkey: {:string, {:max, 15}},
    validate: :boolean,
    swap_commit: :string,
    record: {:required, :any}
  }

  @put_record_t %{
    repo: {:required, :string},
    collection: {:required, :string},
    rkey: {:required, :string},
    validate: :boolean,
    record: {:required, :any},
    swap_record: :string,
    swap_commit: :string
  }

  @doc """
  Create a single new repository record. Requires auth, implemented by PDS.

  The `:collection` param is the record's NSID as a string. The known
  Bluesky NSIDs (`"app.bsky.feed.post"`, `"app.bsky.feed.like"`,
  `"app.bsky.feed.repost"`) are validated against the built-in schemas;
  records for any other collection are sent unvalidated, so
  custom-lexicon collections work out of the box.

  ## Options

    * `:schema` - a Peri schema used to validate the record before sending,
      for any collection. Overrides the built-in validation when both apply.
    * `:http` - options forwarded to `ProtoRune.HTTPClient.request/3`.

  https://docs.bsky.app/docs/api/com-atproto-repo-create-record
  """
  @spec create_record(Session.t() | ProtoRune.Client.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_record(session, params, opts \\ []) do
    execute_write("com.atproto.repo.createRecord", @create_record_t, session, params, opts)
  end

  @doc """
  Get a single record from a repository. Does not require auth.

  https://docs.bsky.app/docs/api/com-atproto-repo-get-record
  """
  def get_record(params) when is_map(params) or is_list(params), do: get_record(nil, params, [])

  def get_record(params, opts) when (is_map(params) or is_list(params)) and is_list(opts) and not is_struct(params) do
    get_record(nil, params, opts)
  end

  def get_record(session_or_client, params) when is_map(params) or is_list(params) do
    get_record(session_or_client, params, [])
  end

  def get_record(session_or_client, params, opts) when is_map(params) or is_list(params) do
    XRPC.get(session_or_client, "com.atproto.repo.getRecord",
      params: wire_map(Map.new(params)),
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  Write a repository record, creating or updating it as needed. Requires auth, implemented by PDS.

  The `:collection` param follows the same rules as `create_record/3`: the
  NSID passes through as-is; records for unknown collections are sent
  unvalidated unless the `:schema` option is given.

  ## Options

    * `:schema` - a Peri schema used to validate the record before sending,
      for any collection. Overrides the built-in validation when both apply.

  https://docs.bsky.app/docs/api/com-atproto-repo-put-record
  """
  @spec put_record(Session.t() | ProtoRune.Client.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_record(session, params, opts \\ []) do
    execute_write("com.atproto.repo.putRecord", @put_record_t, session, params, opts)
  end

  @doc """
  Delete a repository record, or ensure it doesn't exist. Requires auth, implemented by PDS.

  https://docs.bsky.app/docs/api/com-atproto-repo-delete-record
  """
  def delete_record(session_or_client, params, opts \\ []) do
    XRPC.post(session_or_client, "com.atproto.repo.deleteRecord",
      json: params |> Map.new() |> wire_map(),
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  Apply a batch of creates, updates and deletes as a single transaction.
  Requires auth, implemented by PDS.

  Each write is a map with a `"$type"` of
  `"com.atproto.repo.applyWrites#create"`, `#update` or `#delete"`, a
  `:collection` NSID, and an `:rkey` plus `:value` where the operation
  needs them:

      {:ok, _} =
        Repo.apply_writes(session, %{
          repo: Session.did(session),
          writes: [
            %{
              "$type": "com.atproto.repo.applyWrites#create",
              collection: "app.bsky.feed.post",
              value: %{"$type": "app.bsky.feed.post", text: "batched", created_at: now}
            },
            %{
              "$type": "com.atproto.repo.applyWrites#delete",
              collection: "app.bsky.feed.like",
              rkey: "3kxyz"
            }
          ]
        })

  Individual records are not validated client-side; the PDS validates the
  batch atomically.

  https://docs.bsky.app/docs/api/com-atproto-repo-apply-writes
  """
  def apply_writes(session_or_client, params, opts \\ []) do
    XRPC.post(session_or_client, "com.atproto.repo.applyWrites",
      json: params |> Map.new() |> wire_map(),
      http: Keyword.get(opts, :http, [])
    )
  end

  @doc """
  List a range of records in a repository, matching a specific collection. Does not require auth.

  https://docs.bsky.app/docs/api/com-atproto-repo-list-records
  """
  def list_records(params) when is_map(params) or is_list(params), do: list_records(nil, params, [])

  def list_records(params, opts) when (is_map(params) or is_list(params)) and is_list(opts) and not is_struct(params) do
    list_records(nil, params, opts)
  end

  def list_records(session_or_client, params) when is_map(params) or is_list(params) do
    list_records(session_or_client, params, [])
  end

  def list_records(session_or_client, params, opts) when is_map(params) or is_list(params) do
    XRPC.get(session_or_client, "com.atproto.repo.listRecords",
      params: params |> Map.new() |> wire_map(),
      http: Keyword.get(opts, :http, [])
    )
  end

  def describe_repo(params) when is_map(params) or is_list(params), do: describe_repo(nil, params, [])

  def describe_repo(params, opts) when (is_map(params) or is_list(params)) and is_list(opts) and not is_struct(params) do
    describe_repo(nil, params, opts)
  end

  def describe_repo(session_or_client, params) when is_map(params) or is_list(params) do
    describe_repo(session_or_client, params, [])
  end

  def describe_repo(session_or_client, params, opts) when is_map(params) or is_list(params) do
    XRPC.get(session_or_client, "com.atproto.repo.describeRepo",
      params: params |> Map.new() |> wire_map(),
      http: Keyword.get(opts, :http, [])
    )
  end

  defp execute_write(method, schema, session, params, opts) do
    with {:ok, body} <- Peri.validate(schema, params |> Map.new() |> atomize_keys()),
         {:ok, collection, record} <- resolve_collection_and_record(body, opts) do
      body = body |> Map.put(:collection, collection) |> Map.put(:record, record) |> wire_map()
      XRPC.post(session, method, json: body, http: Keyword.get(opts, :http, []))
    end
  end

  # String collections pass through as-is. Known Bluesky NSIDs keep the
  # built-in validation; a caller-supplied schema always wins.
  defp resolve_collection_and_record(%{collection: collection, record: record}, opts) do
    case Keyword.get(opts, :schema) || Map.get(@builtin_schemas, collection) do
      nil ->
        {:ok, collection, record}

      schema ->
        with {:ok, record} <- Peri.validate(schema, record) do
          {:ok, collection, record}
        end
    end
  end

  defp atomize_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {existing_atom(key), atomize_keys(value)} end)
  end

  defp atomize_keys(list) when is_list(list), do: Enum.map(list, &atomize_keys/1)
  defp atomize_keys(value), do: value

  defp existing_atom(key) when is_atom(key), do: key

  defp existing_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> key
  end

  defp existing_atom(key), do: key

  defp wire_map(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {wire_key(key), wire_map(value)} end)
  end

  defp wire_map(list) when is_list(list), do: Enum.map(list, &wire_map/1)
  defp wire_map(value), do: value

  defp wire_key(key) when is_atom(key), do: key |> Atom.to_string() |> camelize()
  defp wire_key(key) when is_binary(key), do: camelize(key)
  defp wire_key(key), do: key

  defp camelize(key) do
    [head | tail] = String.split(key, "_")
    head <> Enum.map_join(tail, &String.capitalize/1)
  end

  @doc """
  Upload a blob of binary data to be stored with the account, for later
  reference in repository records (for example, a profile avatar).
  Requires auth, implemented by PDS.

  Returns `{:ok, %{blob: blob}}` where `blob` is a blob reference map
  suitable for embedding in a record.

  https://docs.bsky.app/docs/api/com-atproto-repo-upload-blob

  ## Examples

      {:ok, %{blob: blob}} = Repo.upload_blob(session, image_data, "image/png")
  """
  @spec upload_blob(Session.t() | ProtoRune.Client.t(), binary(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def upload_blob(session, data, content_type, opts \\ []) when is_binary(data) and is_binary(content_type) do
    XRPC.post(session, "com.atproto.repo.uploadBlob",
      body: data,
      content_type: content_type,
      http: Keyword.get(opts, :http, [])
    )
  end
end
