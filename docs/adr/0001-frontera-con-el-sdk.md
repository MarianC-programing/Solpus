# ADR 0001 — Frontera con el SDK de Solana

- Estado: **aceptado**, versión revisada tras el spike #4
- Fecha: 2026-11-12 (propuesto) · 2026-11-13 (revisado con la evidencia del spike)
- Evidencia: [`docs/spikes/0001-sdk.md`](../spikes/0001-sdk.md)

## Contexto

Necesitamos construir, firmar y enviar transacciones de Solana desde Haskell.
`solana-haskell-sdk` cubre claves, transacciones, JSON-RPC, suscripciones
WebSocket, System Program y SPL Token, y declara `tested-with: GHC 9.6.7`. Es un
paquete joven, de un solo mantenedor y con pocas descargas, y arrastra un árbol
grande de dependencias (127 paquetes en una compilación en frío, incluidos
`web3` y `web3-ethereum`).

## Decisión

1. Usar `solana-haskell-sdk ==1.4.0.0`. El plan inicial fijaba la 1.3.0.0; el
   spike mostró que ambas se comportan igual con el mismo código y que la 1.4.0.0
   corrige defectos que nos afectan (`transferChecked` independiente, `mkPrivateKeyFromBytes`
   y la decodificación base58 de datos de cuenta).
2. Importarlo **únicamente** desde `Solpus.Client.Rpc` y `Solpus.Client.Tx`.
3. Exponer al resto del código una interfaz propia, `MonadSolana`, con tipos de
   `solpus-core`. `solpus-core` no depende del SDK.
4. Usar la capa baja del SDK (`Core.Message`, `RPC.HTTP.Transaction`) con
   `preflightCommitment = confirmed`, y no el módulo `SolanaWeb3`, que el propio
   SDK documenta como apto solo para scripts y demos.
5. **Los errores del SDK son excepciones, no valores `Left`.** `solpus-client`
   envuelve cada llamada con `try` y traduce tres familias a `SolpusError`:
   `JsonRpcException` (RPC), `HttpException` (red) y `ErrorCall` (direcciones
   inválidas por `IsString`). Cualquier otra excepción se trata como defecto y
   no se oculta.
6. No construir direcciones con `IsString` del SDK (es parcial). Se parsean con
   `parseAddress` de `solpus-core`, contrastado en pruebas con
   `mkPublicKeyFromString` del SDK (issue #7).
7. La confirmación usa `awaitSignature` por WebSocket en `confirmed` por
   defecto (0,14–0,39 s en el spike, frente a 13–14 s de finalización).
8. Las lecturas llevan commitment propio: `getBalance` se invoca con una
   llamada propia (`remote "getBalance"` con `ConfigurationObject`), porque el
   del SDK no admite commitment y lee a `finalized` (issue #7).
9. La URL del nodo se trata como secreto: nunca aparece en errores ni logs, y
   el `Show` de `Endpoint` oculta ruta y consulta. Los errores de red usan un
   texto fijo sin la petición (issue #7).
10. La verdad de una confirmación la decide el estado de la firma
    (`getSignatureStatuses`), no el texto de `awaitSignature`, que mezcla fallo
    en cadena, error RPC, trama ilegible y timeout. El WebSocket solo sirve
    para enterarse pronto; una conexión por espera, cerrada siempre. Para
    `wss://` se usa `wuss` 2.0.2.0 (la última compatible con GHC 9.6.7; la
    2.0.2.7 exige `base` 4.20), con `allow-newer: wuss:data-default` acotado a
    ese paquete (issue #10).
11. Un envío incierto nunca se reenvía a ciegas. Se declara expirado solo si la
    altura supera `lastValidBlockHeight` más un margen y una segunda consulta
    sigue sin ver la firma; rehacer la transferencia es opt-in
    (`policyMaxResubmissions`, por defecto 0) (issue #10).
12. Tras un envío, ningún error genérico se devuelve crudo: se conserva la firma
    (`ConfirmationTimeout`) o el `SubmissionUncertain` original, para que quien
    llama consulte el estado en lugar de reenviar (issue #33, auditoría run-1).
13. El WebSocket solo avisa: tras una notificación se consulta siempre el estado
    por HTTP, y solo se confirma si el nodo lo corrobora. Un endpoint WebSocket
    manipulado no puede fabricar una confirmación. Esto sustituye al atajo
    «notificación terminal = éxito» de la decisión 10 (issue #34).
14. Un `RpcError` al enviar significa que no entró, con una excepción medida
    contra Agave 4.4.1: reenviar el mismo payload devuelve `-32002 ... already
    been processed`, y entonces `sendSigned` devuelve su firma. Depende del
    texto del nodo; otro nodo que lo redacte distinto cae en el `RpcError` de
    siempre (issue #34).

## Consecuencias

- Cambiar de SDK, o reemplazarlo, afecta a dos módulos.
- Hay una capa de traducción de tipos y de errores que mantener.
- Las pruebas de `solpus-app` no necesitan red ni el SDK.
- La primera compilación en frío es lenta (unos 15 minutos, estimación
  aproximada); la caché de CI es necesaria.
- Dependemos de un mantenedor único: el aislamiento de la decisión 2 es lo que
  limita ese riesgo.

## Alternativa descartada por ahora (plan B)

Cliente JSON-RPC propio sobre `http-client` y una librería de criptografía
(`crypton`). Da control total pero obliga a implementar la serialización de
transacciones. El spike #4 no mostró ninguna de las condiciones que la
activarían, así que sigue descartada.

## Criterio de revisión

Reabrir esta decisión si ocurre alguna de estas condiciones:

- el SDK queda sin mantenimiento o rompe con una versión nueva de GHC;
- aparecen diferencias de serialización frente a vectores de referencia;
- una versión nueva del SDK cambia el modelo de errores o los tipos de claves;
- el coste de compilación del árbol de dependencias deja de ser asumible.
