# hephaestos-lib.ps1 -- bibliotheque coeur de l'agent Hephaestos.
# PowerShell 5.1-compatible : pas de ?., pas de -AsHashtable.
# Toute interpolation d'URL suivie de "?" doit s'ecrire "${Var}?..." --
# sinon PowerShell parse "$Var?" comme le nom de variable "Var?" (vide, sans erreur).

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Get-HephConfig {
    <#
    .SYNOPSIS
        Charge et valide la config JSON de l'agent (api_base, agent_token, servers[]).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Config introuvable: $Path"
    }

    $raw = Get-Content -LiteralPath $Path -Raw
    $cfg = $raw | ConvertFrom-Json

    if (-not $cfg.api_base) {
        throw "Config invalide ($Path): champ 'api_base' manquant"
    }
    if (-not $cfg.agent_token) {
        throw "Config invalide ($Path): champ 'agent_token' manquant"
    }
    if ($null -eq $cfg.servers) {
        throw "Config invalide ($Path): champ 'servers' manquant"
    }

    return $cfg
}

function Get-LocalBuildId {
    <#
    .SYNOPSIS
        Extrait le buildid d'un appmanifest_<appid>.acf local. Throw si absent/illisible.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ManifestPath
    )

    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "Manifest introuvable: $ManifestPath"
    }

    $content = Get-Content -LiteralPath $ManifestPath -Raw

    if ($content -match '"buildid"\s+"(\d+)"') {
        return $Matches[1]
    }

    throw "buildid introuvable dans $ManifestPath"
}

function Get-ManifestPath {
    <#
    .SYNOPSIS
        Chemin conventionnel du manifest Steam pour un appid, sous une racine SteamCMD.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$SteamRoot,

        [Parameter(Mandatory)]
        [int]$AppId
    )

    return Join-Path $SteamRoot "steamapps\appmanifest_$AppId.acf"
}

function Get-InstallDirFromManifest {
    <#
    .SYNOPSIS
        Extrait le champ "installdir" d'un appmanifest_<appid>.acf -- source de verite Steam,
        a ne jamais dupliquer/deviner dans la config (incident 2026-07-14 : un install_dir
        code en dur et desynchronise du vrai nom de dossier a fait creer par steamcmd une
        installation isolee dans un sous-dossier, jamais mise a jour).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ManifestPath
    )

    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "Manifest introuvable: $ManifestPath"
    }

    $content = Get-Content -LiteralPath $ManifestPath -Raw

    if ($content -match '"installdir"\s+"([^"]+)"') {
        return $Matches[1]
    }

    throw "installdir introuvable dans $ManifestPath"
}

function Get-ServerInstallDir {
    <#
    .SYNOPSIS
        Chemin d'installation reel d'un serveur, derive du manifest (jamais code en dur).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$SteamRoot,

        [Parameter(Mandatory)]
        [int]$AppId
    )

    $manifestPath = Get-ManifestPath -SteamRoot $SteamRoot -AppId $AppId
    $installDirName = Get-InstallDirFromManifest -ManifestPath $manifestPath
    return Join-Path $SteamRoot "steamapps\common\$installDirName"
}

function Get-KnownGamesRegistry {
    <#
    .SYNOPSIS
        Charge le registre statique des jeux connus (agent/known-games.json).
    #>
    param(
        [string]$RegistryPath = (Join-Path $PSScriptRoot "known-games.json")
    )

    if (-not (Test-Path -LiteralPath $RegistryPath)) {
        throw "Registre de jeux connus introuvable: $RegistryPath"
    }

    return Get-Content -LiteralPath $RegistryPath -Raw | ConvertFrom-Json
}

function Get-AppIdFromManifestFilename {
    <#
    .SYNOPSIS
        Extrait l'appid d'un nom de fichier appmanifest_<appid>.acf. Retourne $null si le
        nom ne correspond pas au format attendu (jamais d'exception -- appele en boucle sur
        des noms de fichiers arbitraires du disque).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$FileName
    )

    if ($FileName -match "^appmanifest_(\d+)\.acf$") {
        return [int]$Matches[1]
    }

    return $null
}

function New-RandomPassword {
    <#
    .SYNOPSIS
        Genere un mot de passe alphanumerique aleatoire (jamais loggue en clair par les
        appelants).
    #>
    param(
        [int]$Length = 16
    )

    $chars = (48..57) + (65..90) + (97..122)
    return -join (Get-Random -InputObject $chars -Count $Length | ForEach-Object { [char]$_ })
}

function Resolve-LaunchArgsTemplate {
    <#
    .SYNOPSIS
        Remplace les placeholders {cle} d'un template par leur valeur dans Params. Un
        placeholder absent de Params reste tel quel (pas de remplacement partiel silencieux
        qui produirait une ligne de commande invalide sans avertissement).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Template,

        [Parameter(Mandatory)]
        [hashtable]$Params
    )

    $result = $Template
    foreach ($key in $Params.Keys) {
        $result = $result.Replace("{$key}", "$($Params[$key])")
    }
    return $result
}

function Invoke-RegisterScheduledTask {
    <#
    .SYNOPSIS
        Wrapper mockable autour de Register-ScheduledTask (cree la tache de demarrage d'un
        jeu detecte automatiquement). Meme motif que Invoke-Schtasks/Invoke-Taskkill : isole
        l'appel externe pour rester testable sans Windows reel.
    .NOTES
        Utilise Register-ScheduledTask plutot que schtasks.exe : schtasks echoue sur les
        chemins avec espaces (incident Windrose 2026-07-14, ex. "Windrose Dedicated Server"),
        Register-ScheduledTask les gere correctement.

        Priority 1 (PriorityClass Windows "High") : sans -Settings explicite,
        Register-ScheduledTask applique la priorite PAR DEFAUT 7 (BelowNormal). Un
        serveur de jeu dont le thread principal tourne deja sature a ~100% se fait
        alors preempter par n'importe quel processus concurrent (Defender, autosave,
        l'agent lui-meme) -> lag cote joueurs meme quand le CPU total semble faible
        (incident Palworld 19/07/2026). Realtime (0) est volontairement EVITE : ca
        peut faire perdre la main a la souris/au reseau et degrader l'agent Hephaestos +
        RCON + SSH sur la meme machine -- High est le plafond sain pour un process
        qui doit rester bon citoyen du systeme.

        Mapping Priority(TaskScheduler)->PriorityClass(Windows) NON documente
        fiablement par Microsoft et VERIFIE EMPIRIQUEMENT le 19/07/2026 sur cette
        machine (voir script de test dans l'historique) : 0=Normal, 1=High,
        2-3=AboveNormal, 4-6=Normal, 7-8=BelowNormal. Ne pas supposer une table
        "standard" sans re-tester si Windows Update change ce comportement.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [string]$Execute,

        [string]$Arguments = ""
    )

    $action = if ($Arguments) {
        New-ScheduledTaskAction -Execute $Execute -Argument $Arguments
    } else {
        New-ScheduledTaskAction -Execute $Execute
    }
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    # ExecutionTimeLimit = 0 (illimite) : le defaut Windows (PT72H) fait tuer le serveur
    # de jeu par le Planificateur 72h pile apres son lancement (incidents Palworld
    # 08/08/2026, Enshrouded 06/12/2026 -- LastTaskResult 0x41306).
    $settings = New-ScheduledTaskSettingsSet -Priority 1 -ExecutionTimeLimit ([TimeSpan]::Zero)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
}

function New-GameStartTaskIfMissing {
    <#
    .SYNOPSIS
        Cree la tache planifiee de demarrage d'un jeu si elle n'existe pas deja (idempotent).
        Ne demarre JAMAIS le jeu -- la creation seule ne declenche rien (declencheur ONSTART).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [string]$Execute,

        [string]$Arguments = ""
    )

    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        return
    }

    Invoke-RegisterScheduledTask -TaskName $TaskName -Execute $Execute -Arguments $Arguments
}

function Update-HephServersFromBackend {
    <#
    .SYNOPSIS
        Applique la section servers poussee par le backend (bloc config du GET /orders).
        Le backend est la source de verite depuis le Lot 1 v2 : l'agent ne modifie plus
        jamais sa liste de serveurs lui-meme. Comparaison par hash (fourni par le
        backend, memorise dans backend_config_hash) ; ecriture atomique tmp+rename.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] [string]$ConfigPath,
        $BackendConfig,
        [string]$LogPath
    )
    if ($null -eq $BackendConfig -or -not $BackendConfig.hash) { return $Cfg }
    $current = ""
    if ($Cfg.PSObject.Properties.Name -contains "backend_config_hash") {
        $current = $Cfg.backend_config_hash
    }
    if ($current -eq $BackendConfig.hash) { return $Cfg }

    # Refus des serveurs dont start_task/process contiennent jokers ou caracteres d'injection
    # (Test-HephSafeName) : ils ne sont jamais ecrits dans la config locale.
    $acceptedServers = @()
    foreach ($candidate in @($BackendConfig.servers)) {
        $badField = $null
        foreach ($field in @("start_task", "process")) {
            if ($candidate.PSObject.Properties.Name -contains $field -and $candidate.$field -and
                -not (Test-HephSafeName -Value $candidate.$field)) {
                $badField = $field
            }
        }
        if ($badField) {
            if ($LogPath) {
                Write-HephLog -LogPath $LogPath -Message "config backend: serveur '$($candidate.name)' ignore, ${badField} invalide"
            }
            continue
        }
        $acceptedServers += $candidate
    }
    $Cfg.servers = @($acceptedServers)
    if ($Cfg.PSObject.Properties.Name -contains "backend_config_hash") {
        $Cfg.backend_config_hash = $BackendConfig.hash
    } else {
        $Cfg | Add-Member -NotePropertyName backend_config_hash -NotePropertyValue $BackendConfig.hash
    }
    $tmpPath = "${ConfigPath}.tmp"
    $Cfg | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $tmpPath
    Move-Item -LiteralPath $tmpPath -Destination $ConfigPath -Force
    Write-HephLog -LogPath $LogPath -Message "config serveurs appliquee depuis le backend (hash $($BackendConfig.hash), $(@($Cfg.servers).Count) serveur(s))"
    return $Cfg
}

function Get-DiscoveredGames {
    <#
    .SYNOPSIS
        Rapport-seul : liste les jeux installes (manifests steamapps) absents de la
        config. Remplace l'ancienne fonction d'auto-decouverte qui ecrivait la config
        localement -- incompatible avec la config poussee par le backend (deux
        ecrivains). L'adoption se fait desormais cote backend/UI (Lot 2).
    #>
    param([Parameter(Mandatory)] $Cfg)

    $found = @()
    $manifestDir = Join-Path $Cfg.steamcmd_root "steamapps"
    if (-not (Test-Path -LiteralPath $manifestDir)) { return $found }
    $configured = @($Cfg.servers | ForEach-Object { $_.appid })
    $files = @(Get-ChildItem -LiteralPath $manifestDir -Filter "appmanifest_*.acf" -ErrorAction SilentlyContinue)
    foreach ($file in $files) {
        $appid = Get-AppIdFromManifestFilename -FileName $file.Name
        if ($null -eq $appid -or $appid -eq 228980 -or $appid -in $configured) { continue }
        $raw = Get-Content -LiteralPath $file.FullName -Raw
        $name = ""; $buildid = ""; $installdir = ""
        if ($raw -match '"name"\s+"([^"]*)"') { $name = $Matches[1] }
        if ($raw -match '"buildid"\s+"([^"]*)"') { $buildid = $Matches[1] }
        if ($raw -match '"installdir"\s+"([^"]*)"') { $installdir = $Matches[1] }
        $found += @{ appid = $appid; name = $name; installdir = $installdir; buildid = $buildid }
    }
    return $found
}

function Invoke-Steamcmd {
    <#
    .SYNOPSIS
        Wrapper mockable autour du binaire steamcmd (deploiement Lot 2). Capture la
        sortie (piege PS : stdout non capture d'une commande native devient la valeur
        de retour de la fonction englobante).
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] [string[]]$Arguments
    )
    $output = & $Cfg.steamcmd @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function Get-ExeCandidates {
    <#
    .SYNOPSIS
        Scanne les .exe d'un dossier d'install (profondeur <= 4), exclut les
        installeurs/redistribuables, retourne au plus 30 chemins RELATIFS tries par
        taille decroissante (le binaire serveur est presque toujours le plus gros).
    #>
    param(
        [Parameter(Mandatory)] [string]$InstallDir,
        [int]$MaxDepth = 4,
        [int]$MaxCount = 30
    )
    if (-not (Test-Path -LiteralPath $InstallDir)) {
        throw "Get-ExeCandidates: dossier d'install introuvable: ${InstallDir}"
    }
    $exclude = 'redist|vcredist|dotnet|dxsetup|crashreport'
    $files = @(Get-ChildItem -LiteralPath $InstallDir -Filter "*.exe" -File -Recurse -Depth $MaxDepth -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch $exclude } |
        Sort-Object -Property Length -Descending |
        Select-Object -First $MaxCount)
    $sep = [IO.Path]::DirectorySeparatorChar
    $root = (Get-Item -LiteralPath $InstallDir).FullName.TrimEnd($sep) + $sep
    return @($files | ForEach-Object { $_.FullName.Substring($root.Length) })
}

function Invoke-InstallGame {
    <#
    .SYNOPSIS
        Ordre install_game : steamcmd app_update dans la bibliotheque PAR DEFAUT
        (jamais +force_install_dir -- incident 14-15/07, cf. Update-GameServer), puis
        verification manifest + scan des exe candidats.
    .NOTES
        Verifications qui peuvent echouer : exit code steamcmd, presence du manifest
        apres coup, au moins un exe candidat. Un "Success" steamcmd sans manifest est
        un echec.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] [int]$AppId
    )
    $res = Invoke-Steamcmd -Cfg $Cfg -Arguments @("+login", "anonymous", "+app_update", "$AppId", "validate", "+quit")
    if ($res.ExitCode -ne 0) {
        $tail = (($res.Output -split "`r?`n" | Where-Object { $_ -ne "" } | Select-Object -Last 5) -join " / ")
        return [pscustomobject]@{ ok = $false; detail = "steamcmd a echoue (exit code $($res.ExitCode)): ${tail}"; exe_candidates = $null }
    }
    $manifestPath = Get-ManifestPath -SteamRoot $Cfg.steamcmd_root -AppId $AppId
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        return [pscustomobject]@{ ok = $false; detail = "manifest absent apres steamcmd (${manifestPath}) -- installation non confirmee"; exe_candidates = $null }
    }
    return Invoke-ScanExe -Cfg $Cfg -AppId $AppId
}

function Invoke-ScanExe {
    <#
    .SYNOPSIS
        Ordre scan_exe (adoption d'un jeu deja installe) : resout le dossier d'install
        depuis le manifest et rapporte les exe candidats. Aussi la 2e moitie
        d'Invoke-InstallGame.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] [int]$AppId
    )
    try {
        $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $AppId
        $candidates = @(Get-ExeCandidates -InstallDir $installDir)
    } catch {
        return [pscustomobject]@{ ok = $false; detail = "scan exe impossible: $($_.Exception.Message)"; exe_candidates = $null }
    }
    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{ ok = $false; detail = "aucun exe candidat trouve dans ${installDir}"; exe_candidates = $null }
    }
    return [pscustomobject]@{ ok = $true; detail = "$($candidates.Count) exe candidat(s) dans ${installDir}"; exe_candidates = $candidates }
}

function Invoke-SetupServer {
    <#
    .SYNOPSIS
        Ordre setup_server : valide l'exe choisi (anti-traversal : resolution complete
        puis prefixe contre le dossier d'install, meme pattern que Restore-GameSave),
        cree la tache planifiee (nom = slug), demarre si demande.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $Order
    )
    # task_name et process partent dans la creation de tache planifiee / Get-Process.
    foreach ($field in @("task_name", "process")) {
        if ($Order.PSObject.Properties.Name -contains $field -and $Order.$field -and
            -not (Test-HephSafeName -Value $Order.$field)) {
            return [pscustomobject]@{ ok = $false; detail = "${field} invalide (caracteres non autorises): $($Order.$field)" }
        }
    }
    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId ([int]$Order.appid)
    $sep = [IO.Path]::DirectorySeparatorChar
    $rootFull = [IO.Path]::GetFullPath($installDir).TrimEnd($sep) + $sep
    $exeFull = [IO.Path]::GetFullPath((Join-Path $installDir ([string]$Order.exe_path)))
    if (-not $exeFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ ok = $false; detail = "exe_path '$($Order.exe_path)' hors du dossier d'install" }
    }
    if (-not (Test-Path -LiteralPath $exeFull)) {
        return [pscustomobject]@{ ok = $false; detail = "exe introuvable: ${exeFull}" }
    }
    $arguments = ""
    if ($Order.PSObject.Properties.Name -contains "launch_args" -and $Order.launch_args) {
        $arguments = [string]$Order.launch_args
    }
    New-GameStartTaskIfMissing -TaskName ([string]$Order.task_name) -Execute $exeFull -Arguments $arguments
    if ($Order.PSObject.Properties.Name -contains "start_now" -and $Order.start_now) {
        Start-GameServer -ServerCfg ([pscustomobject]@{
            name = [string]$Order.server; start_task = [string]$Order.task_name
            process = [string]$Order.process })
    }
    return [pscustomobject]@{ ok = $true; detail = "tache planifiee '$($Order.task_name)' prete (exe ${exeFull})" }
}

$script:HephConfigExtensions = @(".ini", ".json", ".cfg", ".txt", ".yml", ".yaml", ".xml",
                                 ".properties", ".lua", ".toml")

function Get-ConfigRoot {
    <#
    .SYNOPSIS
        Resout la racine autorisee pour l'edition de fichiers (Lot 3) : dossier
        d'install (via manifest, comme Update-GameServer) ou dossier de saves (via
        Get-GameSaveDir -- save_dir est TOUJOURS relatif a l'install, meme convention
        que les backups, jamais tel quel). Throw explicite si save demande sans save_dir.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $ServerCfg,
        [Parameter(Mandatory)] [string]$Root
    )
    if ($Root -eq "save") {
        $saveDir = Get-GameSaveDir -Cfg $Cfg -ServerCfg $ServerCfg
        if (-not $saveDir) {
            throw "Get-ConfigRoot: save_dir non configure pour '$($ServerCfg.name)'"
        }
        return $saveDir
    }
    return Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId ([int]$ServerCfg.appid)
}

function Invoke-ListFiles {
    <#
    .SYNOPSIS
        Ordre list_files : arborescence des fichiers de config (whitelist
        d'extensions), profondeur <= 6, <= 500 entrees, chemins relatifs
        normalises en '/' sur le wire.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $ServerCfg,
        [Parameter(Mandatory)] [string]$Root
    )
    try {
        $rootDir = Get-ConfigRoot -Cfg $Cfg -ServerCfg $ServerCfg -Root $Root
    } catch {
        return [pscustomobject]@{ ok = $false; detail = $_.Exception.Message; files = @() }
    }
    if (-not (Test-Path -LiteralPath $rootDir)) {
        return [pscustomobject]@{ ok = $false; detail = "dossier introuvable: ${rootDir}"; files = @() }
    }
    $sep = [IO.Path]::DirectorySeparatorChar
    $rootFull = (Get-Item -LiteralPath $rootDir).FullName.TrimEnd($sep) + $sep
    $items = @(Get-ChildItem -LiteralPath $rootDir -File -Recurse -Depth 6 -ErrorAction SilentlyContinue |
        Where-Object { $script:HephConfigExtensions -contains $_.Extension.ToLower() } |
        Select-Object -First 500)
    $files = @($items | ForEach-Object {
        $_.FullName.Substring($rootFull.Length).Replace($sep, "/")
    })
    return [pscustomobject]@{ ok = $true; detail = "$($files.Count) fichier(s)"; files = $files }
}

function Invoke-ReadFile {
    <#
    .SYNOPSIS
        Ordre read_file : anti-traversal (GetFullPath + prefixe, meme pattern que
        Invoke-SetupServer), whitelist d'extensions, borne 512 Ko, contenu en
        base64 + sha256.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $ServerCfg,
        [Parameter(Mandatory)] [string]$Root,
        [Parameter(Mandatory)] [string]$Path
    )
    try {
        $rootDir = Get-ConfigRoot -Cfg $Cfg -ServerCfg $ServerCfg -Root $Root
    } catch {
        return [pscustomobject]@{ ok = $false; detail = $_.Exception.Message }
    }
    $relative = ($Path -replace "/", [IO.Path]::DirectorySeparatorChar)
    $sep = [IO.Path]::DirectorySeparatorChar
    $rootFull = [IO.Path]::GetFullPath($rootDir).TrimEnd($sep) + $sep
    $fileFull = [IO.Path]::GetFullPath((Join-Path $rootDir $relative))
    if (-not $fileFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ ok = $false; detail = "chemin '${Path}' hors du dossier autorise" }
    }
    $ext = [IO.Path]::GetExtension($fileFull).ToLower()
    if ($script:HephConfigExtensions -notcontains $ext) {
        return [pscustomobject]@{ ok = $false; detail = "extension '${ext}' non autorisee" }
    }
    if (-not (Test-Path -LiteralPath $fileFull)) {
        return [pscustomobject]@{ ok = $false; detail = "fichier introuvable: ${fileFull}" }
    }
    $size = (Get-Item -LiteralPath $fileFull).Length
    if ($size -gt 524288) {
        return [pscustomobject]@{ ok = $false; detail = "fichier trop volumineux (${size} octets, max 512 Ko)" }
    }
    $bytes = [IO.File]::ReadAllBytes($fileFull)
    $sha256 = (Get-FileHash -LiteralPath $fileFull -Algorithm SHA256).Hash.ToLower()
    return [pscustomobject]@{ ok = $true; detail = "lu (${size} octets)"
        content_b64 = [Convert]::ToBase64String($bytes); sha256 = $sha256 }
}

function Invoke-WriteFile {
    <#
    .SYNOPSIS
        Ordre write_file : anti-traversal (meme pattern que Invoke-ReadFile),
        refus sur conflit sha256 (aucune ecriture, aucun .hephaestos-bak), sinon backup
        .hephaestos-bak (ecrase a chaque fois) puis ecriture atomique tmp+rename (meme
        idiome que Update-HephServersFromBackend).
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $ServerCfg,
        [Parameter(Mandatory)] [string]$Root,
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$ContentB64,
        [Parameter(Mandatory)] [string]$ExpectedSha256
    )
    try {
        $rootDir = Get-ConfigRoot -Cfg $Cfg -ServerCfg $ServerCfg -Root $Root
    } catch {
        return [pscustomobject]@{ ok = $false; detail = $_.Exception.Message }
    }
    $relative = ($Path -replace "/", [IO.Path]::DirectorySeparatorChar)
    $sep = [IO.Path]::DirectorySeparatorChar
    $rootFull = [IO.Path]::GetFullPath($rootDir).TrimEnd($sep) + $sep
    $fileFull = [IO.Path]::GetFullPath((Join-Path $rootDir $relative))
    if (-not $fileFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ ok = $false; detail = "chemin '${Path}' hors du dossier autorise" }
    }
    $ext = [IO.Path]::GetExtension($fileFull).ToLower()
    if ($script:HephConfigExtensions -notcontains $ext) {
        return [pscustomobject]@{ ok = $false; detail = "extension '${ext}' non autorisee" }
    }
    if (-not (Test-Path -LiteralPath $fileFull)) {
        return [pscustomobject]@{ ok = $false; detail = "fichier introuvable: ${fileFull}" }
    }
    $currentSha = (Get-FileHash -LiteralPath $fileFull -Algorithm SHA256).Hash.ToLower()
    if ($currentSha -ne $ExpectedSha256.ToLower()) {
        return [pscustomobject]@{ ok = $false
            detail = "le fichier a change depuis sa lecture (conflit) -- ecriture refusee" }
    }
    Copy-Item -LiteralPath $fileFull -Destination "${fileFull}.hephaestos-bak" -Force
    $bytes = [Convert]::FromBase64String($ContentB64)
    $tmpPath = "${fileFull}.tmp"
    [IO.File]::WriteAllBytes($tmpPath, $bytes)
    Move-Item -LiteralPath $tmpPath -Destination $fileFull -Force
    return [pscustomobject]@{ ok = $true; detail = "ecrit ($($bytes.Length) octets), backup .hephaestos-bak cree" }
}

# Timeout (secondes) des appels HTTP "legers" (api.steamcmd.net, push Kuma) : sans lui,
# Invoke-RestMethod attend indefiniment sur une connexion pendante et fige tout le cycle.
$script:HephHttpTimeoutSec = 20

function Get-PublicBuildId {
    <#
    .SYNOPSIS
        Interroge api.steamcmd.net pour le buildid public courant d'un appid.
    #>
    param(
        [Parameter(Mandatory)]
        [int]$AppId
    )

    $url = "https://api.steamcmd.net/v1/info/${AppId}"

    try {
        $resp = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec $script:HephHttpTimeoutSec
    } catch {
        throw "Echec appel api.steamcmd.net pour appid ${AppId}: $($_.Exception.Message)"
    }

    if ($null -eq $resp -or $null -eq $resp.data) {
        throw "Reponse steamcmd.net invalide pour appid ${AppId}"
    }

    $appData = $resp.data.$AppId
    if ($null -eq $appData) {
        throw "Reponse steamcmd.net sans donnees pour appid ${AppId}"
    }

    $buildid = $appData.depots.branches.public.buildid
    if (-not $buildid) {
        throw "buildid public introuvable pour appid ${AppId}"
    }

    return [string]$buildid
}

function Send-KumaPush {
    <#
    .SYNOPSIS
        Envoie un heartbeat push vers Uptime Kuma (status up/down, message).
    .NOTES
        Piege PS 13/07 #1 : "?" apres une variable interpolee doit s'ecrire ${Var}?...
        Piege PS 13/07 #2 : le message doit etre URL-encode (espaces -> %20, etc).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$PushUrl,

        [Parameter(Mandatory)]
        [string]$Status,

        [string]$Msg = ""
    )

    $encodedMsg = [Uri]::EscapeDataString($Msg)
    $uri = "${PushUrl}?status=${Status}&msg=${encodedMsg}"

    try {
        return Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec $script:HephHttpTimeoutSec
    } catch {
        throw "Echec push Kuma vers ${PushUrl}: $($_.Exception.Message)"
    }
}

function Invoke-HephApi {
    <#
    .SYNOPSIS
        Appelle l'API backend Hephaestos en Bearer agent_token, corps JSON optionnel.
    #>
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Cfg,

        [Parameter(Mandatory)]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Path,

        $Body = $null,

        # Timeout client explicite : sans lui, Invoke-RestMethod peut attendre
        # indefiniment (aucun timeout par defaut cote PowerShell). Le long-poll passe
        # une valeur > sa duree d'attente serveur ; les appels normaux gardent 30s.
        [int]$TimeoutSec = 30
    )

    if (-not $Cfg.api_base) {
        throw "Invoke-HephApi: Cfg.api_base manquant"
    }
    if (-not $Cfg.agent_token) {
        throw "Invoke-HephApi: Cfg.agent_token manquant"
    }

    $uri = "$($Cfg.api_base)${Path}"
    $headers = @{ Authorization = "Bearer $($Cfg.agent_token)" }

    $params = @{
        Uri        = $uri
        Method     = $Method
        Headers    = $headers
        TimeoutSec = $TimeoutSec
    }

    if ($null -ne $Body) {
        $params.Body = ($Body | ConvertTo-Json -Depth 10)
        $params.ContentType = "application/json"
    }

    try {
        return Invoke-RestMethod @params
    } catch {
        # L'exception d'origine est conservee en InnerException : elle porte la reponse HTTP
        # (Response.StatusCode), que Get-HephHttpStatusCode relit pour distinguer un 409 d'une
        # erreur transitoire. Un simple "throw <chaine>" la perdrait (seul le message survit).
        throw (New-Object System.Exception("Echec appel API Hephaestos ${Method} ${Path}: $($_.Exception.Message)", $_.Exception))
    }
}

function Get-HephHttpStatusCode {
    <#
    .SYNOPSIS
        Code HTTP (entier) d'une erreur d'appel web, ou $null s'il est indeterminable.
    .NOTES
        Lit Exception.Response.StatusCode en remontant la chaine d'InnerException (cas de
        Invoke-HephApi qui enrobe l'exception d'origine), puis replie sur ErrorDetails quand il
        porte un JSON avec status/status_code. JAMAIS de regex "409" sur le message : un uuid
        d'ordre contenant "409" declencherait a tort.
    #>
    param(
        [Parameter(Mandatory)]
        $ErrorRecord
    )

    $ex = $ErrorRecord.Exception
    $depth = 0
    while ($null -ne $ex -and $depth -lt 8) {
        if ($ex.PSObject.Properties.Name -contains "Response" -and $null -ne $ex.Response) {
            $resp = $ex.Response
            if ($resp.PSObject.Properties.Name -contains "StatusCode" -and $null -ne $resp.StatusCode) {
                try { return [int]$resp.StatusCode } catch { }
            }
        }
        $ex = $ex.InnerException
        $depth++
    }

    $details = $null
    if ($null -ne $ErrorRecord.ErrorDetails) { $details = [string]$ErrorRecord.ErrorDetails.Message }
    if ($details) {
        try {
            $obj = $details | ConvertFrom-Json -ErrorAction Stop
            foreach ($name in @("status_code", "status")) {
                if ($obj.PSObject.Properties.Name -contains $name) {
                    $parsed = 0
                    if ([int]::TryParse([string]$obj.$name, [ref]$parsed)) { return $parsed }
                }
            }
        } catch { }
    }
    return $null
}

function Test-HephSafeName {
    <#
    .SYNOPSIS
        Vrai si Value (nom de tache planifiee / de process venu de la config backend) ne
        contient que des caracteres inoffensifs : lettres, chiffres, espace, _ . - \.
    .NOTES
        Refuse notamment * ? (jokers de Get-Process -Name : "*" ciblerait tous les process),
        les quotes, ; & | < > ` $ et les retours a la ligne (injection dans schtasks/taskkill).
        \z (et non $) : "$" accepterait un saut de ligne final.
    #>
    param(
        [AllowNull()] [AllowEmptyString()]
        $Value
    )

    if ($null -eq $Value) { return $false }
    return ([string]$Value -match '^[\p{L}\p{N} _.\\-]+\z')
}

function New-RconPacket {
    <#
    .SYNOPSIS
        Construit un paquet Source RCON (longueur int32 LE, id, type, body, 2 null bytes).
    .NOTES
        Format verifie le 13/07 contre le vrai serveur Palworld 203.0.113.10:25575
        (probe Python) : longueur = id(4) + type(4) + body(N) + 2 null terminators,
        n'inclut PAS le champ longueur lui-meme.
    #>
    param(
        [Parameter(Mandatory)]
        [int]$Id,

        [Parameter(Mandatory)]
        [int]$Type,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Body
    )

    $bodyBytes = [Text.Encoding]::ASCII.GetBytes($Body)
    $length = 4 + 4 + $bodyBytes.Length + 1 + 1

    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    try {
        $bw.Write([int32]$length)
        $bw.Write([int32]$Id)
        $bw.Write([int32]$Type)
        if ($bodyBytes.Length -gt 0) {
            $bw.Write($bodyBytes)
        }
        $bw.Write([byte]0)
        $bw.Write([byte]0)
        $bw.Flush()
        return $ms.ToArray()
    } finally {
        $bw.Dispose()
    }
}

function Read-RconPacket {
    <#
    .SYNOPSIS
        Lit un paquet Source RCON complet depuis un Stream et retourne {Id, Type, Body}.
    #>
    param(
        [Parameter(Mandatory)]
        $Stream
    )

    $lengthBytes = New-Object byte[] 4
    $offset = 0
    while ($offset -lt 4) {
        $n = $Stream.Read($lengthBytes, $offset, 4 - $offset)
        if ($n -le 0) {
            throw "RCON: reponse incomplete (champ longueur)"
        }
        $offset += $n
    }
    $length = [BitConverter]::ToInt32($lengthBytes, 0)

    $payload = New-Object byte[] $length
    $offset = 0
    while ($offset -lt $length) {
        $n = $Stream.Read($payload, $offset, $length - $offset)
        if ($n -le 0) {
            throw "RCON: reponse tronquee"
        }
        $offset += $n
    }

    $id = [BitConverter]::ToInt32($payload, 0)
    $type = [BitConverter]::ToInt32($payload, 4)
    $bodyLength = $length - 4 - 4 - 2
    $body = ""
    if ($bodyLength -gt 0) {
        $body = [Text.Encoding]::ASCII.GetString($payload, 8, $bodyLength)
    }

    return [pscustomobject]@{
        Id   = $id
        Type = $type
        Body = $body
    }
}

function New-RconClient {
    <#
    .SYNOPSIS
        Cree un TcpClient configure avec des timeouts Send/Receive, sans se connecter.
    .NOTES
        Fix 2026-07-13 (2e passe) : sans timeout explicite, un serveur qui accepte la socket
        sans jamais repondre (ou un hote injoignable au niveau applicatif) bloque l'agent
        indefiniment. Separe de Invoke-Rcon pour rester testable sans reseau reel : la
        configuration des timeouts ne necessite pas de Connect().
    #>
    param(
        [int]$TimeoutMs = 5000
    )

    $client = New-Object System.Net.Sockets.TcpClient
    $client.SendTimeout = $TimeoutMs
    $client.ReceiveTimeout = $TimeoutMs
    return $client
}

function Invoke-Rcon {
    <#
    .SYNOPSIS
        Authentifie puis execute une commande via Source RCON, retourne le corps de reponse.
    .NOTES
        $Stream est un point d'injection pour les tests (paquet AUTH/EXEC verifie sans reseau
        reel) ; en usage normal, laisser $null pour ouvrir une vraie connexion TCP via
        New-RconClient (timeouts Send/Receive/Read/Write appliques, $TimeoutMs configurable).

        Fix 2026-07-13 (2e passe) : certains serveurs RCON Source envoient un paquet
        SERVERDATA_RESPONSE_VALUE (type=0) vide juste apres l'auth, AVANT le vrai
        SERVERDATA_AUTH_RESPONSE (type=2) qui porte le id reel (-1 si refuse). On ignore
        tout paquet qui n'est pas de type 2, avec une limite de lecture pour ne pas boucler
        indefiniment sur un flux corrompu. Le cas deja valide en live (type=2 immediat) reste
        compatible : premiere iteration de la boucle.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$RconHost,

        [Parameter(Mandatory)]
        [int]$Port,

        [Parameter(Mandatory)]
        [string]$Password,

        [Parameter(Mandatory)]
        [string]$Command,

        [int]$TimeoutMs = 5000,

        $Stream = $null
    )

    $client = $null
    $ownsStream = $false

    if ($null -eq $Stream) {
        $client = New-RconClient -TimeoutMs $TimeoutMs
        $client.Connect($RconHost, $Port)
        $Stream = $client.GetStream()
        if ($Stream.CanTimeout) {
            $Stream.ReadTimeout = $TimeoutMs
            $Stream.WriteTimeout = $TimeoutMs
        }
        $ownsStream = $true
    }

    try {
        $authPacket = New-RconPacket -Id 1 -Type 3 -Body $Password
        $Stream.Write($authPacket, 0, $authPacket.Length)

        $maxAuthPackets = 3
        $authResp = $null
        for ($i = 0; $i -lt $maxAuthPackets; $i++) {
            $pkt = Read-RconPacket -Stream $Stream
            if ($pkt.Type -eq 2) {
                $authResp = $pkt
                break
            }
        }

        if ($null -eq $authResp) {
            throw "RCON: pas de SERVERDATA_AUTH_RESPONSE (type=2) recu apres $maxAuthPackets paquets"
        }

        if ($authResp.Id -eq -1) {
            throw "RCON auth refused"
        }

        $execPacket = New-RconPacket -Id 2 -Type 2 -Body $Command
        $Stream.Write($execPacket, 0, $execPacket.Length)
        $execResp = Read-RconPacket -Stream $Stream

        return $execResp.Body
    } finally {
        if ($ownsStream -and $client) {
            $client.Close()
        }
    }
}

function Get-PalworldAdminPassword {
    <#
    .SYNOPSIS
        Extrait AdminPassword depuis un fichier PalWorldSettings.ini.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$SettingsIni
    )

    if (-not (Test-Path -LiteralPath $SettingsIni)) {
        throw "Fichier de settings introuvable: $SettingsIni"
    }

    $content = Get-Content -LiteralPath $SettingsIni -Raw

    if ($content -match 'AdminPassword="([^"]*)"') {
        return $Matches[1]
    }

    throw "AdminPassword introuvable dans $SettingsIni"
}

function Get-PalworldPlayers {
    <#
    .SYNOPSIS
        Liste et compte les joueurs connectes via RCON ShowPlayers.
    .NOTES
        Retourne TOUJOURS un objet {Count, Players} (jamais $null lui-meme) : Count est un
        entier (0 si aucun joueur), Players un tableau d'objets {name, playeruid, steamid}
        extraits des colonnes CSV (deja presentes dans ShowPlayers, aucun appel RCON
        supplementaire necessaire pour le SteamID).
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg
    )

    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $settingsIni = Join-Path $installDir "Pal\Saved\Config\WindowsServer\PalWorldSettings.ini"
    $password = Get-PalworldAdminPassword -SettingsIni $settingsIni

    $csv = Invoke-Rcon -RconHost $ServerCfg.rcon.host -Port $ServerCfg.rcon.port -Password $password -Command "ShowPlayers"

    $lines = @($csv -split "`n" | Where-Object { $_.Trim() -ne "" })

    if ($lines.Count -le 1) {
        return [pscustomobject]@{ Count = 0; Players = @() }
    }

    $players = @()
    foreach ($line in $lines[1..($lines.Count - 1)]) {
        # Format "name,playeruid,steamid" : le NOM peut contenir des virgules (ex. "Bob, le
        # Brave"), pas les deux derniers champs. Parse depuis la FIN de ligne : steamid =
        # dernier champ, playeruid = avant-dernier, nom = tout le reste rejoint. "\r" final
        # retire (fins de ligne CRLF) pour ne pas polluer le steamid.
        $fields = $line.TrimEnd("`r") -split ","
        if ($fields.Count -ge 3) {
            $players += [pscustomobject]@{
                name      = ($fields[0..($fields.Count - 3)] -join ",")
                playeruid = $fields[$fields.Count - 2].Trim()
                steamid   = $fields[$fields.Count - 1].Trim()
            }
        }
    }

    return [pscustomobject]@{ Count = $players.Count; Players = $players }
}

function Get-ValheimLogInfo {
    <#
    .SYNOPSIS
        Resume texte + comptage construits depuis le log console Valheim redirige par
        le wrapper run-valheim.bat -- Valheim n'a ni RCON ni responder A2S exploitable
        (verifie empiriquement le 09/09/2026 : timeout meme en local sur le process
        reel), c'est la seule source d'info disponible.
    .NOTES
        Retourne TOUJOURS un objet {Info, Count, SteamIds} (jamais $null lui-meme,
        meme motif que Get-PalworldPlayers/Get-WindrosePlayers) : Info/Count valent
        $null si le fichier est absent/illisible ou si aucune ligne de version Valheim
        reconnue n'y figure (jamais d'exception : source moins fiable qu'un appel RCON
        direct, le fichier peut etre en cours d'ecriture ou tronque a l'instant T).

        Count = connexions SteamID DISTINCTES VUES depuis le debut du fichier de log
        (tronque a chaque demarrage par le wrapper, donc "depuis le demarrage du
        serveur") -- volontairement PAS un compteur de joueurs actuellement en ligne :
        choix accepte explicitement par l'utilisateur le 09/09/2026 pour l'afficher
        quand meme dans la colonne "joueurs" du dashboard, sachant qu'aucune ligne de
        deconnexion fiable n'a ete identifiee dans les logs Valheim -- le nombre ne peut
        que grandir tant que le process ne redemarre pas. Le marqueur de jonction ("Got
        character ZDOID from <steamid>") est deduit de la documentation communautaire,
        PAS verifie contre une vraie connexion reelle depuis cet environnement (aucun
        client Valheim disponible ici) -- a confirmer a la premiere connexion reelle.

        Scan du fichier ENTIER via Select-String -Path (streaming, pas de chargement
        integral en memoire) plutot qu'un -Tail borne : la ligne de version n'apparait
        qu'UNE FOIS au tout debut du log (au boot), donc un tail sur un serveur up depuis
        plusieurs heures la fait sortir de la fenetre et l'ancienne version de cette
        fonction retournait $null en continu malgre un log valide -- bug reel constate
        le 09/09/2026 en prod (rcon_info restait vide apres ~2h de fonctionnement).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$LogPath
    )

    $empty = [pscustomobject]@{ Info = $null; Count = $null; SteamIds = @(); LiveCount = $null }

    try {
        if (-not (Test-Path -LiteralPath $LogPath)) {
            return $empty
        }

        $versionMatch = Select-String -LiteralPath $LogPath -Pattern "Console: Valheim ([\d.]+) \(network version (\d+)\)" | Select-Object -Last 1
        if (-not $versionMatch) {
            return $empty
        }
        $version = $versionMatch.Matches[0].Groups[1].Value
        $network = $versionMatch.Matches[0].Groups[2].Value

        # Bug reel corrige le 18/09/2026 : le format reel de cette ligne est
        # "Got character ZDOID from <NomDePersonnage> : <id1>:<id2>" -- un NOM,
        # jamais un SteamID numerique comme la doc communautaire (jamais verifiee
        # contre une vraie connexion avant ce jour, cf. note ci-dessus) le laissait
        # supposer. L'ancien pattern "from (\d+)" ne matchait donc AUCUNE ligne
        # reelle : Count est reste a 0 en continu pendant 9 jours, invisible faute
        # de connexion reelle pour l'exercer. SteamIds contient donc des noms de
        # personnage, pas des SteamID64 -- dedup par nom (limite acceptee : deux
        # joueurs avec le meme nom de personnage sous-compteraient, cas non
        # rencontre et juge tres improbable face au bug precedent qui comptait
        # TOUJOURS zero).
        $steamIds = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($match in (Select-String -LiteralPath $LogPath -Pattern "Got character ZDOID from (.+?) : ")) {
            [void]$steamIds.Add($match.Matches[0].Groups[1].Value)
        }

        $count = $steamIds.Count
        $label = if ($count -le 1) { "connexion" } else { "connexions" }
        $info = "Valheim $version (network $network) - $count $label vue(s) depuis le demarrage"

        # Bug reel corrige le 18/09/2026 (meme journee que le fix ci-dessus) :
        # le dashboard affichait un compteur de joueurs qui ne descendait jamais
        # (Count = noms distincts vus depuis le demarrage, cumulatif par design),
        # y compris quand plus personne n'etait connecte. Le moteur Valheim tient
        # DEJA un compteur live dans les lignes "Player joined"/"Player connection
        # lost" ("now N player(s)") -- jamais exploite avant ce jour (la note du
        # 09/09/2026 ci-dessus supposait qu'aucun marqueur de deconnexion fiable
        # n'existait, sans avoir observe de vraie session avec deconnexions
        # reelles). LiveCount = dernier "now N" du fichier, 0 si aucune ligne
        # (log valide mais personne n'a encore rejoint) -- c'est CE champ qui doit
        # piloter l'affichage du nombre de joueurs, Count reste informatif
        # (total de visiteurs distincts depuis le demarrage, dans Info).
        $liveMatch = Select-String -LiteralPath $LogPath -Pattern "now (\d+) player\(s\)" | Select-Object -Last 1
        $liveCount = if ($liveMatch) { [int]$liveMatch.Matches[0].Groups[1].Value } else { 0 }

        return [pscustomobject]@{ Info = $info; Count = $count; SteamIds = @($steamIds); LiveCount = $liveCount }
    } catch {
        return $empty
    }
}

function Get-ServerRconInfo {
    <#
    .SYNOPSIS
        Recupere les infos serveur brutes via la commande RCON "Info" (Palworld
        uniquement -- retourne $null sans tenter de connexion pour tout serveur
        sans configuration rcon, ex. Windrose/Valheim).
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg
    )

    if (-not ($ServerCfg.PSObject.Properties.Name -contains "rcon" -and $ServerCfg.rcon)) {
        return $null
    }

    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $settingsIni = Join-Path $installDir "Pal\Saved\Config\WindowsServer\PalWorldSettings.ini"
    $password = Get-PalworldAdminPassword -SettingsIni $settingsIni

    return Invoke-Rcon -RconHost $ServerCfg.rcon.host -Port $ServerCfg.rcon.port -Password $password -Command "Info"
}

function Get-ProcessMetrics {
    <#
    .SYNOPSIS
        CPU (%, ramene sur l'echelle 0-100 par le nombre de coeurs logiques) et
        RAM (Mo) du process serveur. $null pour les deux champs si le process
        est introuvable ou si la requete CIM echoue -- jamais d'exception non
        capturee.
    .NOTES
        Win32_PerfFormattedData_PerfProc_Process expose un pourcentage deja
        calcule par Windows (pas besoin de deux echantillons espaces comme
        avec Get-Counter brut) MAIS ne le normalise PAS par le nombre de
        coeurs -- un process multithread peut y depasser 100% sur une machine
        multicoeur (convention Perfmon/`top` classique, differente de celle du
        Gestionnaire des taches moderne). Sans cette division, un serveur
        utilisant 1,5 coeur sur une machine a 6 coeurs remonte "156%", lu a
        tort comme une anomalie -- corrige le 2026-07-14 apres un signalement
        en prod (Palworld affichait 156% sur une machine a 6 coeurs).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ProcessName
    )

    try {
        $proc = Get-Process -Name $ProcessName -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ CpuPercent = $null; MemMb = $null }
    }

    # Somme : Windrose peut avoir deux instances du meme process (cf. Stop-GameServer).
    $memMb = [math]::Round(($proc | Measure-Object -Property WorkingSet64 -Sum).Sum / 1MB, 1)

    $cpuPercent = $null
    try {
        $perf = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfProc_Process -Filter "Name = '$ProcessName'" -ErrorAction Stop
        $cores = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).NumberOfLogicalProcessors
        if ($perf -and $cores) {
            $rawPercent = [double]((@($perf) | Select-Object -First 1).PercentProcessorTime)
            $cpuPercent = [math]::Round($rawPercent / $cores, 1)
        }
    } catch {
        $cpuPercent = $null
    }

    return [pscustomobject]@{ CpuPercent = $cpuPercent; MemMb = $memMb }
}

function Get-WindrosePlayers {
    <#
    .SYNOPSIS
        Liste et compte les joueurs connectes via le fichier de statut ecrit par le mod
        WindrosePlus (pas de RCON necessaire -- simple lecture fichier, deja tenu a jour
        par le mod).
    .NOTES
        Retourne TOUJOURS un objet {Count, Players}. Count est $null (pas 0) si l'info est
        indisponible (fichier absent, JSON invalide, format inattendu) -- distinct de 0 qui
        signifie "aucun joueur connecte". Players est toujours un tableau (jamais $null
        lui-meme, meme quand Count est $null) pour eviter aux appelants un double test null.
        steamid est toujours $null ici : WindrosePlus n'expose pas de SteamID verifie a ce
        jour (voir docs/specs/2026-07-14-player-details-design.md, hors scope de cette phase).
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg
    )

    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $statusPath = Join-Path $installDir "windrose_plus_data\server_status.json"

    if (-not (Test-Path -LiteralPath $statusPath)) {
        return [pscustomobject]@{ Count = $null; Players = @() }
    }

    try {
        $raw = Get-Content -LiteralPath $statusPath -Raw -ErrorAction Stop
        $data = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ Count = $null; Players = @() }
    }

    if (-not $data.server -or $null -eq $data.server.player_count) {
        return [pscustomobject]@{ Count = $null; Players = @() }
    }

    $players = @()
    if ($data.players) {
        foreach ($p in @($data.players)) {
            $players += [pscustomobject]@{
                name       = $p.name
                session_id = $p.session_id
                steamid    = $null
            }
        }
    }

    return [pscustomobject]@{ Count = [int]$data.server.player_count; Players = $players }
}

function ConvertFrom-A2sInfoPlayers {
    <#
    .SYNOPSIS
        Extrait le nombre de joueurs d'une reponse A2S_INFO (0x49). Retourne $null si la
        reponse n'est pas exploitable (jamais d'exception : parseur pur, testable).
    .NOTES
        Format A2S_INFO : FF FF FF FF 49 <protocol:1> <name\0><map\0><folder\0><game\0>
        <appid:2> <players:1> ... -- on saute les 4 chaines null-terminees puis le short
        appid, l'octet suivant est le compte de joueurs.
    #>
    param(
        [Parameter(Mandatory)]
        [byte[]]$Response
    )

    if ($Response.Length -lt 10 -or $Response[4] -ne 0x49) {
        return $null
    }

    $offset = 6  # apres header(4) + type(1) + protocol(1)
    for ($s = 0; $s -lt 4; $s++) {
        while ($offset -lt $Response.Length -and $Response[$offset] -ne 0) { $offset++ }
        $offset++
        if ($offset -ge $Response.Length) { return $null }
    }
    $offset += 2  # short appid
    if ($offset -ge $Response.Length) { return $null }
    return [int]$Response[$offset]
}

function Get-A2sPlayerCount {
    <#
    .SYNOPSIS
        Nombre de joueurs via une requete A2S_INFO UDP (jeux Source query, ex. Valheim :
        query_port = port de jeu + 1). Retourne $null en cas d'echec (timeout, reponse
        invalide) -- $null = "inconnu", jamais 0 par defaut.
    .NOTES
        Gere le handshake anti-spoof moderne : si le serveur repond S2C_CHALLENGE (0x41),
        la requete est re-emise avec les 4 octets de challenge en suffixe.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$HostName,

        [Parameter(Mandatory)]
        [int]$Port,

        [int]$TimeoutMs = 2000
    )

    $baseQuery = [byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x54) +
        [System.Text.Encoding]::ASCII.GetBytes("Source Engine Query") + [byte[]](0x00)

    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.Client.ReceiveTimeout = $TimeoutMs
        $udp.Connect($HostName, $Port)
        $udp.Send($baseQuery, $baseQuery.Length) | Out-Null
        $remoteEp = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any, 0)
        $resp = $udp.Receive([ref]$remoteEp)

        if ($resp.Length -ge 9 -and $resp[4] -eq 0x41) {
            $challenged = $baseQuery + $resp[5..8]
            $udp.Send($challenged, $challenged.Length) | Out-Null
            $resp = $udp.Receive([ref]$remoteEp)
        }

        return ConvertFrom-A2sInfoPlayers -Response $resp
    } catch {
        return $null
    } finally {
        $udp.Close()
    }
}

function Get-GameSaveDir {
    <#
    .SYNOPSIS
        Chemin absolu du dossier de saves du serveur (installDir + save_dir relatif de la
        config), ou $null si save_dir n'est pas configure (backups desactives).
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg
    )

    if (-not ($ServerCfg.PSObject.Properties.Name -contains "save_dir") -or -not $ServerCfg.save_dir) {
        return $null
    }
    # save_dir vient de la config poussee par le backend : relatif strict (ni "..", ni
    # lecteur, ni UNC, ni racine), puis controle de prefixe GetFullPath contre le dossier
    # d'install (meme garde que Invoke-ReadFile). Restore-GameSave y fait un remplacement
    # complet de dossier : un save_dir hors install serait destructeur.
    $relative = [string]$ServerCfg.save_dir
    if ($relative -match '^[\\/]' -or $relative -match '^[A-Za-z]:' -or (($relative -split '[\\/]') -contains "..")) {
        throw "Get-GameSaveDir: save_dir invalide (chemin relatif sans '..', ni lecteur ni UNC attendu): ${relative}"
    }
    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $sep = [IO.Path]::DirectorySeparatorChar
    # Separateurs normalises vers celui de la plateforme (no-op sous Windows).
    $relative = $relative -replace '[\\/]', [string]$sep
    $full = Join-Path $installDir $relative
    $rootTrimmed = [IO.Path]::GetFullPath($installDir).TrimEnd('\', '/')
    $rootFull = $rootTrimmed + $sep
    $fullResolved = [IO.Path]::GetFullPath($full)
    $resolvedTrimmed = $fullResolved.TrimEnd('\', '/')
    # Strictement SOUS la racine : un save_dir qui se resout sur la racine elle-meme
    # ("./", "x\..\", separateur final) ferait deplacer toute l'installation.
    if (-not $fullResolved.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase) -or
        $resolvedTrimmed -ieq $rootTrimmed) {
        throw "Get-GameSaveDir: save_dir '${relative}' hors du dossier d'install"
    }
    return $full
}

function Get-SaveBackupDir {
    <#
    .SYNOPSIS
        Dossier des backups zip de CE serveur (backup_root de la config, defaut
        <steamcmd_root>\hephaestos-backups, + sous-dossier au nom du serveur).
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg
    )

    $root = if ($Cfg.PSObject.Properties.Name -contains "backup_root" -and $Cfg.backup_root) {
        $Cfg.backup_root
    } else {
        Join-Path $Cfg.steamcmd_root "hephaestos-backups"
    }
    return Join-Path $root $ServerCfg.name
}

function Backup-GameSave {
    <#
    .SYNOPSIS
        Zippe le dossier de saves vers <backup_dir>\<UTC yyyyMMdd-HHmmss>-<Kind>.zip,
        purge au-dela de backup_keep (defaut 10, les plus recents gardes), retourne le
        nom du fichier cree.
    .NOTES
        Verifications qui peuvent echouer : dossier de saves existant ET zip reellement
        produit sur disque (jamais confiance au seul retour de Compress-Archive).
        Le tri de purge s'appuie sur le NOM (timestamp UTC prefixe, lexicographiquement
        chronologique), pas sur les dates filesystem. backup_keep s'applique PAR TYPE
        (suffixe <kind> du nom de fichier), pas globalement.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg,

        [string]$Kind = "manual"
    )

    $saveDir = Get-GameSaveDir -Cfg $Cfg -ServerCfg $ServerCfg
    if (-not $saveDir) {
        throw "Backup-GameSave: save_dir non configure pour '$($ServerCfg.name)'"
    }
    if (-not (Test-Path -LiteralPath $saveDir)) {
        throw "Backup-GameSave: dossier de saves introuvable: ${saveDir}"
    }

    $backupDir = Get-SaveBackupDir -Cfg $Cfg -ServerCfg $ServerCfg
    if (-not (Test-Path -LiteralPath $backupDir)) {
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    }

    $file = "$((Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'))-${Kind}.zip"
    $dest = Join-Path $backupDir $file
    Compress-Archive -Path (Join-Path $saveDir "*") -DestinationPath $dest -Force

    if (-not (Test-Path -LiteralPath $dest)) {
        throw "Backup-GameSave: le zip n'a pas ete produit: ${dest}"
    }

    $keep = 10
    if ($Cfg.PSObject.Properties.Name -contains "backup_keep" -and $Cfg.backup_keep) {
        $keep = [int]$Cfg.backup_keep
    }
    # Retention PAR TYPE (kind = suffixe du nom <ts>-<kind>.zip : daily, manual, pre-update,
    # pre-restart, pre-restore, pre-bepinex...) : `keep` s'applique a chaque type
    # separement, pour qu'une rafale de pre-* n'evince plus les sauvegardes quotidiennes.
    # Les noms hors schema forment un type a part ("autre").
    $byKind = @{}
    foreach ($zipFile in @(Get-ChildItem -LiteralPath $backupDir -Filter "*.zip")) {
        $kindKey = "autre"
        if ($zipFile.Name -match '^\d{8}-\d{6}-(.+)\.zip$') { $kindKey = $Matches[1] }
        if (-not $byKind.ContainsKey($kindKey)) { $byKind[$kindKey] = @() }
        $byKind[$kindKey] += $zipFile
    }
    foreach ($kindKey in $byKind.Keys) {
        $byKind[$kindKey] |
            Sort-Object -Property Name -Descending |
            Select-Object -Skip $keep |
            Remove-Item -Force
    }

    return $file
}

function Get-GameSaveBackups {
    <#
    .SYNOPSIS
        Liste les backups zip du serveur, plus recent d'abord : tableau de
        @{file; size_mb; created}. Vide (jamais $null, jamais d'exception) si aucun.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg
    )

    $backupDir = Get-SaveBackupDir -Cfg $Cfg -ServerCfg $ServerCfg
    if (-not (Test-Path -LiteralPath $backupDir)) {
        return @()
    }

    return @(Get-ChildItem -LiteralPath $backupDir -Filter "*.zip" |
        Sort-Object -Property Name -Descending |
        ForEach-Object {
            @{
                file    = $_.Name
                size_mb = [math]::Round($_.Length / 1MB, 1)
                created = $_.LastWriteTimeUtc.ToString("o")
            }
        })
}

function Assert-HephZipSafe {
    <#
    .SYNOPSIS
        Valide une archive AVANT toute ecriture : ouvrable (non tronquee), non vide, et sans
        entree a chemin absolu / lecteur / contenant "..". Leve une exception sinon.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ZipPath
    )

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = $null
    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    } catch {
        throw "Restore-GameSave: archive illisible ou tronquee (${ZipPath}): $($_.Exception.Message)"
    }
    try {
        $count = 0
        foreach ($entry in $zip.Entries) {
            $count++
            $entryName = [string]$entry.FullName
            if ($entryName -match '^[\\/]' -or $entryName -match '^[A-Za-z]:' -or (($entryName -split '[\\/]') -contains "..")) {
                throw "Restore-GameSave: entree d'archive a chemin dangereux refusee: ${entryName}"
            }
        }
        if ($count -eq 0) {
            throw "Restore-GameSave: archive vide: ${ZipPath}"
        }
    } finally {
        $zip.Dispose()
    }
}

function Restore-GameSave {
    <#
    .SYNOPSIS
        Restaure un backup zip : validation du zip -> stop serveur -> copie de surete de la
        save actuelle (pre-restore) -> extraction dans un dossier temporaire voisin ->
        echange (ancienne save mise de cote, nouvelle en place, ancienne supprimee
        seulement apres succes) -> start SI le jeu tournait avant (un jeu eteint le reste).
        Retourne un detail lisible pour l'ordre.
    .NOTES
        Le nom du backup vient d'un ordre reseau : valide STRICTEMENT (pas de separateur
        de chemin -- anti-traversal) et doit exister dans le dossier de backups du
        serveur. Le contenu du zip est valide AVANT tout arret/ecriture (zip tronque ou
        entree "..", chemin absolu => refus, save d'origine jamais touchee).

        La copie de surete est OBLIGATOIRE quand la save existe : si elle echoue, la
        restauration est ABANDONNEE (aucune suppression) -- l'ancien comportement
        poursuivait et detruisait la seule copie. Tout echec apres l'arret du serveur
        laisse la save d'origine en place (ou la restaure) et relance le serveur.

        -LockPath (optionnel) : verrou de l'agent, rafraichi pendant le decompte d'arret.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg,

        [Parameter(Mandatory)]
        [string]$BackupFile,

        [string]$LockPath = $null
    )

    if ($BackupFile -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*\.zip$') {
        throw "Restore-GameSave: nom de backup invalide: ${BackupFile}"
    }

    $backupPath = Join-Path (Get-SaveBackupDir -Cfg $Cfg -ServerCfg $ServerCfg) $BackupFile
    if (-not (Test-Path -LiteralPath $backupPath)) {
        throw "Restore-GameSave: backup introuvable: ${backupPath}"
    }

    $saveDir = Get-GameSaveDir -Cfg $Cfg -ServerCfg $ServerCfg
    if (-not $saveDir) {
        throw "Restore-GameSave: save_dir non configure pour '$($ServerCfg.name)'"
    }

    # Validation du zip AVANT d'arreter le serveur ou d'ecrire quoi que ce soit.
    Assert-HephZipSafe -ZipPath $backupPath

    $wasRunning = [bool](Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue)
    $stopArgs = @{}
    if ($LockPath) { $stopArgs.LockPath = $LockPath }
    Stop-GameServer -Cfg $Cfg -ServerCfg $ServerCfg -Reason "Restauration" @stopArgs

    $parentDir = Split-Path -Path $saveDir -Parent
    $leafName = Split-Path -Path $saveDir -Leaf
    $suffix = [guid]::NewGuid().ToString("N").Substring(0, 8)
    $tmpDir = Join-Path $parentDir "${leafName}.restore-${suffix}"
    $oldDir = Join-Path $parentDir "${leafName}.old-${suffix}"
    $safetyNote = ""
    $oldMoved = $false

    try {
        if (Test-Path -LiteralPath $saveDir) {
            try {
                $safety = Backup-GameSave -Cfg $Cfg -ServerCfg $ServerCfg -Kind "pre-restore"
                $safetyNote = ", save precedente conservee dans ${safety}"
            } catch {
                throw "Restore-GameSave: copie de surete impossible, restauration abandonnee (save intacte): $($_.Exception.Message)"
            }
        } elseif (-not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }

        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        try {
            Expand-Archive -LiteralPath $backupPath -DestinationPath $tmpDir -Force
        } catch {
            throw "Restore-GameSave: echec d'extraction de ${BackupFile} (save intacte): $($_.Exception.Message)"
        }
        if (-not (Get-ChildItem -LiteralPath $tmpDir | Select-Object -First 1)) {
            throw "Restore-GameSave: archive extraite vide pour ${BackupFile} (save intacte)"
        }

        # Echange : l'ancienne save est DEPLACEE (pas supprimee) ; en cas d'echec de la mise
        # en place de la nouvelle, elle est remise a sa place.
        if (Test-Path -LiteralPath $saveDir) {
            Move-Item -LiteralPath $saveDir -Destination $oldDir -ErrorAction Stop
            $oldMoved = $true
        }
        try {
            Move-Item -LiteralPath $tmpDir -Destination $saveDir -ErrorAction Stop
        } catch {
            $moveError = $_.Exception.Message
            if ($oldMoved) {
                try {
                    Move-Item -LiteralPath $oldDir -Destination $saveDir -ErrorAction Stop
                    $oldMoved = $false
                } catch {
                    throw "Restore-GameSave: mise en place echouee (${moveError}) ET restauration de l'ancienne save impossible : elle se trouve dans ${oldDir}"
                }
            }
            throw "Restore-GameSave: mise en place de la nouvelle save echouee, ancienne save restauree: ${moveError}"
        }
    } catch {
        $failure = $_.Exception.Message
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        # Save d'origine en place : on relance le serveur arrete par nos soins (best-effort).
        # Jamais de relance sans save en place (un start creerait un monde vierge).
        if ($wasRunning -and (Test-Path -LiteralPath $saveDir)) {
            try {
                Start-GameServer -ServerCfg $ServerCfg
            } catch {
                $startError = $_.Exception.Message
                Write-Warning "Restore-GameSave: relance du serveur impossible apres echec de restauration: ${startError}"
                $failure += "; ATTENTION le serveur n'a pas pu etre relance: ${startError}"
            }
        }
        throw $failure
    }

    if ($oldMoved) {
        try {
            Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction Stop
        } catch {
            $safetyNote += ", ATTENTION ancienne save non supprimee (${oldDir}): $($_.Exception.Message)"
        }
    }

    if (-not $wasRunning) {
        return "restauration de ${BackupFile} effectuee${safetyNote}, jeu laisse eteint"
    }
    Start-GameServer -ServerCfg $ServerCfg

    return "restauration de ${BackupFile} effectuee${safetyNote}"
}

function Get-InstalledWorkshopMods {
    <#
    .SYNOPSIS
        Liste les IDs Workshop actuellement installes (sous-dossiers de Mods\Workshop\).
    .NOTES
        Retourne un tableau vide (jamais $null, jamais d'exception) si le dossier
        Mods\Workshop n'existe pas encore -- cas normal avant le premier mod installe.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg
    )

    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $workshopDir = Join-Path $installDir "Mods\Workshop"

    if (-not (Test-Path -LiteralPath $workshopDir)) {
        return @()
    }

    return @(Get-ChildItem -LiteralPath $workshopDir -Directory | Select-Object -ExpandProperty Name)
}

function Install-WorkshopMod {
    <#
    .SYNOPSIS
        Telecharge un mod Steam Workshop via steamcmd et le copie dans Mods\Workshop\<id>.
    .NOTES
        Meme convention d'appel que Update-GameServer : invocation directe de $Cfg.steamcmd
        via l'operateur &, sortie capturee explicitement (2>&1 | Out-String) pour eviter
        qu'une sortie stdout non capturee ne devienne la valeur de retour de la fonction
        (meme piege documente sur Update-GameServer, fix F1 du 13/07).
        Utilise Cfg.steamcmd_login s'il est defini (compte Steam reel), sinon "anonymous"
        par defaut. Incident 2026-07-14 : le login anonyme echoue systematiquement pour
        workshop_download_item sur Palworld (steamcmd repond exit 0 mais "ERROR! Download
        item X failed (Failure)." et ne produit aucun dossier) -- l'editeur n'a pas active
        "anonymous game servers can download workshop items" dans Steamworks pour ce jeu.
        Le compte reel (deja authentifie une fois via Steam Guard, credentials mis en cache
        par steamcmd lui-meme) contourne cette limitation.
        Verifie la presence reelle du dossier de destination apres la copie -- ne fait
        jamais confiance au seul code de sortie de steamcmd/Copy-Item (verification qui
        peut echouer).
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg,

        [Parameter(Mandatory)]
        [string]$WorkshopId
    )

    # Defense en profondeur (le backend borne deja workshop_id a ^\d{1,20}$) : $WorkshopId
    # est concatene dans des chemins passes a Copy-Item/Remove-Item -- un id de traversal
    # ('..' etc.) resout meme sous -LiteralPath, et l'agent tourne en Administrator. Ne
    # jamais faire confiance a une seule couche pour une valeur ensuite manipulee sur disque.
    if ($WorkshopId -notmatch '^\d{1,20}$') {
        throw "Install-WorkshopMod: workshop_id invalide (numerique attendu): ${WorkshopId}"
    }

    $login = if ($Cfg.PSObject.Properties.Name -contains "steamcmd_login" -and $Cfg.steamcmd_login) {
        $Cfg.steamcmd_login
    } else {
        "anonymous"
    }

    $steamArgs = @(
        "+login", $login,
        "+workshop_download_item", "$($ServerCfg.workshop_appid)", $WorkshopId,
        "+quit"
    )
    $steamOutput = & $Cfg.steamcmd @steamArgs 2>&1 | Out-String
    $steamExitCode = $LASTEXITCODE

    # Le cache de credentials steamcmd (compte reel + Steam Guard) peut expirer : le
    # symptome brut ("FAILED (Invalid Password)" etc.) est cryptique dans le detail
    # d'ordre remonte au dashboard. Message actionnable plutot que le tail generique.
    # Motifs volontairement restreints aux messages d'ECHEC explicites : "Steam Guard"
    # ou "Two-factor" seuls apparaissent aussi dans des prompts/bannieres de sorties
    # par ailleurs reussies (revue 15/07) et donneraient de faux rejets.
    if ($steamOutput -match "Invalid Password|Login Failure|Invalid Login Auth Code|Account Logon Denied|FAILED \(Auth") {
        throw "echec d'authentification steamcmd pour le login '${login}' -- le cache de credentials a probablement expire : se reconnecter une fois interactivement sur la machine (steamcmd +login ${login}, code Steam Guard), puis relancer l'installation du mod ${WorkshopId}"
    }

    if ($steamExitCode -ne 0) {
        $tail = (($steamOutput -split "`r?`n" | Where-Object { $_ -ne "" } | Select-Object -Last 5) -join " / ")
        throw "steamcmd a echoue pour le mod ${WorkshopId} (exit code ${steamExitCode}): ${tail}"
    }

    $downloadedDir = Join-Path $Cfg.steamcmd_root "steamapps\workshop\content\$($ServerCfg.workshop_appid)\$WorkshopId"
    if (-not (Test-Path -LiteralPath $downloadedDir)) {
        throw "steamcmd n'a pas produit le dossier attendu pour le mod ${WorkshopId} (workshop_download_item a peut-etre echoue)"
    }

    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $destinationDir = Join-Path $installDir "Mods\Workshop\$WorkshopId"

    # Si le mod est deja installe (reinstall/rafraichissement), Copy-Item vers un dossier
    # destination existant copierait la source A L'INTERIEUR de la cible (imbrication
    # <id>\<id>\...) au lieu de remplacer son contenu -- on supprime d'abord pour rester
    # idempotent, peu importe l'etat de depart.
    if (Test-Path -LiteralPath $destinationDir) {
        Remove-Item -LiteralPath $destinationDir -Recurse -Force
    }

    Copy-Item -LiteralPath $downloadedDir -Destination $destinationDir -Recurse -Force

    if (-not (Test-Path -LiteralPath $destinationDir)) {
        throw "la copie du mod ${WorkshopId} vers ${destinationDir} a echoue"
    }
}

function Remove-WorkshopMod {
    <#
    .SYNOPSIS
        Supprime le dossier d'un mod Workshop installe. No-op silencieux s'il est deja absent.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg,

        [Parameter(Mandatory)]
        [string]$WorkshopId
    )

    # Defense en profondeur (cf. Install-WorkshopMod) : -LiteralPath resout quand meme
    # '..', et Remove-Item -Recurse tourne en Administrator -- un id de traversal ferait
    # supprimer des dossiers hors du mod. Le backend borne deja, l'agent revalide.
    if ($WorkshopId -notmatch '^\d{1,20}$') {
        throw "Remove-WorkshopMod: workshop_id invalide (numerique attendu): ${WorkshopId}"
    }

    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $modDir = Join-Path $installDir "Mods\Workshop\$WorkshopId"

    if (Test-Path -LiteralPath $modDir) {
        Remove-Item -LiteralPath $modDir -Recurse -Force
    }
}

function Invoke-Schtasks {
    <#
    .SYNOPSIS
        Wrapper mockable autour du binaire schtasks.exe (declenche la tache de start).
    .NOTES
        Isole l'appel externe pour rester testable sans Windows reel : les tests mockent
        cette fonction plutot que le binaire schtasks lui-meme.
    #>
    param(
        [Parameter(Mandatory)]
        [string[]]$ArgumentList
    )

    & schtasks.exe @ArgumentList | Out-Null
    return $LASTEXITCODE
}

function Invoke-Taskkill {
    <#
    .SYNOPSIS
        Wrapper mockable autour du binaire taskkill.exe (arret gracieux puis forcage /F).
    .NOTES
        Meme motif que Invoke-Schtasks : isole l'appel externe pour rester testable.
    #>
    param(
        [Parameter(Mandatory)]
        [string[]]$ArgumentList
    )

    # Aucune valeur de retour : un entier non capture polluerait la sortie de Stop-GameServer,
    # donc le resultat de Update/Restart/Restore. L'effet se verifie sur le process.
    & taskkill.exe @ArgumentList | Out-Null
}

function Start-HephSleepWithLock {
    <#
    .SYNOPSIS
        Start-Sleep qui rafraichit le verrou de l'agent toutes les RefreshEverySeconds (60 s).
    .NOTES
        Le verrou (age max 10 min) n'est rafraichi par le cycle qu'AVANT chaque ordre : un
        decompte d'arret long (stop_warn_seconds) ou une file d'ordres le laisserait
        vieillir, et un second cycle volerait le verrou en plein arret. Sans LockPath :
        Start-Sleep simple (comportement historique, un seul appel).
    #>
    param(
        [Parameter(Mandatory)]
        [int]$Seconds,

        [string]$LockPath = $null,

        [int]$RefreshEverySeconds = 60
    )

    if (-not $LockPath) {
        Start-Sleep -Seconds $Seconds
        return
    }

    $remaining = $Seconds
    while ($remaining -gt 0) {
        try {
            Set-Content -LiteralPath $LockPath -Value (Get-Date).ToString("o") -Force
        } catch {
            Write-Warning "Start-HephSleepWithLock: rafraichissement du verrou impossible ($($_.Exception.Message))"
        }
        $chunk = [Math]::Min($RefreshEverySeconds, $remaining)
        Start-Sleep -Seconds $chunk
        $remaining -= $chunk
    }
}

function Send-HephCtrlC {
    <#
    .SYNOPSIS
        Envoie un vrai Ctrl+C a la console d'un process. Retourne $true si l'envoi a reussi.
    .NOTES
        taskkill sans /F ne fait rien sur un serveur de jeu en mode console (aucune fenetre) :
        Valheim restait sourd 120 s puis etait tue SANS sauvegarder (constate le 18/12/2026,
        jusqu'a 30 min de jeu perdues). Fait dans un process separe : s'attacher a une autre
        console oblige a quitter la sienne, ce que l'agent ne doit pas subir.
    #>
    param(
        [Parameter(Mandatory)]
        [int]$ProcessId
    )

    $code = @"
Add-Type -Namespace Heph -Name ConsoleCtrl -MemberDefinition '
[DllImport("kernel32.dll")] public static extern bool AttachConsole(uint pid);
[DllImport("kernel32.dll")] public static extern bool FreeConsole();
[DllImport("kernel32.dll")] public static extern bool SetConsoleCtrlHandler(System.IntPtr handler, bool add);
[DllImport("kernel32.dll")] public static extern bool GenerateConsoleCtrlEvent(uint evt, uint group);'
[void][Heph.ConsoleCtrl]::FreeConsole()
if (-not [Heph.ConsoleCtrl]::AttachConsole(${ProcessId})) { exit 2 }
[void][Heph.ConsoleCtrl]::SetConsoleCtrlHandler([IntPtr]::Zero, `$true)
`$sent = [Heph.ConsoleCtrl]::GenerateConsoleCtrlEvent(0, 0)
Start-Sleep -Milliseconds 500
if (`$sent) { exit 0 } else { exit 3 }
"@
    try {
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
        & powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    }
}

function Get-HephBatchParentId {
    <#
    .SYNOPSIS
        PID du "cmd.exe /c xxx.bat" qui a lance un process, ou $null.
    .NOTES
        Apres un Ctrl+C, ce cmd reste bloque sur "Terminer le programme de commandes (O/N) ?" :
        la tache planifiee reste "Running" et le demarrage suivant est ignore en silence.
    #>
    param(
        [Parameter(Mandatory)]
        [int]$ProcessId
    )

    try {
        $child = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = ${ProcessId}" -ErrorAction Stop
        if (-not $child) { return $null }
        $parent = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $($child.ParentProcessId)" -ErrorAction Stop
        if ($parent -and $parent.Name -eq "cmd.exe" -and $parent.CommandLine -match '(?i)/c\s.*\.(bat|cmd)') {
            return [int]$parent.ProcessId
        }
    } catch { }
    return $null
}

$script:HephStopForced = $false

function Get-HephStopNote {
    <#
    .SYNOPSIS
        Mention a ajouter au detail de l'ordre si le dernier arret a du etre force.
    #>
    if ($script:HephStopForced) { return " (ATTENTION arret force : derniere sauvegarde du jeu non garantie)" }
    return ""
}

function Stop-GameServer {
    <#
    .SYNOPSIS
        Arrete le serveur de jeu via l'adaptateur declare dans ServerCfg.stop_adapter.
    .NOTES
        "palworld-rcon" : sequence RCON Broadcast -> 60s -> Save -> 10s -> Shutdown 10.
        "generic-graceful" : Ctrl+C dans la console du jeu, qui sauvegarde puis quitte (repli :
        taskkill SANS /F si la console est inaccessible),
        attente 120s max via Wait-Process, puis /F en dernier recours (avec avertissement).
        "generic-force" : taskkill /F direct, sans tentative gracieuse ni attente de 120s --
        reserve aux jeux dont l'arret gracieux echoue systematiquement et immediatement (ex.
        Windrose, confirme le 14/07 : taskkill sans /F erreurait aussitot, faisant quand meme
        attendre les 120s complets de Wait-Process pour rien avant de forcer).
        Dans tous les cas, on attend la fin reelle du process via Wait-Process avant de
        rendre la main -- ne jamais se fier au seul code de retour de la commande d'arret.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg,

        [string]$Reason = "Mise_a_jour",

        # Verrou de l'agent a rafraichir pendant le decompte d'avertissement (voir
        # Start-HephSleepWithLock) ; optionnel, absent = Start-Sleep simple.
        [string]$LockPath = $null
    )

    $script:HephStopForced = $false

    # Defense en profondeur : "process" vient de la config backend et part dans
    # Get-Process -Name (jokers) puis taskkill -- "*" viserait tous les process.
    if ($ServerCfg.PSObject.Properties.Name -contains "process" -and $null -ne $ServerCfg.process -and
        -not (Test-HephSafeName -Value $ServerCfg.process)) {
        throw "Stop-GameServer: process invalide '$($ServerCfg.process)' pour '$($ServerCfg.name)'"
    }

    switch ($ServerCfg.stop_adapter) {
        "palworld-rcon" {
            # Serveur deja mort avant meme de commencer : aucun appel RCON, aucune
            # resolution de mot de passe -- retour immediat. Check fait AVANT toute
            # autre chose (incident 18/07 : serveur mort entre Save et Shutdown a
            # fait remonter une exception non rattrapee jusqu'a Restart-GameServer).
            $procEntry = Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue
            if (-not $procEntry) {
                return
            }

            $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
            $settingsIni = Join-Path $installDir "Pal\Saved\Config\WindowsServer\PalWorldSettings.ini"
            $password = Get-PalworldAdminPassword -SettingsIni $settingsIni

            # Annonce + attente SEULEMENT si des joueurs sont (peut-etre) presents :
            # serveur prouve vide (0 strict) = arret direct, ~70s gagnees sur chaque
            # update/restart. Comptage inconnu ($null, ex. RCON ShowPlayers en echec)
            # = prudence, on annonce comme avant. Delai configurable par serveur via
            # stop_warn_seconds (defaut 60).
            $warnSeconds = 60
            if ($ServerCfg.PSObject.Properties.Name -contains "stop_warn_seconds" -and $null -ne $ServerCfg.stop_warn_seconds) {
                $warnSeconds = [int]$ServerCfg.stop_warn_seconds
            }
            $playersCount = $null
            try {
                $playersCount = (Get-PalworldPlayers -Cfg $Cfg -ServerCfg $ServerCfg).Count
            } catch {
                $playersCount = $null
            }

            try {
                if ($playersCount -ne 0) {
                    Invoke-Rcon -RconHost $ServerCfg.rcon.host -Port $ServerCfg.rcon.port -Password $password -Command "Broadcast ${Reason}_dans_${warnSeconds}s" | Out-Null
                    Start-HephSleepWithLock -Seconds $warnSeconds -LockPath $LockPath
                }
                Invoke-Rcon -RconHost $ServerCfg.rcon.host -Port $ServerCfg.rcon.port -Password $password -Command "Save" | Out-Null
                Start-Sleep -Seconds 10
                Invoke-Rcon -RconHost $ServerCfg.rcon.host -Port $ServerCfg.rcon.port -Password $password -Command "Shutdown 10" | Out-Null
            } catch {
                # Serveur mort/mourant en cours de sequence (ex. connexion refusee) :
                # ne pas propager -- fallback taskkill /F sur tout process encore vivant.
                Write-Warning "Stop-GameServer: [$($ServerCfg.name)] sequence RCON echouee ($($_.Exception.Message)) -- fallback taskkill /F"
                $survivors = @(Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue | Where-Object { $_ })
                foreach ($proc in $survivors) {
                    Invoke-Taskkill -ArgumentList @("/PID", "$($proc.Id)", "/F")
                }
            }

            $proc = Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue
            if ($proc) {
                Wait-Process -Id $proc.Id -Timeout 120 -ErrorAction SilentlyContinue
            }

            # Verification de l'EFFET : Wait-Process -ErrorAction SilentlyContinue avale le
            # timeout, un process rebelle (Shutdown ignore) resterait vivant sans que rien ne
            # le signale -- l'update lancerait alors steamcmd sur un serveur encore actif.
            # Process encore la => taskkill /F puis courte attente ; toujours la => throw.
            $stillAlive = @(Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue | Where-Object { $_ })
            if ($stillAlive.Count -gt 0) {
                Write-Warning "Stop-GameServer: [$($ServerCfg.name)] process encore actif apres 120s, forcage taskkill /F"
                $script:HephStopForced = $true
                foreach ($survivor in $stillAlive) {
                    Invoke-Taskkill -ArgumentList @("/PID", "$($survivor.Id)", "/F")
                }
                foreach ($survivor in $stillAlive) {
                    Wait-Process -Id $survivor.Id -Timeout 15 -ErrorAction SilentlyContinue
                }
                $afterKill = @(Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue | Where-Object { $_ })
                if ($afterKill.Count -gt 0) {
                    throw "Stop-GameServer: [$($ServerCfg.name)] le process '$($ServerCfg.process)' est toujours en vie apres taskkill /F"
                }
            }
        }
        "generic-graceful" {
            $procs = @(Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue | Where-Object { $_ })
            if ($procs.Count -eq 0) {
                return
            }
            if ($procs.Count -gt 1) {
                Write-Warning "Stop-GameServer: [$($ServerCfg.name)] $($procs.Count) instances detectees simultanement -- arret de toutes"
            }

            $stopStartedAt = Get-Date
            $batchParents = @($procs | ForEach-Object { Get-HephBatchParentId -ProcessId $_.Id } | Where-Object { $_ })
            foreach ($proc in $procs) {
                if (-not (Send-HephCtrlC -ProcessId $proc.Id)) {
                    Invoke-Taskkill -ArgumentList @("/PID", "$($proc.Id)") | Out-Null
                }
            }

            $exitedGracefully = $true
            foreach ($proc in $procs) {
                try {
                    Wait-Process -Id $proc.Id -Timeout 120 -ErrorAction Stop
                } catch {
                    $exitedGracefully = $false
                }
            }

            if (-not $exitedGracefully) {
                Write-Warning "Stop-GameServer: [$($ServerCfg.name)] arret gracieux non confirme apres 120s pour au moins une instance, forcage taskkill /F"
                $script:HephStopForced = $true
                foreach ($proc in $procs) {
                    if ((Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) {
                        Invoke-Taskkill -ArgumentList @("/PID", "$($proc.Id)", "/F")
                    }
                }
            }

            foreach ($parentId in $batchParents) {
                if (Get-Process -Id $parentId -ErrorAction SilentlyContinue | Where-Object {
                        # Demarre apres le debut de l'arret = PID reattribue a un autre cmd
                        $_.ProcessName -eq "cmd" -and $_.StartTime -lt $stopStartedAt }) {
                    Invoke-Taskkill -ArgumentList @("/PID", "${parentId}", "/F") | Out-Null
                }
            }
        }
        "generic-force" {
            $procs = @(Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue | Where-Object { $_ })
            if ($procs.Count -eq 0) {
                return
            }
            if ($procs.Count -gt 1) {
                Write-Warning "Stop-GameServer: [$($ServerCfg.name)] $($procs.Count) instances detectees simultanement -- arret de toutes"
            }

            foreach ($proc in $procs) {
                Invoke-Taskkill -ArgumentList @("/PID", "$($proc.Id)", "/F")
            }

            foreach ($proc in $procs) {
                Wait-Process -Id $proc.Id -Timeout 120 -ErrorAction SilentlyContinue
            }
        }
        "rcon-generic" {
            # Source RCON generique : credentials/commandes depuis le REGISTRE (bloc
            # config pousse par le backend), pas de fichier ini specifique au jeu.
            if (-not ($ServerCfg.PSObject.Properties.Name -contains "rcon" -and $ServerCfg.rcon -and $ServerCfg.rcon.password)) {
                throw "Stop-GameServer: rcon-generic sans bloc rcon/password pour '$($ServerCfg.name)'"
            }
            $rc = $ServerCfg.rcon
            $warnSeconds = 60
            if ($ServerCfg.PSObject.Properties.Name -contains "stop_warn_seconds" -and $null -ne $ServerCfg.stop_warn_seconds) {
                $warnSeconds = [int]$ServerCfg.stop_warn_seconds
            }
            # Comptage joueurs : A2S si query_port configure, sinon inconnu ($null) =
            # prudence, on annonce (meme logique que palworld-rcon).
            $playersCount = $null
            if ($ServerCfg.PSObject.Properties.Name -contains "query_port" -and $ServerCfg.query_port) {
                try {
                    $playersCount = Get-A2sPlayerCount -HostName "127.0.0.1" -Port ([int]$ServerCfg.query_port)
                } catch {
                    $playersCount = $null
                }
            }
            $announce = $null
            if ($rc.PSObject.Properties.Name -contains "announce_command" -and $rc.announce_command) {
                $announce = $rc.announce_command
            }
            $shutdownCmd = "shutdown"
            if ($rc.PSObject.Properties.Name -contains "shutdown_command" -and $rc.shutdown_command) {
                $shutdownCmd = $rc.shutdown_command
            }
            try {
                if ($playersCount -ne 0 -and $announce) {
                    $msg = $announce.Replace("{delay}", "$warnSeconds").Replace("{reason}", $Reason)
                    Invoke-Rcon -RconHost $rc.host -Port $rc.port -Password $rc.password -Command $msg | Out-Null
                    Start-HephSleepWithLock -Seconds $warnSeconds -LockPath $LockPath
                }
                Invoke-Rcon -RconHost $rc.host -Port $rc.port -Password $rc.password -Command $shutdownCmd | Out-Null
            } catch {
                # Serveur mort/mourant en cours de sequence (connexion refusee, mot de passe
                # invalide au wizard, timeout) : ne pas propager -- fallback taskkill /F sur
                # tout process encore vivant. Meme resilience que palworld-rcon (incident 18/07 :
                # une exception RCON non rattrapee cassait toute la chaine update/restart).
                Write-Warning "Stop-GameServer: [$($ServerCfg.name)] sequence RCON rcon-generic echouee ($($_.Exception.Message)) -- fallback taskkill /F"
                $survivors = @(Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue | Where-Object { $_ })
                foreach ($proc in $survivors) {
                    Invoke-Taskkill -ArgumentList @("/PID", "$($proc.Id)", "/F")
                }
            }

            # Attente de la fin REELLE du process ; forcage /F en dernier recours --
            # jamais se fier au seul retour de la commande RCON.
            $procs = @(Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue | Where-Object { $_ })
            $exitedGracefully = $true
            foreach ($proc in $procs) {
                try {
                    Wait-Process -Id $proc.Id -Timeout 120 -ErrorAction Stop
                } catch {
                    $exitedGracefully = $false
                }
            }
            if (-not $exitedGracefully) {
                Write-Warning "Stop-GameServer: [$($ServerCfg.name)] arret rcon-generic non confirme apres 120s, forcage taskkill /F"
                $script:HephStopForced = $true
                foreach ($proc in $procs) {
                    Invoke-Taskkill -ArgumentList @("/PID", "$($proc.Id)", "/F")
                }
            }
        }
        default {
            throw "Stop-GameServer: stop_adapter inconnu '$($ServerCfg.stop_adapter)' pour '$($ServerCfg.name)'"
        }
    }
}

function Start-GameServer {
    <#
    .SYNOPSIS
        Declenche la tache planifiee de demarrage puis attend que le process soit up.
    .NOTES
        Poll toutes les 2s jusqu'a 60s max ; throw si le process n'apparait jamais --
        verification qui peut echouer (un schtasks "reussi" ne garantit pas un process up).

        PriorityClass forcee explicitement en code (High) une fois le process detecte,
        plutot que de se fier a Settings.Priority de la tache planifiee : verifie
        empiriquement le 19/07/2026 que "schtasks.exe /Run" (utilise ici via
        Invoke-Schtasks) NE RESPECTE PAS la priorite configuree sur la tache
        (le process demarre en PriorityClass Normal quel que soit Settings.Priority),
        contrairement a Start-ScheduledTask (cmdlet) qui la respecte. Comme
        Invoke-Schtasks est necessaire ici (coherent avec Register-ScheduledTask,
        Invoke-RegisterScheduledTask), on ne peut pas compter sur la priorite de la
        tache seule -- il faut la reappliquer sur le process reel une fois lance.
    #>
    param(
        [Parameter(Mandatory)]
        $ServerCfg
    )

    # start_task et process viennent de la config backend : refus de tout caractere
    # d'injection/joker (voir Test-HephSafeName) AVANT d'appeler schtasks / Get-Process.
    foreach ($field in @("start_task", "process")) {
        if (-not (Test-HephSafeName -Value $ServerCfg.$field)) {
            throw "Start-GameServer: ${field} invalide ('$($ServerCfg.$field)') pour '$($ServerCfg.name)'"
        }
    }

    Invoke-Schtasks -ArgumentList @("/Run", "/TN", $ServerCfg.start_task) | Out-Null

    $maxSeconds = 60
    $intervalSeconds = 2
    $elapsed = 0

    while ($elapsed -lt $maxSeconds) {
        $proc = Get-Process -Name $ServerCfg.process -ErrorAction SilentlyContinue
        if ($proc) {
            try {
                $proc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High
            } catch {
                Write-Warning "Start-GameServer: [$($ServerCfg.name)] echec elevation PriorityClass ($($_.Exception.Message))"
            }
            return
        }
        Start-Sleep -Seconds $intervalSeconds
        $elapsed += $intervalSeconds
    }

    throw "Start-GameServer: le process '$($ServerCfg.process)' n'est pas monte apres ${maxSeconds}s ('$($ServerCfg.name)')"
}

function Update-GameServer {
    <#
    .SYNOPSIS
        Sequence complete de mise a jour : stop -> steamcmd app_update -> verif buildid -> start.
    .NOTES
        Verification qui peut echouer : le buildid local AVANT/APRES est compare ; un buildid
        inchange alors qu'une MAJ etait attendue est traite comme un echec (ok=$false), meme
        si steamcmd a rendu un exit code 0. En cas d'echec (steamcmd ou buildid inchange), on
        redemarre quand meme l'ancienne version via Start-GameServer plutot que de laisser le
        serveur down.

        Fix 2026-07-13 (F1) : la sortie de l'appel steamcmd est capturee explicitement
        (`2>&1 | Out-String`). Sans cela, la sortie stdout non capturee d'une commande native
        devient la valeur de retour de la FONCTION ENGLOBANTE en PowerShell -- un vrai steamcmd
        emet toujours des centaines de lignes stdout, ce qui aurait transforme le retour de
        Update-GameServer en System.Object[] (lignes + objet melanges) au lieu du
        pscustomobject{ok,detail} attendu. Les dernieres lignes sont incluses dans `detail`
        en cas d'echec, pour le diagnostic.

        Fix 2026-07-13 (F2) : le rollback (redemarrage de l'ancienne version via
        Start-GameServer) est lui-meme protege par un try/catch. Start-GameServer peut throw
        si le process ne remonte pas en 60s -- sans ce garde, cette exception remonterait hors
        de Update-GameServer au lieu de renvoyer proprement {ok=$false, detail}.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg,

        # Verrou de l'agent, transmis a Stop-GameServer (rafraichi pendant le decompte d'arret).
        [string]$LockPath = $null
    )

    $manifestPath = Get-ManifestPath -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid

    $stopArgs = @{}
    if ($LockPath) { $stopArgs.LockPath = $LockPath }
    Stop-GameServer -Cfg $Cfg -ServerCfg $ServerCfg @stopArgs

    # Backup de la save APRES l'arret (save flushee au shutdown) et AVANT steamcmd :
    # filet de securite contre une MAJ qui empoisonne la save (incident Palworld 15/07).
    # Best-effort : un backup rate ne bloque pas la mise a jour, mais est signale.
    $backupNote = ""
    try {
        if (Get-GameSaveDir -Cfg $Cfg -ServerCfg $ServerCfg) {
            $backupFile = Backup-GameSave -Cfg $Cfg -ServerCfg $ServerCfg -Kind "pre-update"
            $backupNote = " (backup ${backupFile})"
        }
    } catch {
        $backupNote = " (BACKUP DE SAVE ECHOUE: $($_.Exception.Message))"
    }

    $buildBefore = Get-LocalBuildId -ManifestPath $manifestPath

    # PAS de +force_install_dir (incident 14-15/07) : la racine steamcmd est deja la
    # bibliotheque par defaut (fichiers sous steamapps\common\<installdir>, manifest sous
    # steamapps\). Le forcer sur install_dir deplace le manifest (buildid jamais vu changer),
    # le forcer sur steamcmd_root deplace les FICHIERS DU JEU a la racine (exit code 8
    # "Missing game files", et Windrose installe en double dans C:\steam le 14/07).
    $steamArgs = @(
        "+login", "anonymous",
        "+app_update", "$($ServerCfg.appid)", "validate",
        "+quit"
    )
    $steamOutput = & $Cfg.steamcmd @steamArgs 2>&1 | Out-String
    $steamExitCode = $LASTEXITCODE

    if ($steamExitCode -ne 0) {
        $tail = (($steamOutput -split "`r?`n" | Where-Object { $_ -ne "" } | Select-Object -Last 5) -join " / ")
        $rollbackDetail = ""
        try {
            Start-GameServer -ServerCfg $ServerCfg
        } catch {
            $rollbackDetail = " ET le redemarrage de secours a aussi echoue : $($_.Exception.Message)"
        }
        return [pscustomobject]@{
            ok     = $false
            detail = "steamcmd a echoue (exit code ${steamExitCode}): ${tail}${rollbackDetail}"
        }
    }

    $buildAfter = Get-LocalBuildId -ManifestPath $manifestPath

    if ($buildAfter -eq $buildBefore) {
        $rollbackDetail = ""
        try {
            Start-GameServer -ServerCfg $ServerCfg
        } catch {
            $rollbackDetail = " ET le redemarrage de secours a aussi echoue : $($_.Exception.Message)"
        }
        return [pscustomobject]@{
            ok     = $false
            detail = "buildid inchange apres steamcmd (toujours ${buildBefore}) -- mise a jour non appliquee${rollbackDetail}${backupNote}"
        }
    }

    Start-GameServer -ServerCfg $ServerCfg

    return [pscustomobject]@{
        ok     = $true
        detail = "mise a jour reussie : ${buildBefore} -> ${buildAfter}${backupNote}$(Get-HephStopNote)"
    }
}

function Restart-GameServer {
    <#
    .SYNOPSIS
        Stop -> backup de la save (best-effort, si save_dir configure) -> start.
        Retourne une note de backup ("" ou " (backup xxx.zip)") a inclure dans le
        detail de l'ordre.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        $ServerCfg,

        # Verrou de l'agent, transmis a Stop-GameServer (rafraichi pendant le decompte d'arret).
        [string]$LockPath = $null
    )

    $stopArgs = @{}
    if ($LockPath) { $stopArgs.LockPath = $LockPath }
    Stop-GameServer -Cfg $Cfg -ServerCfg $ServerCfg -Reason "Redemarrage" @stopArgs

    $backupNote = ""
    try {
        if (Get-GameSaveDir -Cfg $Cfg -ServerCfg $ServerCfg) {
            $backupFile = Backup-GameSave -Cfg $Cfg -ServerCfg $ServerCfg -Kind "pre-restart"
            $backupNote = " (backup ${backupFile})"
        }
    } catch {
        $backupNote = " (BACKUP DE SAVE ECHOUE: $($_.Exception.Message))"
    }

    Start-GameServer -ServerCfg $ServerCfg
    return "${backupNote}$(Get-HephStopNote)"
}

# --- Mods BepInEx (Valheim, pas de Steam Workshop) : telechargement direct
# depuis Thunderstore/GitHub Releases (URL fournie par le backend, deja
# revalidee cote agent), remplacement de fichiers, redemarrage, verification
# horodatee du Chainloader, rollback automatique. Cf.
# docs/plans/2026-09-12-bepinex-mod-updates.md (phase 5a/5b).

# Allowlist d'hotes de telechargement -- verifiee empiriquement le 12/09/2026
# (curl -sI sur les vraies redirections) : thunderstore.io redirige vers
# gcdn.thunderstore.io, GitHub vers release-assets.githubusercontent.com (PAS
# objects.githubusercontent.com, l'ancien hote -- garde par prudence). Miroir
# exact de ALLOWED_DOWNLOAD_HOSTS cote backend (app/bepinex_sources.py).
$script:BepInExAllowedHosts = @(
    "thunderstore.io", "gcdn.thunderstore.io", "github.com",
    "objects.githubusercontent.com", "release-assets.githubusercontent.com"
)
$script:BepInExMaxDownloadBytes = 100MB

function Test-BepInExUrlAllowed {
    <#
    .SYNOPSIS
        Rejette toute URL de telechargement de mod BepInEx hors allowlist,
        non-https, ou porteuse d'identifiants embarques (P6 du plan) -- l'agent
        ne fait jamais confiance a la seule validation backend, deuxieme couche
        obligatoire puisque le contenu telecharge est ensuite execute (DLL).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Url
    )
    $uri = [Uri]$Url
    if ($uri.Scheme -ne "https") {
        throw "Test-BepInExUrlAllowed: schema non https refuse: ${Url}"
    }
    if ($uri.UserInfo) {
        throw "Test-BepInExUrlAllowed: URL avec identifiants embarques refusee: ${Url}"
    }
    if ($script:BepInExAllowedHosts -notcontains $uri.Host) {
        throw "Test-BepInExUrlAllowed: hote de telechargement non autorise: $($uri.Host)"
    }
}

# Timeout (secondes) par requete de telechargement : 100 Mo max, plafond large (liaison
# lente) mais fini -- sans lui une connexion pendante bloque le cycle indefiniment.
$script:BepInExDownloadTimeoutSec = 300
# Nombre maximum de redirections suivies A LA MAIN (chaque cible est revalidee).
$script:BepInExMaxRedirects = 5

function Resolve-BepInExRedirect {
    <#
    .SYNOPSIS
        Si Response est une redirection 3xx, retourne l'URL absolue cible (Location resolue
        contre CurrentUrl) ; $null si ce n'est pas une redirection. Leve une exception si la
        redirection est inexploitable (pas de Location, URL invalide) : fail-closed.
    .NOTES
        Compatible Windows PowerShell 5.1 (WebException.Response : HttpWebResponse, en-tetes
        WebHeaderCollection, acces par indexeur) ET PowerShell 7 (HttpResponseMessage,
        Headers.Location de type Uri). Response peut aussi etre un objet de reponse
        retourne (non leve) portant StatusCode/Headers.
    #>
    param(
        $Response,

        [Parameter(Mandatory)]
        [string]$CurrentUrl
    )

    if ($null -eq $Response) { return $null }
    if (-not ($Response.PSObject.Properties.Name -contains "StatusCode") -or $null -eq $Response.StatusCode) { return $null }
    $code = 0
    try { $code = [int]$Response.StatusCode } catch { return $null }
    if (@(301, 302, 303, 307, 308) -notcontains $code) { return $null }

    $location = $null
    if ($Response.PSObject.Properties.Name -contains "Headers" -and $null -ne $Response.Headers) {
        $headers = $Response.Headers
        if ($headers.PSObject.Properties.Name -contains "Location" -and $null -ne $headers.Location) {
            $location = $headers.Location
        } else {
            try { $location = $headers["Location"] } catch { $location = $null }
        }
    }
    if ($location -is [array]) { $location = $location[0] }
    $locationText = ""
    if ($location -is [Uri]) { $locationText = $location.OriginalString } elseif ($null -ne $location) { $locationText = [string]$location }
    if ([string]::IsNullOrWhiteSpace($locationText)) {
        throw "Invoke-BepInExDownload: redirection ${code} sans en-tete Location depuis ${CurrentUrl} : URL finale indeterminee, telechargement refuse"
    }

    $next = $null
    $isValid = [Uri]::TryCreate([Uri]$CurrentUrl, $locationText, [ref]$next)
    if (-not $isValid -or $null -eq $next -or -not $next.IsAbsoluteUri) {
        throw "Invoke-BepInExDownload: en-tete Location inexploitable depuis ${CurrentUrl} : '${locationText}'"
    }
    return $next.AbsoluteUri
}

function Invoke-BepInExDownload {
    <#
    .SYNOPSIS
        Telecharge un mod BepInEx vers DestPath. Les redirections sont suivies A LA MAIN
        (max BepInExMaxRedirects) et CHAQUE URL (initiale et cibles) est validee contre
        l'allowlist + https AVANT d'etre requetee ; rejette (et supprime) un fichier au-dela
        de BepInExMaxDownloadBytes. Wrapper isole autour d'Invoke-WebRequest pour rester
        mockable en test sans reseau reel.
    .NOTES
        Verification qui peut echouer : la presence reelle du fichier sur disque est
        controlee explicitement, jamais seulement le code de retour de la commande.

        Revue securite du 12/09/2026 (H1) puis durcissement v2.4.0 : l'ancienne version
        laissait Invoke-WebRequest suivre 5 redirections puis relisait l'URL finale APRES
        coup -- le contenu d'un hote hors allowlist etait deja telecharge (et fail-open si
        l'URL finale etait illisible). Desormais -MaximumRedirection 0 : aucune requete
        n'est jamais emise vers un hote non valide, et toute redirection sans cible
        exploitable est un ECHEC (fail-closed). L'URL finale est par construction la
        derniere URL requetee (deja validee) ; si la reponse annonce en plus une URI
        (BaseResponse.ResponseUri en 5.1, RequestMessage.RequestUri en 7), elle est
        revalidee et le fichier supprime si elle est hors allowlist.
    #>
    param(
        [Parameter(Mandatory)] [string]$Url,
        [Parameter(Mandatory)] [string]$DestPath
    )

    try {
        $currentUrl = $Url
        $redirects = 0
        $response = $null
        while ($true) {
            Test-BepInExUrlAllowed -Url $currentUrl
            $response = $null
            $nextUrl = $null
            try {
                $response = Invoke-WebRequest -Uri $currentUrl -OutFile $DestPath -MaximumRedirection 0 -UseBasicParsing -PassThru -TimeoutSec $script:BepInExDownloadTimeoutSec -ErrorAction Stop
            } catch {
                $failure = $_
                $errorResponse = $null
                if ($failure.Exception.PSObject.Properties.Name -contains "Response") { $errorResponse = $failure.Exception.Response }
                $nextUrl = Resolve-BepInExRedirect -Response $errorResponse -CurrentUrl $currentUrl
                if (-not $nextUrl) {
                    throw "Invoke-BepInExDownload: echec telechargement ${currentUrl}: $($failure.Exception.Message)"
                }
            }
            if (-not $nextUrl) {
                $nextUrl = Resolve-BepInExRedirect -Response $response -CurrentUrl $currentUrl
            }
            if (-not $nextUrl) { break }

            # Corps eventuel de la reponse 3xx ecrit par -OutFile : jamais conserve.
            Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
            $redirects++
            if ($redirects -gt $script:BepInExMaxRedirects) {
                throw "Invoke-BepInExDownload: trop de redirections (max $($script:BepInExMaxRedirects)) depuis ${Url}"
            }
            $currentUrl = $nextUrl
        }

        $finalUri = $null
        if ($response -and $response.PSObject.Properties.Name -contains "BaseResponse" -and $response.BaseResponse) {
            $baseResponse = $response.BaseResponse
            if ($baseResponse.PSObject.Properties.Name -contains "ResponseUri" -and $baseResponse.ResponseUri) {
                $finalUri = $baseResponse.ResponseUri
            } elseif ($baseResponse.PSObject.Properties.Name -contains "RequestMessage" -and
                      $baseResponse.RequestMessage -and $baseResponse.RequestMessage.RequestUri) {
                $finalUri = $baseResponse.RequestMessage.RequestUri
            }
        }
        if ($finalUri) {
            try {
                Test-BepInExUrlAllowed -Url $finalUri.AbsoluteUri
            } catch {
                throw "Invoke-BepInExDownload: redirection vers un hote non autorise (${finalUri}): $($_.Exception.Message)"
            }
        }
        if (-not (Test-Path -LiteralPath $DestPath)) {
            throw "Invoke-BepInExDownload: fichier non produit apres telechargement: ${DestPath}"
        }
        $size = (Get-Item -LiteralPath $DestPath).Length
        if ($size -gt $script:BepInExMaxDownloadBytes) {
            throw "Invoke-BepInExDownload: fichier trop volumineux (${size} octets, max ${script:BepInExMaxDownloadBytes})"
        }
    } catch {
        # Tout echec : aucun fichier partiel/non fiable ne reste sur disque.
        Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
        throw
    }
}

function Expand-BepInExPackage {
    <#
    .SYNOPSIS
        Extrait un zip de mod BepInEx vers DestDir (efface DestDir au prealable
        s'il existe). Chaque entree est validee AVANT extraction (protection
        zip-slip) : une entree qui resoudrait hors de DestDir fait tout echouer,
        rien n'est laisse a moitie extrait.
    .NOTES
        Revue securite du 12/09/2026 (H2) : double garde. Un rejet EXPLICITE sur
        la forme litterale du nom d'entree (segment "..", chemin commencant par
        "/", lettre de lecteur Windows type "C:") est fait AVANT tout
        GetFullPath/Join-Path -- Path.Combine/GetFullPath ont un comportement
        different selon la plateforme pour un chemin qui "a l'air absolu"
        (Windows: Join-Path avec un enfant absolu ignore le parent, deja
        rattrape par le containment check ci-dessous ; Linux, ou tournent les
        tests Pester : "C:/x" n'est PAS reconnu comme absolu, le containment
        check seul ne l'aurait pas rattrape). Le check explicite ci-dessous est
        donc la garde qui marche identiquement sur les deux plateformes ; le
        containment check GetFullPath reste en filet de securite secondaire.
    #>
    param(
        [Parameter(Mandatory)] [string]$ZipPath,
        [Parameter(Mandatory)] [string]$DestDir
    )
    if (Test-Path -LiteralPath $DestDir) {
        Remove-Item -LiteralPath $DestDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $DestDir -Force | Out-Null

    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    $sep = [IO.Path]::DirectorySeparatorChar
    $destFull = [IO.Path]::GetFullPath($DestDir).TrimEnd($sep) + $sep
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name)) {
                continue  # entree "dossier" pure (FullName se termine par /), rien a extraire
            }
            $entrySegments = $entry.FullName -split "/"
            if ($entrySegments -contains ".." -or $entry.FullName.StartsWith("/") -or $entry.FullName -match "^[A-Za-z]:") {
                throw "Expand-BepInExPackage: entree zip invalide (traversal ou absolue): $($entry.FullName)"
            }
            $relative = $entry.FullName -replace "/", $sep
            $targetPath = [IO.Path]::GetFullPath((Join-Path $DestDir $relative))
            if (-not $targetPath.StartsWith($destFull, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Expand-BepInExPackage: entree zip hors du dossier de destination (zip-slip): $($entry.FullName)"
            }
            $targetDir = Split-Path -Path $targetPath -Parent
            if (-not (Test-Path -LiteralPath $targetDir)) {
                New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
            }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $targetPath, $true)
        }
    } finally {
        $zip.Dispose()
    }
    return $DestDir
}

function Copy-BepInExPayload {
    <#
    .SYNOPSIS
        Copie le contenu utile d'un package BepInEx extrait vers le dossier serveur.
    .NOTES
        target="plugins" : copie <ExtractedDir>/plugins/* TEL QUEL sous
        BepInEx/plugins/ -- BepInEx scanne ses plugins recursivement, verifie
        empiriquement le 12/09/2026 (XPortal en sous-dossier plugins/XPortal/
        charge sans probleme). Pas de renommage/normalisation force dans un
        dossier <Package>/ : la structure choisie par l'auteur du mod est deja
        correcte pour BepInEx.

        target="root" (le pack BepInEx lui-meme) : copie UNIQUEMENT
        <wrapper>/BepInEx/core, doorstop_config.ini, winhttp.dll -- ne touche
        JAMAIS BepInEx/plugins ni BepInEx/config (ecraserait tous les autres
        mods deja installes). <wrapper> = <ExtractedDir>/<Package>/ (les zips
        BepInExPack_Valheim de Thunderstore sont wrappes dans un dossier du nom
        du package), avec repli sur ExtractedDir si absent.

        Retourne la liste des chemins relatifs (separateur "/", ancres a la
        racine du dossier serveur) reellement ecrits -- persistes cote backend
        comme installed_paths, reutilises par Remove-BepInExPaths a la
        prochaine mise a jour.
    #>
    param(
        [Parameter(Mandatory)] [string]$ExtractedDir,
        [Parameter(Mandatory)] [string]$ServerDir,
        [Parameter(Mandatory)] [ValidateSet("plugins", "root")] [string]$Target,
        [Parameter(Mandatory)] [string]$Package
    )
    $written = [System.Collections.Generic.List[string]]::new()

    if ($Target -eq "plugins") {
        $pluginsSrc = Join-Path $ExtractedDir "plugins"
        if (-not (Test-Path -LiteralPath $pluginsSrc)) {
            # Repli : certains packages Thunderstore (ex. ValheimPlus_Grantapher_Temporary,
            # verifie sur le vrai zip le 18/09/2026) wrappent leur payload sous
            # BepInEx/plugins/ au lieu d'un dossier plugins/ a la racine du zip --
            # les deux conventions coexistent chez differents auteurs, aucune n'est
            # universelle malgre le commentaire initial de cette fonction.
            $nestedSrc = Join-Path $ExtractedDir "BepInEx\plugins"
            if (Test-Path -LiteralPath $nestedSrc) {
                $pluginsSrc = $nestedSrc
            } else {
                # 3e convention (PlantEverything, verifie sur le vrai zip Thunderstore
                # le 19/09/2026) : la/les DLL directement a la racine du zip, a cote de
                # manifest.json/README/icon/CHANGELOG. Seuls les .dll racine sont
                # copies -- jamais les fichiers de metadonnees du package.
                $rootDlls = @(Get-ChildItem -LiteralPath $ExtractedDir -File -Filter "*.dll")
                if ($rootDlls.Count -eq 0) {
                    throw "Copy-BepInExPayload: dossier 'plugins' absent du package '${Package}'"
                }
                $rootDest = Join-Path $ServerDir "BepInEx\plugins"
                New-Item -ItemType Directory -Path $rootDest -Force | Out-Null
                foreach ($dll in $rootDlls) {
                    Copy-Item -LiteralPath $dll.FullName -Destination (Join-Path $rootDest $dll.Name) -Force
                    $written.Add("BepInEx/plugins/$($dll.Name)")
                }
                return @($written)
            }
        }
        $pluginsDest = Join-Path $ServerDir "BepInEx\plugins"
        New-Item -ItemType Directory -Path $pluginsDest -Force | Out-Null
        Get-ChildItem -LiteralPath $pluginsSrc | ForEach-Object {
            $dest = Join-Path $pluginsDest $_.Name
            if ($_.PSIsContainer) {
                Copy-Item -LiteralPath $_.FullName -Destination $dest -Recurse -Force
            } else {
                Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
            }
            $written.Add("BepInEx/plugins/$($_.Name)")
        }
        return @($written)
    }

    $wrapper = Join-Path $ExtractedDir $Package
    if (-not (Test-Path -LiteralPath $wrapper)) {
        $wrapper = $ExtractedDir
    }
    $coreSrc = Join-Path $wrapper "BepInEx\core"
    if (-not (Test-Path -LiteralPath $coreSrc)) {
        throw "Copy-BepInExPayload: 'BepInEx/core' absent du package '${Package}'"
    }
    $coreDest = Join-Path $ServerDir "BepInEx\core"
    if (Test-Path -LiteralPath $coreDest) {
        Remove-Item -LiteralPath $coreDest -Recurse -Force
    }
    Copy-Item -LiteralPath $coreSrc -Destination $coreDest -Recurse -Force
    $written.Add("BepInEx/core")

    foreach ($file in @("doorstop_config.ini", "winhttp.dll")) {
        $src = Join-Path $wrapper $file
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $ServerDir $file) -Force
            $written.Add($file)
        }
    }
    return @($written)
}

function Remove-BepInExPaths {
    <#
    .SYNOPSIS
        Supprime les anciens chemins d'un mod cible="plugins" AVANT sa
        reinstallation (evite un double chargement du meme mod si sa structure
        change entre deux versions -- ex. un fichier a plat remplace par un
        dossier). Ne concerne jamais les mods cible="root" (jamais supprimes,
        seulement ecrases en place par Copy-BepInExPayload).
    .NOTES
        Valide chaque chemin AVANT toute suppression (traversal, absolu, hors de
        BepInEx/plugins/) -- ces chemins sont deja revalides cote backend
        (storage_bepinex.validate_installed_paths), mais l'agent ne fait jamais
        confiance a une seule couche pour une operation de suppression (P5).
    #>
    param(
        [Parameter(Mandatory)] [string]$ServerDir,
        [Parameter(Mandatory)] [string[]]$Paths
    )
    foreach ($path in $Paths) {
        $normalized = $path -replace "\\", "/"
        $segments = $normalized -split "/"
        if ($segments -contains ".." -or $normalized.StartsWith("/") -or $normalized -match "^[A-Za-z]:") {
            throw "Remove-BepInExPaths: chemin invalide (traversal ou absolu): ${path}"
        }
        if (-not $normalized.StartsWith("BepInEx/plugins/")) {
            throw "Remove-BepInExPaths: chemin hors de BepInEx/plugins/: ${path}"
        }
        $full = Join-Path $ServerDir ($normalized -replace "/", [IO.Path]::DirectorySeparatorChar)
        if (Test-Path -LiteralPath $full) {
            Remove-Item -LiteralPath $full -Recurse -Force
        }
    }
}

function Get-BepInExBackupDir {
    <#
    .SYNOPSIS
        Dossier des backups zip de l'etat BepInEx (distinct du dossier de
        backups de save, meme racine backup_root) -- ne doit jamais polluer
        Get-GameSaveBackups (l'UI les listerait comme des saves restaurables).
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $ServerCfg
    )
    $root = if ($Cfg.PSObject.Properties.Name -contains "backup_root" -and $Cfg.backup_root) {
        $Cfg.backup_root
    } else {
        Join-Path $Cfg.steamcmd_root "hephaestos-backups"
    }
    return Join-Path $root "$($ServerCfg.name)-bepinex"
}

function Backup-BepInExState {
    <#
    .SYNOPSIS
        Zippe l'etat BepInEx courant du dossier serveur (BepInEx/, winhttp.dll,
        doorstop_config.ini -- ce qui existe) AVANT toute modification.
    .NOTES
        BLOQUANT (contrairement au backup de save, best-effort) : si ce backup
        echoue, Update-BepInExMods n'installe rien -- sans backup fiable, un
        echec de verification post-demarrage n'aurait rien a restaurer.
        Purge au-dela de 5 backups conserves (etat BepInEx = quelques dizaines
        de Mo par snapshot, pas besoin d'une retention aussi longue que les saves).
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $ServerCfg,
        [Parameter(Mandatory)] [string]$ServerDir
    )

    $backupDir = Get-BepInExBackupDir -Cfg $Cfg -ServerCfg $ServerCfg
    if (-not (Test-Path -LiteralPath $backupDir)) {
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    }
    $stagingDir = Join-Path ([IO.Path]::GetTempPath()) "hephaestos-bepinex-backup-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null
    try {
        foreach ($item in @("BepInEx", "winhttp.dll", "doorstop_config.ini")) {
            $src = Join-Path $ServerDir $item
            if (Test-Path -LiteralPath $src) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $stagingDir $item) -Recurse -Force
            }
        }
        $file = "$((Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'))-bepinex.zip"
        $dest = Join-Path $backupDir $file
        Compress-Archive -Path (Join-Path $stagingDir "*") -DestinationPath $dest -Force
        if (-not (Test-Path -LiteralPath $dest)) {
            throw "Backup-BepInExState: le zip n'a pas ete produit: ${dest}"
        }
    } finally {
        Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Get-ChildItem -LiteralPath $backupDir -Filter "*.zip" |
        Sort-Object -Property Name -Descending |
        Select-Object -Skip 5 |
        Remove-Item -Force

    return $dest
}

function Restore-BepInExBackup {
    <#
    .SYNOPSIS
        Restaure un backup Backup-BepInExState par-dessus le dossier serveur
        (ecrase les fichiers en conflit). BepInEx/plugins est PURGE avant
        extraction : Expand-Archive n'efface jamais, et un fichier pose par une MAJ
        partielle pouvait survivre a la restauration. Ce n'etait pas inoffensif :
        quand un mod change de layout (dossier BepInEx/plugins/EpicLoot/ installe
        a la main -> DLL a plat posee par la MAJ, cf. Copy-BepInExPayload), la
        restauration remettait l'ancien dossier SANS retirer la copie a plat, donc
        la meme DLL deux fois (double GUID BepInEx). Le backup contient tout
        BepInEx/ : la purge de plugins/ ne perd rien qu'il ne restaure. Si
        l'extraction echoue apres la purge, l'exception remonte (rollback en echec
        signale a l'appelant) et le zip reste sur disque.
    #>
    param(
        [Parameter(Mandatory)] [string]$BackupZipPath,
        [Parameter(Mandatory)] [string]$ServerDir
    )
    if (-not (Test-Path -LiteralPath $BackupZipPath)) {
        throw "Restore-BepInExBackup: backup introuvable: ${BackupZipPath}"
    }
    $pluginsDir = Join-Path $ServerDir "BepInEx\plugins"
    if (Test-Path -LiteralPath $pluginsDir) {
        Remove-Item -LiteralPath $pluginsDir -Recurse -Force
    }
    Expand-Archive -LiteralPath $BackupZipPath -DestinationPath $ServerDir -Force
}

function Get-BepInExLogStatus {
    <#
    .SYNOPSIS
        Lit BepInEx/LogOutput.log (PAS le log console applicatif -- lui seul
        contient les lignes "N plugins to load"/"Loading [Nom Version]"/
        "Chainloader startup complete", verifie empiriquement le 12/09/2026)
        et rapporte l'etat du dernier demarrage.
    .NOTES
        Jamais d'exception (meme motif que Get-ValheimLogInfo) : fichier
        absent/illisible -> ChainloaderComplete=$false, Plugins=@().

        P2 (verification qui peut echouer) : MinWriteTimeUtc rejette un
        LogOutput.log dont la derniere ecriture PRECEDE ce seuil, meme s'il
        contient deja un "Chainloader startup complete" d'un boot precedent --
        sans ce garde, un redemarrage rate laisserait relire l'ancien succes et
        rendrait la verification mensongere.

        P3 : les lignes "[Error]" (shaders manquants, cinematique d'intro ratee
        sur un headless -nographics -- presentes meme SANS aucun mod) ne sont
        jamais un critere d'echec ici, seule l'absence du marqueur de fin de
        Chainloader ou d'un plugin attendu compte (verifie par l'appelant).
    #>
    param(
        [Parameter(Mandatory)] [string]$LogPath,
        [Parameter(Mandatory)] [datetime]$MinWriteTimeUtc
    )
    $empty = [pscustomobject]@{ ChainloaderComplete = $false; Plugins = @() }
    try {
        if (-not (Test-Path -LiteralPath $LogPath)) {
            return $empty
        }
        $lastWrite = (Get-Item -LiteralPath $LogPath).LastWriteTimeUtc
        if ($lastWrite -lt $MinWriteTimeUtc) {
            return $empty
        }
        $content = Get-Content -LiteralPath $LogPath -Raw
        $complete = $content -match "Chainloader startup complete"
        $plugins = @()
        foreach ($m in [regex]::Matches($content, "Loading \[([^\]]+) (\S+)\]")) {
            $plugins += [pscustomobject]@{ Name = $m.Groups[1].Value; Version = $m.Groups[2].Value }
        }
        return [pscustomobject]@{ ChainloaderComplete = [bool]$complete; Plugins = $plugins }
    } catch {
        return $empty
    }
}

function Update-BepInExMods {
    <#
    .SYNOPSIS
        Sequence complete de mise a jour groupee de N mods BepInEx.
    .NOTES
        $Mods : tableau d'objets {slug, package, version, download_url, target,
        previous_paths, expected_plugin}. expected_plugin (nom attendu dans une
        ligne "Loading [<Nom> ...]") est $null/absent pour le pack BepInEx
        lui-meme (target=root, n'apparait jamais dans la liste des plugins
        charges par le Chainloader).

        Sequence non negociable (cf. plan, section Phase 5a) :
        1. Telecharge+extrait TOUS les mods en staging AVANT tout arret (P8) --
           un Thunderstore/GitHub indisponible ne doit jamais couper le serveur
           pour rien.
        2. Backup de la save (best-effort, meme motif que Update-GameServer).
        3. Arret du serveur.
        4. Backup BLOQUANT de l'etat BepInEx courant (etape 4 obligatoire avant
           toute modification -- pas de backup, pas de MAJ).
        5. Retrait des anciens chemins "plugins" puis pose des nouveaux fichiers.
        6. Redemarrage + verification horodatee du Chainloader (P2/P3) : rollback
           automatique (restauration + redemarrage) si le Chainloader n'est
           jamais confirme ou si un plugin attendu manque a l'appel.

        Chaque etape de rollback est elle-meme protegee par un try/catch (meme
        piege F2 que Update-GameServer : Start-GameServer peut throw si le
        process ne remonte pas, l'exception ne doit jamais s'echapper de cette
        fonction).
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $ServerCfg,
        [Parameter(Mandatory)] [array]$Mods
    )

    $serverDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $ServerCfg.appid
    $stagingRoot = Join-Path ([IO.Path]::GetTempPath()) "hephaestos-bepinex-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null

    try {
        $prepared = @()
        foreach ($mod in $Mods) {
            try {
                $zipPath = Join-Path $stagingRoot "$($mod.package).zip"
                Invoke-BepInExDownload -Url $mod.download_url -DestPath $zipPath
                $extractDir = Expand-BepInExPackage -ZipPath $zipPath -DestDir (Join-Path $stagingRoot $mod.package)
                $prepared += [pscustomobject]@{ Mod = $mod; ExtractedDir = $extractDir }
            } catch {
                return [pscustomobject]@{
                    ok     = $false
                    detail = "preparation echouee pour '$($mod.slug)': $($_.Exception.Message) -- aucun fichier modifie, serveur non touche"
                }
            }
        }

        $backupNote = ""
        try {
            if (Get-GameSaveDir -Cfg $Cfg -ServerCfg $ServerCfg) {
                $saveBackup = Backup-GameSave -Cfg $Cfg -ServerCfg $ServerCfg -Kind "pre-bepinex"
                $backupNote = " (save: ${saveBackup})"
            }
        } catch {
            $backupNote = " (BACKUP DE SAVE ECHOUE: $($_.Exception.Message))"
        }

        Stop-GameServer -Cfg $Cfg -ServerCfg $ServerCfg

        try {
            $bepinexBackup = Backup-BepInExState -Cfg $Cfg -ServerCfg $ServerCfg -ServerDir $serverDir
        } catch {
            $rollbackDetail = ""
            try { Start-GameServer -ServerCfg $ServerCfg } catch {
                $rollbackDetail = " ET le redemarrage de secours a aussi echoue: $($_.Exception.Message)"
            }
            return [pscustomobject]@{
                ok     = $false
                detail = "backup de l'etat BepInEx echoue, mise a jour annulee: $($_.Exception.Message)${rollbackDetail}"
            }
        }

        try {
            foreach ($p in $prepared) {
                if ($p.Mod.target -eq "plugins" -and $p.Mod.previous_paths) {
                    Remove-BepInExPaths -ServerDir $serverDir -Paths $p.Mod.previous_paths
                }
            }
            $installed = @()
            foreach ($p in $prepared) {
                $paths = Copy-BepInExPayload -ExtractedDir $p.ExtractedDir -ServerDir $serverDir `
                    -Target $p.Mod.target -Package $p.Mod.package
                $installed += [pscustomobject]@{ slug = $p.Mod.slug; version = $p.Mod.version; paths = $paths }
            }
        } catch {
            $rollbackDetail = ""
            try {
                Restore-BepInExBackup -BackupZipPath $bepinexBackup -ServerDir $serverDir
                Start-GameServer -ServerCfg $ServerCfg
            } catch {
                $rollbackDetail = " ET le rollback a aussi echoue: $($_.Exception.Message)"
            }
            return [pscustomobject]@{
                ok     = $false
                detail = "pose des fichiers echouee: $($_.Exception.Message) -- restauration tentee${rollbackDetail}"
            }
        }

        $startedAt = (Get-Date).ToUniversalTime()
        try {
            Start-GameServer -ServerCfg $ServerCfg
        } catch {
            $rollbackDetail = ""
            try {
                Restore-BepInExBackup -BackupZipPath $bepinexBackup -ServerDir $serverDir
                Start-GameServer -ServerCfg $ServerCfg
            } catch {
                $rollbackDetail = " ET le rollback a aussi echoue: $($_.Exception.Message)"
            }
            return [pscustomobject]@{
                ok     = $false
                detail = "redemarrage echoue apres pose des mods: $($_.Exception.Message) -- restauration tentee${rollbackDetail}"
            }
        }

        $logPath = Join-Path $serverDir "BepInEx\LogOutput.log"
        $maxSeconds = 180
        $intervalSeconds = 5
        $elapsed = 0
        $status = $null
        while ($elapsed -lt $maxSeconds) {
            $status = Get-BepInExLogStatus -LogPath $logPath -MinWriteTimeUtc $startedAt
            if ($status.ChainloaderComplete) { break }
            Start-Sleep -Seconds $intervalSeconds
            $elapsed += $intervalSeconds
        }

        $expectedNames = @($Mods | Where-Object { $_.PSObject.Properties.Name -contains "expected_plugin" -and $_.expected_plugin } |
            ForEach-Object { $_.expected_plugin })
        $loadedNames = @($status.Plugins | ForEach-Object { $_.Name })
        $missing = @($expectedNames | Where-Object { $loadedNames -notcontains $_ })

        if (-not $status.ChainloaderComplete -or $missing.Count -gt 0) {
            $reason = if (-not $status.ChainloaderComplete) {
                "Chainloader non confirme apres ${maxSeconds}s"
            } else {
                "plugin(s) manquant(s) apres demarrage: $($missing -join ', ')"
            }
            $rollbackDetail = ""
            try {
                Stop-GameServer -Cfg $Cfg -ServerCfg $ServerCfg
                Restore-BepInExBackup -BackupZipPath $bepinexBackup -ServerDir $serverDir
                Start-GameServer -ServerCfg $ServerCfg
            } catch {
                $rollbackDetail = " ET le rollback a aussi echoue: $($_.Exception.Message)"
            }
            return [pscustomobject]@{
                ok     = $false
                detail = "verification post-demarrage echouee (${reason}) -- restauration tentee${rollbackDetail}"
            }
        }

        return [pscustomobject]@{
            ok                = $true
            detail            = "mise a jour reussie: $((($installed | ForEach-Object { "$($_.slug) -> $($_.version)" }) -join ', '))${backupNote}"
            bepinex_installed = $installed
        }
    } finally {
        Remove-Item -LiteralPath $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
