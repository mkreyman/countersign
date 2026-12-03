defmodule DemoWeb.SigningFlowTest do
  use DemoWeb.ConnCase, async: true

  import Swoosh.TestAssertions

  alias Demo.Agreements

  test "an agreement is sent, opened from the email, verified and signed", %{conn: conn} do
    {:ok, agreement} =
      Agreements.create_agreement(%{"title" => "Lease", "body" => "Rent is due on the 1st."})

    conn =
      post(conn, ~p"/agreements/#{agreement.id}/send", %{
        "signer" => %{"name" => "Mary Smith", "email" => "mary@example.com"}
      })

    assert redirected_to(conn) == ~p"/agreements/#{agreement.id}"

    assert_email_sent(fn email ->
      assert email.subject == "Countersign Demo sent you a document to sign"
      assert [{"Mary Smith", "mary@example.com"}] = email.to
      send(self(), {:link, email.text_body})
    end)

    assert_received {:link, body}
    [_, token] = Regex.run(~r"/sign/([A-Za-z0-9_-]{43})", body)

    conn = get(build_conn(), ~p"/sign/#{token}")
    assert html_response(conn, 200) =~ "We'll send a code to m•••@example.com."

    conn = post(recycle(conn), ~p"/sign/#{token}/code")
    assert html_response(conn, 200) =~ "Enter your code"

    assert_email_sent(fn email ->
      send(self(), {:code, Regex.run(~r/\d{6}/, email.subject)})
    end)

    assert_received {:code, [code]}

    conn = post(recycle(conn), ~p"/sign/#{token}/verify", %{"code" => %{"code" => code}})
    assert redirected_to(conn) == ~p"/sign/#{token}/review"

    conn = get(recycle(conn), ~p"/sign/#{token}/review")
    assert html_response(conn, 200) =~ "Rent is due on the 1st."

    # The checkbox's hidden input posts "false" when the box is left unticked.
    conn =
      post(recycle(conn), ~p"/sign/#{token}/sign", %{
        "signature" => %{"consent" => "false", "signer_name" => "Mary Smith"}
      })

    assert redirected_to(conn) == ~p"/sign/#{token}/review"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Tick the box"

    conn =
      post(recycle(conn), ~p"/sign/#{token}/sign", %{
        "signature" => %{"consent" => "true", "signer_name" => "Mary Smith"}
      })

    assert html_response(conn, 200) =~ "Signed. Countersign Demo has been told."

    signed = Agreements.get_agreement!(agreement.id)
    assert signed.signed_by_name == "Mary Smith"
    assert signed.signed_method == "typed"
    assert signed.signed_at

    assert html_response(get(build_conn(), ~p"/sign/#{token}"), 410) =~ "can't be used"
  end

  test "an unknown link answers 404 with no name", %{conn: conn} do
    conn = get(conn, ~p"/sign/#{String.duplicate("a", 43)}")
    html = html_response(conn, 404)
    assert html =~ "This link can't be used."
    refute html =~ "Countersign Demo to send"
  end

  test "the review page needs a verified code", %{conn: conn} do
    {:ok, agreement} = Agreements.create_agreement(%{"title" => "T", "body" => "B"})

    {:ok, request} =
      Demo.Signing.send_for_signature(agreement, %{"name" => "M", "email" => "m@example.com"})

    {:ok, url} = Countersign.Requests.link_url(Demo.Signing.config(), request)
    token = url |> String.split("/") |> List.last()

    assert redirected_to(get(conn, ~p"/sign/#{token}/review")) == ~p"/sign/#{token}"
  end
end
