# ============================================================
# convert_to_opus.ps1
#
# Convierte archivos MP3, WAV, FLAC, M4A y OGG a OPUS de forma recursiva
# y, opcionalmente, elimina los originales ya convertidos.
#
# Caracteristicas:
# - Busca .mp3, .wav, .flac, .m4a y .ogg en la carpeta raiz y subcarpetas
# - Guarda el .opus en la misma carpeta del archivo original
# - Conserva metadatos (UTF-8: tildes, enie, japones, etc.)
# - Conserva caratulas embebidas, normalizadas a JPEG limpio
#   (METADATA_BLOCK_PICTURE)
# - Si el archivo de origen ya contiene Opus, copia el audio sin recodificar
# - Conserva CreationTime y LastWriteTime
# - Si el OPUS ya existe y es valido, lo salta; si no es valido, lo regenera
# - Con -DeleteOriginals elimina el original SOLO si su OPUS es valido
# - Nunca elimina originales que comparten nombre base en la misma carpeta
#   (p. ej. "cancion.mp3" y "cancion.flac"), porque comparten el mismo .opus
# - Muestra al final el espacio ahorrado / liberado y el tiempo total
# - Genera un log solo si ocurre algun error o aviso
#
# Uso:
#   Convertir la carpeta actual (no borra nada):
#     .\convert_to_opus.ps1
#
#   Convertir otra carpeta con otro bitrate:
#     .\convert_to_opus.ps1 "D:\Music" -Bitrate 160k
#
#   Convertir y eliminar los originales convertidos:
#     .\convert_to_opus.ps1 "D:\Music" -DeleteOriginals
#
#   Igual, pero enviando los originales a la papelera:
#     .\convert_to_opus.ps1 "D:\Music" -DeleteOriginals -UseRecycleBin
#
#   Vista previa (no convierte ni borra nada):
#     .\convert_to_opus.ps1 "D:\Music" -DeleteOriginals -DryRun
# ============================================================

param (
    [Parameter(Position = 0)]
    [string]$RootPath = ".",

    [ValidatePattern('^\d+k$')]
    [string]$Bitrate = "128k",

    # Elimina el original tras verificar que su OPUS es valido.
    [switch]$DeleteOriginals,

    # Con -DeleteOriginals: envia los originales a la papelera en vez de
    # borrarlos definitivamente (no libera espacio hasta vaciarla).
    [switch]$UseRecycleBin,

    # Muestra lo que se haria sin convertir ni borrar nada.
    [switch]$DryRun
)

$ErrorActionPreference = "Continue"

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

if ([string]::IsNullOrWhiteSpace($RootPath)) {
    $RootPath = "."
}

if ($UseRecycleBin -and -not $DeleteOriginals) {
    Write-Host "AVISO: -UseRecycleBin no tiene efecto sin -DeleteOriginals." -ForegroundColor Yellow
}

if ($UseRecycleBin) {
    Add-Type -AssemblyName Microsoft.VisualBasic
}

# ============================================================
# EJECUTAR FFmpeg SIN GENERAR NativeCommandError FALSOS
# ============================================================

function Invoke-FFmpeg {
    param (
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [string[]]$IgnoreErrorPatterns = @()
    )

    $output = @(
        & ffmpeg @Arguments 2>&1 |
            ForEach-Object { $_.ToString() }
    )

    $exitCode = $LASTEXITCODE

    $visibleOutput = @(
        $output | Where-Object {

            $line = $_
            $ignore = $false

            foreach ($pattern in $IgnoreErrorPatterns) {
                if ($line -match $pattern) {
                    $ignore = $true
                    break
                }
            }

            -not $ignore
        }
    )

    return [PSCustomObject]@{
        ExitCode  = $exitCode
        Output    = $visibleOutput
        AllOutput = $output
    }
}

# ============================================================
# EJECUTAR FFprobe
# ============================================================

function Invoke-FFprobe {
    param (
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $output = @(
        & ffprobe @Arguments 2>&1 |
            ForEach-Object { $_.ToString() }
    )

    $exitCode = $LASTEXITCODE

    return [PSCustomObject]@{
        ExitCode = $exitCode
        Output   = $output
        Text     = ($output -join "`r`n")
    }
}

# ============================================================
# ADVERTENCIA JPEG CONOCIDA
# ============================================================

$IgnoreMjpegWarning = @(
    'unable to decode APP fields:\s*Invalid data found when processing input'
)

# ============================================================
# UTILIDADES
# ============================================================

function Format-Size {
    param (
        [double]$Bytes
    )

    $sign = ""
    if ($Bytes -lt 0) {
        $sign = "-"
        $Bytes = -$Bytes
    }

    $units = @("B", "KB", "MB", "GB", "TB")
    $i = 0

    while ($Bytes -ge 1024 -and $i -lt ($units.Count - 1)) {
        $Bytes /= 1024
        $i++
    }

    if ($i -eq 0) {
        return "$sign$([int]$Bytes) $($units[$i])"
    }

    return "$sign{0:N2} {1}" -f $Bytes, $units[$i]
}

function Write-LogLine {
    param (
        [string]$Line
    )

    [System.IO.File]::AppendAllText(
        $script:logFile,
        $Line + "`r`n",
        $Utf8NoBom
    )
}

function Remove-OriginalFile {
    param (
        [string]$FilePath
    )

    if ($UseRecycleBin) {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
            $FilePath,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
        )
    }
    else {
        Remove-Item -LiteralPath $FilePath -Force -ErrorAction Stop
    }
}

# ============================================================
# OBTENER INFORMACION DE LA CARATULA
# ============================================================

function Get-CoverInfo {
    param (
        [string]$FilePath
    )

    $result = Invoke-FFprobe -Arguments @(
        "-v"
        "error"
        "-select_streams"
        "v"
        "-show_entries"
        "stream=index,codec_name,width,height,pix_fmt:stream_disposition=attached_pic"
        "-of"
        "json"
        $FilePath
    )

    if ($result.ExitCode -ne 0) {
        return $null
    }

    if ([string]::IsNullOrWhiteSpace($result.Text)) {
        return $null
    }

    try {
        $data = $result.Text | ConvertFrom-Json
    }
    catch {
        return $null
    }

    if (-not $data.streams) {
        return $null
    }

    $covers = @(
        @($data.streams) | Where-Object {
            $_.disposition -and $_.disposition.attached_pic -eq 1
        }
    )

    if ($covers.Count -eq 0) {
        return $null
    }

    return (
        $covers |
        Sort-Object @{
            Expression = {
                switch ($_.codec_name.ToLower()) {
                    "mjpeg" { 0 }
                    "jpeg"  { 0 }
                    "png"   { 1 }
                    "webp"  { 2 }
                    default { 3 }
                }
            }
        } |
        Select-Object -First 1
    )
}

# ============================================================
# OBTENER CODEC DE AUDIO
# ============================================================

function Get-AudioCodec {
    param (
        [string]$FilePath
    )

    $result = Invoke-FFprobe -Arguments @(
        "-v"
        "error"
        "-select_streams"
        "a:0"
        "-show_entries"
        "stream=codec_name"
        "-of"
        "default=nw=1:nk=1"
        $FilePath
    )

    if ($result.ExitCode -ne 0) {
        return $null
    }

    return $result.Text.Trim()
}

# ============================================================
# CREAR METADATA_BLOCK_PICTURE
# ============================================================

function Write-UInt32BE {
    param (
        [System.IO.Stream]$Stream,
        [UInt32]$Value
    )

    $bytes = [BitConverter]::GetBytes($Value)

    if ([BitConverter]::IsLittleEndian) {
        [Array]::Reverse($bytes)
    }

    $Stream.Write($bytes, 0, 4)
}

function New-MetadataBlockPicture {
    param (
        [string]$ImagePath,
        [string]$MimeType,
        [UInt32]$Width,
        [UInt32]$Height,
        [UInt32]$Depth = 24
    )

    # 3 = Cover (front)
    $pictureType = [UInt32]3

    $mimeBytes = [System.Text.Encoding]::ASCII.GetBytes($MimeType)
    $descriptionBytes = [byte[]]@()
    $imageBytes = [System.IO.File]::ReadAllBytes($ImagePath)

    $memory = New-Object System.IO.MemoryStream

    try {
        Write-UInt32BE $memory $pictureType

        Write-UInt32BE $memory ([UInt32]$mimeBytes.Length)
        if ($mimeBytes.Length -gt 0) {
            $memory.Write($mimeBytes, 0, $mimeBytes.Length)
        }

        Write-UInt32BE $memory ([UInt32]$descriptionBytes.Length)
        if ($descriptionBytes.Length -gt 0) {
            $memory.Write($descriptionBytes, 0, $descriptionBytes.Length)
        }

        Write-UInt32BE $memory $Width
        Write-UInt32BE $memory $Height
        Write-UInt32BE $memory $Depth

        # Indexed colors
        Write-UInt32BE $memory 0

        # Image size
        Write-UInt32BE $memory ([UInt32]$imageBytes.Length)

        if ($imageBytes.Length -gt 0) {
            $memory.Write($imageBytes, 0, $imageBytes.Length)
        }

        return [Convert]::ToBase64String($memory.ToArray())
    }
    finally {
        $memory.Dispose()
    }
}

# ============================================================
# VALIDAR OPUS
# ============================================================

function Test-OpusFile {
    param (
        [string]$FilePath
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        return $false
    }

    try {
        $file = Get-Item -LiteralPath $FilePath -ErrorAction Stop

        if ($file.Length -le 0) {
            return $false
        }
    }
    catch {
        return $false
    }

    $result = Invoke-FFprobe -Arguments @(
        "-v"
        "error"
        "-select_streams"
        "a:0"
        "-show_entries"
        "stream=codec_name,duration"
        "-of"
        "json"
        $FilePath
    )

    if ($result.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($result.Text)) {
        return $false
    }

    try {
        $data = $result.Text | ConvertFrom-Json
    }
    catch {
        return $false
    }

    $streams = @($data.streams)

    if ($streams.Count -eq 0) {
        return $false
    }

    if ($streams[0].codec_name -ne "opus") {
        return $false
    }

    $duration = "$($streams[0].duration)"

    if ([string]::IsNullOrWhiteSpace($duration) -or $duration -eq "N/A") {
        return $false
    }

    try {
        if ([double]::Parse($duration, [System.Globalization.CultureInfo]::InvariantCulture) -le 0) {
            return $false
        }
    }
    catch {
        return $false
    }

    return $true
}

# ============================================================
# VALIDAR CARATULA DEL OPUS
# ============================================================

function Test-OpusCover {
    param (
        [string]$FilePath
    )

    $result = Invoke-FFprobe -Arguments @(
        "-v"
        "error"
        "-select_streams"
        "v"
        "-show_entries"
        "stream=codec_name,width,height:stream_disposition=attached_pic"
        "-of"
        "json"
        $FilePath
    )

    if ($result.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($result.Text)) {
        return $false
    }

    try {
        $data = $result.Text | ConvertFrom-Json
    }
    catch {
        return $false
    }

    if (-not $data.streams) {
        return $false
    }

    return @(
        @($data.streams) | Where-Object {
            $_.disposition -and $_.disposition.attached_pic -eq 1
        }
    ).Count -gt 0
}

# ============================================================
# CONVERTIR UN ARCHIVO
# Lanza una excepcion si algo falla. Devuelve el codec de origen.
# ============================================================

function Convert-ToOpus {
    param (
        [System.IO.FileInfo]$InputFile,
        [string]$OutputPath
    )

    $tempId = [Guid]::NewGuid().ToString()
    $tempMetadata = Join-Path $env:TEMP "ogg_$tempId.ffmeta"
    $tempCover = Join-Path $env:TEMP "ogg_$tempId.jpg"

    try {

        # ====================================================
        # DETECTAR CODEC DE AUDIO
        # ====================================================

        $audioCodec = Get-AudioCodec $InputFile.FullName

        if ([string]::IsNullOrWhiteSpace($audioCodec)) {
            throw "No se pudo detectar el codec de audio."
        }

        Write-Host "Codec de audio: $audioCodec" -ForegroundColor DarkGray

        # ====================================================
        # DETECTAR CARATULA
        # ====================================================

        $coverInfo = Get-CoverInfo $InputFile.FullName
        $hasCover = $null -ne $coverInfo

        if ($hasCover) {

            Write-Host "Caratula encontrada: $($coverInfo.codec_name) $($coverInfo.width)x$($coverInfo.height)" -ForegroundColor DarkYellow

            # =================================================
            # EXTRAER METADATOS COMO FFMETADATA UTF-8
            # =================================================

            $metadataResult = Invoke-FFmpeg -Arguments @(
                "-hide_banner"
                "-loglevel"
                "error"
                "-nostdin"
                "-y"
                "-i"
                $InputFile.FullName
                "-map_metadata"
                "0"
                "-f"
                "ffmetadata"
                $tempMetadata
            ) -IgnoreErrorPatterns $IgnoreMjpegWarning

            if (
                $metadataResult.ExitCode -ne 0 -or
                -not (Test-Path -LiteralPath $tempMetadata -PathType Leaf)
            ) {
                throw "No se pudieron extraer los metadatos."
            }

            # =================================================
            # NORMALIZAR CARATULA A JPEG
            # =================================================

            $coverResult = Invoke-FFmpeg -Arguments @(
                "-hide_banner"
                "-loglevel"
                "error"
                "-nostdin"
                "-y"
                "-i"
                $InputFile.FullName
                "-map"
                "0:$($coverInfo.index)"
                "-frames:v"
                "1"
                "-c:v"
                "mjpeg"
                "-q:v"
                "2"
                $tempCover
            ) -IgnoreErrorPatterns $IgnoreMjpegWarning

            if (
                $coverResult.ExitCode -ne 0 -or
                -not (Test-Path -LiteralPath $tempCover -PathType Leaf)
            ) {
                throw "No se pudo extraer/normalizar la caratula."
            }

            # =================================================
            # DIMENSIONES DE LA CARATULA LIMPIA
            # =================================================

            $normalizedResult = Invoke-FFprobe -Arguments @(
                "-v"
                "error"
                "-select_streams"
                "v:0"
                "-show_entries"
                "stream=width,height"
                "-of"
                "json"
                $tempCover
            )

            if ($normalizedResult.ExitCode -ne 0) {
                throw "No se pudo analizar la caratula normalizada."
            }

            try {
                $normalizedInfo = $normalizedResult.Text | ConvertFrom-Json
            }
            catch {
                throw "No se pudo interpretar la caratula normalizada."
            }

            $normalizedStreams = @($normalizedInfo.streams)

            if ($normalizedStreams.Count -eq 0) {
                throw "La caratula normalizada no contiene una imagen valida."
            }

            # =================================================
            # CREAR METADATA_BLOCK_PICTURE
            # =================================================

            $pictureBase64 = New-MetadataBlockPicture `
                -ImagePath $tempCover `
                -MimeType "image/jpeg" `
                -Width ([UInt32]$normalizedStreams[0].width) `
                -Height ([UInt32]$normalizedStreams[0].height) `
                -Depth ([UInt32]24)

            # '=' debe escaparse dentro de FFMETADATA
            $pictureBase64Escaped = $pictureBase64.Replace("=", "\=")

            # =================================================
            # MODIFICAR METADATA EN UTF-8
            # =================================================

            $metadataText = [System.IO.File]::ReadAllText(
                $tempMetadata,
                $Utf8NoBom
            )

            $filteredLines = @(
                $metadataText -split "`r?`n" |
                    Where-Object {
                        $_ -notmatch '^METADATA_BLOCK_PICTURE='
                    }
            )

            $filteredLines += "METADATA_BLOCK_PICTURE=$pictureBase64Escaped"

            [System.IO.File]::WriteAllText(
                $tempMetadata,
                (($filteredLines -join "`r`n") + "`r`n"),
                $Utf8NoBom
            )
        }
        else {
            Write-Host "Sin caratula embebida." -ForegroundColor DarkGray
        }

        # ====================================================
        # CONVERSION
        # ====================================================

        $ffArgs = @(
            "-hide_banner"
            "-loglevel"
            "error"
            "-nostdin"
            "-y"
            "-i"
            $InputFile.FullName
        )

        if ($hasCover) {
            # Metadatos (con la caratula) desde el FFMETADATA preparado
            $ffArgs += @("-i", $tempMetadata, "-map", "0:a:0", "-map_metadata", "1")
        }
        else {
            $ffArgs += @("-map", "0:a:0", "-map_metadata", "0")
        }

        $ffArgs += @("-map_chapters", "0")

        if ($audioCodec -eq "opus") {
            Write-Host "Audio ya es Opus: copiando sin recodificar..." -ForegroundColor Cyan
            $ffArgs += @("-c:a", "copy")
        }
        else {
            Write-Host "Convirtiendo a Opus $Bitrate..." -ForegroundColor Cyan
            $ffArgs += @("-c:a", "libopus", "-b:a", $Bitrate)
        }

        $ffArgs += @("-f", "opus", $OutputPath)

        $conversionResult = Invoke-FFmpeg `
            -Arguments $ffArgs `
            -IgnoreErrorPatterns $IgnoreMjpegWarning

        if ($conversionResult.ExitCode -ne 0) {

            $detail = ($conversionResult.AllOutput -join "`r`n").Trim()

            if ([string]::IsNullOrWhiteSpace($detail)) {
                $detail = "FFmpeg termino con codigo $($conversionResult.ExitCode)."
            }

            throw "FFmpeg fallo: $detail"
        }

        # ====================================================
        # VALIDAR RESULTADO
        # ====================================================

        if (-not (Test-OpusFile $OutputPath)) {
            throw "El OPUS generado no paso la validacion."
        }

        if ($hasCover -and -not (Test-OpusCover $OutputPath)) {
            throw "El OPUS fue creado pero no contiene una caratula valida."
        }

        # ====================================================
        # RESTAURAR FECHAS
        # ====================================================

        $fallbackDate = Get-Date
        $newFile = Get-Item -LiteralPath $OutputPath -ErrorAction Stop

        $creation = $InputFile.CreationTime
        if ($null -eq $creation) { $creation = $fallbackDate }

        $lastWrite = $InputFile.LastWriteTime
        if ($null -eq $lastWrite) { $lastWrite = $fallbackDate }

        try {
            $newFile.CreationTime = $creation
        }
        catch {
            Write-Host "No se pudo conservar CreationTime." -ForegroundColor Yellow
        }

        try {
            $newFile.LastWriteTime = $lastWrite
        }
        catch {
            Write-Host "No se pudo conservar LastWriteTime." -ForegroundColor Yellow
        }

        $coverText = if ($hasCover) { "caratula OK" } else { "sin caratula" }
        Write-Host "OPUS valido ($coverText, metadatos UTF-8 OK)." -ForegroundColor Green

        return $audioCodec
    }
    finally {

        # Limpiar temporales
        foreach ($temp in @($tempMetadata, $tempCover)) {
            if ($temp -and (Test-Path -LiteralPath $temp)) {
                Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

# ============================================================
# VERIFICAR FFMPEG / FFPROBE
# ============================================================

if (-not (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue)) {
    Write-Host "ERROR: no se encontro ffmpeg.exe." -ForegroundColor Red
    exit 1
}

if (-not (Get-Command ffprobe.exe -ErrorAction SilentlyContinue)) {
    Write-Host "ERROR: no se encontro ffprobe.exe." -ForegroundColor Red
    exit 1
}

# ============================================================
# VERIFICAR CARPETA
# ============================================================

if (-not (Test-Path -LiteralPath $RootPath -PathType Container)) {
    Write-Host "ERROR: la carpeta no existe: $RootPath" -ForegroundColor Red
    exit 1
}

$root = (Resolve-Path -LiteralPath $RootPath).Path

# ============================================================
# LOG
# ============================================================

$logFile = Join-Path $root "convert_to_opus_errors.log"

if (Test-Path -LiteralPath $logFile -PathType Leaf) {
    Remove-Item -LiteralPath $logFile -Force -ErrorAction Stop
}

# ============================================================
# BUSCAR ARCHIVOS DE AUDIO RECURSIVAMENTE
# ============================================================

$files = @(
    Get-ChildItem `
        -LiteralPath $root `
        -Recurse `
        -File `
        -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Extension -match '^\.(mp3|wav|flac|m4a|ogg)$'
        } |
        Sort-Object FullName
)

# Originales que comparten carpeta + nombre base generan el mismo .opus:
# nunca se borran automaticamente.
$sharedOpus = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

$files |
    Group-Object { Join-Path $_.DirectoryName "$($_.BaseName).opus" } |
    Where-Object { $_.Count -gt 1 } |
    ForEach-Object { [void]$sharedOpus.Add($_.Name) }

$countedOpus = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

$totalFiles = $files.Count
$currentFile = 0

$converted = 0
$skipped = 0
$errors = 0
$deleted = 0
$notDeleted = 0
$deleteErrors = 0

# Bytes
$sourceBytesConverted = [long]0   # originales convertidos en esta ejecucion
$opusBytesConverted = [long]0     # OPUS generados en esta ejecucion
$sourceBytesExisting = [long]0    # originales que ya tenian OPUS valido
$opusBytesExisting = [long]0      # esos OPUS ya existentes
$bytesDeleted = [long]0           # originales eliminados

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "CONVERSOR MP3/WAV/FLAC/M4A/OGG -> OPUS" -ForegroundColor Cyan
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Carpeta raiz      : $root" -ForegroundColor White
Write-Host "Archivos de audio : $totalFiles ($(Format-Size (($files | Measure-Object Length -Sum).Sum)))" -ForegroundColor Yellow
Write-Host "Bitrate           : $Bitrate" -ForegroundColor Yellow

if ($DeleteOriginals) {
    $mode = if ($UseRecycleBin) { "SI (a la papelera)" } else { "SI (definitivo)" }
    Write-Host "Borrar originales : $mode" -ForegroundColor Red
}
else {
    Write-Host "Borrar originales : NO (usa -DeleteOriginals)" -ForegroundColor Green
}

if ($sharedOpus.Count -gt 0) {
    Write-Host "Nombres repetidos : $($sharedOpus.Count) (sus originales no se borraran)" -ForegroundColor Yellow
}

if ($DryRun) {
    Write-Host ""
    Write-Host "MODO VISTA PREVIA (-DryRun): no se convertira ni borrara nada." -ForegroundColor Magenta
}

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""

# ============================================================
# PROCESAR
# ============================================================

foreach ($inputFile in $files) {

    $currentFile++

    Write-Progress `
        -Activity "Convirtiendo a OPUS" `
        -Status "$currentFile / $totalFiles - $($inputFile.Name)" `
        -PercentComplete ([int](($currentFile / [math]::Max($totalFiles, 1)) * 100))

    $outputName = Join-Path $inputFile.DirectoryName "$($inputFile.BaseName).opus"
    $isShared = $sharedOpus.Contains($outputName)

    Write-Host ""
    Write-Host "[$currentFile/$totalFiles] $($inputFile.FullName)" -ForegroundColor Cyan

    # ========================================================
    # CONVERTIR (O SALTAR SI YA EXISTE UN OPUS VALIDO)
    # ========================================================

    $opusOk = $false

    if (Test-OpusFile $outputName) {

        Write-Host "OPUS existente y valido. Saltando conversion." -ForegroundColor Gray

        $skipped++
        $opusOk = $true

        # Un OPUS compartido solo se cuenta una vez en las estadisticas
        if ($countedOpus.Add($outputName)) {
            $sourceBytesExisting += $inputFile.Length
            $opusBytesExisting += (Get-Item -LiteralPath $outputName).Length
        }
    }
    elseif ($DryRun) {

        Write-Host "[VISTA PREVIA] Se convertiria a: $outputName" -ForegroundColor Magenta
        $converted++
        $sourceBytesConverted += $inputFile.Length

        # Simular que el OPUS quedaria bien para mostrar el borrado
        $opusOk = $true
    }
    else {

        if (Test-Path -LiteralPath $outputName -PathType Leaf) {
            Write-Host "OPUS existente pero invalido. Se regenerara." -ForegroundColor Yellow
            Remove-Item -LiteralPath $outputName -Force -ErrorAction SilentlyContinue
        }

        try {
            [void](Convert-ToOpus -InputFile $inputFile -OutputPath $outputName)

            $opusSize = (Get-Item -LiteralPath $outputName).Length

            $converted++
            $opusOk = $true
            [void]$countedOpus.Add($outputName)
            $sourceBytesConverted += $inputFile.Length
            $opusBytesConverted += $opusSize

            $ratio = if ($inputFile.Length -gt 0) { 100 - (100 * $opusSize / $inputFile.Length) } else { 0 }

            Write-Host ("COMPLETADO: {0} -> {1} ({2:N0}% menos)" -f `
                (Format-Size $inputFile.Length), (Format-Size $opusSize), $ratio) -ForegroundColor Green
        }
        catch {

            $errors++

            Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
            Write-LogLine "[ERROR] $($inputFile.FullName) :: $($_.Exception.Message)"

            # Eliminar OPUS incompleto/incorrecto
            if (Test-Path -LiteralPath $outputName -PathType Leaf) {
                Remove-Item -LiteralPath $outputName -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # ========================================================
    # ELIMINAR ORIGINAL (SOLO CON -DeleteOriginals Y OPUS VALIDO)
    # ========================================================

    if (-not $DeleteOriginals -or -not $opusOk) {
        continue
    }

    if ($isShared) {

        $notDeleted++

        Write-Host "NO SE BORRA: otro original de la carpeta comparte el mismo .opus." -ForegroundColor Yellow
        Write-LogLine "[AVISO] No borrado (nombre base repetido): $($inputFile.FullName)"
        continue
    }

    if ($DryRun) {

        Write-Host "[VISTA PREVIA] Se eliminaria el original." -ForegroundColor Magenta
        $deleted++
        $bytesDeleted += $inputFile.Length
        continue
    }

    try {
        Remove-OriginalFile $inputFile.FullName

        $deleted++
        $bytesDeleted += $inputFile.Length

        $where = if ($UseRecycleBin) { " (papelera)" } else { "" }
        Write-Host "Original eliminado$where." -ForegroundColor DarkGreen
    }
    catch {

        $deleteErrors++

        Write-Host "ERROR AL ELIMINAR: $($_.Exception.Message)" -ForegroundColor Red
        Write-LogLine "[DELETE_ERROR] $($inputFile.FullName) :: $($_.Exception.Message)"
    }
}

Write-Progress -Activity "Convirtiendo a OPUS" -Completed

$stopwatch.Stop()

# ============================================================
# RESUMEN
# ============================================================

$elapsed = $stopwatch.Elapsed
$elapsedText = "{0:00}:{1:00}:{2:00}" -f [int][math]::Floor($elapsed.TotalHours), $elapsed.Minutes, $elapsed.Seconds

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
if ($DryRun) {
    Write-Host "VISTA PREVIA FINALIZADA (no se modifico nada)" -ForegroundColor Magenta
}
else {
    Write-Host "PROCESO FINALIZADO" -ForegroundColor Cyan
}
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Carpeta raiz   : $root" -ForegroundColor White
Write-Host "Tiempo total   : $elapsedText" -ForegroundColor White
Write-Host "Encontrados    : $totalFiles" -ForegroundColor White
Write-Host "Convertidos    : $converted" -ForegroundColor Green
Write-Host "Ya existian    : $skipped" -ForegroundColor Yellow
Write-Host "Errores        : $errors" -ForegroundColor Red

if ($DeleteOriginals) {
    Write-Host "Eliminados     : $deleted" -ForegroundColor Green
    Write-Host "No eliminados  : $notDeleted" -ForegroundColor Yellow
    Write-Host "Errores borrado: $deleteErrors" -ForegroundColor Red
}

# ------------------------------------------------------------
# ESPACIO
# ------------------------------------------------------------

Write-Host ""
Write-Host "---------------- ESPACIO ---------------------" -ForegroundColor Cyan

if ($DryRun) {
    Write-Host "Originales a convertir : $(Format-Size $sourceBytesConverted)" -ForegroundColor White
    Write-Host "(el tamano final del OPUS solo se conoce tras convertir)" -ForegroundColor DarkGray
}
elseif ($converted -gt 0) {
    $savedConverted = $sourceBytesConverted - $opusBytesConverted
    $pct = if ($sourceBytesConverted -gt 0) { 100 * $savedConverted / $sourceBytesConverted } else { 0 }

    Write-Host "Originales convertidos : $(Format-Size $sourceBytesConverted)" -ForegroundColor White
    Write-Host "OPUS generados         : $(Format-Size $opusBytesConverted)" -ForegroundColor White
    Write-Host ("Ahorro de la conversion: {0} ({1:N1}%)" -f (Format-Size $savedConverted), $pct) -ForegroundColor Green
}
else {
    Write-Host "No se convirtio ningun archivo en esta ejecucion." -ForegroundColor DarkGray
}

if ($sourceBytesExisting -gt 0) {
    $savedExisting = $sourceBytesExisting - $opusBytesExisting
    Write-Host ("Ahorro de OPUS previos : {0} ({1} -> {2})" -f `
        (Format-Size $savedExisting), (Format-Size $sourceBytesExisting), (Format-Size $opusBytesExisting)) -ForegroundColor DarkGreen
}

if ($DeleteOriginals) {

    $label = if ($DryRun) { "Se eliminarian        " } else { "Originales eliminados " }
    Write-Host "$label : $(Format-Size $bytesDeleted)" -ForegroundColor White

    if ($DryRun) {
        # Nada mas que calcular
    }
    elseif ($UseRecycleBin) {
        Write-Host "Los originales estan en la papelera: el espacio se libera al vaciarla." -ForegroundColor Yellow
    }
    else {
        # Variacion real del disco en esta ejecucion
        $net = $bytesDeleted - $opusBytesConverted

        if ($net -ge 0) {
            Write-Host "Espacio liberado (neto): $(Format-Size $net)" -ForegroundColor Green
        }
        else {
            Write-Host "Espacio extra usado    : $(Format-Size (-$net))" -ForegroundColor Yellow
        }
    }
}
elseif (-not $DryRun -and $converted -gt 0) {
    Write-Host "Espacio extra usado    : $(Format-Size $opusBytesConverted) (los originales se conservan)" -ForegroundColor Yellow
    Write-Host "Usa -DeleteOriginals para liberar el espacio." -ForegroundColor DarkGray
}

Write-Host ""

if ($errors -eq 0 -and $deleteErrors -eq 0) {
    Write-Host "Todo termino correctamente." -ForegroundColor Green
}
else {
    Write-Host "Hay archivos con errores. Revisa:" -ForegroundColor Yellow
    Write-Host $logFile -ForegroundColor White
}

if ($notDeleted -gt 0) {
    Write-Host "Hay originales no borrados por compartir nombre; revisalos a mano (ver log)." -ForegroundColor Yellow
}

Write-Host ""

if ($errors -gt 0 -or $deleteErrors -gt 0) {
    exit 1
}
