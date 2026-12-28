defmodule ProtoRune.Atproto.Identity.SigningKey do
  @moduledoc """
  Decodes and verifies the repository signing key advertised by an ATProto DID.

  ## 1. Protocol role

  Commit signatures are checked against the `#atproto` verification method
  in the repository's DID document. This module extracts that key and
  verifies the raw signature bytes. See
  [ATProto cryptography](https://atproto.com/specs/cryptography).

  ## 2. Invariants and wire format

  The multibase/multicodec key encoding used by `did:key` is also used in
  modern `Multikey` verification methods. This helper reads the method from
  the DID document; it does not resolve a `did:key` identifier itself.
  Modern `Multikey` methods use base58btc multibase (`z`) and a multicodec
  prefix followed by a compressed SEC1 public point. The secp256k1 codec
  value is `0xe7` (varint bytes `e7 01`); the P-256 codec value is `0x1200`
  (varint bytes `80 24`). The compressed point is decompressed to the
  uncompressed `04 || X || Y` form expected by OTP. Legacy verification
  methods carry an uncompressed point and name the curve in their `type`.

  ATProto signatures are fixed-width 64-byte `r || s` values. Signature
  producers should normalize `s` to the low-S representative (`s <= n / 2`,
  replacing `s` with `n - s` when needed) before emitting the wire value.
  `verify/4` converts the received pair to DER for `:crypto.verify/5`; it
  does not rewrite or enforce low-S values.

  ## 3. Boundaries and failures

  This module does not resolve a DID, fetch a DID document, or establish that
  the document is trusted. The caller must obtain a trusted document and
  check its identity against the commit. `from_did_doc/1` returns tagged
  errors for a missing key, unsupported multibase or key type, and invalid
  public-key shape. `verify/4` returns `false` for a signature with the wrong
  length or one that fails cryptographic verification.

  ## 4. Minimal example

      {:error, :missing_signing_key} =
        ProtoRune.Atproto.Identity.SigningKey.from_did_doc(%{})
  """

  # Extraction and use of the repo signing key advertised in a DID
  # document's `#atproto` verification method. Modern Multikey methods
  # are multibase (base58btc, `z` prefix) with a multicodec prefix:
  # 0x8024 for P-256, 0xe701 for secp256k1. Legacy methods carry the raw
  # uncompressed point and name the curve in their `type`. Shared by
  # ProtoRune.Commit (repo commits) and ProtoRune.Atproto.Identity
  # (verify_signature/3).

  @p256 <<0x80, 0x24>>
  @k256 <<0xE7, 0x01>>

  @legacy_p256 "EcdsaSecp256r1VerificationKey2019"
  @legacy_k256 "EcdsaSecp256k1VerificationKey2019"

  # Curve parameters for point decompression, needed because modern
  # Multikey methods advertise compressed 33-byte public keys while
  # :crypto.verify/5 wants an uncompressed point. Legacy methods arrive
  # uncompressed and pass through.
  @curves %{
    secp256r1: %{
      p: 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF,
      a: 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC,
      b: 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
    },
    secp256k1: %{
      p: 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F,
      a: 0,
      b: 7
    }
  }

  @doc """
  Returns the `{point, curve}` of the DID document's `#atproto` signing
  key, with the point uncompressed for `:crypto.verify/5`.

  Accepts both modern `Multikey` methods (multicodec-prefixed compressed
  key) and the legacy `EcdsaSecp256r1VerificationKey2019` /
  `EcdsaSecp256k1VerificationKey2019` methods (raw uncompressed key,
  curve carried by the `type`).
  """
  @spec from_did_doc(map()) :: {:ok, binary(), :secp256r1 | :secp256k1} | {:error, atom()}
  def from_did_doc(doc) when is_map(doc) do
    case get_key(doc, :verification_method) do
      methods when is_list(methods) -> extract_method(methods)
      _other -> {:error, :missing_signing_key}
    end
  end

  defp extract_method(methods) do
    with %{} = method <- Enum.find(methods, &atproto_method?/1) || :missing,
         multibase when is_binary(multibase) <-
           get_key(method, :public_key_multibase) || :missing,
         {:ok, bytes} <- decode_multibase(multibase),
         {:ok, key, curve} <- extract_key(method, bytes) do
      decompress(key, curve)
    else
      :missing -> {:error, :missing_signing_key}
      {:error, reason} -> {:error, reason}
    end
  end

  defp get_key(map, key) when is_map(map) do
    string_key = Atom.to_string(key)
    camel_key = camelize(string_key)

    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, camel_key) -> Map.get(map, camel_key)
      Map.has_key?(map, string_key) -> Map.get(map, string_key)
      true -> nil
    end
  end

  defp camelize(key) do
    [head | tail] = String.split(key, "_")
    head <> Enum.map_join(tail, &String.capitalize/1)
  end

  @doc """
  Verifies a raw 64-byte `r || s` ECDSA signature over `message`.
  """
  @spec verify(binary(), :secp256r1 | :secp256k1, binary(), binary()) :: boolean()
  def verify(point, curve, message, <<_::binary-64>> = sig) do
    :crypto.verify(:ecdsa, :sha256, message, der_signature(sig), [point, curve])
  end

  def verify(_point, _curve, _message, _sig), do: false

  defp atproto_method?(method) do
    case get_key(method, :id) do
      id when is_binary(id) -> String.ends_with?(id, "#atproto")
      _ -> false
    end
  end

  defp decode_multibase("z" <> encoded) do
    {:ok, base58_decode(encoded)}
  end

  defp decode_multibase(_other), do: {:error, :unsupported_multibase}

  # Modern Multikey methods carry a multicodec-prefixed compressed point.
  defp extract_key(method, bytes) do
    case get_key(method, :type) do
      "Multikey" -> split_codec(bytes)
      type when is_binary(type) -> legacy_key(type, bytes)
      _ -> {:error, :unsupported_key_type}
    end
  end

  # Legacy methods carry the uncompressed point itself; the `type` names
  # the curve.

  defp legacy_key(@legacy_p256, bytes), do: {:ok, bytes, :secp256r1}
  defp legacy_key(@legacy_k256, bytes), do: {:ok, bytes, :secp256k1}
  defp legacy_key(_type, _bytes), do: {:error, :unsupported_key_type}

  defp split_codec(<<@p256, key::binary>>), do: {:ok, key, :secp256r1}
  defp split_codec(<<@k256, key::binary>>), do: {:ok, key, :secp256k1}
  defp split_codec(_other), do: {:error, :unsupported_key_type}

  # y² = x³ + ax + b (mod p); both supported curves have p ≡ 3 (mod 4), so
  # y = rhs^((p+1)/4) mod p and the prefix byte selects the root's parity.
  # Legacy methods arrive uncompressed; the exact 65-byte shape (0x04 ||
  # X || Y) is what :crypto.verify/5 expects, anything else is invalid.
  defp decompress(<<0x04, _rest::binary-64>> = point, curve), do: {:ok, point, curve}

  defp decompress(<<prefix, x::unsigned-big-256>>, curve) when prefix in [0x02, 0x03] do
    %{p: p, a: a, b: b} = Map.fetch!(@curves, curve)
    rhs = Integer.mod(x * x * x + a * x + b, p)
    y = rhs |> :crypto.mod_pow(div(p + 1, 4), p) |> :binary.decode_unsigned()

    if rem(y, 2) == prefix - 0x02 do
      {:ok, <<0x04, x::unsigned-big-256, y::unsigned-big-256>>, curve}
    else
      {:ok, <<0x04, x::unsigned-big-256, p - y::unsigned-big-256>>, curve}
    end
  end

  defp decompress(_key, _curve), do: {:error, :invalid_public_key}

  # ATProto signatures are raw 64-byte r || s; :crypto.verify/5 expects DER.
  defp der_signature(<<r::binary-32, s::binary-32>>) do
    r_der = der_integer(r)
    s_der = der_integer(s)
    sequence = r_der <> s_der
    <<0x30, byte_size(sequence)>> <> sequence
  end

  defp der_integer(bytes) do
    int = bytes |> :binary.decode_unsigned() |> :binary.encode_unsigned()

    case int do
      <<high, _rest::binary>> when high >= 0x80 -> <<0x02, byte_size(int) + 1, 0x00>> <> int
      _other -> <<0x02, byte_size(int)>> <> int
    end
  end

  @base58_alphabet ~c"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

  defp base58_decode(string) do
    string
    |> String.to_charlist()
    |> Enum.reduce(0, fn char, acc ->
      acc * 58 + Enum.find_index(@base58_alphabet, &(&1 == char))
    end)
    |> :binary.encode_unsigned()
    |> restore_leading_zeros(string)
  end

  # Each leading '1' in base58 encodes a leading 0x00 byte that
  # encode_unsigned/1 drops.
  defp restore_leading_zeros(bytes, string) do
    zeros = String.length(string) - String.length(String.trim_leading(string, "1"))
    :binary.copy(<<0>>, zeros) <> bytes
  end
end
