{-# LANGUAGE OverloadedStrings #-}

{- | Confirmación de transacciones: espera por WebSocket y consulta de estado.

Importa el SDK (comprobado por @scripts/check-boundaries.sh@).

__La verdad la decide el estado de la firma, no el texto del transporte.__
@awaitSignature@ del SDK devuelve un @Left String@ que mezcla un fallo en
cadena, un error RPC, una trama ilegible y un timeout, y deja pasar las
excepciones del transporte. Aquí el WebSocket solo sirve para enterarse
pronto; si no confirma, se consulta @getSignatureStatuses@ por HTTP y se
decide con lo que el nodo dice de la firma.

Una conexión por espera, que se cierra siempre (también si hay timeout).
Ningún error contiene la URL del nodo (la ruta de @wss://@ puede llevar una
clave de API).
-}
module Solpus.Client.Confirm
  ( WsOutcome (..)
  , awaitViaWebSocket
  , awaitIO
  , fetchSignatureStatus
  , fetchBlockHeight
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception
  ( Handler (..)
  , IOException
  , SomeAsyncException
  , SomeException
  , catches
  , fromException
  , throwIO
  )
import Data.Aeson (encode)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import Data.Word (Word64)
import Network.JsonRpc.TinyClient (JsonRpc (..))
import Network.Solana.Core.Crypto (unsafeSigFromString)
import Network.Solana.RPC.HTTP.Account (TransactionSignatureStatus (..), getSignatureStatuses)
import Network.Solana.RPC.HTTP.Types (ConfigurationObject)
import Network.Solana.RPC.WebSocket (RequestId (..), WsTransport (..), awaitSignature)
import Network.Web3.Provider (runWeb3With)
import Network.WebSockets qualified as WS
import Solpus.Client.Class (SignatureStatus (..), reachedLevel)
import Solpus.Client.Config (WsTarget (..), configEndpoint, wsTarget)
import Solpus.Client.Env
import Solpus.Core.Error (SolpusError (..))
import Solpus.Core.Types (Commitment (..), Signature, commitmentText, signatureText)
import System.Timeout (timeout)
import Wuss (runSecureClient)

-- | Cómo terminó la espera por WebSocket (sin interpretar textos del SDK).
data WsOutcome
  = -- | El nodo notificó que la firma llegó al nivel pedido, en este slot.
    WsConfirmed !Word64
  | {- | Se conectó, pero la espera acabó sin una confirmación (timeout, fallo
    en cadena, trama ilegible o conexión cerrada). Decide el estado.
    -}
    WsEnded
  | -- | No se pudo establecer la conexión (red, TLS o apretón de manos).
    WsUnavailable
  deriving (Eq, Show)

-- | Margen para conectar, además del tiempo de espera de la notificación.
connectGraceSeconds :: Int
connectGraceSeconds = 5

{- | Espera la notificación de la firma por WebSocket. Una conexión por espera.
Un servidor local (@http@ a localhost) usa @ws@; cualquier otro, @wss@ con la
validación de certificados por defecto de la librería TLS.
-}
awaitViaWebSocket :: Env -> Commitment -> Int -> Signature -> IO WsOutcome
awaitViaWebSocket env level seconds signature =
  fromMaybe WsUnavailable
    <$> ( timeout ((seconds + connectGraceSeconds) * 1_000_000) attempt
            `catches` [ Handler (\(_ :: IOException) -> pure (Just WsUnavailable))
                      , Handler (\(_ :: WS.ConnectionException) -> pure (Just WsEnded))
                      , Handler (\(_ :: WS.HandshakeException) -> pure (Just WsUnavailable))
                      , -- Los fallos de conexión y de TLS (rechazo, apretón de manos,
                        -- certificado) tienen tipos propios de la librería TLS. El
                        -- WebSocket solo acelera: si no hay, decide el estado por
                        -- HTTPS. Las excepciones asíncronas (cancelación) se relanzan.
                        Handler $ \(e :: SomeException) -> case fromException e of
                          Just (_ :: SomeAsyncException) -> throwIO e
                          Nothing -> pure (Just WsUnavailable)
                      ]
        )
 where
  target = wsTarget (configEndpoint (envConfig env))
  sdkSignature = unsafeSigFromString (T.unpack (signatureText signature))
  attempt = do
    result <-
      connect (wsSecure target) (wsHost target) (wsPort target) (wsPath target) $ \connection ->
        awaitSignature
          (WsTransport (WS.sendTextData connection) (WS.receiveData connection))
          (RequestId 1)
          (Just (T.unpack (commitmentText level)))
          seconds
          sdkSignature
    pure (either (const WsEnded) WsConfirmed result)
  connect True host port = runSecureClient host (fromIntegral port)
  connect False host port = WS.runClient host port

{- | Espera a que una firma alcance un nivel. El WebSocket solo avisa pronto:
__el resultado siempre sale del estado que informa el nodo por HTTP__, tanto
con notificación como sin ella. Así un endpoint WebSocket manipulado no puede
fabricar una confirmación (auditoría run-1, decisión del 2026-12-08).
Tras una notificación se reintenta la consulta unas pocas veces, porque el
estado puede tardar unos milisegundos en ser visible por HTTP.
-}
awaitIO :: Env -> Commitment -> Int -> Signature -> IO (Either SolpusError SignatureStatus)
awaitIO env level seconds signature = do
  outcome <- awaitViaWebSocket env level seconds signature
  let attempts = case outcome of
        WsConfirmed _ -> verifyAttempts
        _ -> 1
  verify attempts
 where
  verify :: Int -> IO (Either SolpusError SignatureStatus)
  verify attemptsLeft = do
    status <- fetchSignatureStatus env signature
    case status of
      Left err -> pure (Left err)
      Right (Just s)
        | Just failure <- statusFailure s -> pure (Left (TransactionFailed failure))
        | reachedLevel level s -> pure (Right s)
      Right _
        | attemptsLeft > 1 -> threadDelay verifyDelayMicros >> verify (attemptsLeft - 1)
        | otherwise -> pure (Left (ConfirmationTimeout (signatureText signature)))

-- | Consultas HTTP tras una notificación del WebSocket, y pausa entre ellas.
verifyAttempts :: Int
verifyAttempts = 4

verifyDelayMicros :: Int
verifyDelayMicros = 300_000

-- | Estado de una firma, o 'Nothing' si el nodo no la conoce.
fetchSignatureStatus :: Env -> Signature -> IO (Either SolpusError (Maybe SignatureStatus))
fetchSignatureStatus env signature =
  translating $
    either (Left . classifyWeb3) (Right . firstStatus)
      <$> runWeb3With
        (envManager env)
        (providerOf env)
        (getSignatureStatuses [unsafeSigFromString (T.unpack (signatureText signature))])
 where
  firstStatus (Just status : _) = Just (toStatus status)
  firstStatus _ = Nothing

-- | Altura de bloque a @confirmed@ (la del SDK usaría @finalized@).
fetchBlockHeight :: Env -> IO (Either SolpusError Word64)
fetchBlockHeight env =
  translating $
    either (Left . classifyWeb3) Right
      <$> runWeb3With (envManager env) (providerOf env) (getBlockHeightWith confirmedOptions)

getBlockHeightWith :: (JsonRpc m) => ConfigurationObject -> m Word64
getBlockHeightWith = remote "getBlockHeight"

toStatus :: TransactionSignatureStatus -> SignatureStatus
toStatus status =
  SignatureStatus
    { statusSlot = slotTxStatus status
    , statusLevel = confirmationStatusTxStatus status >>= levelOf
    , statusFailure = failureText . encode <$> errTxStatus status
    }
 where
  levelOf "processed" = Just Processed
  levelOf "confirmed" = Just Confirmed
  levelOf "finalized" = Just Finalized
  levelOf _ = Nothing
  failureText = T.take 200 . decodeUtf8With lenientDecode . BL.toStrict
