# Seguridad de Solpus

Registro de hallazgos y controles. La fuente de cada hallazgo es la auditoría
`run-1` (commit `b56f7fe`, 2026-12-06), hecha con la skill `security-audit`.

## Alcance y límites de la auditoría

- No es un pentest profesional ni sustituye una revisión humana independiente.
- La skill exige un entorno sin red externa para ejecutar código del objetivo.
  Los leads que dependen de GitHub o de ejecutar binarios quedaron «por validar»
  y se resolvieron después, en local, como se indica abajo.
- Tres verificadores de la fase 3 fallaron por cuota; esos leads solo pasaron
  la verificación de la fase 5.

## Hallazgos

| Id | Hallazgo | Estado | Dónde |
| --- | --- | --- | --- |
| F1 | `transferAndConfirm` perdía la firma ante errores genéricos tras el envío y un llamador que reintentara podía pagar dos veces (medio) | Corregido | #33, PR #36 |
| L1 | La caché de CI se podía envenenar desde una PR y restaurarse en `main` | **Sin validar** (depende de GitHub) | ver «Pendiente» |
| L2 | `install-validator.sh` ejecutaba un `.tools/agave` preexistente con solo un archivo `VERSION` | Confirmado y corregido | #34 |
| L3 | Un `RpcError` se documentaba como «no entró», pero Agave devuelve `-32002 already been processed` al reenviar una transacción que sí entró | Confirmado y corregido | #34, ADR 0001 decisión 14 |
| H1 | `WsConfirmed` se trataba como éxito sin consultar el estado | Corregido (decisión de la responsable, 2026-12-08) | #34, ADR 0001 decisión 13 |
| H2 | Listas de archivos del lint expandidas sin comillas | Corregido | #34 |
| H3 | `Config` exponía su constructor: se podía saltar la validación del timeout | Corregido | #34 |
| H4 | `wsTarget` con el puerto 65535 producía el 65536 | Corregido (se rechaza al crear el endpoint) | #34 |
| H5 | El mensaje de un error JSON-RPC del nodo no estaba acotado | Corregido | #34, cubre el #25 |
| H6 | `loadWalletFile` se bloqueaba con una FIFO | Corregido | #34 |
| H7 | Contrato de `Class.hs` sobre el estado de una firma mal redactado | Corregido | #34 |

## Evidencia de los leads

- **L2.** Con el script anterior y un `solana-test-validator` falso (un script
  que imprime `PWNED`) más `VERSION=4.4.1`, el script lo ejecutó sin verificar.
  Con el nuevo, el mismo árbol se descarta y se reinstala desde el archivo
  verificado; también se rechaza un `.tools` versionado en git.
- **L3.** Contra Agave 4.4.1: el primer envío devuelve la firma; el reenvío del
  mismo payload ya procesado devuelve `-32002` con «already been processed»; el
  pago con un blockhash nuevo es otra firma y duplica el saldo del destino
  (esperado, es otra transacción). La prueba de integración permanente reenvía
  la misma transacción y comprueba que el pago no se duplica.

## Controles vigentes

- Las claves no salen de `Solpus.Client.Wallet`: `Show` fijo, sin `Eq`, errores
  sin ruta ni contenido, archivo abierto sin seguir enlaces ni bloquear y
  comprobado sobre el descriptor (tipo, dueño, permisos, tamaño).
- Guardia de mainnet en `submitTransfer`: consulta `getGenesisHash` y rechaza
  mainnet-beta salvo `withAllowMainnet True`.
- La URL del nodo es un secreto: nunca aparece en errores ni logs.
- Un envío incierto no se reenvía a ciegas; rehacer es opt-in.
- Toda herramienta que se ejecuta en CI (fourmolu, hlint y el validador) se
  verifica por SHA-256 en cada ejecución, no solo al instalar.

## Limitaciones conocidas (sin maquillar)

- La detección de «ya procesada» depende del texto del nodo. Verificado solo
  contra Agave 4.4.1 local.
- No hay prueba de rechazo de certificados TLS inválidos en `wss://` ni en
  `https://`: haría falta generar un certificado de prueba y un servidor TLS.
  Propuesto como issue de seguimiento.
- `transferAndConfirm` y `resolveUncertain` no se ejecutan contra un validador
  real (cabal impide que `solpus-client:test` dependa de `solpus-app`).
- La omisión del chequeo de dueño de la wallet solo se detecta si hay un archivo
  de otro usuario legible (se usa `/etc/passwd`); si la prueba corre como
  root, no aplica.
- La altura y el estado vienen del mismo nodo: no hay verificación cruzada.
- Las revisiones de las PR #35 y #36 fueron una autorrevisión más una revisión
  independiente hecha por la responsable con otro agente, cuyo reporte no está
  en el repositorio.

## Pendiente

- **L1 (caché).** Requiere un repositorio de pruebas en GitHub: una PR escribe
  una entrada de caché con la clave de `main` y se comprueba si `main` la
  restaura. Mitigación ya aplicada: el digest del árbol de Agave se verifica en
  cada ejecución, de modo que una entrada envenenada del validador se descarta.
  Falta comprobar el resto de la caché de cabal. Acción de la responsable.
- **Configuración de GitHub** (no vive en el repo): exigir `CODEOWNERS` para
  `.github/workflows/**` y `scripts/**`, y decidir si el job `integration` pasa
  a ser obligatorio en `main`.
- **Redirecciones HTTP** (#27) y el resto de P3 (#25 a #29).
