{- | Interfaz de Solpus con la red de Solana.

Es la única cosa de @solpus-client@ que debe conocer @solpus-app@. La
implementación real (sobre el SDK) y el intérprete en memoria
("Solpus.Client.InMemory") la satisfacen por igual, de modo que los casos de
uso se prueban sin red.

Está dividida en dos clases por /mínimo privilegio/: una función con la
restricción 'MonadSolanaRead' puede consultar la red pero __no puede gastar
dinero__; solo las que piden 'MonadSolana' pueden enviar transferencias. El
compilador lo hace cumplir.

Las claves privadas __no__ aparecen aquí: quién firma una transferencia lo
resuelve la implementación real con su wallet (issue #8).
-}
module Solpus.Client.Class
  ( MonadSolanaRead (..)
  , MonadSolana (..)
  , Transfer (..)
  , SignatureStatus (..)
  , reachedLevel
  ) where

import Data.Text (Text)
import Data.Word (Word64)
import Solpus.Core.Error (SolpusError)
import Solpus.Core.Lamports (Lamports)
import Solpus.Core.Types (Address, Commitment, Signature)

-- | Transferencia de SOL entre dos direcciones.
data Transfer = Transfer
  { transferFrom :: !Address
  , transferTo :: !Address
  , transferAmount :: !Lamports
  }
  deriving (Eq, Show)

{- | Lo que el nodo sabe de una transacción ya vista. Una transacción que el
nodo no conoce no tiene 'SignatureStatus' (se representa con 'Nothing').
-}
data SignatureStatus = SignatureStatus
  { statusSlot :: !Word64
  , statusLevel :: !(Maybe Commitment)
  -- ^ Nivel de confirmación alcanzado, si el nodo lo informa.
  , statusFailure :: !(Maybe Text)
  -- ^ Error de la transacción en cadena, acotado a 200 caracteres.
  }
  deriving (Eq, Show)

-- | ¿La transacción alcanzó al menos este nivel (y no falló)?
reachedLevel :: Commitment -> SignatureStatus -> Bool
reachedLevel wanted status = case (statusFailure status, statusLevel status) of
  (Nothing, Just level) -> level >= wanted
  _ -> False

{- | Consultas de solo lectura. Cada una devuelve un 'Either': los fallos de red
y del nodo son valores esperables, no excepciones.
-}
class (Monad m) => MonadSolanaRead m where
  {- | Saldo de una cuenta. Una cuenta que no existe tiene saldo cero, igual
  que en el RPC de Solana.
  -}
  getBalance :: Address -> m (Either SolpusError Lamports)

  {- | Estado de una firma, o 'Nothing' si el nodo no la conoce. La consulta
  (@getSignatureStatuses@) no tiene parámetro de commitment: pide buscar
  también en el historial (@searchTransactionHistory@) y el nivel que se
  devuelve es el @confirmationStatus@ que informa el nodo.
  -}
  getSignatureStatus :: Signature -> m (Either SolpusError (Maybe SignatureStatus))

  -- | Altura de bloque actual del nodo, a @confirmed@.
  getBlockHeight :: m (Either SolpusError Word64)

  {- | Espera a que una firma alcance un nivel de confirmación, hasta el límite
  de segundos dado. Si el nodo informa que la transacción falló, devuelve
  'TransactionFailed'; si no llega a tiempo, 'ConfirmationTimeout'. La
  decisión final se toma siempre con el estado que informa el nodo
  ('getSignatureStatus'): un aviso por WebSocket solo adelanta la consulta, no
  la sustituye.
  -}
  awaitConfirmation :: Commitment -> Int -> Signature -> m (Either SolpusError SignatureStatus)

-- | Operaciones que cambian el estado de la red. Incluye las de solo lectura.
class (MonadSolanaRead m) => MonadSolana m where
  {- | Envía una transferencia y devuelve su firma. Que la firma llegue a un
  nivel de confirmación concreto es asunto de 'awaitConfirmation'.
  -}
  submitTransfer :: Transfer -> m (Either SolpusError Signature)
