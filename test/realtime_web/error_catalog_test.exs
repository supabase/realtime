defmodule RealtimeWeb.ErrorCatalogTest do
  use ExUnit.Case, async: true

  alias RealtimeWeb.ErrorCatalog
  alias RealtimeWeb.ErrorCatalog.ClientError

  # One row for each clause of lookup/1: {error, reason, code}. Each loop holds the clauses of one kind.
  describe "lookup/1" do
    for {error, reason, code} <- [
          {{:error, :read_unauthorized, "room"}, :read_unauthorized, "Unauthorized"},
          {{:error, :write_unauthorized}, :write_unauthorized, "Unauthorized"},
          {{:error, :expired_token, "x"}, :expired_token, "InvalidJWTToken"},
          {{:error, :missing_claims}, :missing_claims, "InvalidJWTToken"},
          {{:error, :invalid_claim, "iat"}, :invalid_claim, "InvalidJWTToken"},
          {{:error, 0}, :invalid_exp, "InvalidJWTToken"},
          {{:error, :token_malformed, "x"}, :token_malformed, "MalformedJWT"},
          {{:error, :token_malformed}, :token_malformed, "MalformedJWT"},
          {{:error, :invalid_token}, :invalid_token, "MalformedJWT"},
          {{:error, :expected_header_map}, :expected_header_map, "MalformedJWT"},
          {{:error, :expected_claims_map}, :expected_claims_map, "MalformedJWT"},
          {{:error, :signature_error}, :signature_error, "JwtSignatureError"},
          {{:error, {:error_generating_signer, "kid"}}, :error_generating_signer, "JwtSignerError"},
          {{:error, :error_generating_signer}, :error_generating_signer, "JwtSignerError"},
          {{:error, :missing_api_key}, :missing_api_key, "MissingAPIKey"},
          {{:error, :too_many_channels}, :too_many_channels, "ChannelRateLimitReached"},
          {{:error, :too_many_connections}, :too_many_connections, "ConnectionRateLimitReached"},
          {{:error, :too_many_node_joins}, :too_many_node_joins, "JoinsRateLimitReached"},
          {{:error, :too_many_socket_joins}, :too_many_socket_joins, "SocketJoinRateLimitReached"},
          {{:error, :tenant_not_found}, :tenant_not_found, "TenantNotFound"},
          {{:error, :tenant_not_found, "external_id"}, :tenant_not_found, "TenantNotFound"},
          {{:error, :tenant_suspended}, :tenant_suspended, "RealtimeDisabledForTenant"},
          {{:error, :private_only}, :private_only, "PrivateOnly"},
          {{:error, :topic_name_required}, :topic_name_required, "TopicNameRequired"},
          {{:error, :presence_key_too_large, %{size_bytes: 2, max_bytes: 1}}, :presence_key_too_large,
           "PresenceKeyTooLarge"},
          {{:error, :invalid_replay_params}, :invalid_replay_params, "UnableToReplayMessages"},
          {{:error, :invalid_replay_channel}, :invalid_replay_channel, "UnableToReplayMessages"},
          {{:error, :postgres_subscribe_invalid_params, "x"}, :postgres_subscribe_invalid_params,
           "RealtimeDisabledForConfiguration"},
          {{:error, :presence_track_unauthorized, "room"}, :presence_track_unauthorized, "Unauthorized"},
          {{:error, :presence_rate_limit_exceeded}, :presence_rate_limit_exceeded, "ClientPresenceRateLimitReached"},
          {{:error, :invalid_presence_payload}, :invalid_presence_payload, "InvalidPresencePayload"},
          {{:error, :unknown_presence_event, "x"}, :unknown_presence_event, "UnknownPresenceEvent"},
          {{:error, :payload_size_exceeded}, :payload_size_exceeded, "PayloadSizeExceeded"},
          {{:error, :persistence_rate_limit}, :persistence_rate_limit, "PersistenceRateLimit"},
          {{:error, :persistence_buffer_full}, :persistence_buffer_full, "PersistenceBufferFull"},
          {{:error, :persistence_invalid_ttl}, :persistence_invalid_ttl, "PersistenceInvalidTtl"},
          {{:error, :persistence_unauthorized}, :persistence_unauthorized, "PersistenceUnauthorized"},
          {{:error, :broadcast_backlog}, :broadcast_backlog, "MessagePerSecondRateLimitReached"},
          {{:error, :batch_rejected}, :batch_rejected, "UnprocessableEntity"},
          {{:error, :read_permissions_revoked}, :read_permissions_revoked, "ReadPermissionsRevoked"}
        ] do
      test "#{inspect(error)} is #{reason} with code #{code} and kind rejected" do
        assert_lookup(unquote(Macro.escape(error)), unquote(reason), unquote(code), :rejected)
      end
    end

    # The CDC wait states are here because the CDC manager waits on the tenant database.
    for {error, reason, code} <- [
          {{:error, :increase_connection_pool}, :increase_connection_pool, "IncreaseConnectionPool"},
          {{:error, :tenant_db_too_many_connections}, :tenant_db_too_many_connections, "DatabaseLackOfConnections"},
          {{:error, :connect_rate_limit_reached}, :connect_rate_limit_reached, "DatabaseConnectionRateLimitReached"},
          {{:error, :tenant_database_unavailable}, :tenant_database_unavailable, "UnableToConnectToProject"},
          {{:error, :query_canceled, "x"}, :query_canceled, "QueryCanceled"},
          {{:error, :initializing}, :initializing, "InitializingProjectConnection"},
          {{:error, :tenant_database_connection_initializing}, :initializing, "InitializingProjectConnection"},
          {{:error, :failed_to_replay_messages}, :failed_to_replay_messages, "UnableToReplayMessages"},
          {{:error, :postgres_subscribe_cdc_not_ready, []}, :postgres_subscribe_cdc_not_ready,
           "ReconnectSubscribeToPostgres"},
          {{:error, :postgres_subscribe_timeout, 100}, :postgres_subscribe_timeout, "PostgresChangesSubscribeTimeout"},
          {{:error, :rls_policy_error, "x"}, :rls_policy_error, "RlsPolicyError"},
          {{:error, :persistence_failed}, :persistence_failed, "PersistenceFailed"},
          {{:error, :persistence_unavailable}, :persistence_unavailable, "PersistenceUnavailable"},
          {{:error, :persistence_timeout}, :persistence_timeout, "PersistenceTimeout"},
          {{:error, :unsupported_payload}, :unsupported_payload, "UnableToPersistMessage"}
        ] do
      test "#{inspect(error)} is #{reason} with code #{code} and kind upstream_failure" do
        assert_lookup(unquote(Macro.escape(error)), unquote(reason), unquote(code), :upstream_failure)
      end
    end

    # missing_partition is here because Realtime creates the messages partitions. unable_to_set_policies is here
    # because it also carries Realtime RPC errors. postgres_subscribe_failed is here for a Realtime RPC error, a
    # rate counter error or an error that Realtime does not expect.
    for {error, reason, code} <- [
          {{:error, :missing_partition}, :missing_partition, "MissingPartition"},
          {{:error, :unable_to_set_policies, :x}, :unable_to_set_policies, "UnableToSetPolicies"},
          {{:error, :postgres_subscribe_failed, {:error, :rpc_error, :timeout}}, :postgres_subscribe_failed,
           "TimeoutOnRpcCall"},
          {{:error, :postgres_subscribe_failed, {:error, :rpc_error, :badrpc}}, :postgres_subscribe_failed,
           "ErrorOnRpcCall"},
          {{:error, :postgres_subscribe_failed, :rate_counter_error}, :postgres_subscribe_failed, "RateCounterError"},
          {{:error, :postgres_subscribe_failed, :x}, :postgres_subscribe_failed, "UnableToSubscribeToPostgres"},
          {{:error, :rpc_error, :timeout}, :rpc_timeout, "TimeoutOnRpcCall"},
          {{:error, :rpc_error, :badrpc}, :rpc_error, "ErrorOnRpcCall"},
          {{:error, :shutdown_in_progress}, :shutdown_in_progress, "RealtimeRestarting"},
          {{:error, {:muster_join, :boom}}, :muster_join, "MusterJoinError"},
          {{:error, {:muster_join_timeout, 100}}, :muster_join_timeout, "MusterJoinError"},
          {{:error, :postgres_subscribe_exception, %RuntimeError{message: "x"}}, :postgres_subscribe_exception,
           "UnableToSubscribeToPostgres"},
          {{:error, :unable_to_track_presence, "x"}, :unable_to_track_presence, "UnableToTrackPresence"},
          {{:error, {:exception, %RuntimeError{message: "x"}}}, :exception, "UnknownErrorOnChannel"},
          {{:error, :something_unexpected}, :unknown, "UnknownErrorOnChannel"},
          {:not_an_error_tuple, :unknown, "UnknownErrorOnChannel"}
        ] do
      test "#{inspect(error)} is #{reason} with code #{code} and kind internal_failure" do
        assert_lookup(unquote(Macro.escape(error)), unquote(reason), unquote(code), :internal_failure)
      end
    end

    test "a changeset with a payload size error is payload_size_exceeded, even with other errors" do
      changeset =
        {%{}, %{payload: :map, persist: :boolean}}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(:persist, "can only be used on private channels")
        |> Ecto.Changeset.add_error(:payload, "Payload size exceeds tenant limit", validation: :payload_size)

      assert %ClientError{reason: :payload_size_exceeded, code: "PayloadSizeExceeded", kind: :rejected} =
               ErrorCatalog.lookup({:error, changeset})
    end

    test "a changeset without a payload size error is invalid_request" do
      changeset =
        {%{}, %{payload: :map}}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(:payload, "can't be blank", validation: :required)

      assert %ClientError{reason: :invalid_request, code: "UnprocessableEntity", kind: :rejected} =
               ErrorCatalog.lookup({:error, changeset})
    end

    test "the message of a broadcast backlog is the message of the channel shutdown" do
      assert %ClientError{message: "Too many broadcasts queued on this socket"} =
               ErrorCatalog.lookup({:error, :broadcast_backlog})
    end

    test "the message of a subscribe rate counter error names the rate counter" do
      assert %ClientError{message: "Unable to read the subscription error rate"} =
               ErrorCatalog.lookup({:error, :postgres_subscribe_failed, :rate_counter_error})
    end
  end

  defp assert_lookup(error, reason, code, kind) do
    assert %ClientError{reason: ^reason, code: ^code, kind: ^kind} = ErrorCatalog.lookup(error)
  end
end
