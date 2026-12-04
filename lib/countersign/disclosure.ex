defmodule Countersign.Disclosure do
  @moduledoc """
  The package's default consumer disclosure: what a signer reads and accepts
  before an electronic signature, in the spirit of the U.S. ESIGN Act's
  consumer consent (15 U.S.C. 7001(c)). It says what will be signed
  electronically, that the signer may sign on paper instead, that consent may
  be withdrawn before signing, what the signer needs to read the document, how
  to get a copy, and that the sender keeps the record.

  A host uses it unless its `Countersign.Config` names another `:disclosure`
  (`%{version: pos_integer, text: String.t()}`). A request stores the
  `version` and `sha256` its signer accepted, so a later change to the text
  never rewrites what an earlier signer saw: change the text, bump the
  version.

  Paragraphs are separated by a blank line.
  """

  @version 1

  @text """
  You are asked to sign the document on the next page electronically. Your electronic signature has the same effect as your signature on paper.

  You do not have to sign electronically. You can choose "Sign on paper instead" and the sender will be told to arrange a paper copy for you to sign. There is no charge for this.

  You can withdraw this consent at any time before you sign, by choosing "Sign on paper instead" or by leaving this page. Withdrawing does not undo a signature you have already given.

  To read and sign the document you need a device with a current web browser that can show PDF documents, and access to the email address or phone number this link was sent to.

  After you sign, you can download a copy of the signed document from this link for 30 days. You can also ask the sender for a paper copy at any time.

  The sender keeps the signed document, and a record of when and how it was signed, as part of their records.
  """

  @doc "The disclosure's version."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The disclosure's text, paragraphs separated by a blank line."
  @spec text() :: String.t()
  def text, do: String.trim(@text)

  @doc "The SHA-256 of `text/0`, 64 lowercase hex characters."
  @spec sha256() :: String.t()
  def sha256, do: :crypto.hash(:sha256, text()) |> Base.encode16(case: :lower)

  @doc "The disclosure as `Countersign.Config` holds it."
  @spec default() :: Countersign.Config.disclosure()
  def default, do: %{version: version(), text: text(), sha256: sha256()}

  @doc "The text's paragraphs, for a page to render one by one."
  @spec paragraphs(String.t()) :: [String.t()]
  def paragraphs(text),
    do: text |> String.split(~r/\n\s*\n/, trim: true) |> Enum.map(&String.trim/1)
end
