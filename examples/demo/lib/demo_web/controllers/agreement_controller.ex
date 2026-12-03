defmodule DemoWeb.AgreementController do
  use DemoWeb, :controller

  import Phoenix.Component, only: [to_form: 1, to_form: 2]

  alias Demo.Agreements
  alias Demo.Signing

  def index(conn, _params) do
    render(conn, :index,
      agreements: Agreements.list_agreements(),
      form: to_form(Agreements.change_agreement())
    )
  end

  def create(conn, %{"agreement" => params}) do
    case Agreements.create_agreement(params) do
      {:ok, agreement} ->
        redirect(conn, to: ~p"/agreements/#{agreement.id}")

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> render(:index, agreements: Agreements.list_agreements(), form: to_form(changeset))
    end
  end

  def show(conn, %{"id" => id}) do
    render(conn, :show,
      agreement: Agreements.get_agreement!(id),
      form: to_form(%{"name" => "", "email" => ""}, as: :signer)
    )
  end

  def send_link(conn, %{"id" => id, "signer" => signer}) do
    agreement = Agreements.get_agreement!(id)

    case Signing.send_for_signature(agreement, signer) do
      {:ok, _request} ->
        conn
        |> put_flash(:info, "Signing link sent. Open it from the mailbox at /dev/mailbox.")
        |> redirect(to: ~p"/agreements/#{agreement.id}")

      {:error, reason} ->
        conn
        |> put_flash(:error, "Could not send: #{describe(reason)}")
        |> redirect(to: ~p"/agreements/#{agreement.id}")
    end
  end

  defp describe({:request_open, _role}),
    do: "a signing link is already waiting for this agreement"

  defp describe(:not_signable), do: "this agreement is already signed"

  defp describe(%Ecto.Changeset{errors: errors}),
    do: Enum.map_join(errors, ", ", fn {field, {msg, _}} -> "#{field} #{msg}" end)

  defp describe(other), do: inspect(other)
end
