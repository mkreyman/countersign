defmodule Countersign.Web.DocumentControllerTest do
  use Countersign.DataCase, async: true

  import Phoenix.ConnTest
  import Plug.Conn

  alias Countersign.Request
  alias Countersign.Requests
  alias Countersign.Test.Router
  alias Countersign.Test.SigningConfig

  @recipient %{
    role: "client",
    signer_name: "Mary Smith",
    signer_relationship: "self",
    delivery_channel: "email",
    to_address: "Mary.Smith@Example.com"
  }

  setup %{scope_id: scope_id} do
    config = SigningConfig.config()
    TestHost.put_subject(scope_id, "agreement", "a-1")
    ref = %{scope_id: scope_id, subject_type: "agreement", subject_id: "a-1", sent_by_ref: "u-1"}
    {:ok, [request]} = Requests.send(config, ref, [@recipient])
    {:ok, url} = Requests.link_url(config, request)
    :ok = Requests.request_code(config, request)

    {:ok, request} =
      Requests.verify_code(config, request, TestHost.last_code(scope_id, request.id))

    %{config: config, request: request, token: url |> String.split("/") |> List.last()}
  end

  defp get_as(request, path) do
    session =
      if request,
        do: %{
          "remote_signing" => %{
            "request_id" => request.id,
            "verified_at" => System.os_time(:second)
          }
        },
        else: %{}

    build_conn(:get, path)
    |> init_test_session(session)
    |> Router.call(Router.init([]))
  end

  describe "the document" do
    test "renders the PDF inline, uncached, frameable only by the page", ctx do
      conn = get_as(ctx.request, "/sign/#{ctx.token}/document")

      assert conn.status == 200
      assert conn.resp_body == "%PDF-1.7 review agreement a-1"
      assert get_resp_header(conn, "content-type") == ["application/pdf"]
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert get_resp_header(conn, "content-disposition") == [~s(inline; filename="document.pdf")]
      assert get_resp_header(conn, "content-security-policy") == ["frame-ancestors 'self'"]

      assert {:view, id, %{purpose: :review}} =
               List.last(TestHost.recorded(ctx.scope_id, :audits))

      assert id == ctx.request.id
    end

    test "downloads it as an attachment", ctx do
      conn = get_as(ctx.request, "/sign/#{ctx.token}/document?download=1")
      assert ["attachment; " <> _] = get_resp_header(conn, "content-disposition")
    end

    test "a changed document supersedes the request and answers 410", ctx do
      TestHost.put_subject(ctx.scope_id, "agreement", "a-1", hash: TestHost.hash("v2"))
      conn = get_as(ctx.request, "/sign/#{ctx.token}/document")

      assert conn.status == 410
      assert conn.resp_body =~ "changed after it was sent"
      assert %Request{status: :superseded} = Repo.get!(Request, ctx.request.id)
    end

    test "without a verified code it goes back to the landing page", ctx do
      conn = get_as(nil, "/sign/#{ctx.token}/document")
      assert redirected_to(conn) == "/sign/#{ctx.token}"
    end
  end

  describe "the copy" do
    test "a signed request's copy downloads; a pending one has none", ctx do
      assert redirected_to(get_as(ctx.request, "/sign/#{ctx.token}/copy")) ==
               "/sign/#{ctx.token}"

      {:ok, consented} = Requests.consent(ctx.config, ctx.request, %{})

      {:ok, _signed} =
        Requests.sign(ctx.config, consented, %{signer_name: "M", method: :typed, token: ctx.token})

      conn = get_as(ctx.request, "/sign/#{ctx.token}/copy")

      assert conn.status == 200
      assert conn.resp_body == "%PDF-1.7 copy agreement a-1"

      assert {:view, _request, %{purpose: :copy}} =
               List.last(TestHost.recorded(ctx.scope_id, :audits))

      assert get_resp_header(conn, "content-disposition") ==
               [~s(attachment; filename="signed-document.pdf")]
    end
  end
end
