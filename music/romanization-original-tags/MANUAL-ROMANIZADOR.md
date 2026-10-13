# Manual del romanizador automático

`romanize_folder.py` romaniza nombres de archivos, carpetas y metadatos de archivos MP3 y Opus (`.opus`). Convierte el japonés a Hepburn ASCII sin macrones; conserva las partes que no están en japonés. En cada valor de la etiqueta `Title`, pone en mayúscula la primera letra alfabética, también cuando el título ya estaba romanizado. Se ejecuta recursivamente desde la carpeta indicada y, por seguridad, primero muestra una vista previa.

## Requisitos

- Windows 10/11 o macOS/Linux.
- Python 3.10 o posterior.
- Las dependencias de `requirements-romanizer.txt`.
- Si una ruta romanizada supera el límite habitual de Windows, habilitar y aplicar el soporte de rutas largas de Windows.

## Preparación en Windows

Abre PowerShell en la carpeta que contiene `romanize_folder.py` y ejecuta:

```powershell
py -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements-romanizer.txt
```

## Preparación en macOS/Linux

Desde la carpeta del script:

```bash
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements-romanizer.txt
```

## Vista previa

Desde la carpeta que contiene el script, indica la carpeta objetivo:

```powershell
.\.venv\Scripts\python.exe .\romanize_folder.py "D:\Mi música\Álbum"
```

Si abres la terminal en la carpeta que quieres procesar y el script también está allí, se puede omitir el argumento:

```powershell
.\.venv\Scripts\python.exe .\romanize_folder.py
```

En macOS/Linux, usa `.venv/bin/python` en lugar de `.venv\Scripts\python.exe`.

La vista previa no modifica archivos. Enumera los nombres y valores de metadatos que cambiarían. Revisa especialmente los nombres propios y los títulos japoneses: la lectura automática de kanji puede ser ambigua y el programa no verifica las propuestas con fuentes externas.

## Aplicar cambios

Después de revisar la vista previa, añade `--apply`:

```powershell
.\.venv\Scripts\python.exe .\romanize_folder.py "D:\Mi música\Álbum" --apply
```

En macOS/Linux, sustituye `.venv\Scripts\python.exe` por `.venv/bin/python`.

El programa:

1. Comprueba que los nombres de destino no colisionen y que sean válidos en Windows.
2. Hace copias de seguridad de los archivos MP3 y Opus cuyas etiquetas vaya a cambiar.
3. Romaniza los campos de texto de las etiquetas. Para MP3, al guardar usa ID3v2.3 UTF-16 y quita ID3v1 para evitar duplicados truncados; para Opus, conserva los comentarios Vorbis.
4. Renombra archivos y carpetas.
5. Guarda las copias previas y `romanization-report.csv` en una carpeta `.romanize-backup-AAAAMMDD-HHMMSS` dentro de la carpeta procesada.

No se alteran los bytes de audio deliberadamente. Las carátulas y otros fotogramas ID3 no textuales se conservan al guardar con Mutagen.

## Qué procesa

- Todos los nombres de archivos y directorios bajo la carpeta objetivo.
- Archivos `.mp3` y `.opus` (sin distinguir mayúsculas/minúsculas).
- Los campos de texto ID3 de MP3 y todos los comentarios de texto Vorbis de Opus, incluidos título, álbum, intérpretes y comentarios. Los valores que no contienen japonés quedan iguales, salvo la mayúscula inicial del título.
- El primer carácter alfabético de cada valor `Title` se convierte en mayúscula, aunque no tuviera japonés.
- Los archivos y directorios simbólicos se omiten para evitar cambiar destinos externos.
- Se omiten las carpetas `.venv`, `venv` y las carpetas `.romanize-*` para no recorrer el entorno de Python ni respaldos anteriores.

No modifica el contenido de documentos, imágenes, vídeos ni otros formatos de audio.

## Copias de seguridad y recuperación

No borres la carpeta `.romanize-backup-...` hasta comprobar el resultado.

- El CSV registra los nombres y valores de metadatos anteriores y nuevos.
- Los archivos de audio originales respaldados están bajo `.romanize-backup-.../audio/`, conservando su estructura relativa.
- Para restaurar un archivo de audio, copia su respaldo sobre el MP3 u Opus correspondiente en la carpeta procesada. El CSV permite ver los nombres previos si necesitas deshacer un renombrado.
- Si el programa informa que la reversión quedó incompleta, conserva el directorio de respaldo y no vuelvas a ejecutar el proceso hasta resolverlo.

El programa no sobreescribe intencionalmente destinos existentes. Si detecta una colisión o un nombre no permitido, detiene la aplicación antes de modificar la colección.

## Limitaciones

La romanización automática no siempre puede inferir la lectura correcta de nombres de personas, lugares, títulos con kanji poco comunes, abreviaturas o lecturas artísticas. La vista previa es una parte importante del flujo: confirma esos casos antes de aplicar. La herramienta no añade macrones y no traduce el significado.
