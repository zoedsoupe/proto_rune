defmodule ProtoRune.Atproto.OAuth.PKCE do
  @moduledoc """
  Proof Key for Code Exchange (PKCE) helpers for the AT Protocol OAuth flow.

  Implements the S256 code challenge method from RFC 7636 using only
  `:crypto`. The code verifier is a high-entropy random string sent to the
  token endpoint, while the code challenge is its SHA-256 hash sent during
  the authorization request.

  See the [ATProto OAuth PKCE rules](https://atproto.com/specs/oauth#pkce).

  ## Invariants and wire format

  This module uses S256 only: the challenge is unpadded base64url of the
  SHA-256 digest of the verifier. `generate_verifier/0` starts with 32
  cryptographically secure random bytes and base64url-encodes them. The
  verifier is kept for the token exchange; the challenge is sent in the
  authorization request.

  ## Boundaries and failures

  These helpers do not store or transmit verifier material. They accept a
  binary verifier and return direct strings, not tagged error tuples. The
  caller must retain the generated verifier for the matching authorization
  transaction and send the matching S256 challenge.

  ## Example

      {verifier, challenge} = ProtoRune.Atproto.OAuth.PKCE.generate()
      ^challenge = ProtoRune.Atproto.OAuth.PKCE.challenge(verifier)
  """

  @verifier_bytes 32

  @doc """
  Generates a random code verifier.

  Returns a base64url-encoded string (without padding) derived from 32
  cryptographically secure random bytes.
  """
  @spec generate_verifier() :: String.t()
  def generate_verifier do
    @verifier_bytes
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Computes the S256 code challenge for a code verifier.

  ## Examples

      iex> PKCE.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
      "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
  """
  @spec challenge(String.t()) :: String.t()
  def challenge(verifier) when is_binary(verifier) do
    :sha256
    |> :crypto.hash(verifier)
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Generates a `{code_verifier, code_challenge}` pair.
  """
  @spec generate() :: {String.t(), String.t()}
  def generate do
    verifier = generate_verifier()
    {verifier, challenge(verifier)}
  end
end
