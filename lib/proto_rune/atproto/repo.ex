defmodule ProtoRune.Atproto.Repo do
  @moduledoc """
  Low-level `com.atproto.repo` operations.

  Create, read, update, delete, and list records in a repository.
  Write operations require an authenticated session or client; read operations
  (`get_record`, `list_records`) accept an optional session or client.

  For common Bluesky actions (posting, liking, reposting) prefer the
  high-level `ProtoRune` API, which provides helpers for common Bluesky records.
  """

  alias ProtoRune.Session
  alias ProtoRune.XRPC

  @doc """
  Create a single new repository record. Requires auth, implemented by PDS.

  The `:collection` param is the record's NSID as a string. The record is sent
  as provided; the PDS validates it against the collection's lexicon.

  ## Options

    * `:http` - options forwarded to `ProtoRune.HTTPClient.request/3`.

  https://docs.bsky.app/docs/api/com-atproto-repo-create-record
  """
  @spec create_record(Session.t() | ProtoRune.Client.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_record(session, params, opts \\ []) do
    with {:ok, body} <- create_record_body(params) do
      XRPC.post(session, "com.atproto.repo.createRecord",
        json: body,
        http: Keyword.get(opts, :http, [])
      )
    end
  end

  @doc """
  Get a single record from a repository. Does not require auth.

  https://docs.bsky.app/docs/api/com-atproto-repo-get-record
  """
  @spec get_record(map() | keyword()) :: {:ok, map()} | {:error, term()}
  @spec get_record(map() | keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  @spec get_record(Session.t() | ProtoRune.Client.t() | nil | String.t(), map() | keyword()) ::
          {:ok, map()} | {:error, term()}
  @spec get_record(
          Session.t() | ProtoRune.Client.t() | nil | String.t(),
          map() | keyword(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def get_record(params) when is_map(params) or is_list(params), do: get_record(nil, params, [])

  def get_record(params, opts)
      when (is_map(params) or is_list(params)) and is_list(opts) and not is_struct(params) do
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

  The `:collection` param is the record's NSID as a string. The record is sent
  as provided; the PDS validates it against the collection's lexicon.

  https://docs.bsky.app/docs/api/com-atproto-repo-put-record
  """
  @spec put_record(Session.t() | ProtoRune.Client.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_record(session, params, opts \\ []) do
    with {:ok, body} <- put_record_body(params) do
      XRPC.post(session, "com.atproto.repo.putRecord",
        json: body,
        http: Keyword.get(opts, :http, [])
      )
    end
  end

  @doc """
  Delete a repository record, or ensure it doesn't exist. Requires auth, implemented by PDS.

  https://docs.bsky.app/docs/api/com-atproto-repo-delete-record
  """
  @spec delete_record(Session.t() | ProtoRune.Client.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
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
  @spec apply_writes(Session.t() | ProtoRune.Client.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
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
  @spec list_records(map() | keyword()) :: {:ok, map()} | {:error, term()}
  @spec list_records(map() | keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  @spec list_records(Session.t() | ProtoRune.Client.t() | nil | String.t(), map() | keyword()) ::
          {:ok, map()} | {:error, term()}
  @spec list_records(
          Session.t() | ProtoRune.Client.t() | nil | String.t(),
          map() | keyword(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def list_records(params) when is_map(params) or is_list(params),
    do: list_records(nil, params, [])

  def list_records(params, opts)
      when (is_map(params) or is_list(params)) and is_list(opts) and not is_struct(params) do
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

  @spec describe_repo(map() | keyword()) :: {:ok, map()} | {:error, term()}
  @spec describe_repo(map() | keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  @spec describe_repo(Session.t() | ProtoRune.Client.t() | nil | String.t(), map() | keyword()) ::
          {:ok, map()} | {:error, term()}
  @spec describe_repo(
          Session.t() | ProtoRune.Client.t() | nil | String.t(),
          map() | keyword(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def describe_repo(params) when is_map(params) or is_list(params),
    do: describe_repo(nil, params, [])

  def describe_repo(params, opts)
      when (is_map(params) or is_list(params)) and is_list(opts) and not is_struct(params) do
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

  defp create_record_body(params) do
    with {:ok, params} <- params_map(params),
         {:ok, repo} <- required_string(params, :repo),
         {:ok, collection} <- required_string(params, :collection),
         {:ok, record} <- required_map(params, :record),
         {:ok, rkey} <- optional_param(params, :rkey, &(is_binary(&1) and byte_size(&1) <= 15)),
         {:ok, validate} <- optional_param(params, :validate, &is_boolean/1),
         {:ok, swap_commit} <- optional_param(params, :swap_commit, &is_binary/1) do
      body = %{"repo" => repo, "collection" => collection, "record" => wire_map(record)}
      body = maybe_put(body, "rkey", rkey)
      body = maybe_put(body, "validate", validate)
      body = maybe_put(body, "swapCommit", swap_commit)
      {:ok, body}
    end
  end

  defp put_record_body(params) do
    with {:ok, params} <- params_map(params),
         {:ok, repo} <- required_string(params, :repo),
         {:ok, collection} <- required_string(params, :collection),
         {:ok, rkey} <- required_string(params, :rkey),
         {:ok, record} <- required_map(params, :record),
         {:ok, validate} <- optional_param(params, :validate, &is_boolean/1),
         {:ok, swap_record} <- optional_param(params, :swap_record, &is_binary/1),
         {:ok, swap_commit} <- optional_param(params, :swap_commit, &is_binary/1) do
      body = %{
        "repo" => repo,
        "collection" => collection,
        "rkey" => rkey,
        "record" => wire_map(record)
      }

      body = maybe_put(body, "validate", validate)
      body = maybe_put(body, "swapRecord", swap_record)
      body = maybe_put(body, "swapCommit", swap_commit)
      {:ok, body}
    end
  end

  defp params_map(params) when is_map(params), do: {:ok, params}

  defp params_map(params) when is_list(params) do
    if Keyword.keyword?(params) do
      {:ok, Map.new(params)}
    else
      invalid_params(:expected_map_or_keyword_list)
    end
  end

  defp params_map(_params), do: invalid_params(:expected_map_or_keyword_list)

  defp required_string(params, key) do
    case fetch_param(params, key) do
      {:ok, value} when is_binary(value) and byte_size(value) > 0 -> {:ok, value}
      {:ok, _value} -> invalid_params({:invalid, key})
      :error -> invalid_params({:missing, key})
    end
  end

  defp required_map(params, key) do
    case fetch_param(params, key) do
      {:ok, value} when is_map(value) -> {:ok, value}
      {:ok, _value} -> invalid_params({:invalid, key})
      :error -> invalid_params({:missing, key})
    end
  end

  defp optional_param(params, key, valid?) do
    case fetch_param(params, key) do
      {:ok, value} ->
        if valid?.(value), do: {:ok, value}, else: invalid_params({:invalid, key})

      :error ->
        {:ok, nil}
    end
  end

  defp fetch_param(params, key) do
    case Map.fetch(params, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(params, Atom.to_string(key))
    end
  end

  defp invalid_params(reason), do: {:error, {:invalid_params, reason}}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp wire_map(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {wire_key(key), wire_map(value)} end)
  end

  defp wire_map(list) when is_list(list), do: Enum.map(list, &wire_map/1)
  defp wire_map(value), do: value

  defp wire_key(key) when is_atom(key), do: key |> Atom.to_string() |> camelize()
  defp wire_key(key) when is_binary(key), do: key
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
  def upload_blob(session, data, content_type, opts \\ [])
      when is_binary(data) and is_binary(content_type) do
    XRPC.post(session, "com.atproto.repo.uploadBlob",
      body: data,
      content_type: content_type,
      http: Keyword.get(opts, :http, [])
    )
  end
end
