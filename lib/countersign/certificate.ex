defmodule Countersign.Certificate do
  @moduledoc """
  The signing certificate: one page saying who signed what, proven how, and
  when, built from the signed request and two labels the host gives
  (`c:Countersign.Signable.type_label/1` and
  `c:Countersign.Signable.role_label/2`).

  It holds the agency, the subject's kind and id, the content hash the
  signature was taken against, the signer's name as signed, role and
  relationship, the delivery channel and the address hint, the first send
  and every resend, every code verification, the consent version and the
  disclosure's hash, the time of signing, the method, the signer's IP
  address and user agent, and the host's signature reference. It holds no
  address, no signature image and nothing of the subject's content.

  `html/4` builds a self-contained page (its CSS inline, nothing fetched);
  `render/3` turns it into a PDF through `c:Countersign.Host.html_to_pdf/1`.
  `Countersign.Workers.Certificate` renders and stores it.

  ## Options

    * `:time_zone` - a time zone name; each time is then shown in it as
      well as in UTC. Shifting needs the host's time zone database
      (`Calendar.put_time_zone_database/1`). Default: UTC only.
  """

  alias Countersign.Certificate.HTML
  alias Countersign.Config
  alias Countersign.Request
  alias Phoenix.HTML.Safe

  @typedoc "The facts the page shows."
  @type facts :: %{
          agency: String.t(),
          type_label: String.t(),
          subject_id: String.t(),
          content_sha256: String.t(),
          signer_name: String.t(),
          role_label: String.t(),
          relationship: String.t() | nil,
          delivery_channel: atom(),
          to_hint: String.t(),
          sent_at: DateTime.t(),
          resent_times: [DateTime.t()],
          unrecorded_resends: non_neg_integer(),
          last_sent_at: DateTime.t() | nil,
          verified_times: [DateTime.t()],
          consent_version: pos_integer() | nil,
          consent_sha256: String.t() | nil,
          signed_at: DateTime.t(),
          sign_method: :drawn | :typed | nil,
          sign_ip: String.t() | nil,
          sign_user_agent: String.t() | nil,
          signature_ref: String.t()
        }

  @doc "The facts of a signed `request` on `subject`."
  @spec facts(Config.t(), Request.t(), Countersign.Signable.subject()) :: facts()
  def facts(%Config{} = config, %Request{status: :signed} = request, subject) do
    %{
      agency: config.host.display_name(request.scope_id),
      type_label: config.signable.type_label(subject),
      subject_id: request.subject_id,
      content_sha256: request.content_sha256,
      signer_name: request.signer_name,
      role_label: config.signable.role_label(subject, request.role),
      relationship: request.signer_relationship,
      delivery_channel: request.delivery_channel,
      to_hint: request.to_hint,
      sent_at: request.inserted_at,
      resent_times: request.resent_times,
      # Resends from before migration version 2 kept no time of their own.
      unrecorded_resends: max(request.send_count - 1 - length(request.resent_times), 0),
      last_sent_at: request.last_sent_at,
      verified_times: request.verified_times,
      consent_version: request.consent_version,
      consent_sha256: request.consent_sha256,
      signed_at: request.signed_at,
      sign_method: request.sign_method,
      sign_ip: request.sign_ip,
      sign_user_agent: request.sign_user_agent,
      signature_ref: request.signature_ref
    }
  end

  @doc "The certificate of a signed `request` on `subject`, as a self-contained HTML page."
  @spec html(Config.t(), Request.t(), Countersign.Signable.subject(), keyword()) :: iodata()
  def html(%Config{} = config, %Request{status: :signed} = request, subject, opts \\ []) do
    %{facts: facts(config, request, subject), time_zone: Keyword.get(opts, :time_zone)}
    |> HTML.page()
    |> Safe.to_iodata()
  end

  @doc """
  The certificate of a signed `request` as a PDF: the subject fetched in the
  request's scope, the page built by `html/4` and rendered by the host.
  Answers `{:error, :not_found}` when the subject is gone and the host's
  error when rendering fails.
  """
  @spec render(Config.t(), Request.t(), keyword()) ::
          {:ok, binary()} | {:error, :not_found | term()}
  def render(%Config{} = config, %Request{status: :signed} = request, opts \\ []) do
    with {:ok, subject} <-
           config.signable.fetch(request.scope_id, request.subject_type, request.subject_id) do
      render(config, request, subject, opts)
    end
  end

  @doc "As `render/3`, for a `subject` the caller has already fetched."
  @spec render(Config.t(), Request.t(), Countersign.Signable.subject(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  def render(%Config{} = config, %Request{status: :signed} = request, subject, opts),
    do: config.host.html_to_pdf(html(config, request, subject, opts))
end
