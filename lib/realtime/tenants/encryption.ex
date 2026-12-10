defmodule Realtime.Tenants.Encryption do
  @moduledoc """
  Per-tenant move of stored secrets from AES-128-ECB to AES-256-GCM.

  ## Choosing the cipher

  A tenant's writes use GCM when `DB_ENC_WRITE_GCM` is set, `DB_ENC_KEY_GCM` is configured and the
  `gcm_encryption_backfill` feature flag covers the tenant. Otherwise they use ECB. Both ciphers can
  always be read, so turning the flag off moves a tenant back to ECB on its next write, without a deploy.

  Create the `gcm_encryption_backfill` flag before enabling `DB_ENC_WRITE_GCM` in an environment.
  Without the flag every tenant is written with ECB.

  Turning GCM writes off does not move existing GCM values back to ECB. Keep `DB_ENC_KEY_GCM` set, with
  the same value on every node, as long as any stored value starts with `g1:`.

  ## How tenants move

    * Upserts through `Realtime.Api` encrypt new values with the tenant's cipher.
    * `Realtime.Tenants.EncryptionReconciler` re-encrypts values still on ECB when a tenant is loaded
      into the tenant cache.

  An upsert that sends the value already stored keeps the stored ciphertext. GCM produces a different
  ciphertext on every call, so re-encrypting would make each repeated upsert look like a secret change
  and disconnect the tenant's clients. Those values are moved by the reconciler instead.

  ## Tracking progress

  `gcm_migrated_at` is set once all of a tenant's encrypted values are on GCM, and cleared when any of
  them goes back to ECB. Tenants with a null `gcm_migrated_at` are the ones left to move, and the
  reconciler skips the rest. Upserts and the reconciler both decide it from the row they write, since
  the other one may have changed it after it was read.

  ## Removal

  This module, `Realtime.Tenants.EncryptionReconciler` and the ECB code in `Realtime.Crypto` are
  removed once no tenant is left on ECB.
  """

  alias Realtime.Api.Tenant
  alias Realtime.Crypto
  alias Realtime.FeatureFlags

  @flag "gcm_encryption_backfill"

  @doc """
  Returns the cipher for a tenant's next write.

  `:gcm` when GCM writes are enabled and the #{@flag} flag covers the tenant, `:ecb` otherwise.

  Given a `%Tenant{}`, the tenant's flag override is read from the struct. Given an external_id, it is
  read from the tenant cache, so it must not be called from that cache's fallback. A new tenant is not
  in the cache yet, so an override sent when creating it is ignored and the tenant starts on ECB until
  the reconciler moves it.
  """
  @spec cipher_for(Tenant.t() | binary() | nil) :: Crypto.cipher()
  def cipher_for(nil), do: :ecb
  def cipher_for(%Tenant{external_id: nil}), do: :ecb

  def cipher_for(tenant_or_id) do
    if Crypto.write_gcm?() and FeatureFlags.enabled?(@flag, tenant_or_id), do: :gcm, else: :ecb
  end
end
