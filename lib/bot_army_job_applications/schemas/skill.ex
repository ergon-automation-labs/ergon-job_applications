defmodule BotArmyJobApplications.Schemas.Skill do
  @moduledoc """
  Ecto schema for skills.
  """

  use Ecto.Schema
  import Ecto.Changeset

  # `skills` carries `slug`, `version`, `is_active` and `markdown_content` with
  # NOT NULL defaults, and a unique index on `(tenant_id, slug, is_active)`. The
  # schema did not name them, so every insert took `slug = ''` from the default
  # and the second skill of a resume violated the index — an import could never
  # have stored two skills. They are declared here so a resume's skills can carry
  # a slug that is unique to that resume.

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @foreign_key_type Ecto.UUID

  schema "skills" do
    field(:resume_id, :string)
    field(:name, :string)
    field(:tags, :map)
    field(:proficiency, :string)
    field(:years, :integer)

    field(:slug, :string, default: "")
    field(:version, :integer, default: 1)
    field(:is_active, :boolean, default: true)

    field(:tenant_id, :binary_id)
    field(:user_id, :binary_id)
    timestamps()
  end

  @doc false
  def changeset(skill, attrs) do
    skill
    |> cast(attrs, [
      :resume_id,
      :name,
      :tags,
      :proficiency,
      :years,
      :tenant_id,
      :user_id,
      :slug,
      :version,
      :is_active
    ])
    |> validate_required([:resume_id, :name, :tenant_id])
    |> unique_constraint(:slug, name: :skills_tenant_id_slug_is_active_index)
  end
end
