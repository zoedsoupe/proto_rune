defmodule ProtoRune.MixProject do
  use Mix.Project

  @version "2.1.0"
  @source_url "https://github.com/zoedsoupe/proto_rune"

  def project do
    [
      app: :proto_rune,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: docs(),
      package: package(),
      description: description(),
      dialyzer: [
        plt_local_path: "priv/plts",
        ignore_warnings: ".dialyzerignore.exs",
        plt_add_apps: [:mix, :ex_unit]
      ],
      elixirc_paths: elixirc_paths(Mix.env())
    ]
  end

  # Fixtures stay out of elixirc_paths: compiling the repo.car script rewrote the committed fixture.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :inets, :ssl]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:finch, "~> 0.24", optional: true},
      {:mint, "~> 1.8"},
      {:mint_web_socket, "~> 1.0"},
      {:telemetry, "~> 1.4"},
      {:burnish, "~> 0.1", only: [:dev, :test], runtime: false},
      {:ex_doc, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp package do
    %{
      name: "proto_rune",
      licenses: ["MIT"],
      contributors: ["zoedsoupe"],
      links: %{
        "GitHub" => @source_url,
        "Docs" => "https://hexdocs.pm/proto_rune",
        "Sponsor" => "https://github.com/sponsors/zoedsoupe"
      },
      files: ~w[lib guides mix.exs README.md LICENSE]
    }
  end

  defp docs do
    guides = [
      "guides/authentication.md",
      "guides/posting-content.md",
      "guides/bot-development.md",
      "guides/repository-operations.md",
      "guides/xrpc.md",
      "guides/migration-v2.md"
    ]

    cheatsheets = [
      "guides/cheatsheets/bluesky.cheatmd"
    ]

    dev = ["README.md", "CONTRIBUTING.md", "LICENSE"]

    [
      main: "readme",
      extras: dev ++ guides ++ cheatsheets,
      groups_for_extras: [
        Guides: guides,
        Cheatsheets: cheatsheets,
        Development: dev
      ],
      groups_for_modules: [
        "Client & XRPC": [
          ProtoRune,
          ProtoRune.Client,
          ProtoRune.Client.Handler,
          ProtoRune.XRPC,
          ProtoRune.XRPC.Error,
          ProtoRune.HTTPClient,
          ProtoRune.HTTPClient.Adapter,
          ProtoRune.HTTPClient.Adapters.Httpc,
          ProtoRune.HTTPClient.Adapters.Finch,
          ProtoRune.HTTPClient.Adapters.PinnedMint,
          ProtoRune.HTTPClient.SSRF
        ],
        "Authentication & OAuth": [
          ProtoRune.Session,
          ProtoRune.Session.Store,
          ProtoRune.SessionManager,
          ProtoRune.Atproto.Session,
          ProtoRune.Atproto.OAuth,
          ProtoRune.Atproto.OAuth.Client,
          ProtoRune.Atproto.OAuth.Discovery,
          ProtoRune.Atproto.OAuth.Flow,
          ProtoRune.Atproto.OAuth.DPoP,
          ProtoRune.Atproto.OAuth.PKCE,
          ProtoRune.Atproto.OAuth.Session
        ],
        Identity: [
          ProtoRune.Atproto,
          ProtoRune.Atproto.Identity,
          ProtoRune.Atproto.Identity.DIDResolver,
          ProtoRune.Atproto.Identity.HandleResolver,
          ProtoRune.Atproto.Identity.SigningKey
        ],
        "Data Model & Repository": [
          ProtoRune.Atproto.Repo,
          ProtoRune.Atproto.Sync,
          ProtoRune.CAR,
          ProtoRune.CBOR,
          ProtoRune.CID,
          ProtoRune.Commit,
          ProtoRune.MST,
          ProtoRune.MST.Inversion,
          ProtoRune.Varint
        ],
        "Event Streams": [
          ProtoRune.Stream,
          ProtoRune.Stream.Event,
          ProtoRune.Stream.Firehose,
          ProtoRune.Stream.Jetstream,
          ProtoRune.Stream.Transport,
          ProtoRune.Stream.Transport.Mint
        ],
        Bluesky: [
          ProtoRune.Bsky,
          ProtoRune.Bsky.Post,
          ProtoRune.Bsky.Embed,
          ProtoRune.Bsky.Video,
          ProtoRune.Bsky.FeedGen,
          ProtoRune.RichText
        ],
        Bot: [
          ProtoRune.Bot,
          ProtoRune.Bot.Consumer,
          ProtoRune.Bot.Poller
        ]
      ]
    ]
  end

  defp description do
    """
    ATProtocol and Bluesky SDK and Bot framework for Elixir
    """
  end
end
