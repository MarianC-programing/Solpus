{-# LANGUAGE OverloadedStrings #-}

{- | Configuración de la conexión con un nodo de Solana.

Un 'Endpoint' puede llevar una clave de API en la ruta o en la consulta
(@https://nodo.example/?api-key=...@). Por eso es abstracto y su 'Show' solo
enseña el origen: la URL completa ('endpointText') debe tratarse como secreto
y no escribirse en logs ni en mensajes de error.
-}
module Solpus.Client.Config
  ( -- * Endpoint
    Endpoint
  , mkEndpoint
  , endpointText

    -- * WebSocket
  , WsTarget (..)
  , wsTarget

    -- * Configuración (abstracta: solo se modifica con los setters que validan)
  , Config
  , configEndpoint
  , configCommitment
  , configTimeoutSeconds
  , configAllowMainnet
  , mkConfig
  , localConfig
  , withEndpoint
  , withCommitment
  , withTimeoutSeconds
  , withAllowMainnet
  , minTimeoutSeconds
  , maxTimeoutSeconds
  ) where

import Data.Char (isAscii, isAsciiLower, isAsciiUpper, isControl, isDigit, isHexDigit, isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Solpus.Core.Error (ValidationError (..))
import Solpus.Core.Types (Commitment (..))

{- | URL de un nodo. Solo http o https, sin credenciales en la URL, y http
únicamente hacia la propia máquina.
-}
newtype Endpoint = Endpoint Text
  deriving (Eq)

-- | Solo muestra esquema y autoridad; oculta ruta y consulta.
instance Show Endpoint where
  show (Endpoint url) = "Endpoint " <> show (originOnly url)

-- | URL completa. __Tratar como secreto.__
endpointText :: Endpoint -> Text
endpointText (Endpoint url) = url

data Scheme = Http | Https
  deriving (Eq)

{- | Dónde conectar el WebSocket de un nodo. Su 'Show' no escribe la ruta: es
la misma que la del RPC y puede llevar una clave de API.
-}
data WsTarget = WsTarget
  { wsSecure :: !Bool
  , wsHost :: !String
  , wsPort :: !Int
  , wsPath :: !String
  }
  deriving (Eq)

instance Show WsTarget where
  show target =
    "WsTarget "
      <> (if wsSecure target then "wss://" else "ws://")
      <> wsHost target
      <> ":"
      <> show (wsPort target)

{- | Dirección del WebSocket que corresponde a un 'Endpoint'. @http@ pasa a
@ws@ y @https@ a @wss@, con la misma ruta y consulta (los proveedores sirven el
WebSocket en la misma URL). Un nodo local arrancado con
@solana-test-validator@ atiende el WebSocket en el puerto del RPC más uno
(8899 y 8900); a un proveedor se conecta con el mismo puerto.
-}
wsTarget :: Endpoint -> WsTarget
wsTarget (Endpoint url) =
  WsTarget
    { wsSecure = secure
    , wsHost = T.unpack host
    , wsPort = port
    , wsPath = path
    }
 where
  (secure, rest) = case (T.stripPrefix "https://" url, T.stripPrefix "http://" url) of
    (Just r, _) -> (True, r)
    (_, Just r) -> (False, r)
    _ -> (False, url) -- inalcanzable: 'mkEndpoint' ya lo validó
  (authority, afterAuthority) = T.break (`elem` ("/?#" :: String)) rest
  (host, explicitPort) = case T.stripPrefix "[" authority of
    Just inner ->
      let (literal, afterLiteral) = T.breakOn "]" inner
       in (literal, portOf (T.drop 1 afterLiteral))
    Nothing ->
      let (name, portPart) = T.breakOn ":" authority
       in (name, portOf portPart)
  portOf portPart = case T.stripPrefix ":" portPart of
    Just digits | not (T.null digits) -> Just (T.foldl' (\acc c -> acc * 10 + fromEnum c - fromEnum '0') 0 digits)
    _ -> Nothing
  port = case explicitPort of
    Just p | not secure && isLocalHost host -> p + 1
    Just p -> p
    Nothing -> if secure then 443 else 80
  path =
    let tail' = T.unpack (T.takeWhile (/= '#') afterAuthority)
     in case tail' of
          "" -> "/"
          '?' : _ -> '/' : tail'
          _ -> tail'

{- | Valida una URL de nodo. El texto rechazado no se conserva en el error.

Reglas: máximo 2048 caracteres ASCII sin espacios ni control; esquema
@http://@ o @https://@ en minúsculas; host no vacío; puerto numérico entre 1
y 65535; nada de @usuario:clave\@@ en la autoridad; y @http@ solo hacia
@localhost@, @127.0.0.1@ o @[::1]@.
-}
mkEndpoint :: Text -> Either ValidationError Endpoint
mkEndpoint url
  | T.length url > maxEndpointChars = Left InvalidEndpoint
  | T.any (\c -> not (isAscii c) || isSpace c || isControl c) url = Left InvalidEndpoint
  | otherwise = do
      (scheme, rest) <- splitScheme url
      let authority = T.takeWhile (`notElem` ("/?#" :: String)) rest
      host <- parseAuthority authority
      -- El WebSocket de un nodo local está en el puerto siguiente: con el 65535
      -- no habría puerto válido.
      if scheme == Http && (not (isLocalHost host) || explicitPortOf authority == Just 65535)
        then Left InvalidEndpoint
        else Right (Endpoint url)

maxEndpointChars :: Int
maxEndpointChars = 2048

-- | El puerto escrito en la autoridad, si lo hay y es numérico.
explicitPortOf :: Text -> Maybe Int
explicitPortOf authority =
  let afterHost = case T.stripPrefix "[" authority of
        Just inner -> T.drop 1 (snd (T.breakOn "]" inner))
        Nothing -> snd (T.breakOn ":" authority)
   in case T.stripPrefix ":" afterHost of
        Just digits
          | not (T.null digits) && T.all isDigit digits ->
              Just (T.foldl' (\acc c -> acc * 10 + fromEnum c - fromEnum '0') 0 digits)
        _ -> Nothing

splitScheme :: Text -> Either ValidationError (Scheme, Text)
splitScheme url = case (T.stripPrefix "https://" url, T.stripPrefix "http://" url) of
  (Just rest, _) -> Right (Https, rest)
  (_, Just rest) -> Right (Http, rest)
  _ -> Left InvalidEndpoint

-- | Devuelve el host (sin corchetes ni puerto) o rechaza la autoridad.
parseAuthority :: Text -> Either ValidationError Text
parseAuthority authority
  | T.null authority = Left InvalidEndpoint
  | T.any (== '@') authority = Left InvalidEndpoint
  | Just inner <- T.stripPrefix "[" authority = do
      let (literal, afterLiteral) = T.breakOn "]" inner
      rest <- maybe (Left InvalidEndpoint) Right (T.stripPrefix "]" afterLiteral)
      validIpv6 literal
      validPort rest
      Right literal
  | otherwise = do
      let (host, portPart) = T.breakOn ":" authority
      validHostname host
      validPort portPart
      Right host

validIpv6 :: Text -> Either ValidationError ()
validIpv6 literal
  | not (T.null literal) && T.any (== ':') literal && T.all (\c -> isHexDigit c || c == ':') literal =
      Right ()
  | otherwise = Left InvalidEndpoint

validHostname :: Text -> Either ValidationError ()
validHostname host
  | T.null host = Left InvalidEndpoint
  | T.head host == '.' || T.last host == '.' = Left InvalidEndpoint
  | T.all (\c -> isAscii c && (c == '-' || c == '.' || isDigit c || isAsciiLetter c)) host = Right ()
  | otherwise = Left InvalidEndpoint
 where
  isAsciiLetter c = isAsciiLower c || isAsciiUpper c

-- | El resto tras el host: vacío o @:puerto@.
validPort :: Text -> Either ValidationError ()
validPort rest
  | T.null rest = Right ()
  | Just digits <- T.stripPrefix ":" rest
  , not (T.null digits)
  , T.length digits <= 5
  , T.all isDigit digits
  , let port = T.foldl' (\acc c -> acc * 10 + fromEnum c - fromEnum '0') 0 digits
  , port >= 1
  , port <= 65535 =
      Right ()
  | otherwise = Left InvalidEndpoint

isLocalHost :: Text -> Bool
isLocalHost host = T.toLower host `elem` ["localhost", "127.0.0.1", "::1"]

-- | @esquema://autoridad@ y, si había más, @/...@.
originOnly :: Text -> Text
originOnly url =
  let (scheme, afterScheme) = T.breakOn "://" url
      body = T.drop 3 afterScheme
      authority = T.takeWhile (`notElem` ("/?#" :: String)) body
      hidden = T.length body > T.length authority
   in scheme <> "://" <> authority <> (if hidden then "/..." else "")

{- | Cómo hablar con el nodo.

Es abstracta a propósito: el constructor y los campos no se exportan, de modo
que no se puede saltar la validación del timeout con una actualización de
registro. Se construye con 'mkConfig' o 'localConfig' y se modifica con
'withEndpoint', 'withCommitment', 'withTimeoutSeconds' y 'withAllowMainnet'.
-}
data Config = Config
  { cfgEndpoint :: !Endpoint
  , cfgCommitment :: !Commitment
  , cfgTimeoutSeconds :: !Int
  , cfgAllowMainnet :: !Bool
  }
  deriving (Eq, Show)

-- | El nodo al que se conecta.
configEndpoint :: Config -> Endpoint
configEndpoint = cfgEndpoint

-- | Nivel de commitment de las lecturas. Por defecto 'Confirmed'.
configCommitment :: Config -> Commitment
configCommitment = cfgCommitment

-- | Tiempo máximo de espera de una respuesta, en segundos.
configTimeoutSeconds :: Config -> Int
configTimeoutSeconds = cfgTimeoutSeconds

{- | Si se permite gastar fondos reales: sin esto, 'submitTransfer' rechaza los
nodos de mainnet-beta. Por defecto 'False'; activarlo requiere la decisión
escrita que pide D5.
-}
configAllowMainnet :: Config -> Bool
configAllowMainnet = cfgAllowMainnet

withEndpoint :: Endpoint -> Config -> Config
withEndpoint endpoint config = config{cfgEndpoint = endpoint}

withCommitment :: Commitment -> Config -> Config
withCommitment commitment config = config{cfgCommitment = commitment}

-- | Cambia el timeout, con los mismos límites que 'mkConfig'.
withTimeoutSeconds :: Int -> Config -> Either ValidationError Config
withTimeoutSeconds timeout config = do
  validTimeout timeout
  Right config{cfgTimeoutSeconds = timeout}

-- | Permite o no gastar fondos reales. Ver 'configAllowMainnet'.
withAllowMainnet :: Bool -> Config -> Config
withAllowMainnet allow config = config{cfgAllowMainnet = allow}

validTimeout :: Int -> Either ValidationError ()
validTimeout timeout
  | timeout < minTimeoutSeconds || timeout > maxTimeoutSeconds =
      Left (InvalidTimeout minTimeoutSeconds maxTimeoutSeconds)
  | otherwise = Right ()

-- | Timeout mínimo permitido, en segundos.
minTimeoutSeconds :: Int
minTimeoutSeconds = 1

-- | Timeout máximo permitido, en segundos.
maxTimeoutSeconds :: Int
maxTimeoutSeconds = 300

-- | Construye una configuración validando endpoint y timeout.
mkConfig :: Text -> Commitment -> Int -> Either ValidationError Config
mkConfig url commitment timeout = do
  endpoint <- mkEndpoint url
  validTimeout timeout
  Right (Config endpoint commitment timeout False)

-- | Validador local en el puerto por defecto, con @confirmed@ y 30 s.
localConfig :: Config
localConfig = Config (Endpoint "http://127.0.0.1:8899") Confirmed 30 False
