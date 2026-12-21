{-# LANGUAGE OverloadedStrings #-}

module Test.Confirm (tests) where

import Control.Concurrent (forkIO, killThread)
import Control.Exception (SomeException, bracket, finally, try)
import Control.Monad (forever)
import Data.ByteString qualified as BS
import Data.IORef (readIORef)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Network.Socket
  ( Family (AF_INET)
  , SockAddr (SockAddrInet)
  , Socket
  , SocketOption (ReuseAddr)
  , SocketType (Stream)
  , accept
  , bind
  , close
  , defaultProtocol
  , listen
  , setSocketOption
  , socket
  , socketPort
  , tupleToHostAddress
  )
import Network.Socket.ByteString (sendAll)
import Network.WebSockets qualified as WS
import Solpus.Client.Class (MonadSolanaRead (..), SignatureStatus (..))
import Solpus.Client.Config
  ( Config
  , WsTarget (..)
  , configEndpoint
  , localConfig
  , mkConfig
  , mkEndpoint
  , withEndpoint
  , wsTarget
  )
import Solpus.Client.Confirm (WsOutcome (..), awaitViaWebSocket)
import Solpus.Client.Rpc (newEnv, runSolpusIO)
import Solpus.Core.Error (SolpusError (..))
import Solpus.Core.Types (Commitment (..), Signature, signatureFromBytes, signatureText)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))
import Test.Transfer (rpcResult, withFakeNode)

sig :: Signature
sig = either (error . show) id (signatureFromBytes (BS.replicate 64 7))

statusReply :: String -> String
statusReply entry = rpcResult ("{\"context\":{\"slot\":1},\"value\":[" <> entry <> "]}")

okEntry :: String -> String
okEntry level = "{\"slot\":5,\"confirmations\":null,\"err\":null,\"confirmationStatus\":\"" <> level <> "\"}"

-- | Nodo falso que responde a @getSignatureStatuses@ con una entrada fija.
statusNode :: String -> String -> String -> Maybe String
statusNode entry method _ = case method of
  "getSignatureStatuses" -> Just (statusReply entry)
  "getBlockHeight" -> Just (rpcResult "777")
  _ -> Nothing

tests :: TestTree
tests =
  testGroup
    "Confirmación (cliente)"
    [ targetTests
    , statusTests
    , fallbackTests
    , viaWebSocketTests
    , webSocketTests
    ]

target :: String -> WsTarget
target url = case mkEndpoint (T.pack url) of
  Right endpoint -> wsTarget endpoint
  Left err -> error (show err)

targetTests :: TestTree
targetTests =
  testGroup
    "endpoint WebSocket"
    [ testCase "un validador local usa el puerto del RPC más uno" $
        target "http://127.0.0.1:8899" @?= WsTarget False "127.0.0.1" 8900 "/"
    , testCase "localhost con IPv6" $
        target "http://[::1]:8899" @?= WsTarget False "::1" 8900 "/"
    , testCase "https pasa a wss, mismo puerto y ruta por defecto" $
        target "https://api.devnet.solana.com" @?= WsTarget True "api.devnet.solana.com" 443 "/"
    , testCase "un proveedor con puerto conserva el puerto" $
        target "https://nodo.example:8443/ruta?k=1" @?= WsTarget True "nodo.example" 8443 "/ruta?k=1"
    , testCase "la consulta sola se convierte en ruta" $
        wsPath (target "https://nodo.example?api-key=X") @?= "/?api-key=X"
    , testCase "la clave de API no sale en el Show del destino" $
        assertBool
          "el Show muestra la ruta"
          (not ("SECRETO" `isInfixOf` show (target "https://nodo.example/v2/SECRETO?api-key=SECRETO")))
    ]

statusTests :: TestTree
statusTests =
  testGroup
    "estado de una firma y altura"
    [ testCase "desconocida: Nothing" $
        withFakeNode (statusNode "null") $ \config _ -> do
          env <- newEnv config
          runSolpusIO env (getSignatureStatus sig) >>= (@?= Right Nothing)
    , testCase "conocida: slot y nivel" $
        withFakeNode (statusNode (okEntry "finalized")) $ \config _ -> do
          env <- newEnv config
          runSolpusIO env (getSignatureStatus sig)
            >>= (@?= Right (Just (SignatureStatus 5 (Just Finalized) Nothing)))
    , testCase "fallida en cadena: el error va acotado a 200 caracteres" $ do
        let big =
              "{\"slot\":5,\"confirmations\":null,\"err\":{\"InstructionError\":[0,{\"Custom\":\""
                <> replicate 500 'x'
                <> "\"}]},\"confirmationStatus\":\"confirmed\"}"
        withFakeNode (statusNode big) $ \config _ -> do
          env <- newEnv config
          result <- runSolpusIO env (getSignatureStatus sig)
          case result of
            Right (Just status) -> do
              fmap T.length (statusFailure status) @?= Just 200
              assertBool
                "perdió el contenido"
                ("InstructionError" `T.isInfixOf` fromMaybe "" (statusFailure status))
            other -> assertFailure ("se esperaba un estado: " <> show other)
    , testCase "la altura se pide a confirmed" $
        withFakeNode (statusNode "null") $ \config seen -> do
          env <- newEnv config
          runSolpusIO env getBlockHeight >>= (@?= Right 777)
          calls <- readIORef seen
          assertBool
            "no pidió confirmed"
            ("\"commitment\":\"confirmed\"" `isInfixOf` fromMaybe "" (lookup "getBlockHeight" calls))
    ]

-- | Sin nada escuchando en el puerto del WebSocket, la verdad la da el estado.
fallbackTests :: TestTree
fallbackTests =
  testGroup
    "espera sin WebSocket: decide el estado"
    [ testCase "la consulta de estado lleva la firma y pide buscar en el historial" $
        withFakeNode (statusNode (okEntry "finalized")) $ \config seen -> do
          env <- newEnv config
          _ <- runSolpusIO env (awaitConfirmation Confirmed 1 sig)
          calls <- readIORef seen
          case lookup "getSignatureStatuses" calls of
            Nothing -> assertFailure "no se llamó a getSignatureStatuses"
            Just body -> do
              assertBool "el cuerpo no lleva la firma" (T.unpack (signatureText sig) `isInfixOf` body)
              assertBool
                "el cuerpo no pide searchTransactionHistory=true"
                ("\"searchTransactionHistory\":true" `isInfixOf` body)
    , testCase "ya finalizada: se devuelve el estado" $
        withFakeNode (statusNode (okEntry "finalized")) $ \config _ -> do
          env <- newEnv config
          runSolpusIO env (awaitConfirmation Confirmed 1 sig)
            >>= (@?= Right (SignatureStatus 5 (Just Finalized) Nothing))
    , testCase "falló en cadena: TransactionFailed"
        $ withFakeNode
          ( statusNode
              "{\"slot\":5,\"confirmations\":1,\"err\":{\"InstructionError\":[0,{\"Custom\":1}]},\"confirmationStatus\":\"confirmed\"}"
          )
        $ \config _ -> do
          env <- newEnv config
          result <- runSolpusIO env (awaitConfirmation Confirmed 1 sig)
          case result of
            Left (TransactionFailed text) -> assertBool "sin detalle" ("Custom" `T.isInfixOf` text)
            other -> assertFailure ("se esperaba TransactionFailed: " <> show other)
    , testCase "el nodo no la conoce: ConfirmationTimeout con la firma" $
        withFakeNode (statusNode "null") $ \config _ -> do
          env <- newEnv config
          runSolpusIO env (awaitConfirmation Confirmed 1 sig)
            >>= (@?= Left (ConfirmationTimeout (signatureText sig)))
    , testCase "solo processed cuando se pide confirmed: todavía no" $
        withFakeNode (statusNode (okEntry "processed")) $ \config _ -> do
          env <- newEnv config
          runSolpusIO env (awaitConfirmation Confirmed 1 sig)
            >>= (@?= Left (ConfirmationTimeout (signatureText sig)))
    , testCase "si tampoco hay HTTP: error de red sin URL ni puerto" $
        withFakeNode (\_ _ -> Nothing) $ \config _ -> do
          env <- newEnv config
          result <- runSolpusIO env (awaitConfirmation Confirmed 1 sig)
          case result of
            Left err@(NetworkFailure _) -> do
              let text = show err
              assertBool "contiene el host" (not ("127.0.0.1" `isInfixOf` text))
              assertBool "contiene el puerto" (not (show (port config) `isInfixOf` text))
            other -> assertFailure ("se esperaba NetworkFailure: " <> show other)
    ]
 where
  port config = wsPort (wsTarget (configEndpoint config)) - 1

-- ---------------------------------------------------------------------------
-- Un servidor WebSocket falso en un puerto que elegimos nosotros.

{- | Escucha en un puerto libre @w@ y atiende cada conexión con el manejador.
El endpoint HTTP que corresponde (el WebSocket local usa el puerto del RPC más
uno) es @w - 1@, que aquí nadie escucha porque solo se prueba el WebSocket.
-}
withWsServer :: (WS.Connection -> IO ()) -> (Config -> IO a) -> IO a
withWsServer handler action = bracket open close $ \sock -> do
  w <- socketPort sock
  tid <- forkIO (forever (serve sock))
  config <-
    either
      (fail . show)
      pure
      (mkConfig (T.pack ("http://127.0.0.1:" <> show (fromIntegral w - 1 :: Int))) Confirmed 5)
  action config `finally` killThread tid
 where
  open = do
    sock <- socket AF_INET Stream defaultProtocol
    setSocketOption sock ReuseAddr 1
    bind sock (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
    listen sock 8
    pure sock
  serve :: Socket -> IO ()
  serve sock = do
    (conn, _) <- accept sock
    _ <- forkIO $ (`finally` close conn) $ do
      pending <- WS.makePendingConnection conn WS.defaultConnectionOptions
      connection <- WS.acceptRequest pending
      r <- try (handler connection)
      case r of
        Left (_ :: SomeException) -> pure ()
        Right () -> pure ()
    pure ()

{- | Escucha en un puerto libre y contesta texto plano a quien intente TLS. El
endpoint es @https@ para que el cliente use @wss@ (el apretón de manos TLS falla).
-}
withPlainServer :: (Config -> IO a) -> IO a
withPlainServer action = bracket open close $ \sock -> do
  p <- socketPort sock
  tid <- forkIO (forever (serve sock))
  config <-
    either
      (fail . show)
      pure
      (mkConfig (T.pack ("https://127.0.0.1:" <> show (fromIntegral p :: Int))) Confirmed 5)
  action config `finally` killThread tid
 where
  open = do
    sock <- socket AF_INET Stream defaultProtocol
    setSocketOption sock ReuseAddr 1
    bind sock (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
    listen sock 8
    pure sock
  serve sock = do
    (conn, _) <- accept sock
    _ <- forkIO ((`finally` close conn) (sendAll conn "HTTP/1.1 200 OK\r\n\r\nno soy TLS"))
    pure ()

{- | Nodo falso HTTP y, en el puerto siguiente, un WebSocket: lo que hay en un
validador local (el cliente deriva el puerto del WebSocket sumando uno). Si el
puerto siguiente está ocupado, se vuelve a intentar con otro par.
-}
withNodeAndWs ::
  (String -> String -> Maybe String) -> (WS.Connection -> IO ()) -> (Config -> IO a) -> IO a
withNodeAndWs http wsHandler action = go (20 :: Int)
 where
  go 0 = fail "no se encontró un par de puertos consecutivos libres"
  go n = do
    result <- withFakeNode http $ \config _ -> do
      let wsPortNumber = wsPort (wsTarget (configEndpoint config))
      bound <- try (bindAt wsPortNumber) :: IO (Either SomeException Socket)
      case bound of
        Left _ -> pure Nothing
        Right sock -> do
          tid <- forkIO (forever (serve sock))
          Just <$> action config `finally` (killThread tid >> close sock)
    maybe (go (n - 1)) pure result
  bindAt port = do
    sock <- socket AF_INET Stream defaultProtocol
    setSocketOption sock ReuseAddr 1
    bind sock (SockAddrInet (fromIntegral port) (tupleToHostAddress (127, 0, 0, 1)))
    listen sock 8
    pure sock
  serve :: Socket -> IO ()
  serve sock = do
    (conn, _) <- accept sock
    _ <- forkIO $ (`finally` close conn) $ do
      pending <- WS.makePendingConnection conn WS.defaultConnectionOptions
      connection <- WS.acceptRequest pending
      r <- try (wsHandler connection)
      case r of
        Left (_ :: SomeException) -> pure ()
        Right () -> pure ()
    pure ()

-- | El WebSocket confirma la firma en el slot 5 (lo que haría un nodo real).
notifyConfirmed :: WS.Connection -> IO ()
notifyConfirmed connection = do
  _ <- WS.receiveData connection :: IO BS.ByteString
  WS.sendTextData connection ("{\"jsonrpc\":\"2.0\",\"result\":23784,\"id\":1}" :: BS.ByteString)
  WS.sendTextData
    connection
    ( "{\"jsonrpc\":\"2.0\",\"method\":\"signatureNotification\",\"params\":{\"result\":{\"context\":{\"slot\":5},\"value\":{\"err\":null}},\"subscription\":23784}}" ::
        BS.ByteString
    )

{- | El WebSocket solo avisa: el resultado sale siempre del estado por HTTP, de
modo que un WebSocket manipulado no puede fabricar una confirmación.
-}
viaWebSocketTests :: TestTree
viaWebSocketTests =
  testGroup
    "espera con WebSocket: decide el estado por HTTP"
    [ testCase "el WebSocket confirma pero el nodo no conoce la firma: ConfirmationTimeout" $
        withNodeAndWs (statusNode "null") notifyConfirmed $ \config -> do
          env <- newEnv config
          runSolpusIO env (awaitConfirmation Confirmed 5 sig)
            >>= (@?= Left (ConfirmationTimeout (signatureText sig)))
    , testCase "el WebSocket confirma pero el nodo solo la ve en processed: no se da por confirmada" $
        withNodeAndWs (statusNode (okEntry "processed")) notifyConfirmed $ \config -> do
          env <- newEnv config
          runSolpusIO env (awaitConfirmation Confirmed 5 sig)
            >>= (@?= Left (ConfirmationTimeout (signatureText sig)))
    , testCase "el WebSocket confirma y el nodo lo corrobora: se devuelve el estado del nodo" $
        withNodeAndWs (statusNode (okEntry "finalized")) notifyConfirmed $ \config -> do
          env <- newEnv config
          runSolpusIO env (awaitConfirmation Confirmed 5 sig)
            >>= (@?= Right (SignatureStatus 5 (Just Finalized) Nothing))
    , testCase "el WebSocket confirma pero el nodo dice que falló: TransactionFailed"
        $ withNodeAndWs
          ( statusNode
              "{\"slot\":5,\"confirmations\":1,\"err\":{\"InstructionError\":[0,{\"Custom\":1}]},\"confirmationStatus\":\"confirmed\"}"
          )
          notifyConfirmed
        $ \config -> do
          env <- newEnv config
          result <- runSolpusIO env (awaitConfirmation Confirmed 5 sig)
          case result of
            Left (TransactionFailed _) -> pure ()
            other -> assertFailure ("se esperaba TransactionFailed: " <> show other)
    ]

webSocketTests :: TestTree
webSocketTests =
  testGroup
    "WebSocket"
    [ testCase "sin nadie escuchando: no disponible" $
        withWsServer (const (pure ())) $ \config -> do
          env <- newEnv (withEndpoint (either (error . show) id (mkEndpoint "http://127.0.0.1:1")) config)
          awaitViaWebSocket env Confirmed 1 sig >>= (@?= WsUnavailable)
    , testCase "el nodo notifica la firma: confirmada en su slot"
        $ withWsServer
          ( \connection -> do
              _ <- WS.receiveData connection :: IO BS.ByteString
              WS.sendTextData connection ("{\"jsonrpc\":\"2.0\",\"result\":23784,\"id\":1}" :: BS.ByteString)
              WS.sendTextData
                connection
                ( "{\"jsonrpc\":\"2.0\",\"method\":\"signatureNotification\",\"params\":{\"result\":{\"context\":{\"slot\":5},\"value\":{\"err\":null}},\"subscription\":23784}}" ::
                    BS.ByteString
                )
          )
        $ \config -> do
          env <- newEnv config
          awaitViaWebSocket env Confirmed 5 sig >>= (@?= WsConfirmed 5)
    , testCase "el servidor cierra a media espera: terminó sin confirmar"
        $ withWsServer
          ( \connection -> do
              _ <- WS.receiveData connection :: IO BS.ByteString
              WS.sendClose connection ("adiós" :: BS.ByteString)
              _ <- try (WS.receiveDataMessage connection) :: IO (Either SomeException WS.DataMessage)
              pure ()
          )
        $ \config -> do
          env <- newEnv config
          awaitViaWebSocket env Confirmed 5 sig >>= (@?= WsEnded)
    , testCase "la notificación de un fallo en cadena no cuenta como confirmada"
        $ withWsServer
          ( \connection -> do
              _ <- WS.receiveData connection :: IO BS.ByteString
              WS.sendTextData connection ("{\"jsonrpc\":\"2.0\",\"result\":23784,\"id\":1}" :: BS.ByteString)
              WS.sendTextData
                connection
                ( "{\"jsonrpc\":\"2.0\",\"method\":\"signatureNotification\",\"params\":{\"result\":{\"context\":{\"slot\":5},\"value\":{\"err\":{\"InstructionError\":[0,{\"Custom\":1}]}}},\"subscription\":23784}}" ::
                    BS.ByteString
                )
          )
        $ \config -> do
          env <- newEnv config
          awaitViaWebSocket env Confirmed 5 sig >>= (@?= WsEnded)
    , testCase "wss a un puerto cerrado: no disponible, sin que escape la excepción de conexión" $ do
        env <-
          newEnv (withEndpoint (either (error . show) id (mkEndpoint "https://127.0.0.1:1")) localConfig)
        awaitViaWebSocket env Confirmed 1 sig >>= (@?= WsUnavailable)
    , testCase
        "wss contra un servidor que no habla TLS: no disponible, sin que escape el fallo del apretón"
        $ withPlainServer
        $ \config -> do
          env <- newEnv config
          awaitViaWebSocket env Confirmed 1 sig >>= (@?= WsUnavailable)
    ]
