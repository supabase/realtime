defmodule RealtimeWeb.ErrorCatalog do
  @moduledoc """
  Describes each error that a client request can fail with: its reason, its log code, its message and how to
  log it.

  `lookup/1` takes an error as a handler returns it and returns a `ClientError`. It has no side effects.
  Each entry path decides what to do with the `ClientError`: whether to log it, and how to reply to the client.
  An entry path overrides the catalog for an error by matching on `ClientError.reason`.
  """

  defmodule ClientError do
    @moduledoc """
    The description of one error that a client sees.

      * `reason` - the atom that identifies the error. Logic should use these values where possible.
      * `error` - the error as the handler returned it.
      * `code` - the log code. Some entry paths also send it to the client. More than one reason can share a code.
      * `message` - the text for the log line and the client.
      * `log_message` - the text for the log line when it differs from `message`. It is `nil` otherwise.
      * `level` - the log level. The client's `log_level` connect param can stop a warning.
      * `throttle` - `{max_count, window_ms}` limits the log lines for each tenant and code.
      * `kind` - the outcome category that the request metrics record for the error. `:rejected` means
        Realtime refused the request. `:upstream_failure` means a dependency of Realtime failed.
        `:internal_failure` means Realtime failed. The default is `:internal_failure`.
    """

    @enforce_keys [:reason, :error, :code, :message]
    defstruct [
      :reason,
      :error,
      :code,
      :message,
      log_message: nil,
      level: :error,
      throttle: nil,
      kind: :internal_failure
    ]

    @type kind :: :rejected | :upstream_failure | :internal_failure

    @type t :: %__MODULE__{
            reason: atom(),
            error: term(),
            code: String.t(),
            message: String.t(),
            log_message: term(),
            level: :error | :warning,
            throttle: {pos_integer(), pos_integer()} | nil,
            kind: kind()
          }

    @doc """
    Returns the text of the log line, after the code: `log_message` when it is set, otherwise `message`.
    A `log_message` that is not a string is inspected.
    """
    @spec log_text(t()) :: String.t()
    def log_text(%__MODULE__{log_message: nil, message: message}), do: message
    def log_text(%__MODULE__{log_message: text}) when is_binary(text), do: text
    def log_text(%__MODULE__{log_message: term}), do: inspect(term, pretty: true)
  end

  @spec lookup(term()) :: ClientError.t()
  def lookup({:error, :expired_token, msg} = error), do: jwt_warning(error, :expired_token, msg)

  def lookup({:error, :missing_claims} = error) do
    jwt_warning(error, :missing_claims, "Fields `role` and `exp` are required in JWT")
  end

  def lookup({:error, :invalid_claim, claim} = error) do
    jwt_warning(error, :invalid_claim, "JWT claim `#{claim}` is invalid")
  end

  def lookup({:error, :missing_api_key} = error) do
    client_error(error, :missing_api_key, "MissingAPIKey", "API key is missing or not a valid string", :rejected)
  end

  def lookup({:error, :too_many_channels} = error) do
    client_error(error, :too_many_channels, "ChannelRateLimitReached", "Too many channels", :rejected)
  end

  def lookup({:error, :too_many_connections} = error) do
    client_error(error, :too_many_connections, "ConnectionRateLimitReached", "Too many connected users", :rejected)
  end

  def lookup({:error, :too_many_node_joins} = error) do
    %{
      client_error(error, :too_many_node_joins, "JoinsRateLimitReached", "Too many joins per second", :rejected)
      | throttle: {1, 10_000}
    }
  end

  def lookup({:error, :increase_connection_pool} = error) do
    client_error(
      error,
      :increase_connection_pool,
      "IncreaseConnectionPool",
      "Please increase your connection pool size",
      :upstream_failure
    )
  end

  def lookup({:error, :tenant_db_too_many_connections} = error) do
    client_error(
      error,
      :tenant_db_too_many_connections,
      "DatabaseLackOfConnections",
      "Database can't accept more connections, Realtime won't connect",
      :upstream_failure
    )
  end

  def lookup({:error, :connect_rate_limit_reached} = error) do
    client_error(
      error,
      :connect_rate_limit_reached,
      "DatabaseConnectionRateLimitReached",
      "Too many database connections attempts per second",
      :upstream_failure
    )
  end

  # The handlers wrap any authorization error they do not expect, Realtime RPC errors too, so the kind stays
  # internal_failure
  def lookup({:error, :unable_to_set_policies, reason} = error) do
    %{
      client_error(
        error,
        :unable_to_set_policies,
        "UnableToSetPolicies",
        "Realtime was unable to connect to the project database"
      )
      | log_message: reason
    }
  end

  def lookup({:error, :tenant_database_unavailable} = error) do
    client_error(
      error,
      :tenant_database_unavailable,
      "UnableToConnectToProject",
      "Realtime was unable to connect to the project database",
      :upstream_failure
    )
  end

  def lookup({:error, :query_canceled, reason} = error),
    do: client_error(error, :query_canceled, "QueryCanceled", reason, :upstream_failure)

  def lookup({:error, :missing_partition} = error) do
    client_error(
      error,
      :missing_partition,
      "MissingPartition",
      "Realtime was unable to find the expected messages partition"
    )
  end

  def lookup({:error, :rpc_error, :timeout} = error) do
    client_error(error, :rpc_timeout, "TimeoutOnRpcCall", "Node request timeout")
  end

  def lookup({:error, :rpc_error, reason} = error) do
    client_error(error, :rpc_error, "ErrorOnRpcCall", "RPC call error: " <> inspect(reason))
  end

  # Both errors mean that the tenant's database connection is still starting. Connect.lookup_or_start_connection/2
  # returns them after it starts a connection: `:initializing` when the connection is not ready in time, and
  # `:tenant_database_connection_initializing` when the new Connect process is not registered yet. They keep
  # their own messages because the join reply sends the message.
  def lookup({:error, :initializing} = error) do
    client_error(
      error,
      :initializing,
      "InitializingProjectConnection",
      "Realtime is initializing the project connection",
      :upstream_failure
    )
  end

  def lookup({:error, :tenant_database_connection_initializing} = error) do
    client_error(
      error,
      :initializing,
      "InitializingProjectConnection",
      "Connecting to the project database",
      :upstream_failure
    )
  end

  def lookup({:error, :token_malformed, msg} = error),
    do: client_error(error, :token_malformed, "MalformedJWT", msg, :rejected)

  # The verifier returns these when the token is not a decodable JWT
  def lookup({:error, reason} = error)
      when reason in [:token_malformed, :invalid_token, :expected_header_map, :expected_claims_map] do
    client_error(error, reason, "MalformedJWT", "The token provided is not a valid JWT", :rejected)
  end

  def lookup({:error, invalid_exp} = error) when is_integer(invalid_exp) and invalid_exp <= 0 do
    client_error(error, :invalid_exp, "InvalidJWTToken", "Token expiration time is invalid", :rejected)
  end

  def lookup({:error, :private_only} = error) do
    client_error(error, :private_only, "PrivateOnly", "This project only allows private channels", :rejected)
  end

  def lookup({:error, :tenant_not_found} = error) do
    client_error(error, :tenant_not_found, "TenantNotFound", "Tenant with the given ID does not exist", :rejected)
  end

  # The connect names the tenant in the log line
  def lookup({:error, :tenant_not_found, external_id} = error) do
    %{lookup({:error, :tenant_not_found}) | error: error, log_message: "Tenant not found: #{external_id}"}
  end

  def lookup({:error, :tenant_suspended} = error) do
    client_error(
      error,
      :tenant_suspended,
      "RealtimeDisabledForTenant",
      "Realtime disabled for this tenant",
      :rejected
    )
  end

  def lookup({:error, :signature_error} = error) do
    client_error(error, :signature_error, "JwtSignatureError", "Failed to validate JWT signature", :rejected)
  end

  def lookup({:error, :shutdown_in_progress} = error) do
    client_error(error, :shutdown_in_progress, "RealtimeRestarting", "Realtime is restarting, please standby")
  end

  def lookup({:error, :failed_to_replay_messages} = error) do
    client_error(
      error,
      :failed_to_replay_messages,
      "UnableToReplayMessages",
      "Realtime was unable to replay messages",
      :upstream_failure
    )
  end

  def lookup({:error, :invalid_replay_params} = error) do
    client_error(error, :invalid_replay_params, "UnableToReplayMessages", "Replay params are not valid", :rejected)
  end

  def lookup({:error, :invalid_replay_channel} = error) do
    client_error(
      error,
      :invalid_replay_channel,
      "UnableToReplayMessages",
      "Replay is not allowed for public channels",
      :rejected
    )
  end

  # The tenant's keys cannot verify the token: no key has its kid, or its algorithm is not accepted
  def lookup({:error, {:error_generating_signer, kid}} = error) do
    client_error(
      error,
      :error_generating_signer,
      "JwtSignerError",
      "Failed to generate JWT signer for key ID (kid) #{inspect(kid)}, check your JWT secret or JWKS configuration",
      :rejected
    )
  end

  def lookup({:error, :error_generating_signer} = error) do
    client_error(
      error,
      :error_generating_signer,
      "JwtSignerError",
      "Failed to generate JWT signer, check your JWT secret or JWKS configuration",
      :rejected
    )
  end

  def lookup({:error, :presence_key_too_large, %{size_bytes: size_bytes, max_bytes: max_bytes}} = error) do
    client_error(
      error,
      :presence_key_too_large,
      "PresenceKeyTooLarge",
      "Presence key is #{size_bytes} bytes, the maximum is #{max_bytes} bytes",
      :rejected
    )
  end

  def lookup({:error, :topic_name_required} = error) do
    client_error(error, :topic_name_required, "TopicNameRequired", "You must provide a topic name", :rejected)
  end

  def lookup({:error, :too_many_socket_joins} = error) do
    client_error(
      error,
      :too_many_socket_joins,
      "SocketJoinRateLimitReached",
      "Too many joins on this socket",
      :rejected
    )
  end

  def lookup({:error, {:muster_join, reason}} = error) do
    client_error(error, :muster_join, "MusterJoinError", inspect(reason))
  end

  def lookup({:error, {:muster_join_timeout, timeout_ms}} = error) do
    client_error(error, :muster_join_timeout, "MusterJoinError", "timed out after #{timeout_ms}ms")
  end

  # The subscription params are invalid. A retry fails the same way.
  def lookup({:error, :postgres_subscribe_invalid_params, reason} = error) do
    %{
      client_error(error, :postgres_subscribe_invalid_params, "RealtimeDisabledForConfiguration", reason, :rejected)
      | level: :warning
    }
  end

  # The tenant database timed out, or the subscription error rate counter tripped on earlier timeouts. The channel
  # retries.
  def lookup({:error, :postgres_subscribe_failed, :database_timeout} = error) do
    %{
      client_error(
        error,
        :postgres_subscribe_failed,
        "PostgresChangesDatabaseTimeout",
        "Too many database timeouts",
        :upstream_failure
      )
      | level: :warning
    }
  end

  # Realtime cannot read the subscription error rate counter. The channel retries.
  def lookup({:error, :postgres_subscribe_failed, :rate_counter_error} = error) do
    %{
      client_error(
        error,
        :postgres_subscribe_failed,
        "RateCounterError",
        "Unable to read the subscription error rate"
      )
      | level: :warning
    }
  end

  # The RPC call to the node of the subscription pool failed. The channel retries. The code is the code of the RPC error.
  def lookup({:error, :postgres_subscribe_failed, {:error, :rpc_error, _} = rpc_error} = error) do
    %ClientError{code: code} = lookup(rpc_error)
    %{client_error(error, :postgres_subscribe_failed, code, rpc_error) | level: :warning}
  end

  # The subscribe failed for an error that Realtime does not expect. The channel retries.
  def lookup({:error, :postgres_subscribe_failed, reason} = error) do
    %{client_error(error, :postgres_subscribe_failed, "UnableToSubscribeToPostgres", reason) | level: :warning}
  end

  # The CDC manager of the tenant is not ready, because it is starting or waiting. The channel subscribes again.
  # The kind is upstream_failure because the CDC manager waits on the tenant database.
  def lookup({:error, :postgres_subscribe_cdc_not_ready, pg_change_params} = error) do
    %{
      client_error(
        error,
        :postgres_subscribe_cdc_not_ready,
        "ReconnectSubscribeToPostgres",
        "Re-connecting to PostgreSQL with params: " <> inspect(pg_change_params),
        :upstream_failure
      )
      | level: :warning
    }
  end

  # The CDC manager did not become ready in time. The kind is the kind of postgres_subscribe_cdc_not_ready.
  def lookup({:error, :postgres_subscribe_timeout, timeout_ms} = error) do
    client_error(
      error,
      :postgres_subscribe_timeout,
      "PostgresChangesSubscribeTimeout",
      "Timed out after #{timeout_ms}ms waiting for the postgres_changes subscription",
      :upstream_failure
    )
  end

  def lookup({:error, :postgres_subscribe_exception, exception} = error) do
    %{client_error(error, :postgres_subscribe_exception, "UnableToSubscribeToPostgres", exception) | level: :warning}
  end

  # The exception text goes in the log line, not to the client
  def lookup({:error, {:exception, exception}} = error) do
    %{
      client_error(error, :exception, "UnknownErrorOnChannel", "Unknown Error on Channel")
      | log_message: Exception.message(exception)
    }
  end

  def lookup({:error, :rls_policy_error, reason} = error) do
    client_error(error, :rls_policy_error, "RlsPolicyError", reason, :upstream_failure)
  end

  def lookup({:error, :write_unauthorized} = error) do
    client_error(
      error,
      :write_unauthorized,
      "Unauthorized",
      "You do not have permissions to write to this Channel topic",
      :rejected
    )
  end

  def lookup({:error, :read_unauthorized, topic} = error) do
    client_error(
      error,
      :read_unauthorized,
      "Unauthorized",
      "You do not have permissions to read from this Channel topic: #{topic}",
      :rejected
    )
  end

  def lookup({:error, :presence_track_unauthorized, channel_name} = error) do
    client_error(
      error,
      :presence_track_unauthorized,
      "Unauthorized",
      "You do not have permissions to track presence on this Channel topic: #{channel_name}",
      :rejected
    )
  end

  def lookup({:error, :presence_rate_limit_exceeded} = error) do
    client_error(
      error,
      :presence_rate_limit_exceeded,
      "ClientPresenceRateLimitReached",
      "Client presence rate limit exceeded",
      :rejected
    )
  end

  def lookup({:error, :invalid_presence_payload} = error) do
    client_error(
      error,
      :invalid_presence_payload,
      "InvalidPresencePayload",
      "Presence track payload must be a map",
      :rejected
    )
  end

  # Presence matches on the reason, and sends its own message: "Track message size exceeded".
  def lookup({:error, :payload_size_exceeded} = error) do
    client_error(error, :payload_size_exceeded, "PayloadSizeExceeded", "Payload size exceeded", :rejected)
  end

  # The persistence reasons are the acks of a broadcast that asks to persist. A failed persistence logs in
  # Realtime.Messages, and the rate limit logs one aggregate line, so no entry path logs these again.
  def lookup({:error, :persistence_rate_limit} = error) do
    client_error(
      error,
      :persistence_rate_limit,
      "PersistenceRateLimit",
      "Too many broadcasts to persist on this socket",
      :rejected
    )
  end

  def lookup({:error, :persistence_buffer_full} = error) do
    client_error(
      error,
      :persistence_buffer_full,
      "PersistenceBufferFull",
      "The buffer of messages to persist is full",
      :rejected
    )
  end

  def lookup({:error, :persistence_invalid_ttl} = error) do
    client_error(
      error,
      :persistence_invalid_ttl,
      "PersistenceInvalidTtl",
      "persist ttl must be a positive integer of seconds from 1 to #{Realtime.Messages.max_ttl_seconds()}",
      :rejected
    )
  end

  def lookup({:error, :persistence_unauthorized} = error) do
    client_error(
      error,
      :persistence_unauthorized,
      "PersistenceUnauthorized",
      "You do not have permissions to persist broadcasts on this Channel topic",
      :rejected
    )
  end

  def lookup({:error, :persistence_failed} = error) do
    client_error(error, :persistence_failed, "PersistenceFailed", "The broadcast was not persisted", :upstream_failure)
  end

  def lookup({:error, :persistence_unavailable} = error) do
    client_error(
      error,
      :persistence_unavailable,
      "PersistenceUnavailable",
      "Persistence is not available",
      :upstream_failure
    )
  end

  def lookup({:error, :persistence_timeout} = error) do
    client_error(
      error,
      :persistence_timeout,
      "PersistenceTimeout",
      "The broadcast was not persisted in time",
      :upstream_failure
    )
  end

  # A broadcast with a payload that Realtime cannot store. It acks persistence_failed.
  def lookup({:error, :unsupported_payload} = error) do
    client_error(
      error,
      :unsupported_payload,
      "UnableToPersistMessage",
      inspect(error, pretty: true),
      :upstream_failure
    )
  end

  # The socket has more broadcasts queued than its limit, so the channel closes.
  def lookup({:error, :broadcast_backlog} = error) do
    client_error(
      error,
      :broadcast_backlog,
      "MessagePerSecondRateLimitReached",
      "Too many broadcasts queued on this socket",
      :rejected
    )
  end

  # A broadcast that fails validation. A payload size error names the cause, even when the changeset has other
  # errors. The HTTP reply sends the errors of the changeset, not this message.
  def lookup({:error, %Ecto.Changeset{} = changeset} = error) do
    if Enum.any?(changeset.errors, &payload_size_error?/1) do
      client_error(error, :payload_size_exceeded, "PayloadSizeExceeded", "Payload size exceeded", :rejected)
    else
      client_error(error, :invalid_request, "UnprocessableEntity", "Invalid request", :rejected)
    end
  end

  # A valid message of a batch that an invalid message rejects
  def lookup({:error, :batch_rejected} = error) do
    client_error(error, :batch_rejected, "UnprocessableEntity", "The batch has an invalid message", :rejected)
  end

  # The client sends the event, so the message keeps only its first 64 characters
  def lookup({:error, :unknown_presence_event, event} = error) do
    client_error(error, :unknown_presence_event, "UnknownPresenceEvent", String.slice(event, 0, 64), :rejected)
  end

  def lookup({:error, :unable_to_track_presence, reason} = error) do
    client_error(error, :unable_to_track_presence, "UnableToTrackPresence", reason)
  end

  # Only an access token refresh returns it. No entry path logs it.
  def lookup({:error, :read_permissions_revoked} = error) do
    client_error(
      error,
      :read_permissions_revoked,
      "ReadPermissionsRevoked",
      "You no longer have permission to read from this Channel topic",
      :rejected
    )
  end

  def lookup({:error, reason} = error) do
    %{client_error(error, :unknown, "UnknownErrorOnChannel", "Unknown Error on Channel") | log_message: reason}
  end

  # An error shape the catalog does not list. The log line shows the whole term.
  def lookup(error) do
    %{client_error(error, :unknown, "UnknownErrorOnChannel", "Unknown Error on Channel") | log_message: error}
  end

  defp client_error(error, reason, code, message, kind \\ :internal_failure) do
    %ClientError{reason: reason, error: error, code: code, message: text(message), kind: kind}
  end

  # The broadcast handlers tag a payload size error with `validation: :payload_size`
  defp payload_size_error?({field, {_message, opts}}), do: field == :payload and opts[:validation] == :payload_size

  defp jwt_warning(error, reason, message) do
    %{client_error(error, reason, "InvalidJWTToken", message, :rejected) | level: :warning}
  end

  # The same conversion RealtimeChannel.Logging applies to a log message
  defp text(message) when is_binary(message), do: message
  defp text(message), do: inspect(message, pretty: true)
end
