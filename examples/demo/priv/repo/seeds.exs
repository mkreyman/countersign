# One agreement to sign, so the demo has something on its first page.
#
#     mix run priv/repo/seeds.exs

if Demo.Agreements.list_agreements(limit: 1) == [] do
  {:ok, _agreement} =
    Demo.Agreements.create_agreement(%{
      "title" => "Dog-walking agreement",
      "body" => """
      The walker will walk Biscuit every weekday at noon for 30 minutes.
      The owner will pay $15 per walk, invoiced monthly.
      Either party may end this agreement with one week's notice.
      """
    })
end
