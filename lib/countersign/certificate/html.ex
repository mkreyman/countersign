defmodule Countersign.Certificate.HTML do
  @moduledoc """
  The signing certificate's page (`Countersign.Certificate.html/4`): one
  self-contained HTML document, its CSS inline, fetching nothing, so a PDF
  renderer with no network draws it whole.
  """
  use Phoenix.Component

  attr :facts, :map, required: true
  attr :time_zone, :string, default: nil

  @doc "The whole page."
  def page(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <title>Signing certificate</title>
        <style>
          body { font-family: Helvetica, Arial, sans-serif; color: #111827; font-size: 11pt; margin: 0; }
          main { padding: 32pt 36pt; }
          h1 { font-size: 18pt; margin: 0 0 4pt; }
          p.lead { color: #4b5563; margin: 0 0 18pt; }
          h2 { font-size: 12pt; margin: 18pt 0 6pt; border-bottom: 1px solid #d1d5db; padding-bottom: 3pt; }
          table { width: 100%; border-collapse: collapse; }
          th { text-align: left; width: 34%; font-weight: 600; vertical-align: top; padding: 3pt 8pt 3pt 0; }
          td { vertical-align: top; padding: 3pt 0; word-wrap: break-word; overflow-wrap: anywhere; }
          ul { margin: 0; padding-left: 14pt; }
          code { font-family: "Courier New", monospace; font-size: 9.5pt; word-break: break-all; }
        </style>
      </head>
      <body>
        <main>
          <h1>Signing certificate</h1>
          <p class="lead">
            {@facts.agency} · {@facts.type_label} signed by {@facts.signer_name}
          </p>

          <h2>Document</h2>
          <table>
            <tr><th>Agency</th><td>{@facts.agency}</td></tr>
            <tr><th>Document</th><td>{@facts.type_label}</td></tr>
            <tr><th>Document id</th><td><code>{@facts.subject_id}</code></td></tr>
            <tr>
              <th>Content hash (SHA-256)</th>
              <td><code>{@facts.content_sha256}</code></td>
            </tr>
          </table>

          <h2>Signer</h2>
          <table>
            <tr><th>Name as signed</th><td>{@facts.signer_name}</td></tr>
            <tr><th>Signed as</th><td>{@facts.role_label}</td></tr>
            <tr :if={@facts.relationship}>
              <th>Relationship</th><td>{@facts.relationship}</td>
            </tr>
            <tr>
              <th>Link sent by</th>
              <td>{channel(@facts.delivery_channel)} to {@facts.to_hint}</td>
            </tr>
          </table>

          <h2>Evidence</h2>
          <table>
            <tr><th>Link sent</th><td>{time(@facts.sent_at, @time_zone)}</td></tr>
            <tr :if={@facts.resent_times != [] or @facts.unrecorded_resends > 0}>
              <th>Sent again</th>
              <td>
                <ul>
                  <li :if={@facts.unrecorded_resends > 0}>
                    {@facts.unrecorded_resends} time(s) before times were recorded
                    (last send: {time(@facts.last_sent_at, @time_zone)})
                  </li>
                  <li :for={at <- @facts.resent_times}>{time(at, @time_zone)}</li>
                </ul>
              </td>
            </tr>
            <tr>
              <th>Code verified</th>
              <td>
                <ul :if={@facts.verified_times != []}>
                  <li :for={at <- @facts.verified_times}>{time(at, @time_zone)}</li>
                </ul>
                <span :if={@facts.verified_times == []}>not recorded</span>
              </td>
            </tr>
            <tr>
              <th>Agreed to sign electronically</th>
              <td :if={@facts.consent_version}>
                Disclosure version {@facts.consent_version},
                SHA-256 <code>{@facts.consent_sha256}</code>
              </td>
              <td :if={is_nil(@facts.consent_version)}>not recorded</td>
            </tr>
            <tr><th>Signed</th><td>{time(@facts.signed_at, @time_zone)}</td></tr>
            <tr><th>Method</th><td>{method(@facts.sign_method)}</td></tr>
            <tr><th>IP address</th><td>{@facts.sign_ip || "not recorded"}</td></tr>
            <tr><th>Browser</th><td>{@facts.sign_user_agent || "not recorded"}</td></tr>
            <tr>
              <th>Signature record</th>
              <td><code>{@facts.signature_ref}</code></td>
            </tr>
          </table>
        </main>
      </body>
    </html>
    """
  end

  defp channel(:email), do: "email"
  defp channel(:sms), do: "text message"
  defp channel(other), do: to_string(other)

  defp method(:drawn), do: "Drawn on screen"
  defp method(:typed), do: "Name typed"
  defp method(nil), do: "not recorded"

  # UTC always; the host's zone too when it names one.
  defp time(%DateTime{} = at, nil), do: utc(at)

  defp time(%DateTime{} = at, time_zone) do
    local = DateTime.shift_zone!(at, time_zone)
    "#{Calendar.strftime(local, "%B %-d, %Y %-I:%M:%S %p")} #{local.zone_abbr} (#{utc(at)})"
  end

  defp utc(at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")
end
