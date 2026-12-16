defmodule RealtimeWeb.RealtimeChannel.BroadcastErrorsTest do
  use ExUnit.Case, async: true

  alias RealtimeWeb.ErrorCatalog
  alias RealtimeWeb.ErrorCatalog.ClientError
  alias RealtimeWeb.RealtimeChannel.BroadcastErrors
  alias RealtimeWeb.RequestMetrics

  describe "ack/1" do
    # {error, the ack atom the client receives today}
    #
    # rpc_error, rpc_timeout, unknown and exception have catalog codes that do not underscore to
    # :unable_to_handle_broadcast, so the module overrides them.
    for {error, ack} <- [
          {{:error, :unauthorized, "x"}, :unauthorized},
          {{:error, :payload_size_exceeded}, :payload_size_exceeded},
          {{:error, :rls_policy_error, "x"}, :rls_policy_error},
          {{:error, :query_canceled, "x"}, :query_canceled},
          {{:error, :increase_connection_pool}, :increase_connection_pool},
          {{:error, :missing_partition}, :missing_partition},
          {{:error, :unable_to_set_policies, :x}, :unable_to_set_policies},
          {{:error, :tenant_database_unavailable}, :unable_to_connect_to_project},
          {{:error, :tenant_db_too_many_connections}, :database_lack_of_connections},
          {{:error, :connect_rate_limit_reached}, :database_connection_rate_limit_reached},
          {{:error, :initializing}, :initializing_project_connection},
          {{:error, :tenant_database_connection_initializing}, :initializing_project_connection},
          {{:error, :persistence_rate_limit}, :persistence_rate_limit},
          {{:error, :persistence_buffer_full}, :persistence_buffer_full},
          {{:error, :persistence_invalid_ttl}, :persistence_invalid_ttl},
          {{:error, :persistence_unauthorized}, :persistence_unauthorized},
          {{:error, :persistence_failed}, :persistence_failed},
          {{:error, :persistence_unavailable}, :persistence_unavailable},
          {{:error, :persistence_timeout}, :persistence_timeout},
          {{:error, :unsupported_payload}, :persistence_failed},
          {{:error, :rpc_error, :timeout}, :unable_to_handle_broadcast},
          {{:error, :rpc_error, :badrpc}, :unable_to_handle_broadcast},
          {{:error, {:exception, %RuntimeError{message: "x"}}}, :unable_to_handle_broadcast},
          {{:error, :something_unexpected}, :unable_to_handle_broadcast}
        ] do
      test "#{inspect(error)} acks #{ack}, and its outcome is the classification of that ack" do
        client_error = ErrorCatalog.lookup(unquote(Macro.escape(error)))

        assert BroadcastErrors.ack(client_error) == unquote(ack)

        assert BroadcastErrors.outcome(client_error) == RequestMetrics.classify_broadcast_error(unquote(ack))
      end
    end
  end

  describe "log_as/1" do
    @ttl_text "persist ttl must be a positive integer of seconds from 1 to #{Realtime.Messages.max_ttl_seconds()}"
    @project_db "Realtime was unable to connect to the project database"

    # {error, the code and the text after the code that the log line has today}
    #
    # The errors that the database connection lookup returns log the inspected reason, not the catalog message.
    # An error that the authorization query returns logs the catalog message or the reason of the error.
    for {error, code, text} <- [
          {{:error, :tenant_database_unavailable}, "UnableToConnectToProject", @project_db},
          {{:error, :tenant_db_too_many_connections}, "DatabaseLackOfConnections", ":tenant_db_too_many_connections"},
          {{:error, :connect_rate_limit_reached}, "DatabaseConnectionRateLimitReached", ":connect_rate_limit_reached"},
          {{:error, :initializing}, "InitializingProjectConnection", ":initializing"},
          {{:error, :tenant_database_connection_initializing}, "InitializingProjectConnection",
           ":tenant_database_connection_initializing"},
          {{:error, :rpc_error, :timeout}, "UnableToHandleBroadcast", ":timeout"},
          {{:error, :rpc_error, :badrpc}, "UnableToHandleBroadcast", ":badrpc"},
          {{:error, :something_unexpected}, "UnableToHandleBroadcast", ":something_unexpected"},
          {{:error, :rls_policy_error, "permission denied"}, "RlsPolicyError", "permission denied"},
          {{:error, :query_canceled, "canceled"}, "QueryCanceled", "canceled"},
          {{:error, :missing_partition}, "MissingPartition",
           "Realtime was unable to find the expected messages partition"},
          {{:error, :unable_to_set_policies, :something_unexpected}, "UnableToSetPolicies", ":something_unexpected"},
          # Today no log line comes from this error. It is a new line.
          {{:error, :increase_connection_pool}, "IncreaseConnectionPool", "Please increase your connection pool size"},
          {{:error, :persistence_invalid_ttl}, "PersistenceInvalidTtl", @ttl_text},
          {{:error, :unsupported_payload}, "UnableToPersistMessage", "{:error, :unsupported_payload}"},
          {{:error, :broadcast_backlog}, "MessagePerSecondRateLimitReached",
           "Too many broadcasts queued on this socket"}
        ] do
      test "#{inspect(error)} logs #{code}: #{text}" do
        client_error = ErrorCatalog.lookup(unquote(Macro.escape(error)))

        assert %ClientError{code: unquote(code), level: :error, throttle: nil} =
                 logged = BroadcastErrors.log_as(client_error)

        assert ClientError.log_text(logged) == unquote(text)
      end
    end

    # Each of these returns to the client without a log line from the broadcast. The messages of a failed
    # persistence log in Realtime.Messages, and the rate limit logs one aggregate line.
    for error <- [
          {:error, :unauthorized, "x"},
          {:error, :payload_size_exceeded},
          {:error, :persistence_rate_limit},
          {:error, :persistence_buffer_full},
          {:error, :persistence_unauthorized},
          {:error, :persistence_failed},
          {:error, :persistence_unavailable},
          {:error, :persistence_timeout}
        ] do
      test "#{inspect(error)} does not log" do
        assert BroadcastErrors.log_as(ErrorCatalog.lookup(unquote(Macro.escape(error)))) == nil
      end
    end
  end

  describe "an error from the connection lookup" do
    test "of a suspended tenant acks realtime_disabled_for_tenant and is a rejected request" do
      client_error = ErrorCatalog.lookup({:error, :tenant_suspended})

      assert BroadcastErrors.ack(client_error) == :realtime_disabled_for_tenant
      assert BroadcastErrors.outcome(client_error) == {:rejected, :realtime_disabled_for_tenant}

      assert %ClientError{code: "RealtimeDisabledForTenant"} = logged = BroadcastErrors.log_as(client_error)
      assert ClientError.log_text(logged) == "Realtime disabled for this tenant"
    end

    # The catalog lists these for other paths. A broadcast treats them as it did before the catalog.
    for {error, reason} <- [
          {{:error, :tenant_not_found}, ":tenant_not_found"},
          {{:error, :private_only}, ":private_only"}
        ] do
      test "#{inspect(error)} is unhandled, because the broadcast does not list it" do
        client_error = ErrorCatalog.lookup(unquote(Macro.escape(error)))

        assert BroadcastErrors.ack(client_error) == :unable_to_handle_broadcast
        assert BroadcastErrors.outcome(client_error) == {:internal_failure, :unable_to_handle_broadcast}

        assert %ClientError{code: "UnableToHandleBroadcast"} = logged = BroadcastErrors.log_as(client_error)
        assert ClientError.log_text(logged) == unquote(reason)
      end
    end
  end
end
