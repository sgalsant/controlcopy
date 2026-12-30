# ControlCopy

Una ventana sencilla para copiar carpetas grandes en Windows sin escribir comandos. Está pensada sobre todo para pasar muchos gigas de OneDrive al ordenador o a un disco externo: se puede pausar, cerrar y continuar otro día.

Copia de dos formas:

- **Desde este ordenador**, con **robocopy**, que ya viene con Windows.
- **Directamente de la nube de OneDrive**, con [**rclone**](https://rclone.org), sin ocupar espacio en la carpeta local de OneDrive.

![Ventana de ControlCopy durante una copia](captura.png)

> **Estado: en pruebas.** Se ha probado en Wine con simuladores de robocopy y de OneDrive, todavía no en un Windows real ni con una cuenta de OneDrive. Haz primero una prueba con una carpeta pequeña.

## Descargar y abrir

1. Abre [`controlcopy.cmd`](controlcopy.cmd) y pulsa **Download raw file** (el icono de descarga).
2. Haz doble clic en el archivo descargado.
3. Si Windows avisa de que no lo reconoce, pulsa **Más información → Ejecutar de todas formas**.

No hay que instalar nada: usa PowerShell y robocopy, que ya vienen con Windows. Solo si copias de la nube descarga rclone (30 MB), después de preguntarte. Algunos ordenadores de empresas y centros educativos bloquean este tipo de archivos.

## Uso

1. Elige si copias desde **este ordenador** o desde **la nube de OneDrive**.
2. Elige la carpeta que quieres copiar y dónde guardarla.
3. Pulsa **Copiar**.

### La primera vez que copias de la nube

El programa descarga rclone de su [página oficial en GitHub](https://github.com/rclone/rclone/releases), comprueba que es el original y abre el navegador para que inicies sesión en tu cuenta de Microsoft.

- **Solo pide permiso de lectura:** no puede cambiar ni borrar nada en tu OneDrive.
- **La sesión se guarda en tu ordenador**, sin cifrar, en tu carpeta de usuario. No lo uses en una cuenta de Windows compartida, o pulsa **Desconectar** al terminar.
- **Con cuentas de trabajo o de estudios**, puede que el administrador tenga que autorizar rclone.

### Qué forma elegir

| | Este ordenador (robocopy) | La nube (rclone) |
|---|---|---|
| Ocupa espacio en la carpeta de OneDrive | Sí, lo que se descargue | No |
| Hay que iniciar sesión en el programa | No | Sí, una vez |
| La verificación compara | Nombre, tamaño y fecha | Nombre, tamaño y contenido |
| Sirve para otras carpetas y discos | Sí | No, solo OneDrive |

| Botón | Qué hace |
|---|---|
| **Copiar / Continuar** | Copia lo que falte y se salta lo que ya está |
| **Pausar** | Detiene la copia; los archivos terminados se conservan |
| **Verificar** | Compara origen y destino sin copiar nada |
| **Copiar faltantes** | Aparece si falta algo y copia solo esos archivos |
| **Abrir destino** | Abre la carpeta de la copia |
| **Conectar / Desconectar** | Inicia sesión en OneDrive, o borra la sesión guardada |
| **Ver registro** | Muestra el detalle, con la lista de archivos que faltan |

## Qué hace por ti

- **Copia varios archivos a la vez:** con robocopy, desde la carpeta de OneDrive, hasta 16, o 4 si pasan de 64 MB; en otras copias, 8 pequeños a la vez y los grandes de uno en uno. Desde la nube, 16, y aparte hasta 8 de 20 MB o más.
- **Retoma los vídeos a medias:** desde la nube, un archivo de 20 MB o más sigue donde se quedó, aunque cierres el programa.
- **Avisa si OneDrive limita la velocidad:** ocurre cuando recibe muchas peticiones seguidas. La copia espera lo que pide OneDrive y sigue sola.
- **No se atasca:** si un archivo falla, sigue con los demás y lo reintenta al final.
- **Aguanta cortes:** si OneDrive deja de responder o está saturado, espera y continúa solo.
- **Avisa del espacio:** lo comprueba antes de empezar y se detiene si se llena el disco.
- **Verifica al terminar:** comprueba que están todos los archivos.
- **Evita la suspensión** del equipo mientras copia.

## Ten en cuenta

- **No borra nada, pero sí reemplaza:** si un archivo ya existe en el destino y es distinto, lo sustituye por el del origen, aunque el del destino sea más reciente.
- **Al pausar una copia desde este ordenador,** los archivos a medias empiezan de nuevo, salvo si el destino está en red. Desde la nube, solo los de menos de 20 MB.
- **Archivos `.parcial`:** son vídeos y otros archivos grandes a medio descargar. No los borres si quieres retomarlos; desaparecen al completarse.
- **Con robocopy, OneDrive ocupa espacio:** los archivos que descarga se quedan también en tu carpeta de OneDrive. Para recuperarlo, haz clic derecho en la carpeta → **Liberar espacio**. Desde la nube no ocurre.
- **Desde la nube no se copian** el almacén personal ni los blocs de OneNote.
- **Fotos de iPhone con vídeo (Live Photos, `.heic`):** OneDrive entrega la foto sin el vídeo, así que el vídeo no se copia.
- **No copia** los permisos ni los atributos de los archivos, solo su contenido y sus fechas.

## Si no puedes iniciar sesión

rclone necesita el **puerto 53682** para iniciar sesión, y a veces Windows lo tiene reservado; suele pasar con Hyper-V, WSL o Docker. Si ocurre, ControlCopy se ofrece a arreglarlo: Windows te pedirá permiso de administrador y el inicio de sesión continuará solo. Las máquinas virtuales pueden quedarse un momento sin red.

Para hacerlo a mano, cierra las máquinas virtuales, abre **Símbolo del sistema** como administrador y ejecuta:

```bat
net stop winnat
netsh int ipv4 add excludedportrange protocol=tcp startport=53682 numberofports=1
net start winnat
```

Después vuelve a pulsar **Conectar**.

## Archivos que guarda

En `%LOCALAPPDATA%\ControlCopy`:

- `config.json`: las últimas carpetas elegidas.
- `registro.txt`: el detalle de la última copia o verificación. Desde la nube, anota cada minuto la velocidad y si OneDrive la está limitando.
- `rclone-v1.76.1.exe`: solo si has copiado de la nube.
- `rclone.conf`: la sesión de OneDrive. **No compartas este archivo.** Se borra con **Desconectar**.

Para desinstalarlo, borra esa carpeta y `controlcopy.cmd`. Para retirar el permiso de rclone, hazlo desde tu cuenta de Microsoft, en las aplicaciones con acceso.

## Créditos

La copia desde la nube usa [rclone](https://rclone.org), de Nick Craig-Wood y colaboradores, con licencia MIT.
