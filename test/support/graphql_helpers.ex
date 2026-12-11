defmodule AshFeatureFlags.Test.GraphQL.Helpers do
  @moduledoc false
  # Fixtures shared by the GraphQL and JSON:API tests.

  @pro_rule %{
    "id" => "pro",
    "conditions" => [%{"attribute" => "actor.plan", "operator" => "eq", "values" => ["pro"]}],
    "variant" => "on"
  }

  @doc "A rule serving `on` to actors whose plan is `pro`."
  def pro_rule, do: @pro_rule

  @doc "An actor (not persisted) with the given plan."
  def user(plan) do
    struct(AshFeatureFlags.Test.User,
      id: Ash.UUID.generate(),
      email: "#{plan}@example.com",
      plan: plan
    )
  end

  @doc "Destroys every record of an ETS resource, without notifications."
  def clear!(resource) do
    resource
    |> Ash.read!(authorize?: false)
    |> Enum.each(
      &Ash.destroy!(&1, authorize?: false, action: :destroy, return_notifications?: true)
    )
  end

  @doc "Creates a flag through the resource's `create` action (notifications are sent)."
  def create_flag!(resource, attrs, opts \\ []) do
    resource
    |> Ash.Changeset.for_create(:create, Map.new(attrs), Keyword.merge([authorize?: false], opts))
    |> Ash.create!()
  end
end
