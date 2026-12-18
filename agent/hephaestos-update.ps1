# hephaestos-update.ps1 -- mise a jour de l'agent par lui-meme (ordre update_agent).
# Le backend ne fait que TRANSPORTER la version : l'agent n'installe que des fichiers dont
# le manifeste est signe par la cle privee du mainteneur, absente du backend. Un backend
# compromis ne peut donc pas faire executer un faux agent (compte SYSTEM).
# PowerShell 5.1-compatible, charge par hephaestos-agent.ps1 apres hephaestos-lib.ps1.

$script:HephReleasePublicKeyXml = '<RSAKeyValue><Modulus>j2vhKry7eTQ9ZbNUvNs6M5ZmPBrXSNwrX3wdACgd6IX1ZoZxoZItpu3UGtcL086L8m4TxxkxGc7oGfSQU/hK4HpZ/O2M/wnTdqKeLZWEAoSkoFmY2Dn3sdIcIEfX6C1dqLTPylzSaHpzhVW6EH+yofCaW66a10D65kRubpCjvCHUzCtwb2TS6tmeYQBPYYd5KbE7Ny62/KukAdaK8CuGTUbWgR6XGbHvMAXoBniatcHNkSQBgbFM+7dmSsN/zBlXXZOtUJ+/bMDKE03Xof0EEBhB8UlXzABTQnx8HKiJxobq/JXX/XdPi/Z4CxcXSUUqs4rjhQBwiQ9KbfkJEgYZePNYEXFeq6ehtkkLlY6ye7z2rIhnrxjvvEPIsGA75v1lUbP1klYsmNu+KCbtYbvtqR4lKIV7i5HH72hrcvqHJ1mbkKv6ViskfZFoT+jGVMSEuS3Bc5vcj/DeY91rQ3N9n8dSmwePIDcV1KiwLz1jp2/xmkXPAiWILnPC7NF4SXWJ</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'
# Seuls noms installables : jamais la config, le journal, ni un chemin.
$script:HephReleaseFilePattern = '^(hephaestos-[a-z0-9-]+\.ps1|known-games\.json)\z'
$script:HephReleaseRequiredFiles = @("hephaestos-agent.ps1", "hephaestos-lib.ps1", "hephaestos-update.ps1")

function Test-HephReleaseSignature {
    <#
    .SYNOPSIS
        Vrai si Signature (RSA PKCS#1 v1.5, SHA-256) correspond aux octets EXACTS de Data.
    #>
    param(
        [Parameter(Mandatory)] [byte[]]$Data,
        [Parameter(Mandatory)] [byte[]]$Signature,
        [Parameter(Mandatory)] [string]$PublicKeyXml
    )

    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString($PublicKeyXml)
        return [bool]$rsa.VerifyData($Data, "SHA256", $Signature)
    } catch {
        return $false
    } finally {
        $rsa.Dispose()
    }
}

function Get-HephSha256 {
    param([Parameter(Mandatory)] [byte[]]$Data)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Data)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Resolve-HephRelease {
    <#
    .SYNOPSIS
        Valide une reponse /api/agent/release : signature, version strictement superieure,
        noms autorises, empreintes. Retourne {Version, Files = nom -> octets} ou leve.
    .NOTES
        Rien n'est interprete avant la verification de signature. La version doit monter :
        sinon une ancienne version signee mais vulnerable pourrait etre rejouee.
    #>
    param(
        [Parameter(Mandatory)] $Release,
        [Parameter(Mandatory)] [string]$CurrentVersion,
        [string]$PublicKeyXml = $script:HephReleasePublicKeyXml
    )

    $manifestBytes = [Convert]::FromBase64String([string]$Release.manifest_b64)
    $signature = [Convert]::FromBase64String([string]$Release.signature_b64)
    if (-not (Test-HephReleaseSignature -Data $manifestBytes -Signature $signature -PublicKeyXml $PublicKeyXml)) {
        throw "signature invalide, mise a jour refusee"
    }

    $manifest = [System.Text.Encoding]::UTF8.GetString($manifestBytes) | ConvertFrom-Json
    $version = [string]$manifest.version
    if ($version -notmatch '^\d+\.\d+\.\d+\z') { throw "version illisible dans le manifeste" }
    if ([version]$version -le [version]$CurrentVersion) {
        throw "version ${version} non superieure a la version installee ${CurrentVersion}"
    }

    $names = @($manifest.files.PSObject.Properties.Name)
    foreach ($required in $script:HephReleaseRequiredFiles) {
        if ($names -notcontains $required) { throw "fichier ${required} absent du manifeste" }
    }
    $files = @{}
    foreach ($name in $names) {
        if ($name -cnotmatch $script:HephReleaseFilePattern) { throw "nom de fichier refuse: ${name}" }
        if (@($Release.files.PSObject.Properties.Name) -notcontains $name) { throw "fichier ${name} non fourni" }
        $bytes = [Convert]::FromBase64String([string]$Release.files.$name)
        if ((Get-HephSha256 -Data $bytes) -ne [string]$manifest.files.$name) { throw "empreinte incorrecte: ${name}" }
        $files[$name] = $bytes
    }
    return [pscustomobject]@{ Version = $version; Files = $files }
}

function Invoke-HephSelfTest {
    <#
    .SYNOPSIS
        Lance l'agent d'un dossier dans un process separe avec -SelfTest (chargement complet
        + lecture de la config, aucun ordre). Retourne la version annoncee ou leve.
    #>
    param(
        [Parameter(Mandatory)] [string]$AgentDir,
        [Parameter(Mandatory)] [string]$ConfigPath,
        [int]$TimeoutSec = 60
    )

    $outFile = Join-Path $AgentDir "selftest.out"
    $errFile = Join-Path $AgentDir "selftest.err"
    $agentScript = Join-Path $AgentDir "hephaestos-agent.ps1"
    $process = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"${agentScript}`" -ConfigPath `"${ConfigPath}`" -SelfTest"
    # Sans lecture du Handle, PS 5.1 perd le code de sortie d'un process deja termine.
    $null = $process.Handle
    if (-not $process.WaitForExit($TimeoutSec * 1000)) {
        $process.Kill()
        throw "autotest de la nouvelle version sans reponse apres ${TimeoutSec}s"
    }
    $process.WaitForExit()
    $output = (@(Get-Content -LiteralPath $outFile, $errFile -ErrorAction SilentlyContinue) -join " ").Trim()
    if ($process.ExitCode -ne 0 -or $output -notmatch 'SELFTEST OK (\d+\.\d+\.\d+)') {
        throw "autotest de la nouvelle version en echec: ${output}"
    }
    return $Matches[1]
}

function Install-HephRelease {
    <#
    .SYNOPSIS
        Pose les fichiers valides : dossier temporaire -> autotest -> sauvegarde de
        l'existant -> copie. Tout echec pendant la copie remet l'ancienne version.
    .NOTES
        Le script en cours est deja charge en memoire : il finit son cycle, la nouvelle
        version prend effet au cycle planifie suivant.
    #>
    param(
        [Parameter(Mandatory)] $Release,
        [Parameter(Mandatory)] [string]$InstallDir,
        [Parameter(Mandatory)] [string]$ConfigPath,
        [Parameter(Mandatory)] [string]$CurrentVersion
    )

    $staging = Join-Path $InstallDir "update-staging"
    $backup = Join-Path $InstallDir "agent-backup-${CurrentVersion}"
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $staging -Force | Out-Null
    try {
        foreach ($name in $Release.Files.Keys) {
            [System.IO.File]::WriteAllBytes((Join-Path $staging $name), $Release.Files[$name])
        }
        $announced = Invoke-HephSelfTest -AgentDir $staging -ConfigPath $ConfigPath
        if ($announced -ne $Release.Version) {
            throw "la nouvelle version s'annonce ${announced} au lieu de $($Release.Version)"
        }

        New-Item -ItemType Directory -Path $backup -Force | Out-Null
        $existing = @($Release.Files.Keys | Where-Object { Test-Path -LiteralPath (Join-Path $InstallDir $_) })
        foreach ($name in $existing) {
            Copy-Item -LiteralPath (Join-Path $InstallDir $name) -Destination (Join-Path $backup $name) -Force -ErrorAction Stop
        }
        # Script principal en dernier : une coupure au milieu laisse l'ancien agent avec des
        # bibliotheques neuves, qui restent compatibles. Ecrit depuis les octets verifies, puis
        # renomme : un fichier n'est jamais a moitie ecrit.
        $ordered = @($Release.Files.Keys | Where-Object { $_ -ne "hephaestos-agent.ps1" } | Sort-Object) + "hephaestos-agent.ps1"
        try {
            foreach ($name in $ordered) {
                $fresh = Join-Path $InstallDir "${name}.new"
                [System.IO.File]::WriteAllBytes($fresh, $Release.Files[$name])
                Move-Item -LiteralPath $fresh -Destination (Join-Path $InstallDir $name) -Force -ErrorAction Stop
            }
        } catch {
            $cause = $_.Exception.Message
            foreach ($name in $existing) {
                Copy-Item -LiteralPath (Join-Path $backup $name) -Destination (Join-Path $InstallDir $name) -Force -ErrorAction Stop
            }
            throw "copie echouee, version ${CurrentVersion} remise en place: ${cause}"
        }
    } finally {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Update-HephAgent {
    <#
    .SYNOPSIS
        Execute un ordre update_agent. Retourne {ok, detail}, ne leve pas.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] [string]$InstallDir,
        [Parameter(Mandatory)] [string]$ConfigPath,
        [Parameter(Mandatory)] [string]$CurrentVersion
    )

    try {
        $response = Invoke-HephApi -Cfg $Cfg -Method Get -Path "/api/agent/release" -TimeoutSec 60
        $release = Resolve-HephRelease -Release $response -CurrentVersion $CurrentVersion
        Install-HephRelease -Release $release -InstallDir $InstallDir -ConfigPath $ConfigPath -CurrentVersion $CurrentVersion
        return [pscustomobject]@{ ok = $true; detail = "agent ${CurrentVersion} -> $($release.Version), actif au prochain cycle" }
    } catch {
        return [pscustomobject]@{ ok = $false; detail = "mise a jour de l'agent: $($_.Exception.Message)" }
    }
}
