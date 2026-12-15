# Información de Imba-Context

La portada y el aviso de privacidad corresponden a la edición de cuenta privada para Mac, Windows, iPhone y Android. Se publican como archivos estáticos en el Worker independiente `hall-e-info`. El empaquetado copia los dos documentos, la hoja de estilos, las cabeceras y dos imágenes de la web de Imba-Context.

## Comprobación local

Usa Node 22 o posterior y Wrangler 4.170.0. Desde este directorio:

```sh
wrangler deploy --dry-run --config wrangler.jsonc
wrangler dev --local --port 8794 --config wrangler.jsonc
```

En otra terminal, ejecuta `node check.mjs http://127.0.0.1:8794`. Comprueba páginas, imágenes, enlaces de contacto y eliminación, encabezados y respuestas 404.

## Publicación

En la cuenta Free de Imba-Context Production, comprueba el subdominio `hall-e-production` y el nombre del Worker `hall-e-info`. La primera publicación crea ese Worker. Para una actualización, conserva el ID de la versión instalada antes de desplegar.

```sh
wrangler deploy --profile halle-production --config wrangler.jsonc
node check.mjs https://hall-e-info.hall-e-production.workers.dev
```

Conserva el ID de la versión desplegada. Se puede volver al ID previo con `wrangler rollback <id> --profile halle-production --config wrangler.jsonc`. Si es el primer despliegue y hay que retirar el sitio, desactiva el subdominio de este Worker en su configuración de dominios y rutas. Mantén `workers_dev` desactivado en la siguiente publicación si debe seguir retirado.

Los enlaces que utiliza Google son la [portada](https://hall-e-info.hall-e-production.workers.dev/) y el [aviso de privacidad](https://hall-e-info.hall-e-production.workers.dev/privacidad/).
