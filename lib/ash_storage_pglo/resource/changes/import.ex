defmodule AshStoragePGLO.Resource.Changes.Import do
  @moduledoc """
  Change for the `:import` create action on `AshStoragePGLO.Resource` resources.

  Runs inside the action's transaction. Imports the `:data` argument into a
  new PostgreSQL large object via `PgLargeObjects.import/3` and force-changes
  `:oid` on the changeset. With a `:sha256` argument, the base64 SHA-256 of the
  imported bytes must match it, else the action fails with an
  `Ash.Error.Changes.InvalidArgument` on `:sha256` whose value is the actual
  checksum, and the large object is rolled back with it.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias AshPostgres.DataLayer.Info

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      resource = changeset.resource
      data = Ash.Changeset.get_argument(changeset, :data)
      expected = Ash.Changeset.get_argument(changeset, :sha256)
      repo = Info.repo(resource)
      bufsize = AshStoragePGLO.Resource.Info.bufsize(resource)
      ref = make_ref()

      {:ok, oid} = PgLargeObjects.import(repo, hashing(data, ref), bufsize: bufsize)

      case received_hash(ref) do
        actual when is_nil(expected) or actual == expected ->
          Ash.Changeset.force_change_attribute(changeset, :oid, oid)

        actual ->
          Ash.Changeset.add_error(
            changeset,
            InvalidArgument.exception(
              field: :sha256,
              value: actual,
              message: "does not match the data"
            )
          )
      end
    end)
  end

  # The data unchanged; its SHA-256 is sent to this process once it is consumed
  defp hashing(data, ref) when is_binary(data) do
    send(self(), {ref, Base.encode64(:crypto.hash(:sha256, data))})
    data
  end

  defp hashing(data, ref) do
    owner = self()

    Stream.transform(
      data,
      fn -> :crypto.hash_init(:sha256) end,
      fn chunk, hash -> {[chunk], :crypto.hash_update(hash, chunk)} end,
      fn hash -> send(owner, {ref, Base.encode64(:crypto.hash_final(hash))}) end
    )
  end

  defp received_hash(ref) do
    receive do
      {^ref, hash} -> hash
    after
      0 -> nil
    end
  end
end
