defmodule RealtimeWeb.ErrorCatalogTest do
  use ExUnit.Case, async: true

  alias RealtimeWeb.ErrorCatalog
  alias RealtimeWeb.ErrorCatalog.ClientError

  describe "lookup/1 for the errors of a broadcast" do
    # {error, reason, code, kind}
    #
    # missing_partition and unable_to_set_policies are :internal_failure because the broadcast
    # classification had no entry for them. They keep that kind so the SLI numbers do not change.
    for {error, reason, code, kind} <- [
          {{:error, :unauthorized, "x"}, :unauthorized, "Unauthorized", :rejected},
          {{:error, :payload_size_exceeded}, :payload_size_exceeded, "PayloadSizeExceeded", :rejected},
          {{:error, :persistence_rate_limit}, :persistence_rate_limit, "PersistenceRateLimit", :rejected},
          {{:error, :persistence_buffer_full}, :persistence_buffer_full, "PersistenceBufferFull", :rejected},
          {{:error, :persistence_invalid_ttl}, :persistence_invalid_ttl, "PersistenceInvalidTtl", :rejected},
          {{:error, :persistence_unauthorized}, :persistence_unauthorized, "PersistenceUnauthorized", :rejected},
          {{:error, :broadcast_backlog}, :broadcast_backlog, "MessagePerSecondRateLimitReached", :rejected},
          {{:error, :rls_policy_error, "x"}, :rls_policy_error, "RlsPolicyError", :upstream_failure},
          {{:error, :query_canceled, "x"}, :query_canceled, "QueryCanceled", :upstream_failure},
          {{:error, :increase_connection_pool}, :increase_connection_pool, "IncreaseConnectionPool", :upstream_failure},
          {{:error, :tenant_database_unavailable}, :tenant_database_unavailable, "UnableToConnectToProject",
           :upstream_failure},
          {{:error, :tenant_db_too_many_connections}, :tenant_db_too_many_connections, "DatabaseLackOfConnections",
           :upstream_failure},
          {{:error, :connect_rate_limit_reached}, :connect_rate_limit_reached, "DatabaseConnectionRateLimitReached",
           :upstream_failure},
          {{:error, :initializing}, :initializing, "InitializingProjectConnection", :upstream_failure},
          {{:error, :tenant_database_connection_initializing}, :initializing, "InitializingProjectConnection",
           :upstream_failure},
          {{:error, :persistence_failed}, :persistence_failed, "PersistenceFailed", :upstream_failure},
          {{:error, :persistence_unavailable}, :persistence_unavailable, "PersistenceUnavailable", :upstream_failure},
          {{:error, :persistence_timeout}, :persistence_timeout, "PersistenceTimeout", :upstream_failure},
          {{:error, :unsupported_payload}, :unsupported_payload, "UnableToPersistMessage", :upstream_failure},
          {{:error, :tenant_suspended}, :tenant_suspended, "RealtimeDisabledForTenant", :rejected},
          {{:error, :private_only}, :private_only, "PrivateOnly", :rejected},
          {{:error, :batch_rejected}, :batch_rejected, "UnprocessableEntity", :rejected},
          {{:error, :rate_limit_exceeded}, :rate_limit_exceeded, "MessagePerSecondRateLimitReached", :rejected},
          {{:error, :batch_too_large}, :batch_too_large, "MessagePerSecondRateLimitReached", :rejected},
          {{:error, :missing_partition}, :missing_partition, "MissingPartition", :internal_failure},
          {{:error, :unable_to_set_policies, :x}, :unable_to_set_policies, "UnableToSetPolicies", :internal_failure},
          {{:error, :rpc_error, :timeout}, :rpc_timeout, "TimeoutOnRpcCall", :internal_failure},
          {{:error, :rpc_error, :badrpc}, :rpc_error, "ErrorOnRpcCall", :internal_failure},
          {{:error, {:exception, %RuntimeError{message: "x"}}}, :exception, "UnknownErrorOnChannel", :internal_failure},
          {{:error, :something_unexpected}, :unknown, "UnknownErrorOnChannel", :internal_failure}
        ] do
      test "#{inspect(error)} is #{reason} with code #{code} and kind #{kind}" do
        assert %ClientError{reason: unquote(reason), code: unquote(code), kind: unquote(kind)} =
                 ErrorCatalog.lookup(unquote(Macro.escape(error)))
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
  end
end
