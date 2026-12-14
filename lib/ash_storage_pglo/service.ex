defmodule AshStoragePGLO.Service do
  @moduledoc """
  `AshStorage.Service` backend that stores attachment bytes as PostgreSQL
  large objects via `pg_large_objects`.

  Requires an explicit mapping resource (see `AshStoragePGLO.Resource`) to
  translate between `AshStorage` string keys and large-object oids.

  ## Configuration

  Declare it on the blob resource, under a name:

      services do
        service :primary,
                {AshStoragePGLO.Service, lo_resource: MyApp.StorageLO, base_url: "/storage"}
      end

  Mount `AshStorage.Plug.Proxy` on that name to serve downloads:

      forward "/storage", AshStorage.Plug.Proxy,
        blob_resource: MyApp.StorageBlob,
        service: :primary

  ## Options

  - `:lo_resource` — required. The `AshStoragePGLO.Resource` mapping resource.
  - `:base_url` — the path where `AshStorage.Plug.Proxy` is mounted. Without
    it the service grants no `:url`.

  ## Capabilities

  `:logical_checksum`, `:range` and `:serve_by_key`, and `:url` with a
  `:base_url`. A read streams the large object in chunks of the mapping
  resource's `bufsize`, each in a transaction of its own, so the stream can
  be consumed outside one.
  """

  use AshStorage.Service

  alias AshStorage.Error
  alias AshStorage.Service.Context
  alias AshStorage.Service.Source
  alias PgLargeObjects.LargeObject

  require Ash.Query

  @impl true
  def capabilities(%Context{service_opts: opts}) do
    granted = [:logical_checksum, :range, :serve_by_key]
    if Keyword.get(opts, :base_url), do: [:url | granted], else: granted
  end

  @impl true
  def upload(key, %Source{} = source, %Context{} = ctx) when is_binary(key) do
    resource = resource!(ctx)
    repo = repo(resource)
    {:sha256, expected} = Source.checksum(source, :sha256)
    ref = make_ref()

    result =
      repo.transaction(fn ->
        with {:ok, _row} <-
               Ash.create(resource, %{key: key, data: hashing(source, ref)}, action: :import),
             ^expected <- received_hash(ref) do
          :ok
        else
          {:error, _} -> repo.rollback(error(Error.Unavailable, ctx, :upload, key))
          actual -> repo.rollback(mismatch(ctx, key, expected, actual))
        end
      end)

    _ = received_hash(ref)

    with {:ok, :ok} <- result, do: {:ok, %{}}
  end

  @impl true
  def stream(key, %Context{} = ctx, opts) when is_binary(key) do
    resource = resource!(ctx)

    with {:ok, oid, size} <- locate(resource, ctx, :stream, key) do
      {first, stop} = bounds(Keyword.get(opts, :range), size)
      {:ok, chunks(resource, ctx, key, oid, first, stop)}
    end
  end

  @impl true
  def head(key, %Context{} = ctx) when is_binary(key) do
    with {:ok, _oid, size} <- locate(resource!(ctx), ctx, :head, key) do
      {:ok, %{byte_size: size, checksum: nil, content_type: nil}}
    end
  end

  @impl true
  def delete(key, %Context{} = ctx) when is_binary(key) do
    result =
      ctx
      |> resource!()
      |> Ash.Query.filter(key == ^key)
      |> Ash.bulk_destroy(:destroy, %{})

    case result do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{} -> {:error, error(Error.Unavailable, ctx, :delete, key)}
    end
  end

  @impl true
  def url(key, %Context{service_opts: opts} = ctx, %AshStorage.Service.UrlOptions{}) do
    case Keyword.get(opts, :base_url) do
      nil -> {:error, error(Error.Invalid, ctx, :url, key, :missing_base_url)}
      base_url -> {:ok, "#{base_url}/#{key}"}
    end
  end

  defp resource!(%Context{service_opts: opts}), do: Keyword.fetch!(opts, :lo_resource)

  defp repo(resource), do: AshPostgres.DataLayer.Info.repo(resource, :mutate)

  # The source's bytes; once consumed, their SHA-256 is sent to this process
  defp hashing(source, ref) do
    owner = self()

    Stream.transform(
      Source.stream(source),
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

  defp mismatch(ctx, key, expected, actual) do
    %Error.ChecksumMismatch{
      service: ctx.service,
      operation: :upload,
      key: key,
      algorithm: :sha256,
      expected: expected,
      actual: actual
    }
  end

  defp locate(resource, ctx, operation, key) do
    repo = repo(resource)

    result =
      repo.transaction(fn ->
        with {:ok, %{oid: oid}} <- Ash.get(resource, key, not_found_error?: false),
             {:ok, lob} <- LargeObject.open(repo, oid),
             {:ok, size} <- LargeObject.size(lob) do
          {oid, size}
        else
          _ -> repo.rollback(:not_found)
        end
      end)

    case result do
      {:ok, {oid, size}} -> {:ok, oid, size}
      {:error, _} -> {:error, error(Error.NotFound, ctx, operation, key)}
    end
  end

  # The first byte to read and the one after the last, within the object
  defp bounds(nil, size), do: {0, size}
  defp bounds({first, nil}, size), do: {min(first, size), size}
  defp bounds({first, last}, size), do: {min(first, size), min(last + 1, size)}

  defp chunks(resource, ctx, key, oid, first, stop) do
    bufsize = AshStoragePGLO.Resource.Info.bufsize(resource)

    Stream.unfold(first, fn
      position when position >= stop ->
        nil

      position ->
        case read(resource, oid, position, min(bufsize, stop - position)) do
          {:ok, ""} -> nil
          {:ok, chunk} -> {chunk, position + byte_size(chunk)}
          {:error, _} -> raise error(Error.NotFound, ctx, :stream, key)
        end
    end)
  end

  defp read(resource, oid, position, length) do
    repo = repo(resource)

    repo.transaction(fn ->
      with {:ok, lob} <- LargeObject.open(repo, oid),
           {:ok, _position} <- LargeObject.seek(lob, position),
           {:ok, chunk} <- LargeObject.read(lob, length) do
        chunk
      else
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  end

  defp error(module, ctx, operation, key) do
    module.exception(service: ctx.service, operation: operation, key: key)
  end

  defp error(module, ctx, operation, key, reason) do
    module.exception(service: ctx.service, operation: operation, key: key, reason: reason)
  end
end
