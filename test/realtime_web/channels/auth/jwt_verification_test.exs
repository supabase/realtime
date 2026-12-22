defmodule RealtimeWeb.JwtVerificationTest do
  # async: false due to mock usage and changing application env
  use Realtime.DataCase, async: false
  use Mimic

  alias RealtimeWeb.JwtVerification
  alias RealtimeWeb.JwtVerification.Config
  alias RealtimeWeb.Joken.CurrentTime.Mock

  @jwt_secret "secret"
  @alg "HS256"

  setup_all do
    Application.put_env(:realtime, :jwt_secret, @jwt_secret)
    Application.put_env(:realtime, :jwt_claim_validators, %{})
    :ok
  end

  setup do
    start_supervised(Mock)

    # Route Joken's current_time/0 through the Mock so Mock.freeze/0 actually
    # controls the clock the code under test sees. Without this the mock is a
    # no-op and exp/iat assertions flake on second boundaries.
    previous_adapter = Application.get_env(:joken, :current_time_adapter)
    Application.put_env(:joken, :current_time_adapter, Mock)

    on_exit(fn ->
      Application.put_env(:realtime, :jwt_claim_validators, %{})

      if previous_adapter do
        Application.put_env(:joken, :current_time_adapter, previous_adapter)
      else
        Application.delete_env(:joken, :current_time_adapter)
      end
    end)

    :ok
  end

  describe "verify/3" do
    test "when token is not a string" do
      assert {:error, :not_a_string} = JwtVerification.verify([], @jwt_secret, nil)
    end

    test "when token is a badly formatted string fails" do
      invalid_token = "bad_token"

      assert {:error, :token_malformed} =
               JwtVerification.verify(invalid_token, @jwt_secret, nil)
    end

    test "when token has invalid format fails" do
      invalid_token = Base.encode64("{}")

      assert {:error, :token_malformed} =
               JwtVerification.verify(invalid_token, @jwt_secret, nil)
    end

    test "when token header is not a map" do
      invalid_token =
        Base.encode64("[]") <> "." <> Base.encode64("{}") <> "." <> Base.encode64("<<\"sig\">>")

      assert {:error, _reason} = JwtVerification.verify(invalid_token, @jwt_secret, nil)
    end

    test "when token claims is not a map" do
      invalid_token =
        Base.encode64("{}") <> "." <> Base.encode64("[]") <> "." <> Base.encode64("<<\"sig\">>")

      assert {:error, _reason} = JwtVerification.verify(invalid_token, @jwt_secret, nil)
    end

    test "when token header does not have kid or alg" do
      invalid_token =
        Base.encode64(~s[{"kid": "mykid123"}]) <>
          "." <> Base.encode64("{}") <> "." <> Base.encode64(~s[<<"sig">>])

      assert {:error, _reason} = JwtVerification.verify(invalid_token, @jwt_secret, nil)

      invalid_token =
        Base.encode64(~s[{"alg": "HS256"}]) <>
          "." <> Base.encode64("{}") <> "." <> Base.encode64(~s[<<"sig">>])

      assert {:error, _reason} = JwtVerification.verify(invalid_token, @jwt_secret, nil)
    end

    test "when token header alg is not allowed" do
      invalid_token =
        Base.encode64(~s[{"alg": "ZZ999"}]) <>
          "." <> Base.encode64("{}") <> "." <> Base.encode64(~s[<<"sig">>])

      assert {:error, _reason} = JwtVerification.verify(invalid_token, @jwt_secret, nil)
    end

    test "when token is valid and alg is HS256" do
      signer = Joken.Signer.create("HS256", @jwt_secret)

      token = Joken.generate_and_sign!(%{}, %{}, signer)

      assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "when token is valid and alg is HS384" do
      signer = Joken.Signer.create("HS384", @jwt_secret)

      token = Joken.generate_and_sign!(%{}, %{}, signer)

      assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "when token is valid and alg is HS512" do
      signer = Joken.Signer.create("HS512", @jwt_secret)

      token = Joken.generate_and_sign!(%{}, %{}, signer)

      assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "when token has expired we return current time as the message so we can use it in expiration calculations" do
      signer = Joken.Signer.create(@alg, @jwt_secret)

      current_time = 1_610_086_801
      Mock.freeze(current_time)

      token =
        Joken.generate_and_sign!(
          %{"exp" => %Joken.Claim{generate: fn -> current_time end}},
          %{},
          signer
        )

      assert {:error, [message: current_time, claim: "exp", claim_val: 1_610_086_801]} =
               JwtVerification.verify(token, @jwt_secret, nil)

      assert is_integer(current_time)

      token =
        Joken.generate_and_sign!(
          %{"exp" => %Joken.Claim{generate: fn -> current_time - 1 end}},
          %{},
          signer
        )

      assert {:error, [message: current_time, claim: "exp", claim_val: _]} =
               JwtVerification.verify(token, @jwt_secret, nil)

      assert is_integer(current_time)
    end

    test "validates decimal expiration at the same precision as the returned claim" do
      signer = Joken.Signer.create(@alg, @jwt_secret)
      now = 1_610_086_801
      Mock.freeze(now)

      exp = now + 0.25
      token = Joken.generate_and_sign!(%{}, %{"exp" => exp}, signer)
      assert {:error, [message: ^now, claim: "exp", claim_val: ^exp]} = JwtVerification.verify(token, @jwt_secret, nil)

      token = Joken.generate_and_sign!(%{}, %{"exp" => now + 0.75}, signer)
      assert {:ok, %{"exp" => 1_610_086_802}} = JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "when token has not expired" do
      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()

      token =
        Joken.generate_and_sign!(
          %{
            "exp" => %Joken.Claim{generate: fn -> current_time + 1 end}
          },
          %{},
          signer
        )

      assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "rejects token with expired exp encoded as a string" do
      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()
      claim_val = to_string(current_time - 60)

      token =
        Joken.generate_and_sign!(
          %{"exp" => %Joken.Claim{generate: fn -> claim_val end}},
          %{},
          signer
        )

      assert {:error, [message: ^current_time, claim: "exp", claim_val: ^claim_val]} =
               JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "rejects token with future exp encoded as a string" do
      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()
      claim_val = to_string(current_time + 1000)

      token =
        Joken.generate_and_sign!(
          %{"exp" => %Joken.Claim{generate: fn -> claim_val end}},
          %{},
          signer
        )

      assert {:error, [message: ^current_time, claim: "exp", claim_val: ^claim_val]} =
               JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "rejects token with iat encoded as a string" do
      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()
      claim_val = to_string(current_time)

      token =
        Joken.generate_and_sign!(
          %{
            "exp" => %Joken.Claim{generate: fn -> current_time + 1000 end},
            "iat" => %Joken.Claim{generate: fn -> claim_val end}
          },
          %{},
          signer
        )

      assert {:error, [message: "Invalid token", claim: "iat", claim_val: ^claim_val]} =
               JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "accepts token with numeric exp and iat" do
      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()

      token =
        Joken.generate_and_sign!(
          %{
            "exp" => %Joken.Claim{generate: fn -> current_time + 1000 end},
            "iat" => %Joken.Claim{generate: fn -> current_time end}
          },
          %{},
          signer
        )

      assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "accepts token with exp but without iat" do
      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()

      token =
        Joken.generate_and_sign!(
          %{"exp" => %Joken.Claim{generate: fn -> current_time + 1000 end}},
          %{},
          signer
        )

      assert {:ok, claims} = JwtVerification.verify(token, @jwt_secret, nil)
      refute Map.has_key?(claims, "iat")
    end

    test "when token claims match expected claims from :jwt_claim_validators config" do
      Application.put_env(:realtime, :jwt_claim_validators, %{
        "iss" => "Tester",
        "aud" => "www.test.com"
      })

      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()

      token =
        Joken.generate_and_sign!(
          %{
            "exp" => %Joken.Claim{generate: fn -> current_time + 1 end},
            "iss" => %Joken.Claim{generate: fn -> "Tester" end},
            "aud" => %Joken.Claim{generate: fn -> "www.test.com" end},
            "sub" => %Joken.Claim{generate: fn -> "tester@test.com" end}
          },
          %{},
          signer
        )

      assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "when token claims do not match expected claims from :jwt_claim_validators config" do
      Application.put_env(:realtime, :jwt_claim_validators, %{
        "iss" => "Issuer",
        "aud" => "www.test.com"
      })

      signer = Joken.Signer.create(@alg, @jwt_secret)

      Mock.freeze()
      current_time = Mock.current_time()

      token =
        Joken.generate_and_sign!(
          %{
            "exp" => %Joken.Claim{generate: fn -> current_time + 1 end},
            "iss" => %Joken.Claim{generate: fn -> "Tester" end},
            "aud" => %Joken.Claim{generate: fn -> "www.test.com" end},
            "sub" => %Joken.Claim{generate: fn -> "tester@test.com" end}
          },
          %{},
          signer
        )

      assert {:error, [message: "Invalid token", claim: "iss", claim_val: "Tester"]} =
               JwtVerification.verify(token, @jwt_secret, nil)
    end

    test "using RS256 JWK" do
      jwks = %{
        "keys" => [
          %{
            "kty" => "RSA",
            "n" =>
              "6r1mKwCalvJ0NyThyQkBr5huFILwwhXcxtsdlw-WybNz4avzODQwLFkA-b2fnnfdFgualV2NdcvoJSo1bzVGCWWqwWKWdTQKFjtcjAIC4FnhOv5ynNF9Ub-11ORDd1aiq_4XKNA4GaS1HqBekVDAAvJYy99Jz0CkLx4NU_VrS0U9sOQzUAhy2MwZCx2kZ3SWKEMjjEIkbvIb22IdRTyuFsAndKGpyzhw-MalnU5P2hOig-QApNBc0WJtTHTAa4PLQ6v_5jNc5PzCwP8jGK9SlrSF-GOnx9BVBX9t-AIDp-BviKbtY7y-pku6-f7HSiS2T3iAJkHXPm9E_NwwhWzMJQ",
            "e" => "AQAB",
            "kid" => "key-id-1"
          }
        ]
      }

      token =
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDc1NjUsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MTE2NX0.zUeoZrWK1efAc4q9y978_9qkhdXktdjf5H8O9Rw0SHcPaXW8OBcuNR2huRrgORvqFx6_sHn6nCJaWkZGzO-f8wskMD7Z4INq2JUypr6nASie3Qu2lLyeY3WTInaXNAKH-oqlfTLRskbz8zkIxOj2bBJiN9ceQLkJU-c92ndiuiG5D1jyQrGsvRdFem_cemp0yOoEaC0XWdjeV6C_UD-34GIyv3o8H4HZg1GcCiyNnAfDmLAcTOQPmqkwsRDQb-pm5O3HwpQt9WHOB6i1vzf-nmIGyCRA7STPdALK16-aiAyT4SJRxM5WN3iK8yitH7g4JETb9WocBbwIM_zfNnUI5w"

      # Check that the signature is valid even though time may be off.
      assert JwtVerification.verify(token, @jwt_secret, jwks) != {:error, :signature_error}
    end

    test "using RS256 JWK but wrong signature" do
      jwks = %{
        "keys" => [
          %{
            "kty" => "RSA",
            "n" =>
              "6r1mKwCalvJ0NyThyQkBr5huFILwwhXcxtsdlw-WybNz4avzODQwLFkA-b2fnnfdFgualV2NdcvoJSo1bzVGCWWqwWKWdTQKFjtcjAIC4FnhOv5ynNF9Ub-11ORDd1aiq_4XKNA4GaS1HqBekVDAAvJYy99Jz0CkLx4NU_VrS0U9sOQzUAhy2MwZCx2kZ3SWKEMjjEIkbvIb22IdRTyuFsAndKGpyzhw-MalnU5P2hOig-QApNBc0WJtTHTAa4PLQ6v_5jNc5PzCwP8jGK9SlrSF-GOnx9BVBX9t-AIDp-BviKbtY7y-pku6-f7HSiS2T3iAJkHXPm9E_NwwhWzMJQ",
            "e" => "AQAB",
            "kid" => "key-id-1"
          }
        ]
      }

      token =
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDc1NjUsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MTE2NX0.zUeoZrWK1efAc4q9y978_9qkhdXktdjf5H8O9Rw0SHcPaXW8OBcuNR2huRrgORvqFx6_sHn6nCJaWkZGzO-f8wskMD7Z4INq2JUypr6nASie3Qu2lLyeY3WTInaXNAKH-oqlfTLRskbz8zkIxOj2bBJiN9ceQLkJU-c92ndiuiG5D1jyQrGsvRdFem_cemp0yOoEaC0XWdjeV6C_UD-34GIyv3o8H4HZg1GcCiyNnAfDmLAcTOQPmqkwsRDQb-pm5O3HwpQt9WHOB6i1vzf-nmIGyCRA7STPdALK16-aiAyT4SJRxM5WN3iK8yitH7g4JETb9WocBbwIM_zfnnUI5w"

      assert JwtVerification.verify(token, @jwt_secret, jwks) == {:error, :signature_error}
    end

    test "using ES256 JWK" do
      jwks = %{
        "keys" => [
          %{
            "kty" => "EC",
            "x" => "iX_niXPSL2nW-9IyCELzyceAtuE3B98pWML5tQGACD4",
            "y" => "kT02DoLhXx6gtpkbrN8XwQ2wtzE6cDBaqlWgVXIeqV0",
            "crv" => "P-256",
            "d" => "FBVYnsYA2C3FTggEwV8kCRMo4FLl220_cWY2RdXyb_8",
            "kid" => "key-id-1"
          }
        ]
      }

      token =
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDk2NTcsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MzI1N30.IIQBuEiSnZacGMqiqsrLAeRGOjIaB4F3x1gnLN5zvhFryJ-6tdgu96lFv5HUF13IL2UfHWad0OuvoDt4DEHRxw"

      # Check that the signature is valid even though time may be off.
      assert {:error, [message: _, claim: "exp", claim_val: _]} = JwtVerification.verify(token, @jwt_secret, jwks)
    end

    test "using ES256 JWK with wrong signature" do
      jwks = %{
        "keys" => [
          %{
            "kty" => "EC",
            "x" => "iX_niXPSL2nW-9IyCELzyceAtuE3B98pWML5tQGACD4",
            "y" => "kT02DoLhXx6gtpkbrN8XwQ2wtzE6cDBaqlWgVXIeqV0",
            "crv" => "P-256",
            "d" => "FBVYnsYA2C3FTggEwV8kCRMo4FLl220_cWY2RdXyb_8",
            "kid" => "key-id-1"
          }
        ]
      }

      token =
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDk2NTcsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MzI1N30.IIQBuEiSnZacGMqiqsrLAeRGOjIaB4F3x1gnLN5zvhFryJ-6tdgu96lFv5HUF13IL2UfHWad0OuvoDt4DEHrxw"

      assert JwtVerification.verify(token, @jwt_secret, jwks) == {:error, :signature_error}
    end

    test "using HS256 JWK" do
      jwks = %{
        "keys" => [
          %{
            "alg" => "HS256",
            "k" =>
              "WWpiUEVXK2I4dVM1djkzMS9TWTNmb2RtcUtiZVh3NnBHS0JaS1JDMGpaODdhVHpaZ3N0Ly9yMG0wU1M4Z1U4OFE0aGdwclBMMzVRRU5ya253TWxhUlE9PQ",
            "key_ops" => ["verify"],
            "kid" => "4FcGwlBxkBV1bSZw",
            "kty" => "oct"
          }
        ]
      }

      token =
        "eyJhbGciOiJIUzI1NiIsImtpZCI6IjRGY0d3bEJ4a0JWMWJTWnciLCJ0eXAiOiJKV1QifQ.eyJpc3MiOiJodHRwczovL2hqbmRnYWdpZGlwY3RxdXFxeXloLnN1cGFiYXNlLmNvL2F1dGgvdjEiLCJzdWIiOiJmZjA0NjVlMy1lZjk3LTRkYjItOWE1Zi0zZDI4Y2YxODE0MmYiLCJhdWQiOiJhdXRoZW50aWNhdGVkIiwiZXhwIjoxNzUyODA4NjE4LCJpYXQiOjE3NTI4MDUwMTgsImVtYWlsIjoiY2hhdEBlZHVhcmRvLmd1cmdlbC5tZSIsInBob25lIjoiIiwiYXBwX21ldGFkYXRhIjp7InByb3ZpZGVyIjoiZW1haWwiLCJwcm92aWRlcnMiOlsiZW1haWwiXX0sInVzZXJfbWV0YWRhdGEiOnsiZW1haWwiOiJjaGF0QGVkdWFyZG8uZ3VyZ2VsLm1lIiwiZW1haWxfdmVyaWZpZWQiOnRydWUsInBob25lX3ZlcmlmaWVkIjpmYWxzZSwic3ViIjoiZmYwNDY1ZTMtZWY5Ny00ZGIyLTlhNWYtM2QyOGNmMTgxNDJmIn0sInJvbGUiOiJhdXRoZW50aWNhdGVkIiwiYWFsIjoiYWFsMSIsImFtciI6W3sibWV0aG9kIjoicGFzc3dvcmQiLCJ0aW1lc3RhbXAiOjE3NTI4MDUwMTh9XSwic2Vzc2lvbl9pZCI6IjA2MDJkYWM0LWMwMjctNGIwNi1hZDM5LTMzN2ViMTZlODdlNSIsImlzX2Fub255bW91cyI6ZmFsc2V9.SnGzRjLfHPtT64kXYEQVBLKizCl76LqEPILyAPxoDwk"

      # Check that the signature is valid even though time may be off.
      assert {:error, [message: _, claim: "exp", claim_val: _]} = JwtVerification.verify(token, @jwt_secret, jwks)
    end

    test "using JWT without typ header parameter" do
      jwks = %{
        "keys" => [
          %{
            "alg" => "RS256",
            "e" => "AQAB",
            "kid" => "sso_oidc_key_pair_01K20X7J43ZV31EKZMG7X3KW7K",
            "kty" => "RSA",
            "n" =>
              "uyc8QVrMjJTZEZoGNIJrugvf6j3iZ2Uz2IEgFuHCeC5AbM4BwZ4V1JshcW2CRs8uAmEdnH_-jiibayGmoND7OLziZJZsLir_8_kZSc5jjJ-IVFMzB1XXKze44HB3IOpcaPW1IOx0NfSI6-xOFinX7yApTZxXxmLFMEXtOWVsY_MPMrjThfvCSqesDGLRGKCn_DA4Hhaixf4NG-etGUOiavHNpqfREM7td-9caWpIyo7acWcgfYyhkxZbuYRINje1V66HWIdzzZ8uhfLXm-85LZdaWn9J83OHh3TEQW2SIAfHSNZkwXu6h5ndd_ciWxTWuvU3yjWkS-k4C8dXB--bZQ",
            "use" => "sig",
            "x5t#S256" => "HmlJQWnNuujjOdcRTCu5amk1pttdFRMBR7Rl4zplobA"
          }
        ]
      }

      token =
        "eyJhbGciOiJSUzI1NiIsImtpZCI6InNzb19vaWRjX2tleV9wYWlyXzAxSzIwWDdKNDNaVjMxRUtaTUc3WDNLVzdLIn0.eyJyb2xlIjoiYXV0aGVudGljYXRlZCIsImlzcyI6Imh0dHBzOi8vYXBpLndvcmtvcy5jb20vdXNlcl9tYW5hZ2VtZW50L2NsaWVudF8wMUsyMFg3SkNROVg1NDVXUzgwUVpQQTNGUSIsInN1YiI6InVzZXJfMDFLMjBYR1g3SkU1M1JNVEIzRjE0SEFUNTkiLCJzaWQiOiJzZXNzaW9uXzAxSzIwWEdYQVhINjhLMkI0VjcwWko3VzlZIiwianRpIjoiMDFLMjEyUzNLMEpXQ0U3Wk1URVk0RVM4UTYiLCJleHAiOjE3NTQ1MzA5MTQsImlhdCI6MTc1NDUzMDYxNH0.kt-zlPxaLVDMU9iAWCYvi3dtm9HzYponaX5E4lsS2k5F469obf4i9FyLDeXsaPyAN9V3DaAjUwys9lDyjiPsE7y1s2tFE1g9LU4goJbwinkoklUYrTmVVZcY4lkVEQSZZGwmkwgIsqKsdwTlYMzVjejsAk25Foq-FhGdsyoju21sU5S4fZPC-n8Rl8wBwD5rOPFWVHxk3z4z37585LDHhADyq1S17WxLJobfEgK_TeAlwXa2bK14vutVPpuL-qAn8nX8b6aqBoHtvRbfqsi2s72bA1S31rTgT2hgD5hqbn_g0rVmMJXt2u1zl4XDBzUj_c3lxNncUf1MgsVOHrbYRw"

      assert {:error, [message: _, claim: "exp", claim_val: _]} = JwtVerification.verify(token, @jwt_secret, jwks)
    end

    test "using HS256 JWK with wrong signature" do
      jwks = %{
        "keys" => [
          %{
            "alg" => "HS256",
            "k" =>
              "WWpiUEVXK2I4dVM1djkzMS9TWTNmb2RtcUtiZVh3NnBHS0JaS1JDMGpaODdhVHpaZ3N0Ly9yMG0wU1M4Z1U4OFE0aGdwclBMMzVRRU5ya253TWxhUlE9PQ",
            "key_ops" => ["verify"],
            "kid" => "4FcGwlBxkBV1bSZw",
            "kty" => "oct"
          }
        ]
      }

      token =
        "eyJhbGciOiJIUzI1NiIsImtpZCI6IjRGY0d3bEJ4a0JWMWJTWnciLCJ0eXAiOiJKV1QifQ.eyJpc3MiOiJodHRwczovL2hqbmRnYWdpZGlwY3RxdXFxeXloLnN1cGFiYXNlLmNvL2F1dGgvdjEiLCJzdWIiOiJmZjA0NjVlMy1lZjk3LTRkYjItOWE1Zi0zZDI4Y2YxODE0MmYiLCJhdWQiOiJhdXRoZW50aWNhdGVkIiwiZXhwIjoxNzUyODA4NjE4LCJpYXQiOjE3NTI4MDUwMTgsImVtYWlsIjoiY2hhdEBlZHVhcmRvLmd1cmdlbC5tZSIsInBob25lIjoiIiwiYXBwX21ldGFkYXRhIjp7InByb3ZpZGVyIjoiZW1haWwiLCJwcm92aWRlcnMiOlsiZW1haWwiXX0sInVzZXJfbWV0YWRhdGEiOnsiZW1haWwiOiJjaGF0QGVkdWFyZG8uZ3VyZ2VsLm1lIiwiZW1haWxfdmVyaWZpZWQiOnRydWUsInBob25lX3ZlcmlmaWVkIjpmYWxzZSwic3ViIjoiZmYwNDY1ZTMtZWY5Ny00ZGIyLTlhNWYtM2QyOGNmMTgxNDJmIn0sInJvbGUiOiJhdXRoZW50aWNhdGVkIiwiYWFsIjoiYWFsMSIsImFtciI6W3sibWV0aG9kIjoicGFzc3dvcmQiLCJ0aW1lc3RhbXAiOjE3NTI4MDUwMTh9XSwic2Vzc2lvbl9pZCI6IjA2MDJkYWM0LWMwMjctNGIwNi1hZDM5LTMzN2ViMTZlODdlNSIsImlzX2Fub255bW91cyI6ZmFsc2V9.SnGzRjLfHPtT64kXYEQVBLKizCl76LqEPILyApxoDwk"

      assert JwtVerification.verify(token, @jwt_secret, jwks) == {:error, :signature_error}
    end

    test "returns error when no matching JWK is found for RSA algorithm" do
      # Replace with a valid JWT structure
      token =
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDc1NjUsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MTE2NX0.zUeoZrWK1efAc4q9y978_9qkhdXktdjf5H8O9Rw0SHcPaXW8OBcuNR2huRrgORvqFx6_sHn6nCJaWkZGzO-f8wskMD7Z4INq2JUypr6nASie3Qu2lLyeY3WTInaXNAKH-oqlfTLRskbz8zkIxOj2bBJiN9ceQLkJU-c92ndiuiG5D1jyQrGsvRdFem_cemp0yOoEaC0XWdjeV6C_UD-34GIyv3o8H4HZg1GcCiyNnAfDmLAcTOQPmqkwsRDQb-pm5O3HwpQt9WHOB6i1vzf-nmIGyCRA7STPdALK16-aiAyT4SJRxM5WN3iK8yitH7g4JETb9WocBbwIM_zfNnUI5w"

      jwt_secret = "secret"
      jwks = %{"keys" => [%{"kty" => "RSA", "kid" => "some_other_kid"}]}

      assert {:error, {:error_generating_signer, "key-id-1"}} = JwtVerification.verify(token, jwt_secret, jwks)
    end

    test "returns error when no matching JWK is found for EC algorithm" do
      # Replace with a valid JWT structure
      token =
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDc1NjUsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MTE2NX0.zUeoZrWK1efAc4q9y978_9qkhdXktdjf5H8O9Rw0SHcPaXW8OBcuNR2huRrgORvqFx6_sHn6nCJaWkZGzO-f8wskMD7Z4INq2JUypr6nASie3Qu2lLyeY3WTInaXNAKH-oqlfTLRskbz8zkIxOj2bBJiN9ceQLkJU-c92ndiuiG5D1jyQrGsvRdFem_cemp0yOoEaC0XWdjeV6C_UD-34GIyv3o8H4HZg1GcCiyNnAfDmLAcTOQPmqkwsRDQb-pm5O3HwpQt9WHOB6i1vzf-nmIGyCRA7STPdALK16-aiAyT4SJRxM5WN3iK8yitH7g4JETb9WocBbwIM_zfNnUI5w"

      jwt_secret = "secret"
      jwks = %{"keys" => [%{"kty" => "EC", "kid" => "some_other_kid"}]}

      assert {:error, {:error_generating_signer, "key-id-1"}} = JwtVerification.verify(token, jwt_secret, jwks)
    end

    test "returns error when no matching JWK is found for OKP algorithm" do
      # Replace with a valid JWT structure
      token =
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDc1NjUsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MTE2NX0.zUeoZrWK1efAc4q9y978_9qkhdXktdjf5H8O9Rw0SHcPaXW8OBcuNR2huRrgORvqFx6_sHn6nCJaWkZGzO-f8wskMD7Z4INq2JUypr6nASie3Qu2lLyeY3WTInaXNAKH-oqlfTLRskbz8zkIxOj2bBJiN9ceQLkJU-c92ndiuiG5D1jyQrGsvRdFem_cemp0yOoEaC0XWdjeV6C_UD-34GIyv3o8H4HZg1GcCiyNnAfDmLAcTOQPmqkwsRDQb-pm5O3HwpQt9WHOB6i1vzf-nmIGyCRA7STPdALK16-aiAyT4SJRxM5WN3iK8yitH7g4JETb9WocBbwIM_zfNnUI5w"

      jwt_secret = "secret"
      jwks = %{"keys" => [%{"kty" => "OKP", "kid" => "some_other_kid"}]}

      assert {:error, {:error_generating_signer, "key-id-1"}} = JwtVerification.verify(token, jwt_secret, jwks)
    end

    test "returns error without kid when the header has no kid" do
      header = Base.url_encode64(Jason.encode!(%{"alg" => "RS256", "typ" => "JWT"}), padding: false)
      claims = Base.url_encode64(Jason.encode!(%{"exp" => 9_999_999_999}), padding: false)
      token = "#{header}.#{claims}.signature"

      jwks = %{"keys" => [%{"kty" => "RSA", "kid" => "some_kid"}]}

      assert {:error, :error_generating_signer} = JwtVerification.verify(token, "secret", jwks)
    end

    test "using EdDSA(Ed25519) JWK" do
      jwks = %{
        "keys" => [
          %{
            "kty" => "OKP",
            "crv" => "Ed25519",
            "x" => "hR5rgn8NeZtkO6c5zBqQWFskBWnkBGa8c1Noa1L7FRw",
            "d" => "B760w5vOLrntFkIfGZRy7di_WPIYymxTjxufHiuHY0g",
            "kid" => "key-id-1"
          }
        ]
      }

      token =
        "eyJhbGciOiJFZERTQSIsImtpZCI6ImtleS1pZC0xIiwidHlwIjoiSldUIn0.eyJleHAiOjE3MTIwNTMyNTcsImlhdCI6MTcxMjA0OTY1Nywicm9sZSI6ImF1dGhlbnRpY2F0ZWQiLCJzdWIiOiJ1c2VyLWlkIn0.aPgmoz7qHith4CA-T-hazSA375EHTkGQ2o1cjrKd8AkdB22OXy35fsHwjjnNzdQGpkVIaIq0ydLjCtVC7BOCDA"

      # Check that the signature is valid even though time may be off.
      assert {:error, [message: _, claim: "exp", claim_val: _]} = JwtVerification.verify(token, @jwt_secret, jwks)
    end

    test "using EdDSA(Ed25519) JWK with wrong signature" do
      jwks = %{
        "keys" => [
          %{
            "kty" => "OKP",
            "crv" => "Ed25519",
            "x" => "hR5rgn8NeZtkO6c5zBqQWFskBWnkBGa8c1Noa1L7FRw",
            "d" => "B760w5vOLrntFkIfGZRy7di_WPIYymxTjxufHiuHY0g",
            "kid" => "key-id-1"
          }
        ]
      }

      token =
        "eyJhbGciOiJFZERTQSIsImtpZCI6ImtleS1pZC0xIiwidHlwIjoiSldUIn0.eyJleHAiOjE3MTIwNTMyNTcsImlhdCI6MTcxMjA0OTY1Nywicm9sZSI6ImF1dGhlbnRpY2F0ZWQiLCJzdWIiOiJ1c2VyLWlkIn0.aPgmoz7qHith4CA-T-hazSA375EHTkGQ2o1cjrKd8AkdB22OXy35fsHwjjnNzdQGpkVIaIq0ydLjCtVC7BOCDQ"

      assert JwtVerification.verify(token, @jwt_secret, jwks) == {:error, :signature_error}
    end

    test "returns error for an EdDSA alg whose JWK has no supported curve" do
      jwk = %{"kty" => "OKP", "crv" => "X25519", "kid" => "ed-key-1"}
      header = Base.url_encode64(Jason.encode!(%{"alg" => "EdDSA", "kid" => "ed-key-1"}), padding: false)
      claims = Base.url_encode64(Jason.encode!(%{"exp" => 9_999_999_999}), padding: false)
      token = "#{header}.#{claims}.signature"

      assert {:error, _} = JwtVerification.verify(token, @jwt_secret, %{"keys" => [jwk]})
    end

    test "returns error for unsupported algorithm with kid and jwks" do
      header = Base.url_encode64(Jason.encode!(%{"alg" => "PS256", "kid" => "key-1"}), padding: false)
      claims = Base.url_encode64(Jason.encode!(%{"exp" => 9_999_999_999}), padding: false)
      token = "#{header}.#{claims}.signature"

      jwks = %{"keys" => [%{"kty" => "RSA", "kid" => "key-1"}]}

      assert {:error, _} = JwtVerification.verify(token, @jwt_secret, jwks)
    end

    test "falls back to jwt_secret when HS256 kid has no matching JWK" do
      Mock.freeze()
      current_time = Mock.current_time()

      signer = Joken.Signer.create("HS256", @jwt_secret)

      token =
        Joken.generate_and_sign!(
          %{"exp" => %Joken.Claim{generate: fn -> current_time + 100 end}},
          %{},
          signer
        )

      jwks = %{"keys" => [%{"kty" => "oct", "kid" => "wrong-kid"}]}

      assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, jwks)
    end

    test "returns error for HS256 when there is no jwt_secret" do
      header = Base.url_encode64(Jason.encode!(%{"alg" => "HS256"}), padding: false)
      claims = Base.url_encode64(Jason.encode!(%{"exp" => 9_999_999_999}), padding: false)
      token = "#{header}.#{claims}.signature"

      assert {:error, :error_generating_signer} = JwtVerification.verify(token, nil, nil)
    end

    test "returns error when HS256 kid has no matching JWK and there is no jwt_secret" do
      header = Base.url_encode64(Jason.encode!(%{"alg" => "HS256", "kid" => "key-1"}), padding: false)
      claims = Base.url_encode64(Jason.encode!(%{"exp" => 9_999_999_999}), padding: false)
      token = "#{header}.#{claims}.signature"

      jwks = %{"keys" => [%{"kty" => "oct", "kid" => "wrong-kid"}]}

      assert {:error, {:error_generating_signer, "key-1"}} = JwtVerification.verify(token, nil, jwks)
    end

    test "verifies HS256 against a matching oct JWK when there is no jwt_secret" do
      Mock.freeze()
      current_time = Mock.current_time()

      secret = "jwks-only-secret"
      signer = Joken.Signer.create("HS256", secret, %{"kid" => "jwks-key"})

      token =
        Joken.generate_and_sign!(
          %{"exp" => %Joken.Claim{generate: fn -> current_time + 100 end}},
          %{},
          signer
        )

      jwks = %{
        "keys" => [%{"kty" => "oct", "kid" => "jwks-key", "k" => Base.url_encode64(secret, padding: false)}]
      }

      assert {:ok, _claims} = JwtVerification.verify(token, nil, jwks)
    end
  end

  describe "verify/3 with :jwt_denied_algorithms" do
    @ed25519_jwks %{
      "keys" => [
        %{
          "kty" => "OKP",
          "crv" => "Ed25519",
          "x" => "hR5rgn8NeZtkO6c5zBqQWFskBWnkBGa8c1Noa1L7FRw",
          "d" => "B760w5vOLrntFkIfGZRy7di_WPIYymxTjxufHiuHY0g",
          "kid" => "key-id-1"
        }
      ]
    }

    # alg EdDSA, kid key-id-1, signed with the Ed25519 key above
    @eddsa_token "eyJhbGciOiJFZERTQSIsImtpZCI6ImtleS1pZC0xIiwidHlwIjoiSldUIn0.eyJleHAiOjE3MTIwNTMyNTcsImlhdCI6MTcxMjA0OTY1Nywicm9sZSI6ImF1dGhlbnRpY2F0ZWQiLCJzdWIiOiJ1c2VyLWlkIn0.aPgmoz7qHith4CA-T-hazSA375EHTkGQ2o1cjrKd8AkdB22OXy35fsHwjjnNzdQGpkVIaIq0ydLjCtVC7BOCDA"

    test "rejects a token whose algorithm is denied and keeps accepting the others" do
      deny(["HS256"])

      hs256 = Joken.generate_and_sign!(%{}, %{}, Joken.Signer.create("HS256", @jwt_secret))
      hs384 = Joken.generate_and_sign!(%{}, %{}, Joken.Signer.create("HS384", @jwt_secret))

      assert {:error, :error_generating_signer} = JwtVerification.verify(hs256, @jwt_secret, nil)
      assert {:ok, _claims} = JwtVerification.verify(hs384, @jwt_secret, nil)
    end

    test "rejects an EdDSA token when EdDSA is denied" do
      deny(["EdDSA"])

      assert {:error, :error_generating_signer} = JwtVerification.verify(@eddsa_token, @jwt_secret, @ed25519_jwks)
    end

    test "rejects an EdDSA token whose key's curve is denied" do
      deny(["Ed25519"])

      assert {:error, {:error_generating_signer, "key-id-1"}} =
               JwtVerification.verify(@eddsa_token, @jwt_secret, @ed25519_jwks)
    end

    test "accepts an EdDSA token when only another curve is denied" do
      deny(["Ed448"])

      # The token is long expired, so reaching the exp check means its signature verified.
      assert {:error, [message: _, claim: "exp", claim_val: _]} =
               JwtVerification.verify(@eddsa_token, @jwt_secret, @ed25519_jwks)
    end

    # JOSE also takes the curve name as alg, with the same signature scheme as EdDSA. Both tokens have
    # no claims, so they never expire.

    # alg Ed25519, kid key-id-1, signed with the Ed25519 key above
    @ed25519_alg_token "eyJhbGciOiJFZDI1NTE5Iiwia2lkIjoia2V5LWlkLTEiLCJ0eXAiOiJKV1QifQ.e30.4U26WkB3son1eKmLgBqCEDm6P6z4McisuXKxeBHJ-tLLHWiX6MLSTaYJy48NC5_WXZ525PGkOr5AiK6N25BRCQ"

    @ed448_jwks %{
      "keys" => [
        %{
          "kty" => "OKP",
          "crv" => "Ed448",
          "x" => "BYBQQT-cnHwCm79jA43ry9-cQ8nSJAlf9kiWthIqyeWCrKC08igdNb_iQd3t5j1pcgMhj3_jf54A",
          "kid" => "ed448-key"
        }
      ]
    }

    # alg Ed448, kid ed448-key, signed with the private half of the Ed448 key above
    @ed448_alg_token "eyJhbGciOiJFZDQ0OCIsImtpZCI6ImVkNDQ4LWtleSIsInR5cCI6IkpXVCJ9.e30.rRAnbyvIbyJqnVTK_uAdQzp79bQEyBmY42iv_wbLupGAt5nqZNazpDPN6tpUvh3tgz6G4RyqL3gAKXBAe-cYyay2Lm31kQ3KTGRfdettSxHHkw_6xorzYEzcN6FVwMzoi5Qll9extkHvYKGDHH3ZziEA"

    @curve_alg_tokens [
      {@ed25519_alg_token, @ed25519_jwks, "key-id-1"},
      {@ed448_alg_token, @ed448_jwks, "ed448-key"}
    ]

    test "rejects tokens with a curve name as alg when EdDSA is denied" do
      deny(["EdDSA"])

      for {token, jwks, kid} <- @curve_alg_tokens do
        assert {:error, {:error_generating_signer, ^kid}} = JwtVerification.verify(token, @jwt_secret, jwks)
      end
    end

    test "accepts tokens with a curve name as alg when neither EdDSA nor the curve is denied" do
      deny(["ES256"])

      for {token, jwks, _kid} <- @curve_alg_tokens do
        assert {:ok, _claims} = JwtVerification.verify(token, @jwt_secret, jwks)
      end
    end

    @p256_jwks %{
      "keys" => [
        %{
          "kty" => "EC",
          "crv" => "P-256",
          "x" => "Zx96t3RD8Q1t2pzw8P3cvpey-AVZ6cGRoE5cSx9EnrQ",
          "y" => "0zEr2czK6mVQnqOe8j2BNG9SfMhN83Ujevf6qzO9yaE",
          "kid" => "p256-key"
        }
      ]
    }

    # alg ES384, kid p256-key, no claims. The signature is a valid ECDSA signature over P-256 with
    # SHA-384, made with the private half of the P-256 key above. Joken refuses to sign that
    # combination, so it was built by hand with :public_key.
    @es384_alg_p256_token "eyJhbGciOiJFUzM4NCIsImtpZCI6InAyNTYta2V5IiwidHlwIjoiSldUIn0.e30.rwh7c_RxY6p316VjoLYjo48fCIf2gKlBmDsGXEQbR0GOh0A-gcrvM0uj26FkvLILYRgjsXL0icbeP2mGV6V6Jw"

    # Each ES alg is bound to one curve (RFC 7518), so a denied ES256 must also cover P-256 keys under
    # another alg. JOSE enforces this today; the test guards against a dependency upgrade changing it.
    test "rejects a P-256 signature under another ES alg when ES256 is denied" do
      deny(["ES256"])

      assert {:error, :signature_error} = JwtVerification.verify(@es384_alg_p256_token, @jwt_secret, @p256_jwks)
    end
  end

  defp deny(algorithms), do: stub(Config, :denied_algorithms, fn -> algorithms end)
end
