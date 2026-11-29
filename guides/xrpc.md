# XRPC and the Client API

XRPC is the HTTP request layer used by AT Protocol services. ProtoRune exposes it through ProtoRune.XRPC.get/3 and ProtoRune.XRPC.post/3. Requests use endpoint NSIDs, keyword options, and plain string-keyed maps for query parameters and JSON bodies. JSON responses are returned as string-keyed maps.

## GET requests

Pass the session or a ProtoRune.Client as the first argument. A public endpoint can use a service URL or an unauthenticated client.

~~~elixir
alias ProtoRune.XRPC

{:ok, profile} =
  XRPC.get(session, "app.bsky.actor.getProfile",
    params: %{"actor" => "alice.bsky.social"}
  )

profile["handle"]
~~~

Array query parameters use lists:

~~~elixir
{:ok, posts} =
  XRPC.get(session, "app.bsky.feed.getPosts",
    params: %{"uris" => ["at://did:plc:abc/app.bsky.feed.post/3kxyz"]}
  )
~~~

## POST requests

Use :json for a JSON body. Keep JSON field names as strings and use their protocol spelling.

~~~elixir
alias ProtoRune.XRPC

{:ok, result} =
  XRPC.post(session, "com.atproto.repo.createRecord",
    json: %{
      "repo" => ProtoRune.Session.did(session),
      "collection" => "app.bsky.feed.post",
      "record" => %{
        "$type" => "app.bsky.feed.post",
        "text" => "Hello from ProtoRune",
        "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }
  )

result["uri"]
~~~

For binary request bodies, use :body and :content_type. For example, blob uploads use the binary data as the body and the image MIME type as the content type.

## Client configuration

ProtoRune.Client holds service and request configuration. Pass it to the same XRPC functions:

~~~elixir
alias ProtoRune.Client
alias ProtoRune.XRPC

client =
  Client.new(session,
    service: "https://bsky.social",
    proxy: "did:web:api.example.com"
  )

{:ok, timeline} =
  XRPC.get(client, "app.bsky.feed.getTimeline",
    params: %{"limit" => 25}
  )
~~~

A client can also configure an HTTP handler, HTTP options, or an :on_update callback. The callback receives a refreshed session when an expired-token response causes XRPC to refresh and retry the request.

An application may add the ProtoRune supervisor to its supervision tree when it needs a named runtime instance:

~~~elixir
children = [
  {ProtoRune, name: MyApp.ProtoRune}
]

{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

client = ProtoRune.Client.new(session, instance: MyApp.ProtoRune)
~~~

This child is optional. A request can use ProtoRune without adding it to the host application's supervision tree.

## Pagination

ProtoRune.XRPC.paginate/3 lazily follows a response cursor and emits each item from the selected response field. The item key should be a string when the response is a JSON map.

~~~elixir
fetch_page = fn params ->
  XRPC.get(session, "app.bsky.feed.getAuthorFeed", params: params)
end

items =
  fetch_page
  |> ProtoRune.XRPC.paginate(%{"actor" => "alice.bsky.social"}, "feed")
  |> Enum.take(100)
~~~

An endpoint error is emitted as an {:error, reason} item.

## Errors

Failed requests return {:error, %ProtoRune.XRPC.Error{}}. The error contains the reason, message, HTTP status, and optional retry delay.

~~~elixir
case XRPC.get(session, "app.bsky.feed.getPostThread",
       params: %{"uri" => post_uri}
     ) do
  {:ok, thread} ->
    thread["thread"]

  {:error, %ProtoRune.XRPC.Error{reason: :not_found}} ->
    :not_found

  {:error, %ProtoRune.XRPC.Error{reason: :rate_limited, retry_after: retry_after}} ->
    {:retry_after, retry_after}
end
~~~

Further reading: the [AT Protocol XRPC specification](https://atproto.com/specs/xrpc).
