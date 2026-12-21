{-# LANGUAGE OverloadedStrings #-}

{- | Entorno compartido por las llamadas al nodo y traducción de sus errores.

Importa el SDK (comprobado por @scripts/check-boundaries.sh@). Está separado de
"Solpus.Client.Rpc" para que las lecturas, la confirmación y el envío
compartan el mismo entorno y la misma traducción de errores sin importarse
entre sí.

__Nunca se escribe la URL del nodo__ en un error: puede llevar una clave de
API, y @show@ de una 'HttpException' incluye la petición completa.
-}
module Solpus.Client.Env
  ( Env (..)
  , newEnv
  , newEnvWith
  , providerOf
  , confirmedOptions
  , translating
  , classifyJsonRpc
  , classifyHttp
  , classifyWeb3
  , bounded
  ) where

import Control.Exception (Handler (..), catches)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client
  ( HttpException (..)
  , HttpExceptionContent (..)
  , Manager
  , ManagerSettings (managerResponseTimeout)
  , newManager
  , responseStatus
  , responseTimeoutMicro
  )
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types.Status (statusCode)
import Network.JsonRpc.TinyClient (JsonRpcException (..))
import Network.JsonRpc.TinyClient qualified as Rpc
import Network.Solana.RPC.HTTP.Types
  ( ConfigurationObject (..)
  , defaultConfigObject
  )
import Network.Web3.Provider (Provider (HttpProvider), Web3Error (..))
import Solpus.Client.Config (Config, configEndpoint, configTimeoutSeconds, endpointText)
import Solpus.Client.Wallet (Wallet)
import Solpus.Core.Error (SolpusError (..))

-- | Configuración y gestor de conexiones HTTP compartidos entre llamadas.
data Env = Env
  { envConfig :: !Config
  , envManager :: !Manager
  , envWallet :: !(Maybe Wallet)
  -- ^ Clave de firma. Sin ella solo funcionan las lecturas.
  }

{- | Crea el entorno. Aplica el timeout de respuesta de la configuración; el
de conexión lo fija el sistema operativo.
-}
newEnv :: Config -> IO Env
newEnv config = newEnvWith config Nothing

-- | Como 'newEnv', con una wallet opcional para poder enviar transferencias.
newEnvWith :: Config -> Maybe Wallet -> IO Env
newEnvWith config wallet = do
  manager <-
    newManager
      tlsManagerSettings
        { managerResponseTimeout =
            responseTimeoutMicro (configTimeoutSeconds config * 1_000_000)
        }
  pure (Env config manager wallet)

providerOf :: Env -> Provider
providerOf = HttpProvider . T.unpack . endpointText . configEndpoint . envConfig

-- | Lecturas y envío a @confirmed@, independientemente de la configuración.
confirmedOptions :: ConfigurationObject
confirmedOptions = defaultConfigObject{commitment = Just "confirmed"}

{- | Traduce las dos familias de excepciones que el SDK lanza. Cualquier otra
se relanza.
-}
translating :: IO (Either SolpusError a) -> IO (Either SolpusError a)
translating action =
  action
    `catches` [ Handler (pure . Left . classifyJsonRpc)
              , Handler (pure . Left . classifyHttp)
              ]

-- | Error JSON-RPC del nodo, o respuesta que no se pudo interpretar.
classifyJsonRpc :: JsonRpcException -> SolpusError
classifyJsonRpc (CallException err) =
  RpcError (Rpc.errCode err) (T.take maxNodeTextChars (Rpc.errMessage err))
classifyJsonRpc (ParsingException why) = InvalidResponse (bounded why)

{- | Fallo de red. El texto es fijo por tipo de fallo y __no incluye la URL__
ni ninguna parte de la petición.
-}
classifyHttp :: HttpException -> SolpusError
classifyHttp (InvalidUrlException _ _) = NetworkFailure "la URL del nodo no es válida"
classifyHttp (HttpExceptionRequest _ content) = NetworkFailure $ case content of
  ConnectionTimeout -> "se agotó el tiempo para conectar con el nodo"
  ResponseTimeout -> "el nodo no respondió a tiempo"
  ConnectionFailure _ -> "no se pudo conectar con el nodo"
  TlsNotSupported -> "el nodo no admite TLS"
  StatusCodeException response _ ->
    "el nodo respondió con HTTP " <> T.pack (show (statusCode (responseStatus response)))
  _ -> "error de red al hablar con el nodo"

-- | Errores que el proveedor de @web3@ devuelve como valor.
classifyWeb3 :: Web3Error -> SolpusError
classifyWeb3 (JsonRpcFail why) = InvalidResponse ("fallo JSON-RPC: " <> bounded why)
classifyWeb3 (ParserFail why) = InvalidResponse ("respuesta ilegible: " <> bounded why)
classifyWeb3 (UserFail why) = InvalidResponse ("fallo del proveedor: " <> bounded why)

{- | Acota el texto que viene del nodo para que no pueda crecer sin límite.
| Tope de caracteres de cualquier texto que venga del nodo.
-}
maxNodeTextChars :: Int
maxNodeTextChars = 200

bounded :: String -> Text
bounded = T.take maxNodeTextChars . T.pack
