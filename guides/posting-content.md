# Posting Content

A post is an app.bsky.feed.post repository record. Send it through ProtoRune.XRPC.post/3 with a string-keyed JSON map.

## Text posts

~~~elixir
now = DateTime.utc_now() |> DateTime.to_iso8601()

{:ok, post} =
  ProtoRune.XRPC.post(session, "com.atproto.repo.createRecord",
    json: %{
      "repo" => ProtoRune.Session.did(session),
      "collection" => "app.bsky.feed.post",
      "record" => %{
        "$type" => "app.bsky.feed.post",
        "text" => "Hello Bluesky!",
        "createdAt" => now
      }
    }
  )

post_uri = post["uri"]
post_cid = post["cid"]
~~~

Use the langs record field to declare the language or languages:

~~~elixir
record = %{
  "$type" => "app.bsky.feed.post",
  "text" => "Olá!",
  "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
  "langs" => ["pt"]
}

{:ok, post} =
  ProtoRune.XRPC.post(session, "com.atproto.repo.createRecord",
    json: %{
      "repo" => ProtoRune.Session.did(session),
      "collection" => "app.bsky.feed.post",
      "record" => record
    }
  )
~~~

The post record may also contain facets, reply references, labels, and embed data. The PDS validates the record when it is written.

## Rich text facets

Facets mark byte ranges in the UTF-8 encoded text. Each feature identifies a link, mention, or hashtag. The following example links the word Alice; its byte offsets are 6 and 11 because the example text uses ASCII.

~~~elixir
text = "Hello Alice!"

record = %{
  "$type" => "app.bsky.feed.post",
  "text" => text,
  "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
  "facets" => [
    %{
      "index" => %{"byteStart" => 6, "byteEnd" => 11},
      "features" => [
        %{
          "$type" => "app.bsky.richtext.facet#link",
          "uri" => "https://example.com"
        }
      ]
    }
  ]
}

{:ok, post} =
  ProtoRune.XRPC.post(session, "com.atproto.repo.createRecord",
    json: %{
      "repo" => ProtoRune.Session.did(session),
      "collection" => "app.bsky.feed.post",
      "record" => record
    }
  )
~~~

For mentions, resolve the handle to a DID and use a feature with "$type" => "app.bsky.richtext.facet#mention" and a "did" value. For hashtags, use "$type" => "app.bsky.richtext.facet#tag" and a "tag" value. Calculate offsets in bytes, not grapheme positions.

## Replies and deletes

A reply record includes a root reference and a parent reference. Each reference contains the AT-URI and CID of the corresponding post.

~~~elixir
reply_record = %{
  "$type" => "app.bsky.feed.post",
  "text" => "Great point!",
  "createdAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
  "reply" => %{
    "root" => %{"uri" => root_uri, "cid" => root_cid},
    "parent" => %{"uri" => parent_uri, "cid" => parent_cid}
  }
}

{:ok, reply} =
  ProtoRune.XRPC.post(session, "com.atproto.repo.createRecord",
    json: %{
      "repo" => ProtoRune.Session.did(session),
      "collection" => "app.bsky.feed.post",
      "record" => reply_record
    }
  )
~~~

To delete a post, parse its AT-URI and call the repository delete endpoint:

~~~elixir
{:ok, {repo, collection, rkey}} = ProtoRune.Atproto.parse_at_uri(post_uri)

{:ok, _result} =
  ProtoRune.XRPC.post(session, "com.atproto.repo.deleteRecord",
    json: %{
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey
    }
  )
~~~

## Limits and errors

The post endpoint limits text to 300 characters. The PDS validates this and other record constraints.

~~~elixir
case ProtoRune.XRPC.post(session, "com.atproto.repo.createRecord", json: request) do
  {:ok, post} -> post["uri"]
  {:error, %ProtoRune.XRPC.Error{reason: reason}} -> {:request_failed, reason}
  {:error, reason} -> {:transport_error, reason}
end
~~~
