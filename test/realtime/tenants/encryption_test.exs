defmodule Realtime.Tenants.EncryptionTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Realtime.Api.Tenant
  alias Realtime.Crypto
  alias Realtime.FeatureFlags
  alias Realtime.Tenants.Encryption

  @flag "gcm_encryption_backfill"

  describe "cipher_for/1" do
    for write_gcm? <- [true, false], flag? <- [true, false] do
      expected = if write_gcm? and flag?, do: :gcm, else: :ecb

      test "is #{expected} with GCM writes #{write_gcm?} and the flag #{flag?}" do
        stub(Crypto, :write_gcm?, fn -> unquote(write_gcm?) end)
        stub(FeatureFlags, :enabled?, fn @flag, _tenant -> unquote(flag?) end)

        assert Encryption.cipher_for("tenant_1") == unquote(expected)
        assert Encryption.cipher_for(%Tenant{external_id: "tenant_1"}) == unquote(expected)
      end
    end

    test "is ecb without an external_id" do
      reject(&FeatureFlags.enabled?/2)

      assert Encryption.cipher_for(nil) == :ecb
      assert Encryption.cipher_for(%Tenant{external_id: nil}) == :ecb
    end
  end
end
