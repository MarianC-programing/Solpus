{-# LANGUAGE OverloadedStrings #-}

module Test.Confirm (tests) where

import Control.Monad.Trans.State.Strict (State, get, modify', put, runState)
import Data.ByteString qualified as BS
import Data.Word (Word64)
import Solpus.App.Confirm
import Solpus.Client.Class
  ( MonadSolana (..)
  , MonadSolanaRead (..)
  , SignatureStatus (..)
  , Transfer (..)
  )
import Solpus.Core.Error (SolpusError (..))
import Solpus.Core.Lamports (Lamports (..))
import Solpus.Core.Types
  ( Address
  , Commitment (..)
  , Signature
  , addressFromBytes
  , signatureFromBytes
  , signatureText
  )
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase, (@?=))

-- ---------------------------------------------------------------------------
-- Una mónada con respuestas programadas: cada operación consume la siguiente
-- respuesta de su cola y deja constancia en un registro.

data Script = Script
  { queuedSubmits :: [Either SolpusError Signature]
  , queuedStatuses :: [Either SolpusError (Maybe SignatureStatus)]
  , queuedHeights :: [Either SolpusError Word64]
  , queuedAwaits :: [Either SolpusError SignatureStatus]
  , calls :: [String]
  }

newtype ScriptM a = ScriptM (State Script a)
  deriving (Functor, Applicative, Monad)

runScript :: Script -> ScriptM a -> (a, Script)
runScript script (ScriptM action) = runState action script

exhausted :: SolpusError
exhausted = InternalError "el guion se quedó sin respuestas"

-- | Saca la siguiente respuesta de una cola y anota la llamada.
next ::
  String ->
  (Script -> [Either SolpusError r]) ->
  (Script -> [Either SolpusError r] -> Script) ->
  ScriptM (Either SolpusError r)
next name queue setQueue = ScriptM $ do
  script <- get
  put script{calls = calls script <> [name]}
  case queue script of
    [] -> pure (Left exhausted)
    (r : rest) -> do
      modify' (`setQueue` rest)
      pure r

instance MonadSolanaRead ScriptM where
  getBalance _ = pure (Left (InternalError "no se usa"))
  getSignatureStatus _ = next "status" queuedStatuses (\s q -> s{queuedStatuses = q})
  getBlockHeight = next "height" queuedHeights (\s q -> s{queuedHeights = q})
  awaitConfirmation _ _ _ = next "await" queuedAwaits (\s q -> s{queuedAwaits = q})

instance MonadSolana ScriptM where
  submitTransfer _ = next "submit" queuedSubmits (\s q -> s{queuedSubmits = q})

-- ---------------------------------------------------------------------------

sigOf :: Int -> Signature
sigOf n = either (error . show) id (signatureFromBytes (BS.replicate 64 (fromIntegral n)))

addr :: Int -> Address
addr n = either (error . show) id (addressFromBytes (BS.replicate 32 (fromIntegral n)))

transfer :: Transfer
transfer = Transfer (addr 1) (addr 2) (Lamports 1_000)

lastValid :: Word64
lastValid = 1_000

uncertain :: Signature -> SolpusError
uncertain s = SubmissionUncertain (signatureText s) lastValid

landed :: SignatureStatus
landed = SignatureStatus 5 (Just Confirmed) Nothing

failedOnChain :: SignatureStatus
failedOnChain = SignatureStatus 5 (Just Confirmed) (Just "{\"InstructionError\":[0,{\"Custom\":1}]}")

empty' :: Script
empty' = Script [] [] [] [] []

policy :: Int -> ConfirmPolicy
policy resubmissions = defaultConfirmPolicy{policyMaxResubmissions = resubmissions}

count :: String -> Script -> Int
count name = length . filter (== name) . calls

run :: ConfirmPolicy -> Script -> (Either SolpusError ConfirmedTransfer, Script)
run p script = runScript script (transferAndConfirm p transfer)

tests :: TestTree
tests =
  testGroup
    "Confirmación y reintentos"
    [ testGroup "camino normal" normal
    , testGroup "envío incierto" uncertainCases
    , testGroup "resolveUncertain" resolveCases
    ]

normal :: [TestTree]
normal =
  [ testCase "confirmada: un envío y una espera" $ do
      let (r, s) = run (policy 1) empty'{queuedSubmits = [Right (sigOf 1)], queuedAwaits = [Right landed]}
      r @?= Right (ConfirmedTransfer (sigOf 1) landed 1)
      calls s @?= ["submit", "await"]
  , testCase "falla en cadena: se devuelve y no se reenvía" $ do
      let (r, s) =
            run
              (policy 1)
              empty'{queuedSubmits = [Right (sigOf 1)], queuedAwaits = [Left (TransactionFailed "x")]}
      r @?= Left (TransactionFailed "x")
      count "submit" s @?= 1
  , testCase "un error definitivo del nodo no se reintenta aunque se permita rehacer" $ do
      let (r, s) = run (policy 3) empty'{queuedSubmits = [Left (RpcError (-32002) "sin fondos")]}
      r @?= Left (RpcError (-32002) "sin fondos")
      calls s @?= ["submit"]
  , testCase "enviada y la espera falla con un error genérico: ConfirmationTimeout con la firma" $ do
      let generic =
            [ NetworkFailure "no se pudo conectar con el nodo"
            , RpcError (-32005) "nodo atrasado"
            , InvalidResponse "respuesta ilegible"
            ]
      mapM_
        ( \err -> do
            let (r, s) = run (policy 3) empty'{queuedSubmits = [Right (sigOf 1)], queuedAwaits = [Left err]}
            r @?= Left (ConfirmationTimeout (signatureText (sigOf 1)))
            calls s @?= ["submit", "await"]
        )
        generic
  , testCase "enviada pero sin confirmar a tiempo: ConfirmationTimeout y no se reenvía" $ do
      let timeout' = ConfirmationTimeout (signatureText (sigOf 1))
          (r, s) = run (policy 3) empty'{queuedSubmits = [Right (sigOf 1)], queuedAwaits = [Left timeout']}
      r @?= Left timeout'
      count "submit" s @?= 1
  ]

uncertainCases :: [TestTree]
uncertainCases =
  [ testCase "el nodo ya la conoce: se confirma sin reenviar" $ do
      let (r, s) =
            run
              (policy 1)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1))]
                , queuedStatuses = [Right (Just landed)]
                , queuedAwaits = [Right landed]
                }
      r @?= Right (ConfirmedTransfer (sigOf 1) landed 1)
      calls s @?= ["submit", "status", "await"]
  , testCase
      "aún puede entrar (altura == límite + margen): se espera y, si sigue sin saberse, se devuelve el original sin reenviar"
      $ do
        let (r, s) =
              run
                (policy 1)
                empty'
                  { queuedSubmits = [Left (uncertain (sigOf 1))]
                  , queuedStatuses = [Right Nothing, Right Nothing]
                  , queuedHeights = [Right (lastValid + 10), Right (lastValid + 10)]
                  , queuedAwaits = [Left (ConfirmationTimeout "x")]
                  }
        r @?= Left (uncertain (sigOf 1))
        count "submit" s @?= 1
  , testCase "aún puede entrar pero la espera la confirma" $ do
      let (r, s) =
            run
              (policy 1)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1))]
                , queuedStatuses = [Right Nothing]
                , queuedHeights = [Right lastValid]
                , queuedAwaits = [Right landed]
                }
      r @?= Right (ConfirmedTransfer (sigOf 1) landed 1)
      count "submit" s @?= 1
  , testCase
      "aún puede entrar y la espera informa un fallo en cadena: se devuelve sin más consultas ni reenvío"
      $ do
        let (r, s) =
              run
                (policy 3)
                empty'
                  { queuedSubmits = [Left (uncertain (sigOf 1))]
                  , queuedStatuses = [Right Nothing]
                  , queuedHeights = [Right lastValid]
                  , queuedAwaits = [Left (TransactionFailed "x")]
                  }
        r @?= Left (TransactionFailed "x")
        calls s @?= ["submit", "status", "height", "await"]
  , testCase "expirada (altura == límite + margen + 1) y sin permiso: NotLanded, un solo envío" $ do
      let (r, s) =
            run
              (policy 0)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1))]
                , queuedStatuses = [Right Nothing, Right Nothing]
                , queuedHeights = [Right (lastValid + 11)]
                }
      r @?= Left NotLanded
      calls s @?= ["submit", "status", "height", "status"]
  , testCase "expirada con permiso: se rehace con otra transacción y se confirma (dos envíos)" $ do
      let (r, s) =
            run
              (policy 1)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1)), Right (sigOf 2)]
                , queuedStatuses = [Right Nothing, Right Nothing]
                , queuedHeights = [Right (lastValid + 11)]
                , queuedAwaits = [Right landed]
                }
      r @?= Right (ConfirmedTransfer (sigOf 2) landed 2)
      count "submit" s @?= 2
  , testCase "expirada, rehecha y vuelve a ser incierta: no pasa del máximo permitido" $ do
      let (r, s) =
            run
              (policy 1)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1)), Left (uncertain (sigOf 2))]
                , queuedStatuses = replicate 4 (Right Nothing)
                , queuedHeights = replicate 2 (Right (lastValid + 11))
                }
      r @?= Left NotLanded
      count "submit" s @?= 2
  , testCase "entra entre la primera lectura y la segunda: no se da por perdida ni se reenvía" $ do
      let (r, s) =
            run
              (policy 3)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1))]
                , queuedStatuses = [Right Nothing, Right (Just landed)]
                , queuedHeights = [Right (lastValid + 11)]
                , queuedAwaits = [Right landed]
                }
      r @?= Right (ConfirmedTransfer (sigOf 1) landed 1)
      count "submit" s @?= 1
  , testCase "llegó pero falló en cadena: TransactionFailed y no se reenvía" $ do
      let (r, s) =
            run
              (policy 3)
              empty'{queuedSubmits = [Left (uncertain (sigOf 1))], queuedStatuses = [Right (Just failedOnChain)]}
      case r of
        Left (TransactionFailed _) -> pure ()
        other -> assertFailure ("se esperaba TransactionFailed: " <> show other)
      count "submit" s @?= 1
  , testCase "un fallo al consultar el estado conserva el SubmissionUncertain original" $ do
      let boom = NetworkFailure "no se pudo conectar con el nodo"
          (r, s) =
            run (policy 3) empty'{queuedSubmits = [Left (uncertain (sigOf 1))], queuedStatuses = [Left boom]}
      r @?= Left (uncertain (sigOf 1))
      calls s @?= ["submit", "status"]
  , testCase
      "incierto, pendiente y falla la segunda consulta: conserva el original"
      $ do
        let boom = NetworkFailure "no se pudo conectar con el nodo"
            (r, s) =
              run
                (policy 3)
                empty'
                  { queuedSubmits = [Left (uncertain (sigOf 1))]
                  , queuedStatuses = [Right Nothing, Left boom]
                  , queuedHeights = [Right lastValid]
                  , queuedAwaits = [Left (ConfirmationTimeout (signatureText (sigOf 1)))]
                  }
        r @?= Left (uncertain (sigOf 1))
        count "submit" s @?= 1
  , testCase "incierto y falla la lectura de la altura: conserva el original" $ do
      let boom = NetworkFailure "no se pudo conectar con el nodo"
          (r, s) =
            run
              (policy 3)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1))]
                , queuedStatuses = [Right Nothing]
                , queuedHeights = [Left boom]
                }
      r @?= Left (uncertain (sigOf 1))
      count "submit" s @?= 1
  , testCase "incierto, el estado dice llegó y falla la espera: ConfirmationTimeout con la firma" $ do
      let (r, s) =
            run
              (policy 3)
              empty'
                { queuedSubmits = [Left (uncertain (sigOf 1))]
                , queuedStatuses = [Right (Just landed)]
                , queuedAwaits = [Left (NetworkFailure "x")]
                }
      r @?= Left (ConfirmationTimeout (signatureText (sigOf 1)))
      count "submit" s @?= 1
  , testCase "un llamador que reintenta ante el error recibido no paga dos veces" $ do
      -- El llamador ve el resultado de la primera llamada. Si el error le deja
      -- distinguir 'ya enviado' de 'no enviado', no reintenta; si no, reenvía.
      let boom = NetworkFailure "no se pudo conectar con el nodo"
          script =
            empty'
              { queuedSubmits = [Right (sigOf 1), Right (sigOf 2)]
              , queuedAwaits = [Left boom]
              }
          callerRetrying = do
            first <- transferAndConfirm (policy 0) transfer
            case first of
              Left (ConfirmationTimeout _) -> pure first
              Left (SubmissionUncertain _ _) -> pure first
              Left _ -> transferAndConfirm (policy 0) transfer
              Right _ -> pure first
          (_, s) = runScript script callerRetrying
      count "submit" s @?= 1
  ]

resolveCases :: [TestTree]
resolveCases =
  [ testCase "margen 0: la altura límite aún es pendiente y la siguiente, expirada" $ do
      let resolveAt h =
            fst . runScript empty'{queuedStatuses = [Right Nothing, Right Nothing], queuedHeights = [Right h]} $
              resolveUncertain 0 (sigOf 1) lastValid
      resolveAt lastValid @?= Right Pending
      resolveAt (lastValid + 1) @?= Right Expired
  , testCase "se lee la altura antes de la segunda consulta de estado" $ do
      let (_, s) =
            runScript
              empty'{queuedStatuses = [Right Nothing, Right Nothing], queuedHeights = [Right (lastValid + 11)]}
              (resolveUncertain 10 (sigOf 1) lastValid)
      calls s @?= ["status", "height", "status"]
  , testCase "un error al leer la altura se propaga" $ do
      let boom = NetworkFailure "x"
      fst
        ( runScript
            empty'{queuedStatuses = [Right Nothing], queuedHeights = [Left boom]}
            (resolveUncertain 10 (sigOf 1) lastValid)
        )
        @?= Left boom
  , testCase "un margen enorme no desborda ni da por expirada una transacción viva" $
      fst
        ( runScript
            empty'{queuedStatuses = [Right Nothing], queuedHeights = [Right maxBound]}
            (resolveUncertain maxBound (sigOf 1) lastValid)
        )
        @?= Right Pending
  ]
