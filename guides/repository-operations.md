# Repository Operations

Repository operations create, read, update, and delete records. Each record belongs to a repository and collection and has a record key, or rkey. Use ProtoRune.XRPC with string-keyed maps to call the repository endpoints directly.

## Create, read, update, and delete

~~~elixir
alias ProtoRune.XRPC

repo = ProtoRune.Session.did(session)
collection = "app.bsky.feed.post"

# Create
{:ok, created} =
  XRPC.post(session, "com.atproto.repo.createRecord",
    json: %{
      "repo" => repo,
      "collection" => collection,
      "record" => %{
        "$type" => collection,
        "text" => "Hello from the repository API",
        "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }
  )

# Read
{:ok, result} =
  XRPC.get(session, "com.atproto.repo.getRecord",
    params: %{
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey
    }
  )

record = result["value"]

# Update
{:ok, updated} =
  XRPC.post(session, "com.atproto.repo.putRecord",
    json: %{
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey,
      "record" => %{
        "$type" => collection,
        "text" => "Updated text",
        "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }
  )

# Delete
{:ok, deleted} =
  XRPC.post(session, "com.atproto.repo.deleteRecord",
    json: %{
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey
    }
  )
~~~

XRPC JSON responses are string-keyed maps. The create response includes uri and cid. The getRecord response contains the stored record under value.

## AT-URIs, rkeys, and CIDs

A record AT-URI has this form:

~~~
at://did:plc:abc123xyz/app.bsky.feed.post/3kxyz789
~~~

Parse an AT-URI with ProtoRune.Atproto.parse_at_uri/1:

~~~elixir
{:ok, {repo, collection, rkey}} =
  ProtoRune.Atproto.parse_at_uri("at://did:plc:abc123xyz/app.bsky.feed.post/3kxyz789")
~~~

When creating a record, the PDS can generate a timestamp-based rkey. Pass the rkey field to createRecord only when the application needs to choose one.

A CID identifies a version of a record. Use swapRecord or swapCommit on putRecord and deleteRecord to make a write conditional on the current record or repository commit:

~~~elixir
{:ok, current} =
  XRPC.get(session, "com.atproto.repo.getRecord",
    params: %{
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey
    }
  )

{:ok, updated} =
  XRPC.post(session, "com.atproto.repo.putRecord",
    json: %{
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey,
      "swapRecord" => current["cid"],
      "record" => %{
        "$type" => collection,
        "text" => "Updated after checking the current version",
        "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }
  )
~~~

If another write changes the record first, the PDS returns an error instead of applying this update.

## Collections

Common Bluesky collection NSIDs include:

- app.bsky.feed.post
- app.bsky.feed.like
- app.bsky.feed.repost
- app.bsky.graph.follow
- app.bsky.graph.block
- app.bsky.actor.profile

A collection identifies the record type. The PDS validates writes against the schema for that collection.

## Pagination

List records accepts repo, collection, limit, cursor, and reverse query parameters. XRPC.paginate/3 follows the response cursor and emits each record:

~~~elixir
fetch_page = fn params ->
  XRPC.get(session, "com.atproto.repo.listRecords", params: params)
end

records =
  fetch_page
  |> ProtoRune.XRPC.paginate(
    %{"repo" => repo, "collection" => collection, "limit" => "100"},
    "records"
  )
  |> Enum.to_list()
~~~

The endpoint supports a limit from 1 to 100. The cursor is an opaque value from the response. Each result is emitted individually.

## Errors

XRPC failures return ProtoRune.XRPC.Error with a reason and HTTP status. The PDS may reject invalid records, missing records, or conditional writes whose swap value no longer matches.

~~~elixir
case XRPC.post(session, "com.atproto.repo.createRecord", json: request) do
  {:ok, result} ->
    result["uri"]

  {:error, %ProtoRune.XRPC.Error{reason: reason, http_status: status}} ->
    {:request_failed, status, reason}
end
~~~
