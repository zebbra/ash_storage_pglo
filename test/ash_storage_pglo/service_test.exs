defmodule AshStoragePGLO.ServicePostgresTest do
  use AshStoragePGLO.RepoCase, async: true

  alias AshStorage.Service.{Context, Source, UrlOptions}
  alias AshStoragePGLO.Service
  alias AshStoragePGLO.Test.{Repo, StorageLO, StorageLOSmallBufsize}

  defp ctx(opts \\ []), do: Context.new([lo_resource: StorageLO] ++ opts)

  defp read(key, ctx, opts \\ []) do
    {:ok, chunks} = Service.stream(key, ctx, opts)
    Enum.to_list(chunks)
  end

  test "grants :url only with a base_url" do
    assert :url in Service.capabilities(ctx(base_url: "/storage"))
    refute :url in Service.capabilities(ctx())
  end

  test "url/3 without a base_url is Invalid" do
    assert {:error, %AshStorage.Error.Invalid{reason: :missing_base_url}} =
             Service.url("abc", ctx(), %UrlOptions{})
  end

  test "streams the object in chunks of the resource's bufsize" do
    small = Context.new(lo_resource: StorageLOSmallBufsize)
    assert {:ok, %{}} = Service.upload("chunks.txt", Source.new("0123456789"), small)

    assert read("chunks.txt", small) == ["0123", "4567", "89"]
    assert read("chunks.txt", small, range: {3, 8}) == ["3456", "78"]
  end

  test "delete removes the mapping row and the underlying large object" do
    assert {:ok, %{}} = Service.upload("gone.txt", Source.new("bytes"), ctx())
    %StorageLO{oid: oid} = Ash.get!(StorageLO, "gone.txt")

    assert :ok = Service.delete("gone.txt", ctx())

    assert %{num_rows: 0} =
             Repo.query!("SELECT 1 FROM pg_largeobject_metadata WHERE oid = $1", [oid])
  end

  test "a refused upload leaves no large object behind" do
    %{rows: [[before]]} = Repo.query!("SELECT count(*) FROM pg_largeobject_metadata")

    source = %{
      Source.new("changed")
      | checksum: {:sha256, Base.encode64(:crypto.hash(:sha256, "x"))}
    }

    assert {:error, %AshStorage.Error.ChecksumMismatch{}} =
             Service.upload("bad.txt", source, ctx())

    assert %{rows: [[^before]]} = Repo.query!("SELECT count(*) FROM pg_largeobject_metadata")
  end
end
