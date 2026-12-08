import Linen.Control.Monad.Effect.PostgreSQL
import Linen.Control.Monad.Effect.SecretStore
import Linen.Control.Monad.Effect.ObjectStore
import Linen.Control.Monad.Effect.Connector

namespace RuntimeFixture
open Control.Monad.Effect

abbrev compute : PostgreSQL.Capability :=
  { host := "127.0.0.1", port := TEST_POSTGRES_PORT, database := "postgres", user := "compute_owner",
    canSelect := true }

/-- Count rows in the fixture actor's actual SCRAM-authenticated schema. -/
def rows : Eff [PostgreSQL.PostgreSQL compute] Nat := do
  return (← PostgreSQL.select { schema := "compute_owner", name := "notes" }).rows.size

/-- Ask Lun to refuse a query outside the bound schema. -/
def foreign : Eff [PostgreSQL.PostgreSQL compute] Nat := do
  return (← PostgreSQL.select { schema := "other_user", name := "notes" }).rows.size

abbrev secrets : SecretStore.Capability :=
  { canGetValue := true, scopes := [{ namePrefix := [] }] }

/-- Read the graph-bound value from the local Vault fixture. -/
def readSecret : Eff [SecretStore.SecretStore secrets] String := do
  return (← SecretStore.getString ["token"]).toOption.getD "backend refusal"

abbrev objects : ObjectStore.Capability :=
  { canGet := true, scopes := [ObjectStore.under "bucket" ["reports"]] }

/-- Read the object using the bound bucket and brokered operation. -/
def getObject : Eff [ObjectStore.ObjectStore objects] String := do
  return (← ObjectStore.getString "bucket" ["reports", "file"]).toOption.getD "backend refusal"

abbrev connector : Connector.Capability :=
  { provider := "s3", connection := "connection",
    scopes := [{ operation := "objects.read", root := ["reports"] }] }

/-- Call the same object read through the generic Connector interpreter. -/
def relay : Eff [Connector.Connector connector] Lean.Json :=
  Connector.call "objects.read" ["reports", "file"]

end RuntimeFixture
