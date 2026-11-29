defmodule ProtoRune.Stream.JetstreamTest do
  use ExUnit.Case, async: true

  alias ProtoRune.Stream.Event
  alias ProtoRune.Stream.Jetstream

  test "decodes a commit event with an inline record and unified operation" do
    message = %{
      "kind" => "commit",
      "did" => "did:plc:abc",
      "time_us" => 1_725_516_133_891_108,
      "commit" => %{
        "rev" => "3l3qo2vutsw2b",
        "operation" => "create",
        "collection" => "place.quintal.feed.prosa",
        "rkey" => "3l3qo2vutsw2b",
        "cid" => "bafyreid",
        "record" => %{"$type" => "place.quintal.feed.prosa", "texto" => "oi"}
      }
    }

    assert {:ok,
            %Event{
              source: :jetstream,
              type: :commit,
              did: "did:plc:abc",
              cursor: 1_725_516_133_891_108,
              rev: "3l3qo2vutsw2b",
              ops: [
                %{
                  action: :create,
                  path: "place.quintal.feed.prosa/3l3qo2vutsw2b",
                  cid: "bafyreid",
                  record: %{"texto" => "oi"}
                }
              ],
              payload: ^message
            }} = Jetstream.from_message(message)
  end

  test "decodes text JSON messages" do
    assert {:ok, %Event{source: :jetstream, type: :identity, cursor: 7, did: "did:plc:abc"}} =
             Jetstream.decode(~s({"kind":"identity","did":"did:plc:abc","time_us":7}))
  end

  test "decodes identity, account, and unknown event types" do
    assert {:ok, %Event{type: :identity}} =
             Jetstream.from_message(%{"kind" => "identity", "time_us" => 1})

    assert {:ok, %Event{type: :account}} =
             Jetstream.from_message(%{"kind" => "account", "time_us" => 2})

    assert {:ok, %Event{type: :unknown}} =
             Jetstream.from_message(%{"kind" => "new_kind"})
  end

  test "returns errors for invalid messages and malformed commits" do
    assert {:error, :invalid_message} = Jetstream.from_message(%{"did" => "did:plc:abc"})
    assert {:error, :invalid_commit} = Jetstream.from_message(%{"kind" => "commit"})
    assert {:error, _reason} = Jetstream.decode("not json")
  end

  test "builds URLs with repeated filters and cursor" do
    url =
      Jetstream.subscribe_url("wss://jetstream.example.com/", %{
        wanted_collections: ["app.bsky.feed.post", "app.bsky.graph.follow"],
        wanted_dids: ["did:plc:abc"],
        cursor: 123
      })

    assert url =~ "wss://jetstream.example.com/subscribe?"
    assert url =~ "wantedCollections=app.bsky.feed.post"
    assert url =~ "wantedCollections=app.bsky.graph.follow"
    assert url =~ "wantedDids=did%3Aplc%3Aabc"
    assert url =~ "cursor=123"
  end
end
