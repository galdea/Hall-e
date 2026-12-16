# ImbaBrain · evaluación antes de migrar

Base local y origin/main verificados en 40ab658 el 16 de diciembre de 2026. Candidato aislado en audit/engine-paired. Sin despliegue, reanálisis de datos reales, lectura de claves de proveedores ni inferencia facturable.

## Decisión propuesta

Mantener el motor detrás de la API de cuenta. El cliente envía la transcripción cuando tiene sesión y permiso. La ruta autenticada ejecuta la extracción, guarda hallazgos y prepara la revisión sin requerir MCP. Un cliente MCP puede consultar el contexto autorizado. El procesamiento actual es síncrono con la solicitud. Para garantizar finalización tras una desconexión se necesitaría una cola duradera e idempotencia, fuera de este cambio.

Mantener el proveedor configurado mientras se comprueban identidad, cobertura de costos y calidad. Comparar primero Small 4 y Flash-Lite con el mismo presupuesto. Reservar mini para contrastar calidad en casos difíciles. Qwen requiere un precio de alojamiento, capacidad y operación medidos. [GPT-5.4 nano](https://developers.openai.com/api/docs/models/gpt-5.4-nano) es otra opción de extracción a USD 0,20/1,25 por millón, USD 0,00325 en este escenario. Sin evidencia de mejora de calidad, queda fuera de la tanda inicial.

| Candidato | USD/M entrada | USD/M salida | USD por intento 10k + 1k | Fallos | p50 / p95 | USD por aprobada |
|---|---:|---:|---:|---|---|---|
| [Mistral Small 4](https://docs.mistral.ai/models/mistral-small-4-0-26-03) | 0,15 | 0,60 | 0,00210 | s/d | s/d | s/d |
| [Gemini 3.5 Flash-Lite](https://ai.google.dev/gemini-api/docs/pricing) | 0,30 | 2,50 | 0,00550 | s/d | s/d | s/d |
| [GPT-5.4 mini](https://developers.openai.com/api/docs/models/gpt-5.4-mini) | 0,75 | 4,50 | 0,01200 | s/d | s/d | s/d |
| [Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B) | según host | según host | s/d | s/d | s/d | s/d |

Proyección de texto estándar en USD sin caché, audio, impuestos, reintentos ni segunda pasada. Ejemplo de volumen, sin asumir tokens reales ni descuento. s/d indica cero observaciones de inferencia. La tarifa Small 4 es una hipótesis de comparación. El alias solicitado por defecto es mistral-small-latest. Un alias devuelto tampoco identifica una revisión inmutable.

## Evidencia y límites

* El tracker local de Mac contenía un registro finalizado el 15 de diciembre de 2026 a las 20:00:52 UTC con contador pendiente cero. No identifica el modelo, el entorno ni la facturación.
* En el código, las variantes library y pilot reenvían ACCOUNT_CONTEXT_LLM_KEY, ACCOUNT_CONTEXT_LLM_MODEL y ACCOUNT_CONTEXT_LLM_BASE_URL. La ruta usa por defecto api.mistral.ai/v1. El manifiesto de producción versionado contiene marcadores. No se pudo verificar la configuración remota vigente ni el saldo. Wrangler no estaba disponible en PATH y las dos sesiones OAuth locales tenían la fecha de expiración vencida.
* En Mac, la configuración personalizada con modelo Gemini y destino Anthropic afectaba el adaptador local. La validación la bloquea antes de conectar y permite al usuario corregirla en Ajustes. No migra automáticamente sus claves ni cambia su consentimiento. El estado pendiente o fallido vive en memoria. La finalización y los contadores de revisión usan el tracker existente. La interfaz de revisión requiere sesión.
* El Worker registra proveedor por dominio, modelos declarados por el servidor, versión del prompt, duración de la ruta, consumo de fragmentos medidos, estado y error acotado. Un proveedor sin identificación deja la lista vacía. Un fallo parcial no permite inferir gasto cero. Los índices de evidencia son offsets UTF-16 en la transcripción recortada enviada. La comprobación literal no demuestra por sí sola que una interpretación sea correcta.
* La segunda pasada Gemini sigue condicionada por configuración y hallazgos. Su salida es consultiva. El borrador del planner reutiliza las tareas y decisiones retenidas, sin otra extracción. Las ideas quedan en la revisión de hallazgos. La protección de resoluciones usa el identificador existente basado en reunión, segmento, tipo y posición. Revisar cambios de orden antes de reanalizar en lote.

## Reproducción local

Desde la raíz, con Node 22 y SwiftPM en Mac.

```sh
node scripts/imba-e2e/benchmark-context.mjs
node scripts/imba-e2e/benchmark-context.mjs --requests > .build/context-requests.json
node --test coordinator/test/*.test.mjs
swift test --disable-automatic-resolution -j 4 --filter 'LLMEndpointConsentTests|ProjectContextEngine|RecordingCoordinatorCloudAnalysisHookTests|ContextEngineModelsTests'
```

La exportación intercepta el cuerpo construido por el mismo motor con transporte de prueba. Usa solo turnos sintéticos de HAL-11 y etiquetas de solapamiento, sin el bloque ground_truth, nombres de roles, audio ni claves. Se comparan nueve entradas S12–S19B, un mismo catálogo WebC/Riela, temperatura 0,1, JSON y hasta 3.000 tokens de salida. Se prueba comprensión del texto, sin medir ASR ni diarización real.

Para evaluar respuestas obtenidas con autorización, ejecutar `node scripts/imba-e2e/benchmark-context.mjs --replay archivo.json`. El archivo es un array con una fila por combinación de modelo, id y ronda consecutiva desde 1. Cada fila lleva model (identificador de la tabla de modelos del script), id, hash de solicitud, run, content (JSON crudo como string), ms y usd efectivamente atribuibles. Incluir errores con content vacío y costos desconocidos con null. El script rechaza lotes desparejados. El origen de las respuestas debe documentarse por separado.

El evaluador valida JSON y campos esenciales, cita exacta por turno y reglas específicas para dueño, correcciones, monto, hora ambigua, condición, negación, nombres, separación de proyectos y anonimato. Son filtros heurísticos que requieren revisión humana ciega de atribución y falsos positivos antes de elegir. La tasa de fallo incluye transporte, esquema y calidad. El costo por aprobada incluye todos los intentos dividido por las reuniones que pasan. Los percentiles requieren al menos 20 observaciones completas por modelo y usan rango más próximo. No extrapolar el resultado de los tests simulados.

## Condiciones para una corrida real

1. Confirmar el Worker y entorno efectivos, presencia de la clave sin mostrarla, proveedor, versión y tarifa vigente. Verificar por separado saldo, cobertura y retención. No atribuir a estos modelos créditos de ASR ni créditos Google pendientes.
2. Con aprobación y límite comprobado, usar una cuenta de prueba aislada con publicación, segunda pasada y backfill desactivados. Una sola S12, sin reintentos. Detenerse ante error, cuota incierta o modelo inesperado. Verificar respuesta y hallazgos desde la cuenta de prueba.
3. Antes de 36 solicitudes por ronda, calcular el máximo con el conteo de entrada de cada proveedor y 3.000 tokens facturables de salida por solicitud, incluyendo razonamiento si aplica. Verificar compatibilidad de cada adaptador con JSON y límites. Acordar presupuesto explícito y límite duro en el proveedor. Alternar el orden por ronda. No cambiar proveedor ni publicar resultados privados automáticamente.

## Verificación del candidato local

* 414 de 414 pruebas Node en coordinator/test, con concurrencia 2, incluidas rutas autenticadas, autorización, planner, publicación y conservación de resoluciones manuales.
* 33 de 33 pruebas Swift en siete suites con el filtro anterior, incluida la finalización de transcripción con URLProtocol de prueba, ausencia de consentimiento, 503 y desconexión. Compilación local correcta. Sin abrir la aplicación instalada ni verificar visualmente la tarjeta de revisión.
* Nueve cuerpos de solicitud sintéticos generados, cuatro controles del evaluador, 108 filas simuladas para validar agrupación, percentiles y ausencia de costo inferido, y rechazo al alterar un hash. Cero resultados de modelos reales.
* Preferencias verificadas solo en lectura. La app directa usa custom con gemini-2.5-flash en api.anthropic.com. La variante sandbox usa gemini-3.5-flash-lite en generativelanguage.googleapis.com. Ambas tienen IA y consentimiento de nube activos. Esto no certifica la configuración del Worker.
