# Contributing to ProtoRune

## Development setup

1. Fork and clone the repository.
2. Install dependencies with mix deps.get.
3. Run the tests with mix test.

## Code organization

- lib/proto_rune.ex exposes top-level authentication and identity helpers.
- lib/proto_rune/client.ex configures service and request behavior.
- lib/proto_rune/xrpc.ex sends XRPC requests and decodes responses.
- lib/proto_rune/session/ defines session persistence contracts.
- lib/proto_rune/stream.ex and lib/proto_rune/stream/ implement event streams.
- lib/proto_rune/bot/ contains the bot Consumer and Poller.

## Code style

- Run mix format before committing.
- Keep functions focused and small.
- Document public functions with @doc and @moduledoc.
- Add typespecs to public functions where they clarify the contract.

## Testing

- Add tests for new behavior.
- Place tests in test/ to match the source layout.
- Run the test suite with mix test.
- Run mix dialyzer when the change affects types or interfaces.

## Pull requests

1. Create a branch from main.
2. Write a descriptive commit message.
3. Add tests for new behavior.
4. Update documentation when public behavior changes.
5. Include a description of the change in the pull request.

Pull requests should state their purpose, include relevant tests, pass CI checks, and follow the project style.

## Release process

1. Update the version.
2. Update CHANGELOG.md.
3. Create a GitHub release.
4. Publish the package to Hex.pm.

Open an issue or use the repository discussions for questions.
