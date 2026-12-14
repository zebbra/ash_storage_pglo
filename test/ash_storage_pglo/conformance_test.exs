defmodule AshStoragePGLO.ConformanceTest do
  use AshStorage.Service.Conformance,
    service:
      {AshStoragePGLO.Service, lo_resource: AshStoragePGLO.Test.StorageLO, base_url: "/storage"}

  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(AshStoragePGLO.Test.Repo)
  end
end
