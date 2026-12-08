import Linen.Network.Socket
import Linen.Network.WebApp.Server
import Linen.Data.Hex
import Lean.Data.Json

open Lean Network.WebApp

private def brokerReply (body : String) : Except String Json := do
  let request ← Json.parse body
  let call ← request.getObjVal? "call"
  let resource ← call.getObjVal? "resource"
  unless (← call.getObjValAs? String "kind") == "connector" &&
         (← call.getObjValAs? String "operation") == "objects.read" &&
         (← request.getObjValAs? String "orgId") == "org-1" &&
         (← call.getObjValAs? String "account") == "user-1/conn-1" &&
         resource == toJson ["reports", "invoice.json"] &&
         (call.getObjVal? "url").isOk == false do
    throw "wire-contract-refused"
  let payload := Json.mkObj [("resource", resource)]
  return Json.mkObj [("status", toJson (200 : Nat)), ("headers", Json.mkObj []),
    ("body", toJson (Data.Hex.encode payload.compress.toUTF8))]

private def readBody (request : Request) : IO ByteArray := do
  let mut body := ByteArray.empty
  repeat
    let chunk ← getRequestBodyChunk request
    if chunk.isEmpty then break
    body := body ++ chunk
  return body

open Network.HTTP.Types in
private def localOnly (route : Request → IO Response) : Application := fun request respond =>
  AppM.respondIO respond do
    if request.rawPathInfo == "/_health" then return responseLBS status200 [] "ok"
    route request

open Network.HTTP.Types in
private def broker (request : Request) : IO Response := do
  unless request.rawPathInfo == "/v0/egress" do return responseLBS status404 [] "{}"
  match brokerReply (String.fromUTF8! (← readBody request)) with
  | .ok reply => return responseLBS status200 [(hContentType, "application/json")] reply.compress
  | .error _ => return responseLBS status403 [] "{\"error\":\"wire-contract-refused\"}"

private def authHeader (request : Request) : String :=
  ((request.requestHeaders.find? (·.1 == Data.CI.mk' "Authorization")).map (·.2)).getD ""

open Network.HTTP.Types in
private def vault (root : System.FilePath) (request : Request) : IO Response := do
  let headers : ResponseHeaders := [(hContentType, "application/json")]
  unless authHeader request == "Bearer fixture-vault" do return responseLBS status403 headers "{}"
  let "v1" :: "secret" :: "data" :: parts := request.pathInfo
    | return responseLBS status404 headers "{}"
  unless !parts.isEmpty && parts.all (fun part => !part.isEmpty &&
      part.all (fun char => char.isAlphanum || char == '-' || char == '_')) do
    return responseLBS status404 headers "{}"
  let file := (parts.foldl (· / ·) root).withExtension "json"
  unless ← file.pathExists do return responseLBS status404 headers "{}"
  return responseLBS status200 headers ("{\"data\":" ++ (← IO.FS.readFile file) ++ "}")

open Network.HTTP.Types in
private def objectStore (log : System.FilePath) (request : Request) : IO Response := do
  let signed := (authHeader request).startsWith "AWS4-HMAC-SHA256 "
  unless signed && request.rawPathInfo == "/bucket/reports/file" do
    return responseLBS status403 [] "{}"
  let file ← IO.FS.Handle.mk log .append
  file.putStrLn request.rawPathInfo
  return responseLBS status200 [(hContentType, "application/json")] "{\"native\":true}"

private def listen (port : String) (route : Request → IO Response) : IO Unit := do
  let some number := port.toNat? | throw (IO.userError "expected a port number")
  Network.WebApp.Server.runSettings { settingsPort := number.toUInt16, settingsHost := "127.0.0.1" }
    (localOnly route)

/-- Reserve an ephemeral loopback port, or run the local broker wire fixture. -/
def main : List String → IO Unit
  | ["port"] => do
    let socket ← Network.Socket.listenTCP "127.0.0.1" 0
    try IO.println (← Network.Socket.getSockName socket).port
    finally discard <| Network.Socket.close socket
  | ["broker", port] => listen port broker
  | ["vault", port, root] => listen port (vault ⟨root⟩)
  | ["storage", port, log] => listen port (objectStore ⟨log⟩)
  | _ => throw (IO.userError "usage: lun-test-peer port | broker PORT | vault PORT ROOT | storage PORT LOG")
