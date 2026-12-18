# hephaestos-agent.ps1 -- boucle principale de l'agent Hephaestos.
# Un passage = un cycle complet (etat -> kuma -> ordres -> auto-update) puis le script
# se termine ; c'est la tache planifiee (schtasks, toutes les 2 min) qui cadence les cycles.
# PS 5.1-compatible : memes pieges que hephaestos-lib.ps1 ("${Var}?..." avant un "?" litteral,
# variables non definies qui s'interpolent en vide sans erreur).

param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "hephaestos-config.json"),
    [datetime]$Now = (Get-Date),
    [string]$LogPath = "C:\hephaestos\hephaestos-agent.log",
    # Charge tout, lit la config, annonce la version et sort : aucun ordre, aucun appel reseau.
    [switch]$SelfTest
)

. (Join-Path $PSScriptRoot "hephaestos-lib.ps1")
. (Join-Path $PSScriptRoot "hephaestos-update.ps1")

# Version rapportee dans le POST /api/agent/state (agent_version) -- a incrementer a
# chaque changement de contrat/comportement observable par le backend.
$script:HephAgentVersion = "2.5.1"

function Write-HephLog {
    <#
    .SYNOPSIS
        Ajoute une ligne horodatee au fichier de log, avec rotation (tronque a 1 Mo).
    .NOTES
        Rotation simple : si le fichier existant depasse 1 Mo AVANT l'ecriture, il est
        vide avant d'ecrire la nouvelle ligne (pas d'archive, juste eviter la croissance
        indefinie sur C:\hephaestos).

        Horodatage : utilise TOUJOURS (Get-Date) au moment de l'ecriture, jamais le $Now
        fige du cycle -- un cycle long (steamcmd) doit produire des timestamps differents
        entre "cycle demarre" et "done", sinon la reconstruction de timeline en cas
        d'incident est impossible. $Now (parametre du cycle) reste reserve a la logique de
        fenetre auto_update_window.

        Masquage : tout token Kuma present dans le message ("/api/push/<token>", ex. via un
        message d'exception Send-KumaPush qui embarque l'URL complete) est remplace par
        "/api/push/***" avant l'ecriture -- le fichier de log n'est pas un secret store.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$LogPath,

        [Parameter(Mandatory)]
        [string]$Message
    )

    $dir = Split-Path -Path $LogPath -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    if (Test-Path -LiteralPath $LogPath) {
        $existing = Get-Item -LiteralPath $LogPath
        if ($existing.Length -gt 1MB) {
            Set-Content -LiteralPath $LogPath -Value "" -NoNewline
        }
    }

    $maskedMessage = $Message -replace "(/api/push/)[^?&\s]+", '$1***'
    $line = "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] $maskedMessage"
    Add-Content -LiteralPath $LogPath -Value $line
}

function Test-InAutoUpdateWindow {
    <#
    .SYNOPSIS
        Vrai si $Now (heure locale) tombe dans la fenetre auto_update_window (bornes incluses).
    #>
    param(
        $Window,

        [Parameter(Mandatory)]
        [datetime]$Now
    )

    if ($null -eq $Window) {
        return $false
    }

    $startTs = [timespan]::Parse($Window.start)
    $endTs = [timespan]::Parse($Window.end)
    $nowTs = $Now.TimeOfDay

    return ($nowTs -ge $startTs -and $nowTs -le $endTs)
}

function Set-HephOrderStatus {
    <#
    .SYNOPSIS
        POST /api/agent/orders/{id} avec status+detail, retry borne sur erreur transitoire.
        Renvoie $true si le backend a accepte le statut, $false sinon : soit l'ordre est
        deja dans un etat terminal (409 -- deja gere ailleurs, l'appelant ne doit pas
        executer l'action), soit le report a echoue definitivement (erreur loggee).
    .NOTES
        Le 409 est detecte par le CODE HTTP de l'exception (Get-HephHttpStatusCode), JAMAIS
        par un match "409" sur le message : un uuid d'ordre contenant "409" le declencherait
        a tort. Sont retentees (RetryDelaysMs.Count + 1 tentatives, 3 par defaut, backoff
        court injectable pour les tests) les erreurs sans reponse HTTP (reseau), 5xx, 408
        et 429 ; les autres 4xx sont definitives (retenter ne changerait rien).

        Avant v2.4.0 un echec de report renvoyait $true (l'appelant executait l'action sans
        que le backend le sache). Un report FINAL echoue est desormais consigne par
        l'appelant dans le journal d'idempotence pour etre re-tente sans re-execution.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [Parameter(Mandatory)]
        [string]$OrderId,

        [Parameter(Mandatory)]
        [string]$Status,

        $Detail = $null,

        $Extra = $null,

        [string]$LogPath,

        [int[]]$RetryDelaysMs = @(500, 2000)
    )

    $body = @{ status = $Status; detail = $Detail }
    if ($Extra) {
        foreach ($key in $Extra.Keys) { $body[$key] = $Extra[$key] }
    }

    $maxAttempts = @($RetryDelaysMs).Count + 1
    $lastMessage = ""
    $attemptsDone = 0
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $attemptsDone = $attempt
        try {
            Invoke-HephApi -Cfg $Cfg -Method Post -Path "/api/agent/orders/${OrderId}" -Body $body | Out-Null
            return $true
        } catch {
            $httpStatus = Get-HephHttpStatusCode -ErrorRecord $_
            if ($httpStatus -eq 409) {
                Write-HephLog -LogPath $LogPath -Message "ordre ${OrderId}: deja en etat terminal (409), ignore"
                return $false
            }
            $lastMessage = $_.Exception.Message
            $isTransient = ($null -eq $httpStatus) -or ($httpStatus -ge 500) -or ($httpStatus -eq 408) -or ($httpStatus -eq 429)
            if (-not $isTransient) { break }
            if ($attempt -lt $maxAttempts) {
                Start-Sleep -Milliseconds $RetryDelaysMs[$attempt - 1]
            }
        }
    }
    Write-HephLog -LogPath $LogPath -Message "ordre ${OrderId}: ERREUR report statut ${Status} apres ${attemptsDone} tentative(s): ${lastMessage}"
    return $false
}

# --- Journal d'idempotence des ordres (P2) -----------------------------------------------
# Un ordre "running" cote backend est re-servi a chaque cycle (jusqu'a 24 h) : sans memoire
# locale, un agent tue en plein update/restore rejouerait l'action destructive, et un report
# final perdu (backend injoignable) re-executerait un ordre pourtant termine. Le journal
# (orders-journal.json a cote de la config) consigne {id,type,state,at,detail} :
#   started -> done|failed. Ecriture atomique (tmp + Move-Item), purge a 48 h, tout echec
# d'I/O est NON FATAL (journal absent/vide/corrompu = repart a vide, jamais d'exception).
$script:HephJournalMaxAgeHours = 48
$script:HephInterruptedWindowMinutes = 15
$script:HephDestructiveOrderTypes = @("restore_save", "update", "restart", "stop")
# Ordres de lecture seule : rejouables sans danger, et leur resultat (contenu de fichiers de
# config) ne doit pas etre copie sur disque dans le journal.
$script:HephUnjournaledOrderTypes = @("list_files", "read_file")

function Get-HephJournalPath {
    <#
    .SYNOPSIS
        Chemin du journal : orders-journal.json dans le dossier du fichier de config.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ConfigPath
    )

    $dir = Split-Path -Path $ConfigPath -Parent
    if (-not $dir) { $dir = "." }
    return (Join-Path $dir "orders-journal.json")
}

function ConvertTo-HephJournalEntry {
    <#
    .SYNOPSIS
        Entree brute (PSCustomObject issu de ConvertFrom-Json, PS 5.1 compatible) -> table
        normalisee, ou $null si l'entree est inexploitable.
    #>
    param($Raw)

    if ($null -eq $Raw) { return $null }
    $names = @($Raw.PSObject.Properties.Name)
    if (($names -notcontains "id") -or ($names -notcontains "state") -or ($names -notcontains "at")) { return $null }
    if (-not $Raw.id) { return $null }
    $state = [string]$Raw.state
    if (@("started", "done", "failed") -notcontains $state) { return $null }

    # PS 7 convertit seul les chaines ISO 8601 en [datetime] ; PS 5.1 les laisse en chaine.
    $at = $null
    if ($Raw.at -is [datetime]) {
        $at = $Raw.at.ToUniversalTime()
    } else {
        try {
            $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
            $at = [datetime]::Parse([string]$Raw.at, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
        } catch {
            return $null
        }
    }

    $extra = $null
    if ($names -contains "extra" -and $null -ne $Raw.extra) {
        $extra = @{}
        foreach ($prop in $Raw.extra.PSObject.Properties) { $extra[$prop.Name] = $prop.Value }
    }
    $detail = $null
    if ($names -contains "detail" -and $null -ne $Raw.detail) { $detail = [string]$Raw.detail }
    $reported = $false
    if ($names -contains "reported" -and $null -ne $Raw.reported) { $reported = [bool]$Raw.reported }

    return @{
        id       = [string]$Raw.id
        type     = $(if ($names -contains "type") { [string]$Raw.type } else { "" })
        state    = $state
        at       = $at
        detail   = $detail
        extra    = $extra
        reported = $reported
    }
}

function Read-HephJournal {
    <#
    .SYNOPSIS
        Lit le journal : table id -> entree. Absent, vide, corrompu ou de forme inattendue :
        table vide, sans exception.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $journal = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $journal }
    $doc = $null
    try {
        $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($text)) { return $journal }
        $doc = $text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return $journal
    }
    if ($null -eq $doc -or -not (@($doc.PSObject.Properties.Name) -contains "entries")) { return $journal }

    foreach ($raw in @($doc.entries)) {
        $entry = ConvertTo-HephJournalEntry -Raw $raw
        if ($entry) { $journal[$entry.id] = $entry }
    }
    return $journal
}

function Write-HephJournal {
    <#
    .SYNOPSIS
        Ecrit le journal de facon atomique (fichier .tmp puis Move-Item) apres purge des
        entrees de plus de 48 h. Ne leve jamais : retourne $false en cas d'echec d'I/O
        (consigne dans -LogPath si fourni : un Write-Warning seul est invisible pour une
        tache planifiee).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [hashtable]$Journal,

        [datetime]$NowUtc = (Get-Date).ToUniversalTime(),

        [string]$LogPath = $null
    )

    $tmpPath = "${Path}.tmp"
    try {
        $cutoff = $NowUtc.AddHours(-$script:HephJournalMaxAgeHours)
        $items = @()
        foreach ($id in @($Journal.Keys)) {
            $entry = $Journal[$id]
            if ($entry.at -lt $cutoff) { continue }
            $record = [ordered]@{
                id       = $entry.id
                type     = $entry.type
                state    = $entry.state
                at       = $entry.at.ToUniversalTime().ToString("o")
                detail   = $entry.detail
                reported = [bool]$entry.reported
            }
            if ($null -ne $entry.extra) { $record["extra"] = $entry.extra }
            $items += $record
        }
        $json = @{ entries = @($items) } | ConvertTo-Json -Depth 8

        $dir = Split-Path -Path $Path -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Set-Content -LiteralPath $tmpPath -Value $json -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $tmpPath -Destination $Path -Force -ErrorAction Stop
        return $true
    } catch {
        $message = "Write-HephJournal: ecriture du journal impossible (${Path}): $($_.Exception.Message)"
        Write-Warning $message
        if ($LogPath) {
            try { Write-HephLog -LogPath $LogPath -Message $message } catch { }
        }
        Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        return $false
    }
}

function Set-HephJournalEntry {
    <#
    .SYNOPSIS
        Cree/met a jour l'entree d'un ordre (lecture-modification-ecriture du fichier).
        'at' = instant du demarrage : fixe a l'etat started, conserve aux etats finaux.
        Retourne $true si le journal a ete ecrit, $false sinon (echec consigne dans -LogPath).
    #>
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Id,
        [Parameter(Mandatory)] [string]$Type,
        [Parameter(Mandatory)] [ValidateSet("started", "done", "failed")] [string]$State,
        $Detail = $null,
        $Extra = $null,
        [datetime]$NowUtc = (Get-Date).ToUniversalTime(),
        [string]$LogPath = $null
    )

    $journal = Read-HephJournal -Path $Path
    $at = $NowUtc
    if ($State -ne "started" -and $journal.ContainsKey($Id)) { $at = $journal[$Id].at }
    $detailText = $null
    if ($null -ne $Detail) { $detailText = [string]$Detail }
    $journal[$Id] = @{
        id       = $Id
        type     = $Type
        state    = $State
        at       = $at
        detail   = $detailText
        extra    = $Extra
        reported = $false
    }
    return (Write-HephJournal -Path $Path -Journal $journal -NowUtc $NowUtc -LogPath $LogPath)
}

function Set-HephJournalReported {
    <#
    .SYNOPSIS
        Marque l'entree comme "statut final accepte par le backend".
    #>
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Id,
        [string]$LogPath = $null
    )

    $journal = Read-HephJournal -Path $Path
    if (-not $journal.ContainsKey($Id)) { return }
    $journal[$Id].reported = $true
    Write-HephJournal -Path $Path -Journal $journal -LogPath $LogPath | Out-Null
}

function Remove-HephJournalEntry {
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Id
    )

    $journal = Read-HephJournal -Path $Path
    if (-not $journal.ContainsKey($Id)) { return }
    $journal.Remove($Id)
    Write-HephJournal -Path $Path -Journal $journal | Out-Null
}

function Enter-HephOrder {
    <#
    .SYNOPSIS
        Decide si un ordre doit etre EXECUTE (retourne $true) apres consultation du journal,
        et passe l'ordre en "running" cote backend.
    .NOTES
        - id deja termine (done/failed) dans le journal : pas de re-execution, le statut
          final stocke est re-reporte (rattrape un report final perdu).
        - id "started" sans fin, type destructif, demarre il y a moins de 15 min : l'agent a
          ete interrompu en plein ordre ; on ne le rejoue PAS, on le reporte failed
          ("interrompu, non rejoue") -- sinon il resterait running jusqu'a 24 h.
        - sinon : entree "started" ecrite AVANT l'execution, puis POST running. Si ce POST
          est refuse (409) ou echoue, l'entree est retiree (rien n'a ete execute).
        Retourne $false = ordre deja traite ici, l'appelant ne doit rien executer.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $Order,
        [Parameter(Mandatory)] [string]$JournalPath,
        [Parameter(Mandatory)] [string]$LogPath
    )

    $orderId = [string]$Order.id
    $orderType = [string]$Order.type
    $journaled = ($script:HephUnjournaledOrderTypes -notcontains $orderType)

    if ($journaled) {
        $journal = Read-HephJournal -Path $JournalPath
        if ($journal.ContainsKey($orderId)) {
            $entry = $journal[$orderId]
            if ($entry.state -eq "done" -or $entry.state -eq "failed") {
                Write-HephLog -LogPath $LogPath -Message "ordre ${orderId} [${orderType}]: deja $($entry.state) dans le journal, non rejoue, statut final re-reporte"
                $reported = Set-HephOrderStatus -Cfg $Cfg -OrderId $orderId -Status $entry.state -Detail $entry.detail -Extra $entry.extra -LogPath $LogPath
                if ($reported) { Set-HephJournalReported -Path $JournalPath -Id $orderId }
                return $false
            }
            $ageMinutes = ((Get-Date).ToUniversalTime() - $entry.at).TotalMinutes
            if ($entry.state -eq "started" -and ($script:HephDestructiveOrderTypes -contains $orderType) -and
                $ageMinutes -lt $script:HephInterruptedWindowMinutes) {
                $detail = "interrompu, non rejoue (ordre ${orderType} demarre a $($entry.at.ToString('u')) sans fin enregistree : agent interrompu en cours d'execution)"
                Write-HephLog -LogPath $LogPath -Message "ordre ${orderId} [${orderType}]: ${detail}"
                Set-HephJournalEntry -Path $JournalPath -Id $orderId -Type $orderType -State "failed" -Detail $detail -LogPath $LogPath | Out-Null
                $reported = Set-HephOrderStatus -Cfg $Cfg -OrderId $orderId -Status "failed" -Detail $detail -LogPath $LogPath
                if ($reported) { Set-HephJournalReported -Path $JournalPath -Id $orderId }
                return $false
            }
        }
        $startedWritten = Set-HephJournalEntry -Path $JournalPath -Id $orderId -Type $orderType -State "started" -LogPath $LogPath
        if (-not $startedWritten) {
            # Sans entree "started", un crash en plein ordre le ferait rejouer : pour un ordre
            # destructif on refuse de l'executer ; sinon on poursuit (rejouable sans danger).
            if ($script:HephDestructiveOrderTypes -contains $orderType) {
                $detail = "journal d'idempotence indisponible, ordre destructif non execute"
                Write-HephLog -LogPath $LogPath -Message "ordre ${orderId} [${orderType}]: ${detail}"
                Set-HephOrderStatus -Cfg $Cfg -OrderId $orderId -Status "failed" -Detail $detail -LogPath $LogPath | Out-Null
                return $false
            }
            Write-HephLog -LogPath $LogPath -Message "ordre ${orderId} [${orderType}]: journal d'idempotence indisponible, ordre non destructif execute quand meme"
        }
    }

    $proceed = Set-HephOrderStatus -Cfg $Cfg -OrderId $orderId -Status "running" -LogPath $LogPath
    if (-not $proceed -and $journaled) {
        Remove-HephJournalEntry -Path $JournalPath -Id $orderId
    }
    return $proceed
}

function Complete-HephOrder {
    <#
    .SYNOPSIS
        Consigne le resultat final dans le journal AVANT de le reporter au backend, puis
        marque l'entree "reported" si le backend l'a accepte. Un report echoue laisse donc une
        entree done/failed non reportee : au cycle suivant l'ordre (toujours running cote
        backend) est re-reporte par Enter-HephOrder, sans re-execution. Retourne le statut.
    #>
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] $Order,
        [Parameter(Mandatory)] $Result,
        $Extra = $null,
        [Parameter(Mandatory)] [string]$JournalPath,
        [Parameter(Mandatory)] [string]$LogPath
    )

    $orderId = [string]$Order.id
    $orderType = [string]$Order.type
    $finalStatus = if ($Result.ok) { "done" } else { "failed" }
    $journaled = ($script:HephUnjournaledOrderTypes -notcontains $orderType)

    if ($journaled) {
        Set-HephJournalEntry -Path $JournalPath -Id $orderId -Type $orderType -State $finalStatus -Detail $Result.detail -Extra $Extra -LogPath $LogPath | Out-Null
    }
    $reported = Set-HephOrderStatus -Cfg $Cfg -OrderId $orderId -Status $finalStatus -Detail $Result.detail -Extra $Extra -LogPath $LogPath
    if ($reported -and $journaled) {
        Set-HephJournalReported -Path $JournalPath -Id $orderId
    }
    if (-not $reported) {
        Write-HephLog -LogPath $LogPath -Message "ordre ${orderId}: statut final ${finalStatus} non accepte par le backend, sera re-reporte au prochain cycle (sans re-execution)"
    }
    return $finalStatus
}

function Send-HephStateReport {
    <#
    .SYNOPSIS
        Collecte l'etat de tous les serveurs (buildid, process, joueurs, mods, metriques)
        et le POST sur /api/agent/state. Renvoie les buildids locaux et comptages joueurs
        pour reutilisation (pushes kuma, auto-update).
    .NOTES
        Appelee en debut de cycle ET apres chaque ordre execute : l'UI reflete le
        resultat reel d'un restart/update en quelques secondes au lieu d'attendre le
        tick planifie suivant (jusqu'a 2 min de retour perime).
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [string]$LogPath = "C:\hephaestos\hephaestos-agent.log"
    )

    $localBuildIds = @{}
    $playerCounts = @{}
    $stateReport = @{}

    foreach ($serverCfg in $Cfg.servers) {
        try {
            $buildid = $null
            try {
                $manifestPath = Get-ManifestPath -SteamRoot $Cfg.steamcmd_root -AppId $serverCfg.appid
                $buildid = Get-LocalBuildId -ManifestPath $manifestPath
            } catch {
                Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] buildid local indisponible: $($_.Exception.Message)"
            }
            $localBuildIds[$serverCfg.name] = $buildid

            $proc = Get-Process -Name $serverCfg.process -ErrorAction SilentlyContinue
            $processUp = [bool]$proc

            $rconInfo = $null
            $processCpuPercent = $null
            $processMemMb = $null
            if ($processUp) {
                try {
                    $rconInfo = Get-ServerRconInfo -Cfg $Cfg -ServerCfg $serverCfg
                } catch {
                    Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] RCON Info echoue: $($_.Exception.Message)"
                }
                try {
                    $metrics = Get-ProcessMetrics -ProcessName $serverCfg.process
                    $processCpuPercent = $metrics.CpuPercent
                    $processMemMb = $metrics.MemMb
                } catch {
                    Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] metriques process echouees: $($_.Exception.Message)"
                }
            }

            $players = $null
            $playersList = $null
            if ($serverCfg.PSObject.Properties.Name -contains "rcon" -and $serverCfg.rcon) {
                try {
                    $result = Get-PalworldPlayers -Cfg $Cfg -ServerCfg $serverCfg
                    $players = $result.Count
                    if ($null -ne $result.Count) {
                        $playersList = @($result.Players | ForEach-Object {
                            @{ id = $_.playeruid; name = $_.name; steamid = $_.steamid }
                        })
                    }
                } catch {
                    Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] comptage joueurs echoue: $($_.Exception.Message)"
                }
            } elseif ($serverCfg.PSObject.Properties.Name -contains "windrose_plus" -and $serverCfg.windrose_plus) {
                try {
                    $result = Get-WindrosePlayers -Cfg $Cfg -ServerCfg $serverCfg
                    $players = $result.Count
                    if ($null -ne $result.Count) {
                        $playersList = @($result.Players | ForEach-Object {
                            @{ id = $_.session_id; name = $_.name; steamid = $_.steamid }
                        })
                    }
                } catch {
                    Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] comptage joueurs echoue: $($_.Exception.Message)"
                }
            } elseif ($serverCfg.PSObject.Properties.Name -contains "console_log_path" -and $serverCfg.console_log_path) {
                # Repli pour les jeux sans RCON ni A2S exploitable (ex. Valheim, verifie
                # le 09/09/2026 -- Get-A2sPlayerCount timeout meme en local) : rcon_info
                # + comptage tires du meme log console redirige, un seul appel pour les
                # deux. Bug reel corrige le 18/09/2026 : $players pilotait sur Count
                # (noms distincts vus depuis le demarrage, cumulatif, ne descend
                # JAMAIS) -- affichait encore 4 joueurs alors que plus personne n'etait
                # connecte. LiveCount (dernier "now N player(s)" du moteur, cf. doc
                # Get-ValheimLogInfo) reflete l'etat reel. La liste nominative reste
                # basee sur les noms cumulatifs vus (pas de tracking live par nom
                # disponible dans ce log) mais est videe si LiveCount=0 pour eviter
                # d'afficher des noms alors que le compteur affiche zero.
                if ($processUp) {
                    try {
                        $logInfo = Get-ValheimLogInfo -LogPath ([string]$serverCfg.console_log_path)
                        if (-not $rconInfo) { $rconInfo = $logInfo.Info }
                        $players = $logInfo.LiveCount
                        if ($null -ne $logInfo.LiveCount -and $logInfo.LiveCount -gt 0) {
                            $playersList = @($logInfo.SteamIds | ForEach-Object {
                                @{ id = $_; name = $_; steamid = $_ }
                            })
                        }
                    } catch {
                        Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] lecture log console echouee: $($_.Exception.Message)"
                    }
                }
            } elseif ($serverCfg.PSObject.Properties.Name -contains "query_port" -and $serverCfg.query_port) {
                # A2S_INFO (jeux Source query) : compte seul, pas de liste nominative.
                # Ne compte que si le process est up (requete UDP inutile sinon).
                if ($processUp) {
                    try {
                        $players = Get-A2sPlayerCount -HostName "127.0.0.1" -Port ([int]$serverCfg.query_port)
                    } catch {
                        Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] comptage A2S echoue: $($_.Exception.Message)"
                    }
                }
            }
            # Liste VIDE explicite (et non $null) quand on SAIT qu'il n'y a personne : comptage
            # connu a 0, ou process arrete. Le backend lit $null comme "inconnu" et garderait
            # une liste perimee affichee.
            if ($null -eq $playersList) {
                if (-not $processUp -or ($null -ne $players -and $players -eq 0)) {
                    $playersList = @()
                }
            }
            $playerCounts[$serverCfg.name] = $players

            $saveBackups = $null
            try {
                if (Get-GameSaveDir -Cfg $Cfg -ServerCfg $serverCfg) {
                    $saveBackups = @(Get-GameSaveBackups -Cfg $Cfg -ServerCfg $serverCfg)
                }
            } catch {
                Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] liste des backups echouee: $($_.Exception.Message)"
            }

            $installedModIds = $null
            $processStartedAt = $null
            if ($serverCfg.PSObject.Properties.Name -contains "workshop_appid" -and $serverCfg.workshop_appid) {
                try {
                    $installedModIds = @(Get-InstalledWorkshopMods -Cfg $Cfg -ServerCfg $serverCfg)
                } catch {
                    Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] liste des mods echouee: $($_.Exception.Message)"
                }
            }
            if ($proc) {
                # ToUniversalTime() obligatoire : StartTime est en heure LOCALE Windows
                # (la machine est en UTC+2 l'ete) alors que le backend compare mods_changed_at
                # en UTC (isoformat Python) -- une comparaison de chaines ISO8601 avec des
                # offsets differents n'est pas fiable lexicographiquement, d'ou ce piege.
                $processStartedAt = $proc.StartTime.ToUniversalTime().ToString("o")
            }

            $stateReport[$serverCfg.name] = @{
                buildid             = $buildid
                process_up          = $processUp
                players             = $players
                players_list        = $playersList
                installed_mod_ids   = $installedModIds
                save_backups        = $saveBackups
                process_started_at  = $processStartedAt
                rcon_info           = $rconInfo
                process_cpu_percent = $processCpuPercent
                process_mem_mb      = $processMemMb
            }
        } catch {
            Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] ERREUR etat: $($_.Exception.Message)"
        }
    }

    try {
        $body = @{
            servers          = $stateReport
            agent_version    = $script:HephAgentVersion
            config_servers   = @($Cfg.servers)
            discovered_games = @(Get-DiscoveredGames -Cfg $Cfg)
        }
        if ($Cfg.PSObject.Properties.Name -contains "backend_config_hash") {
            $body.config_hash = $Cfg.backend_config_hash
        }
        Invoke-HephApi -Cfg $Cfg -Method Post -Path "/api/agent/state" -Body $body | Out-Null
    } catch {
        Write-HephLog -LogPath $LogPath -Message "ERREUR POST /api/agent/state: $($_.Exception.Message)"
    }

    return @{ LocalBuildIds = $localBuildIds; PlayerCounts = $playerCounts }
}

function Invoke-HephAgentCycle {
    <#
    .SYNOPSIS
        Un cycle complet de l'agent : etat, kuma, drainage des ordres, auto-update.
    .NOTES
        Toute erreur sur un serveur est capturee localement (try/catch) et n'empeche pas
        le traitement des autres serveurs ni la suite du cycle -- verification qui peut
        echouer plutot qu'un crash silencieux du script planifie.

        -LockPath (optionnel) : chemin du verrou pose par Invoke-HephAgentCycleLocked,
        rafraichi avant chaque ordre pendant le drainage. Sans ce touch, une file de
        plusieurs updates depasserait les 10 min d'age max du verrou et le tick planifie
        suivant le volerait -- relançant steamcmd EN PARALLELE sur le meme serveur,
        exactement l'incident que le verrou existe pour eviter.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [datetime]$Now = (Get-Date),

        [string]$LogPath = "C:\hephaestos\hephaestos-agent.log",

        [string]$LockPath = $null,

        # Chemin du fichier de config sur disque -- necessaire pour persister la config
        # serveurs poussee par le backend (Update-HephServersFromBackend, plus bas dans ce
        # cycle). Defaut aligne sur celui du script pour un appel direct hors tests.
        [string]$ConfigPath = (Join-Path $PSScriptRoot "hephaestos-config.json"),

        # Activation reactive (long-poll) : au lieu de terminer le cycle des la file
        # videe, on continue d'interroger le backend avec ?wait pendant cette fenetre
        # (secondes, horloge murale). Un ordre cree par un clic admin est alors pris en
        # ~1s au lieu d'attendre le prochain tick planifie (2 min). 0 = desactive
        # (drainage historique : GET nu, fin des que la file est vide) -- defaut des
        # tests ; l'entrypoint reel passe LongPollWindowSeconds > 0. La fenetre doit
        # rester sous l'intervalle du tick planifie (2 min) : IgnoreNew empeche le
        # chevauchement, le tick suivant reprend a la fin de la fenetre.
        [int]$LongPollWindowSeconds = 0,

        # Duree d'attente serveur par requete long-poll (l'agent enchaine plusieurs
        # requetes courtes dans la fenetre : plus robuste aux coupures qu'une seule
        # longue). Le backend borne cette valeur de son cote.
        [int]$LongPollWaitSeconds = 30,

        # Journal d'idempotence des ordres (P2). Defaut : orders-journal.json a cote de
        # ConfigPath.
        [string]$JournalPath = $null
    )

    Write-HephLog -LogPath $LogPath -Message "=== cycle demarre ==="

    $journalPath = $JournalPath
    if (-not $journalPath) { $journalPath = Get-HephJournalPath -ConfigPath $ConfigPath }
    # Verrou transmis aux fonctions qui l'acceptent (Stop-GameServer rafraichit le verrou
    # pendant son decompte) ; vide si le cycle tourne sans verrou (tests, appel direct).
    $lockArgs = @{}
    if ($LockPath) { $lockArgs.LockPath = $LockPath }

    $state = Send-HephStateReport -Cfg $Cfg -LogPath $LogPath
    $localBuildIds = $state.LocalBuildIds

    if ($Cfg.kuma_agent_push) {
        try {
            Send-KumaPush -PushUrl $Cfg.kuma_agent_push -Status "up" | Out-Null
        } catch {
            Write-HephLog -LogPath $LogPath -Message "ERREUR push kuma_agent_push: $($_.Exception.Message)"
        }
    }

    foreach ($serverCfg in $Cfg.servers) {
        try {
            $public = $null
            try {
                $public = Get-PublicBuildId -AppId $serverCfg.appid
            } catch {
                Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] buildid public indisponible: $($_.Exception.Message)"
            }

            if ($serverCfg.PSObject.Properties.Name -contains "kuma_maj_push" -and $serverCfg.kuma_maj_push) {
                $local = $localBuildIds[$serverCfg.name]
                if ($local -and $public) {
                    if ($local -eq $public) {
                        Send-KumaPush -PushUrl $serverCfg.kuma_maj_push -Status "up" -Msg "A_jour (build ${local})" | Out-Null
                    } else {
                        Send-KumaPush -PushUrl $serverCfg.kuma_maj_push -Status "down" -Msg "MAJ_dispo build ${local} -> ${public}" | Out-Null
                    }
                }
            }
        } catch {
            Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] ERREUR push kuma_maj_push: $($_.Exception.Message)"
        }
    }

    # Drainage sequentiel de la file d'ordres : ordre termine -> re-GET immediat ->
    # ordre suivant, sans attendre le tick planifie de 2 min entre chaque ordre.
    # Le re-GET a chaque iteration honore les annulations survenues entre-temps.
    # Un id n'est tente qu'UNE fois par cycle ($attemptedOrderIds) : un echec de report
    # de statut laisse l'ordre pending, et sans ce garde-fou la boucle le retenterait
    # immediatement a l'infini -- la cadence 2 min throttlait naturellement l'ancien
    # code mono-ordre. Plafond dur en ceinture-bretelles.
    $attemptedOrderIds = @{}
    $longPollDeadline = (Get-Date).AddSeconds($LongPollWindowSeconds)
    # Garde dure anti-boucle-serree (backend qui repondrait immediatement en continu,
    # ex. file d'ordres deja tentes ce cycle) : plafond tres au-dessus du regime nominal
    # ou chaque requete vide bloque jusqu'a LongPollWaitSeconds cote serveur.
    $maxIterations = 1000
    for ($iteration = 0; $iteration -lt $maxIterations; $iteration++) {
        # Temps restant dans la fenetre long-poll. En mode drainage pur
        # (LongPollWindowSeconds=0) waitSec reste 0 : GET nu, aucune attente serveur.
        $remainingSeconds = [int][Math]::Ceiling(($longPollDeadline - (Get-Date)).TotalSeconds)
        if ($LongPollWindowSeconds -gt 0 -and $remainingSeconds -le 0) { break }
        $waitSec = if ($LongPollWindowSeconds -gt 0) {
            [Math]::Min($LongPollWaitSeconds, [Math]::Max(1, $remainingSeconds))
        } else { 0 }

        $orders = @()
        try {
            # ?wait=<sec> (long-poll) uniquement s'il est actif : le backend garde alors
            # la requete ouverte tant que la file est vide (jusqu'a waitSec) et repond
            # des qu'un ordre existe. Path nu si waitSec=0 -> retro-compatible. Timeout
            # client > waitSec (marge reseau) pour ne pas couper l'attente serveur.
            $ordersPath = if ($waitSec -gt 0) { "/api/agent/orders?wait=$waitSec" } else { "/api/agent/orders" }
            $ordersResp = Invoke-HephApi -Cfg $Cfg -Method Get -Path $ordersPath -TimeoutSec ($waitSec + 15)
            $orders = @($ordersResp.orders)
        } catch {
            Write-HephLog -LogPath $LogPath -Message "ERREUR GET /api/agent/orders: $($_.Exception.Message)"
            break
        }

        # Le POST /api/agent/state (Send-HephStateReport, debut de cycle et apres chaque
        # ordre) precede TOUJOURS ce GET /api/agent/orders : le backend est ainsi enrichi
        # du snapshot avant de servir sa config -- invariant d'ordre du cycle, a ne pas
        # inverser. Applique separement du GET (try/catch propre, non bloquant pour le
        # drainage) : un echec d'ecriture de config ne doit pas faire perdre les ordres
        # deja recus dans $ordersResp. $ordersResp.config peut etre absent du mock
        # historique (orders = @($null) sans cle "config") : sous Set-StrictMode, un acces
        # direct a une propriete absente d'un pscustomobject leve une exception, d'ou la
        # garde PSObject.Properties.Name ci-dessous plutot qu'un acces nu.
        try {
            $backendConfig = $null
            if ($ordersResp.PSObject.Properties.Name -contains "config") {
                $backendConfig = $ordersResp.config
            }
            $Cfg = Update-HephServersFromBackend -Cfg $Cfg -ConfigPath $ConfigPath -BackendConfig $backendConfig -LogPath $LogPath
        } catch {
            Write-HephLog -LogPath $LogPath -Message "ERREUR application config backend: $($_.Exception.Message)"
        }

        $order = $orders |
            Where-Object { $_ -and $_.id -and -not $attemptedOrderIds.ContainsKey([string]$_.id) } |
            Select-Object -First 1
        if (-not $order) {
            # Aucun ordre a traiter. Sans long-poll : fin du drainage (historique).
            # Avec long-poll : reboucler jusqu'a la deadline -- si la file etait vide, le
            # serveur a deja consomme le temps d'attente ; si elle ne contenait que des
            # ordres deja tentes ce cycle (report de statut echoue), temporiser pour ne
            # pas boucler serre (le serveur, lui, a repondu immediatement, file non vide).
            if ($LongPollWindowSeconds -le 0) { break }
            if (@($orders).Count -gt 0) { Start-Sleep -Seconds ([Math]::Max(1, $waitSec)) }
            continue
        }
        $attemptedOrderIds[[string]$order.id] = $true

        if ($LockPath) {
            # Rafraichit le verrou avant chaque ordre : une file de plusieurs updates
            # depasserait sinon l'age max du verrou (10 min) et le tick suivant le
            # volerait en plein steamcmd.
            Set-Content -LiteralPath $LockPath -Value (Get-Date).ToString("o") -Force
        }

        # Ordres de deploiement : auto-porteurs (tout le contexte dans le payload),
        # traites AVANT le lookup Cfg.servers -- un serveur en installing/awaiting_setup
        # n'est pas encore dans la config poussee (seuls les "active" le sont).
        $deployTypes = @("install_game", "scan_exe", "setup_server", "update_agent")
        if ($order.type -in $deployTypes) {
            try {
                $proceed = Enter-HephOrder -Cfg $Cfg -Order $order -JournalPath $journalPath -LogPath $LogPath
                if ($proceed) {
                    $result = $null
                    try {
                        switch ($order.type) {
                            "install_game" { $result = Invoke-InstallGame -Cfg $Cfg -AppId ([int]$order.appid) }
                            "scan_exe"     { $result = Invoke-ScanExe -Cfg $Cfg -AppId ([int]$order.appid) }
                            "setup_server" { $result = Invoke-SetupServer -Cfg $Cfg -Order $order }
                            "update_agent" {
                                $result = Update-HephAgent -Cfg $Cfg -InstallDir $PSScriptRoot -ConfigPath $ConfigPath `
                                    -CurrentVersion $script:HephAgentVersion
                            }
                        }
                    } catch {
                        $result = [pscustomobject]@{ ok = $false; detail = "exception: $($_.Exception.Message)" }
                    }
                    $extra = $null
                    if ($result.PSObject.Properties.Name -contains "exe_candidates" -and $result.exe_candidates) {
                        $extra = @{ exe_candidates = @($result.exe_candidates) }
                    }
                    $finalStatus = Complete-HephOrder -Cfg $Cfg -Order $order -Result $result -Extra $extra -JournalPath $journalPath -LogPath $LogPath
                    Write-HephLog -LogPath $LogPath -Message "ordre $($order.id) [$($order.type)/$($order.server)]: ${finalStatus} -- $($result.detail)"
                }
            } catch {
                Write-HephLog -LogPath $LogPath -Message "ordre $($order.id): ERREUR traitement: $($_.Exception.Message)"
            }
            Send-HephStateReport -Cfg $Cfg -LogPath $LogPath | Out-Null
            continue
        }

        $serverCfg = $Cfg.servers | Where-Object { $_.name -eq $order.server } | Select-Object -First 1

        if (-not $serverCfg) {
            Write-HephLog -LogPath $LogPath -Message "ordre $($order.id): serveur '$($order.server)' inconnu de la config, ignore"
            continue
        }

        try {
            $proceed = Enter-HephOrder -Cfg $Cfg -Order $order -JournalPath $journalPath -LogPath $LogPath

            if ($proceed) {
                $result = $null
                try {
                    switch ($order.type) {
                        "update" { $result = Update-GameServer -Cfg $Cfg -ServerCfg $serverCfg @lockArgs }
                        "restart" {
                            $note = Restart-GameServer -Cfg $Cfg -ServerCfg $serverCfg @lockArgs
                            $result = [pscustomobject]@{ ok = $true; detail = "redemarrage effectue${note}" }
                        }
                        "start" {
                            Start-GameServer -ServerCfg $serverCfg
                            $result = [pscustomobject]@{ ok = $true; detail = "demarrage effectue" }
                        }
                        "stop" {
                            Stop-GameServer -Cfg $Cfg -ServerCfg $serverCfg -Reason "Arret" @lockArgs
                            $result = [pscustomobject]@{ ok = $true; detail = "arret effectue$(Get-HephStopNote)" }
                        }
                        "install_mod" {
                            Install-WorkshopMod -Cfg $Cfg -ServerCfg $serverCfg -WorkshopId $order.workshop_id
                            $result = [pscustomobject]@{ ok = $true; detail = "mod $($order.workshop_id) installe" }
                        }
                        "remove_mod" {
                            Remove-WorkshopMod -Cfg $Cfg -ServerCfg $serverCfg -WorkshopId $order.workshop_id
                            $result = [pscustomobject]@{ ok = $true; detail = "mod $($order.workshop_id) retire" }
                        }
                        "backup" {
                            # Flush RCON best-effort avant le zip d'un serveur qui tourne
                            # (Palworld ecrit sa save periodiquement, on fige l'etat courant).
                            if ($serverCfg.PSObject.Properties.Name -contains "rcon" -and $serverCfg.rcon -and
                                (Get-Process -Name $serverCfg.process -ErrorAction SilentlyContinue)) {
                                try {
                                    $installDir = Get-ServerInstallDir -SteamRoot $Cfg.steamcmd_root -AppId $serverCfg.appid
                                    $settingsIni = Join-Path $installDir "Pal\Saved\Config\WindowsServer\PalWorldSettings.ini"
                                    $password = Get-PalworldAdminPassword -SettingsIni $settingsIni
                                    Invoke-Rcon -RconHost $serverCfg.rcon.host -Port $serverCfg.rcon.port -Password $password -Command "Save" | Out-Null
                                    Start-Sleep -Seconds 3
                                } catch {
                                    Write-HephLog -LogPath $LogPath -Message "[$($serverCfg.name)] Save RCON pre-backup echoue (backup quand meme): $($_.Exception.Message)"
                                }
                            }
                            $file = Backup-GameSave -Cfg $Cfg -ServerCfg $serverCfg -Kind "manual"
                            $result = [pscustomobject]@{ ok = $true; detail = "backup ${file} cree" }
                        }
                        "restore_save" {
                            $detail = Restore-GameSave -Cfg $Cfg -ServerCfg $serverCfg -BackupFile $order.backup_file @lockArgs
                            $result = [pscustomobject]@{ ok = $true; detail = $detail }
                        }
                        "list_files" {
                            $result = Invoke-ListFiles -Cfg $Cfg -ServerCfg $serverCfg -Root $order.root
                        }
                        "read_file" {
                            $result = Invoke-ReadFile -Cfg $Cfg -ServerCfg $serverCfg -Root $order.root -Path $order.path
                        }
                        "write_file" {
                            $result = Invoke-WriteFile -Cfg $Cfg -ServerCfg $serverCfg -Root $order.root `
                                -Path $order.path -ContentB64 $order.content_b64 -ExpectedSha256 $order.expected_sha256
                        }
                        "update_bepinex_mods" {
                            $result = Update-BepInExMods -Cfg $Cfg -ServerCfg $serverCfg -Mods $order.mods
                        }
                        default {
                            $result = [pscustomobject]@{ ok = $false; detail = "type d'ordre inconnu: $($order.type)" }
                        }
                    }
                } catch {
                    $result = [pscustomobject]@{ ok = $false; detail = "exception: $($_.Exception.Message)" }
                }

                $extra = $null
                if ($order.type -eq "list_files" -and $result.PSObject.Properties.Name -contains "files") {
                    $extra = @{ files = @($result.files) }
                } elseif ($order.type -eq "read_file" -and $result.PSObject.Properties.Name -contains "content_b64") {
                    $extra = @{ content_b64 = $result.content_b64; sha256 = $result.sha256 }
                } elseif ($order.type -eq "update_bepinex_mods" -and $result.PSObject.Properties.Name -contains "bepinex_installed") {
                    $extra = @{ bepinex_installed = @($result.bepinex_installed | ForEach-Object {
                        @{ slug = $_.slug; version = $_.version; paths = @($_.paths) }
                    }) }
                }
                $finalStatus = Complete-HephOrder -Cfg $Cfg -Order $order -Result $result -Extra $extra -JournalPath $journalPath -LogPath $LogPath
                Write-HephLog -LogPath $LogPath -Message "ordre $($order.id) [$($order.type)/$($serverCfg.name)]: ${finalStatus} -- $($result.detail)"
            }
        } catch {
            Write-HephLog -LogPath $LogPath -Message "ordre $($order.id): ERREUR traitement: $($_.Exception.Message)"
        }

        # Re-rapport d'etat immediat : l'UI voit le resultat reel de l'ordre en
        # secondes au lieu d'attendre le tick planifie suivant.
        Send-HephStateReport -Cfg $Cfg -LogPath $LogPath | Out-Null
    }

    # Decision d'auto-update jeu rapatriee cote backend (app/game_updates.py,
    # 17/07/2026) : le backend cree desormais un ordre "update" quand il juge
    # eligible (buildid diff, 0 joueur, cooldown), et cet ordre est draine comme
    # n'importe quel ordre manuel par la boucle ci-dessus. Get-PublicBuildId reste
    # utilise plus haut pour le push Kuma MAJ (kuma_maj_push) ; auto_update_window/
    # Test-InAutoUpdateWindow restent pour le backup quotidien ci-dessous.

    # Backup quotidien des saves pendant la fenetre d'auto-update : au plus un par
    # 20h par serveur (les cycles de 2 min repassent plusieurs fois dans la fenetre).
    if (Test-InAutoUpdateWindow -Window $Cfg.auto_update_window -Now $Now) {
        foreach ($serverCfg in $Cfg.servers) {
            try {
                $saveDir = Get-GameSaveDir -Cfg $Cfg -ServerCfg $serverCfg
                if (-not $saveDir -or -not (Test-Path -LiteralPath $saveDir)) {
                    continue
                }
                $backups = @(Get-GameSaveBackups -Cfg $Cfg -ServerCfg $serverCfg)
                $needDaily = $true
                if ($backups.Count -gt 0) {
                    $newest = ([datetime]::Parse($backups[0].created)).ToUniversalTime()
                    if (((Get-Date).ToUniversalTime() - $newest).TotalHours -lt 20) {
                        $needDaily = $false
                    }
                }
                if ($needDaily) {
                    $file = Backup-GameSave -Cfg $Cfg -ServerCfg $serverCfg -Kind "daily"
                    Write-HephLog -LogPath $LogPath -Message "[BACKUP] [$($serverCfg.name)] backup quotidien ${file}"
                }
            } catch {
                Write-HephLog -LogPath $LogPath -Message "[BACKUP] [$($serverCfg.name)] ERREUR backup quotidien: $($_.Exception.Message)"
            }
        }
    }

    Write-HephLog -LogPath $LogPath -Message "=== cycle termine ==="
}

function Test-HephLockFree {
    <#
    .SYNOPSIS
        Vrai si le fichier de verrou est absent, ou present mais plus vieux que MaxAgeMinutes.
    .NOTES
        Se base sur LastWriteTime plutot que sur un contenu horodate a parser -- le seul
        contenu du fichier sert de trace pour le diagnostic humain, pas de source de verite.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$LockPath,

        [int]$MaxAgeMinutes = 10,

        [datetime]$Now = (Get-Date)
    )

    if (-not (Test-Path -LiteralPath $LockPath)) {
        return $true
    }

    $age = $Now - (Get-Item -LiteralPath $LockPath).LastWriteTime
    return ($age.TotalMinutes -ge $MaxAgeMinutes)
}

function Test-SteamcmdRunning {
    <#
    .SYNOPSIS
        Vrai si un process steamcmd tourne actuellement sur la machine.
    .NOTES
        Sert a distinguer "cycle mort" (crash agent, verrou orphelin) de "cycle lent"
        (grosse MAJ steamcmd qui depasse l'age max du verrou) avant de voler un verrou
        perime. Fonction separee pour etre mockable dans les tests Pester.
    #>
    return [bool](Get-Process -Name "steamcmd" -ErrorAction SilentlyContinue)
}

function Invoke-HephAgentCycleLocked {
    <#
    .SYNOPSIS
        Enrobe Invoke-HephAgentCycle d'un verrou fichier local anti-recouvrement.
    .NOTES
        Incident evite : la tache planifiee relance le script toutes les 2 min ; un
        Update-GameServer (steamcmd) dure souvent plus longtemps. Sans verrou, un second
        cycle recupererait le meme ordre "running" (pending_orders() renvoie aussi les
        ordres running, et running->running n'est pas un 409) et relancerait
        Update-GameServer EN PARALLELE sur le meme serveur (stop/start/steamcmd concurrents).

        Verrou fichier simple (pas de Mutex .NET global) : suffisant pour une tache
        planifiee mono-machine. Age max par defaut 10 min : largement au-dessus du cycle de
        2 min, en dessous d'une mise a jour qui trainerait anormalement (auquel cas le
        cycle suivant reprend la main plutot que de rester bloque indefiniment sur un
        verrou orphelin, ex. crash du process agent en plein cycle).

        Si le verrou est present et recent : on ne touche NI aux ordres NI a l'etat -- le
        skip est total, pas partiel.

        Le verrou est supprime dans un `finally` : garanti meme si Invoke-HephAgentCycle
        leve une exception non geree (ex. Write-HephLog qui echoue) -- l'exception continue
        de se propager APRES le nettoyage, elle n'est pas avalee ici.
    #>
    param(
        [Parameter(Mandatory)]
        $Cfg,

        [datetime]$Now = (Get-Date),

        [string]$LogPath = "C:\hephaestos\hephaestos-agent.log",

        [Parameter(Mandatory)]
        [string]$LockPath,

        [int]$LockMaxAgeMinutes = 10,

        [string]$ConfigPath = (Join-Path $PSScriptRoot "hephaestos-config.json"),

        [int]$LongPollWindowSeconds = 0,

        [int]$LongPollWaitSeconds = 30
    )

    if (-not (Test-HephLockFree -LockPath $LockPath -MaxAgeMinutes $LockMaxAgeMinutes -Now $Now)) {
        Write-HephLog -LogPath $LogPath -Message "cycle precedent encore actif (lock ${LockPath}), skip"
        return
    }

    # Verrou perime mais steamcmd encore actif = cycle LENT (grosse MAJ), pas mort :
    # voler le verrou relancerait steamcmd en parallele sur le meme serveur --
    # exactement l'incident que le verrou existe pour empecher. On skippe, le tick
    # suivant re-evaluera (des que steamcmd se termine, le vol redevient possible).
    if ((Test-Path -LiteralPath $LockPath) -and (Test-SteamcmdRunning)) {
        Write-HephLog -LogPath $LogPath -Message "verrou perime (${LockPath}) mais steamcmd encore actif : cycle lent presume, skip sans vol de verrou"
        return
    }

    $lockDir = Split-Path -Path $LockPath -Parent
    if ($lockDir -and -not (Test-Path -LiteralPath $lockDir)) {
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    }
    Set-Content -LiteralPath $LockPath -Value $Now.ToString("o") -Force

    try {
        Invoke-HephAgentCycle -Cfg $Cfg -Now $Now -LogPath $LogPath -LockPath $LockPath -ConfigPath $ConfigPath `
            -LongPollWindowSeconds $LongPollWindowSeconds -LongPollWaitSeconds $LongPollWaitSeconds
    } finally {
        Remove-Item -LiteralPath $LockPath -ErrorAction SilentlyContinue
    }
}

if ($MyInvocation.InvocationName -ne ".") {
    $cfg = Get-HephConfig -Path $ConfigPath
    if ($SelfTest) {
        Write-Output "SELFTEST OK $($script:HephAgentVersion)"
        exit 0
    }
    $lockPath = Join-Path $PSScriptRoot "hephaestos-agent.lock"
    # Fenetre de long-poll (activation reactive), configurable via ssc-config.json
    # (long_poll_window_seconds / long_poll_wait_seconds) sans re-deployer le script ;
    # defaut 100s / 30s. Doit rester sous l'intervalle du tick planifie (2 min) --
    # MultipleInstancesPolicy=IgnoreNew empeche le chevauchement, le tick suivant reprend.
    $lpWindow = if ($cfg.PSObject.Properties.Name -contains "long_poll_window_seconds" -and $cfg.long_poll_window_seconds) {
        [int]$cfg.long_poll_window_seconds
    } else { 100 }
    $lpWait = if ($cfg.PSObject.Properties.Name -contains "long_poll_wait_seconds" -and $cfg.long_poll_wait_seconds) {
        [int]$cfg.long_poll_wait_seconds
    } else { 30 }
    Invoke-HephAgentCycleLocked -Cfg $cfg -Now $Now -LogPath $LogPath -LockPath $lockPath -ConfigPath $ConfigPath `
        -LongPollWindowSeconds $lpWindow -LongPollWaitSeconds $lpWait
}
