# Conectar asistentes al calendario de Imba Context en Mac

En la configuración inicial se puede elegir un cliente. Al abrir el calendario después de iniciar sesión, la app intenta registrar la URL de Imba Context para ese cliente una sola vez. La elección vive en memoria. Al cerrar el asistente sin terminar se descarta. También se puede pulsar **Conectar** en la franja del calendario o en **Ajustes → Cuenta**.

La detección no autoriza acceso. El cliente abre su propio flujo OAuth. Revisa la cuenta, el solicitante y el destino en Imba Context antes de permitir la lectura. Puedes revocar cada autorización en **Ajustes → Cuenta**.

## Qué comprueba la app

- **No detectado** significa que no se encontró una aplicación o un ejecutable compatible en las ubicaciones que revisa la app. Una instalación personalizada puede quedar fuera.
- **Disponible** indica que el cliente está instalado. Antes del inicio de sesión solo se comprueba la instalación.
- **Falta autorizar** indica que hay una entrada para la URL de la cuenta y no se encontró un permiso activo de lectura.
- **Config. sin verificar** indica que falta evidencia reciente, que hay varios registros de la misma familia o que no se pudo obtener la lista de autorizaciones.
- **Conectado** indica una configuración local coincidente y uso MCP en los últimos 15 minutos con una credencial de lectura válida al consultar el servidor. Es actividad de la cuenta. Puede provenir de otro Mac. El nombre declarado por un cliente OAuth no certifica su identidad.
- **Revisar ajustes** conserva entradas personalizadas, desactivadas, ilegibles o en conflicto. Revisa la URL en el cliente. No pegues tokens ni compartas archivos de configuración.

El servidor debe anunciar `mcpOAuth`. Si no devuelve `activeUseAt`, una autorización por sí sola queda sin verificar. La app conserva el flujo anterior de Ajustes para servicios antiguos.

## Clientes

| Cliente | Registro y autorización |
| --- | --- |
| [Codex](https://developers.openai.com/codex/mcp/) | `codex mcp add Imba-Context --url <URL>`. Si la entrada ya existe y falta autorización, `codex mcp login Imba-Context --scopes context:read`. |
| [Antigravity](https://antigravity.google/docs/mcp/) | `agy mcp add Imba-Context <URL>`. Autoriza en `/mcp`. Sin CLI, en el IDE abre MCP Store → Manage MCP Servers → View raw config y agrega la entrada indicada bajo `mcpServers`. |
| [Claude Code](https://code.claude.com/docs/en/mcp) | `claude mcp add --transport http --scope user Imba-Context <URL>`. En `/mcp`, selecciona Imba-Context → Authenticate. La instalación de Claude Desktop por sí sola no identifica Claude Code. |

La URL HTTPS está en Ajustes → Cuenta. Solo se registra esa dirección. Cada cliente gestiona sus credenciales. Las entradas existentes en otro perfil o con autenticación personalizada requieren revisión en la herramienta.

## Consultas

Prueba con «¿Qué reuniones tengo mañana en Imba Context?». El cliente puede llamar a `list_meetings` con `calendarOnly: true`, `since` y `until` en ISO 8601, incluyendo la zona horaria. El intervalo admite hasta 31 días. Las reuniones que se superponen al intervalo se devuelven en orden cronológico con título, inicio y fin. Los calendarios que solo están en el dispositivo quedan fuera de esta consulta.

Las herramientas de contexto existentes mantienen las restricciones del proyecto. La autorización de macOS solo admite `context:read`. No se configura ningún proveedor de procesamiento.
