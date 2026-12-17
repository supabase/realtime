defmodule RealtimeWeb.FallbackController do
  @moduledoc """
  Translates controller action results into valid `Plug.Conn` responses.

  See `Phoenix.Controller.action_fallback/1` for more details.
  """

  use RealtimeWeb, :controller
  use Realtime.Logs

  import RealtimeWeb.ErrorHelpers

  alias RealtimeWeb.BroadcastHttpErrors
  alias RealtimeWeb.ErrorCatalog.ClientError

  def call(conn, {:error, :not_found}) do
    log_error("TenantNotFound", "Tenant not found")

    conn
    |> put_status(:not_found)
    |> put_view(RealtimeWeb.ErrorView)
    |> render("error.json", message: "not found")
  end

  def call(conn, {:error, %Ecto.Changeset{} = changeset}) do
    log_error(
      "UnprocessableEntity",
      Ecto.Changeset.traverse_errors(changeset, &translate_error/1)
    )

    conn
    |> put_status(:unprocessable_entity)
    |> put_view(RealtimeWeb.ChangesetView)
    |> render("error.json", changeset: changeset)
  end

  # The controller logged its own line for an error that `log_as/1` names, so a 422 logs no second line.
  def call(conn, {:error, %ClientError{} = client_error}) do
    case {BroadcastHttpErrors.response(client_error), BroadcastHttpErrors.log_as(client_error)} do
      {{:changeset, changeset}, _} -> call(conn, {:error, changeset})
      {{status, message}, nil} -> call(conn, {:error, status, message})
      {{status, message}, _logged} -> render_message(conn, status, message)
    end
  end

  def call(conn, {:error, status, message}) when is_atom(status) and is_binary(message) do
    if status == :unprocessable_entity, do: log_error("UnprocessableEntity", message)
    render_message(conn, status, message)
  end

  def call(conn, {:error, _}) do
    conn
    |> put_status(:unauthorized)
    |> put_view(RealtimeWeb.ErrorView)
    |> render("error.json", message: "Unauthorized")
  end

  def call(conn, %Ecto.Changeset{valid?: false} = changeset) do
    log_error(
      "UnprocessableEntity",
      Ecto.Changeset.traverse_errors(changeset, &translate_error/1)
    )

    conn
    |> put_status(:unprocessable_entity)
    |> put_view(RealtimeWeb.ChangesetView)
    |> render("error.json", changeset: changeset)
  end

  def call(conn, response) do
    log_error("UnknownErrorOnController", response)

    conn
    |> put_status(:unprocessable_entity)
    |> put_view(RealtimeWeb.ErrorView)
    |> render("error.json", message: "Unknown error")
  end

  defp render_message(conn, status, message) do
    conn
    |> put_status(status)
    |> put_view(RealtimeWeb.ErrorView)
    |> render("error.json", message: message)
  end
end
