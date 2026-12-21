{- | Confirmar una transferencia y resolver un envío incierto, sin duplicar pagos.

Solo conoce las interfaces 'MonadSolana' y 'MonadSolanaRead' (comprobado por
@scripts/check-boundaries.sh@).

== Política de reintentos

__Nunca se reenvía a ciegas.__ Un reintento solo puede duplicar un pago si la
transacción original todavía puede entrar a la cadena. Por eso:

* Ante 'SubmissionUncertain' se declara 'Expired' únicamente cuando la altura
  de bloque supera @lastValidBlockHeight + margen@ __y__ la firma sigue sin
  existir en una segunda consulta hecha __después__ de leer la altura. Pasada
  esa altura la transacción ya no puede entrar.
* Mientras no se pruebe la expiración el resultado es 'Pending': se espera la
  confirmación y, si sigue sin saberse, se devuelve el 'SubmissionUncertain'
  original sin reenviar nada.
* Rehacer la transferencia con un blockhash nuevo es __opt-in__
  ('policyMaxResubmissions', 0 por defecto) y solo ocurre tras probar la
  expiración. La transacción nueva es otra (otra firma).
* Un error definitivo del nodo ANTES del envio (por ejemplo @RpcError@) no se
  reintenta. Despues del envio ningun error generico se devuelve crudo: se
  conserva la firma ('ConfirmationTimeout') o el 'SubmissionUncertain'
  original, para que quien llama consulte el estado en lugar de reenviar.

Si una transferencia se envía bien pero no se confirma a tiempo se devuelve
'ConfirmationTimeout' con la firma: no se conoce su altura límite, así que no
se reenvía.
-}
module Solpus.App.Confirm
  ( ConfirmPolicy (..)
  , defaultConfirmPolicy
  , Resolution (..)
  , resolveUncertain
  , ConfirmedTransfer (..)
  , transferAndConfirm
  ) where

import Data.Text (Text)
import Data.Word (Word64)
import Solpus.App.Transfer (transferSol)
import Solpus.Client.Class
  ( MonadSolana
  , MonadSolanaRead (..)
  , SignatureStatus (..)
  , Transfer
  )
import Solpus.Core.Error (SolpusError (..))
import Solpus.Core.Types (Commitment (..), Signature, signatureText)
import Solpus.Core.Validate (parseSignature)

-- | Cómo confirmar y cuándo se permite rehacer una transferencia.
data ConfirmPolicy = ConfirmPolicy
  { policyLevel :: !Commitment
  -- ^ Nivel que debe alcanzar la transferencia.
  , policyTimeoutSeconds :: !Int
  -- ^ Espera máxima por cada confirmación.
  , policyExpiryMargin :: !Word64
  {- ^ Bloques de margen sobre @lastValidBlockHeight@ antes de dar por
  expirada una transferencia.
  -}
  , policyMaxResubmissions :: !Int
  {- ^ Cuántas veces se puede rehacer la transferencia tras probar la
  expiración. 0 por defecto.
  -}
  }
  deriving (Eq, Show)

-- | @confirmed@, 30 s, margen de 10 bloques y sin rehacer.
defaultConfirmPolicy :: ConfirmPolicy
defaultConfirmPolicy = ConfirmPolicy Confirmed 30 10 0

-- | Qué se sabe de una transacción cuyo envío fue incierto.
data Resolution
  = -- | El nodo la conoce y no falló.
    Landed !SignatureStatus
  | -- | El nodo la conoce y falló en cadena.
    Failed !Text
  | -- | Puede entrar todavía: no se ha superado su altura límite con margen.
    Pending
  | -- | Ya no puede entrar y no entró: es seguro rehacerla.
    Expired
  deriving (Eq, Show)

{- | Una consulta (sin espera) para resolver un envío incierto. El orden
importa: primero el estado, luego la altura y, solo si hay que declararla
expirada, el estado otra vez; así una transacción que entra entre las dos
primeras lecturas no se da por perdida.
-}
resolveUncertain ::
  (MonadSolanaRead m) =>
  Word64 ->
  Signature ->
  Word64 ->
  m (Either SolpusError Resolution)
resolveUncertain margin signature lastValid = do
  first <- getSignatureStatus signature
  case first of
    Left err -> pure (Left err)
    Right (Just status) -> pure (Right (known status))
    Right Nothing -> do
      height <- getBlockHeight
      case height of
        Left err -> pure (Left err)
        Right h
          | h <= limit -> pure (Right Pending)
          | otherwise -> do
              second <- getSignatureStatus signature
              pure $ case second of
                Left err -> Left err
                Right (Just status) -> Right (known status)
                Right Nothing -> Right Expired
 where
  known status = maybe (Landed status) Failed (statusFailure status)
  -- Suma saturada: un margen enorme no puede dar la vuelta y declarar expirada
  -- una transacción viva.
  limit = if lastValid > maxBound - margin then maxBound else lastValid + margin

-- | Transferencia confirmada.
data ConfirmedTransfer = ConfirmedTransfer
  { confirmedSignature :: !Signature
  , confirmedStatus :: !SignatureStatus
  , confirmedAttempts :: !Int
  -- ^ Cuántas transferencias distintas se enviaron (1 si no se rehízo).
  }
  deriving (Eq, Show)

{- | Envía una transferencia y espera su confirmación, resolviendo un envío
incierto con la política de arriba.
-}
transferAndConfirm ::
  (MonadSolana m) =>
  ConfirmPolicy ->
  Transfer ->
  m (Either SolpusError ConfirmedTransfer)
transferAndConfirm policy transfer = attempt 1
 where
  attempt n = do
    sent <- transferSol transfer
    case sent of
      Right signature -> confirm n signature
      Left uncertain@(SubmissionUncertain text lastValid) ->
        case parseSignature text of
          Left err -> pure (Left (ValidationFailed err))
          Right signature -> resolveAndSettle n uncertain signature lastValid
      Left err -> pure (Left err)

  confirm n signature = do
    awaited <- awaitConfirmation (policyLevel policy) (policyTimeoutSeconds policy) signature
    pure $ case awaited of
      Right status -> Right (ConfirmedTransfer signature status n)
      -- Un fallo definitivo en cadena se informa tal cual.
      Left failed@(TransactionFailed _) -> Left failed
      -- Cualquier otro fallo ocurre despues del envio: se conserva la firma
      -- para que el llamador consulte el estado en vez de reenviar.
      Left _ -> Left (ConfirmationTimeout (signatureText signature))

  -- Un envío incierto: resolver; si sigue pendiente, esperar y resolver una
  -- vez más; si aun así no se sabe, devolver el error original.
  resolveAndSettle n uncertain signature lastValid = do
    first <- resolveUncertain (policyExpiryMargin policy) signature lastValid
    case first of
      Right Pending -> do
        awaited <- awaitConfirmation (policyLevel policy) (policyTimeoutSeconds policy) signature
        case awaited of
          Right status -> pure (Right (ConfirmedTransfer signature status n))
          Left failed@(TransactionFailed _) -> pure (Left failed)
          Left _ -> do
            second <- resolveUncertain (policyExpiryMargin policy) signature lastValid
            case second of
              Right Pending -> pure (Left uncertain)
              other -> settle n uncertain signature other
      other -> settle n uncertain signature other

  settle n uncertain signature resolution = case resolution of
    -- Fallar al resolver no prueba que la transaccion no entrara: se devuelve
    -- el SubmissionUncertain original (firma y altura limite).
    Left _ -> pure (Left uncertain)
    Right (Landed _) -> confirm n signature
    Right (Failed failure) -> pure (Left (TransactionFailed failure))
    Right Pending -> pure (Left uncertain)
    Right Expired
      | n <= policyMaxResubmissions policy -> attempt (n + 1)
      | otherwise -> pure (Left NotLanded)
