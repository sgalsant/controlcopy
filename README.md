# winrobocopy

Una ventana sencilla para copiar carpetas grandes en Windows con **robocopy**, sin escribir comandos. Está pensada sobre todo para pasar muchos gigas de OneDrive al ordenador: se puede pausar, cerrar y continuar otro día.

![Ventana de winrobocopy durante una copia](captura.png)

> **Estado: en pruebas.** Se ha probado en Wine con un simulador de robocopy, todavía no en un Windows real con OneDrive. Haz primero una prueba con una carpeta pequeña.

## Descargar y abrir

1. Abre [`winrobocopy.cmd`](winrobocopy.cmd) y pulsa **Download raw file** (el icono de descarga).
2. Haz doble clic en el archivo descargado.
3. Si Windows avisa de que no lo reconoce, pulsa **Más información → Ejecutar de todas formas**.

No instala nada: usa robocopy y PowerShell, que ya vienen con Windows. Algunos ordenadores de empresas y centros educativos bloquean este tipo de archivos.

## Uso

1. Elige la carpeta que quieres copiar y dónde guardarla.
2. Pulsa **Copiar**.

| Botón | Qué hace |
|---|---|
| **Copiar / Continuar** | Copia lo que falte y se salta lo que ya está |
| **Pausar** | Detiene la copia; los archivos terminados se conservan |
| **Verificar** | Compara origen y destino sin copiar nada |
| **Copiar faltantes** | Aparece si falta algo y copia solo esos archivos |
| **Abrir destino** | Abre la carpeta de la copia |
| **Ver registro** | Muestra el detalle, con la lista de archivos que faltan |

## Qué hace por ti

- **Copia varios archivos a la vez:** desde OneDrive, hasta 16 a la vez, o 4 si pasan de 64 MB. En otras copias, 8 pequeños a la vez y los grandes de uno en uno.
- **No se atasca:** si un archivo falla, sigue con los demás y lo reintenta al final.
- **Aguanta cortes:** si OneDrive deja de responder, espera y continúa solo.
- **Avisa del espacio:** lo comprueba antes de empezar y se detiene si se llena el disco.
- **Verifica al terminar:** comprueba que están todos los archivos.
- **Evita la suspensión** del equipo mientras copia.

## Ten en cuenta

- **No borra nada, pero sí reemplaza:** si un archivo ya existe en el destino y es distinto, lo sustituye por el del origen, aunque el del destino sea más reciente.
- **La verificación** compara nombre, tamaño y fecha, no el contenido byte a byte.
- **Al pausar,** los archivos a medias empiezan de nuevo, salvo si el destino está en red.
- **OneDrive ocupa espacio en su disco:** los archivos que descarga se quedan también en tu carpeta de OneDrive. Para recuperarlo, haz clic derecho en la carpeta → **Liberar espacio**.
- **No copia** los permisos ni los atributos de los archivos, solo su contenido y sus fechas.

## Archivos que guarda

En `%LOCALAPPDATA%\winrobocopy`:

- `config.json`: las últimas carpetas elegidas.
- `registro.txt`: el detalle de la última copia o verificación.

Para desinstalarlo, borra esa carpeta y `winrobocopy.cmd`.
