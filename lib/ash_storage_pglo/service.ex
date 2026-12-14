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

  alias Ash.Error.Changes.InvalidArgument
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
    {:sha256, expected} = Source.checksum(source, :sha256)
    input = %{key: key, data: Source.stream(source), sha256: expected}

    case Ash.create(resource!(ctx), input, action: :import) do
      {:ok, _row} -> {:ok, %{}}
      {:error, error} -> {:error, upload_error(error, ctx, key, expected)}
    end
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

  defp upload_error(error, ctx, key, expected) do
    case Enum.find(Map.get(error, :errors, []), &match?(%InvalidArgument{field: :sha256}, &1)) do
      %InvalidArgument{value: actual} ->
        %Error.ChecksumMismatch{
          service: ctx.service,
          operation: :upload,
          key: key,
          algorithm: :sha256,
          expected: expected,
          actual: actual
        }

      nil ->
        error(Error.Unavailable, ctx, :upload, key)
    end
  end

  defp locate(resource, ctx, operation, key) do
    result =
      Ash.transact(resource, fn ->
        with {:ok, %{oid: oid}} <- Ash.get(resource, key, not_found_error?: false),
             {:ok, lob} <- LargeObject.open(repo(resource), oid),
             {:ok, size} <- LargeObject.size(lob) do
          {oid, size}
        else
          _ -> {:error, :not_found}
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
