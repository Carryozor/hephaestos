# Mise a jour de l'agent par lui-meme : rien ne s'installe sans signature valide.
BeforeAll {
    $script:agentDir = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:agentDir "hephaestos-lib.ps1")
    . (Join-Path $script:agentDir "hephaestos-update.ps1")

    $script:rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider 2048
    $script:pub = $script:rsa.ToXmlString($false)

    function ConvertTo-B64 { param([byte[]]$Bytes) return [Convert]::ToBase64String($Bytes) }

    # Release signee par la cle de test, telle que le backend la sert.
    function New-TestRelease {
        param([string]$Version = "9.0.0", [hashtable]$Contents, $Signer = $script:rsa)
        $hashes = [ordered]@{}; $served = [ordered]@{}
        foreach ($name in $Contents.Keys) {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($Contents[$name])
            $hashes[$name] = Get-HephSha256 -Data $bytes
            $served[$name] = ConvertTo-B64 $bytes
        }
        $manifest = [System.Text.Encoding]::UTF8.GetBytes((@{ version = $Version; files = $hashes } | ConvertTo-Json))
        return [pscustomobject]@{
            manifest_b64  = ConvertTo-B64 $manifest
            signature_b64 = ConvertTo-B64 $Signer.SignData($manifest, "SHA256")
            files         = [pscustomobject]$served
        }
    }

    function New-Contents {
        param([string]$Announced = "9.0.0")
        return @{
            "hephaestos-agent.ps1"  = "param(`$ConfigPath, [switch]`$SelfTest)`nWrite-Output 'SELFTEST OK ${Announced}'"
            "hephaestos-lib.ps1"    = "# lib neuve"
            "hephaestos-update.ps1" = "# update neuf"
        }
    }
}

AfterAll { $script:rsa.Dispose() }

Describe "Resolve-HephRelease" {
    It "release signee et plus recente : acceptee" {
        $r = Resolve-HephRelease -Release (New-TestRelease -Contents (New-Contents)) -CurrentVersion "2.5.0" -PublicKeyXml $script:pub
        $r.Version | Should -Be "9.0.0"
        $r.Files.Count | Should -Be 3
    }

    It "signee par une autre cle : refusee" {
        $other = New-Object System.Security.Cryptography.RSACryptoServiceProvider 2048
        $release = New-TestRelease -Contents (New-Contents) -Signer $other
        { Resolve-HephRelease -Release $release -CurrentVersion "2.5.0" -PublicKeyXml $script:pub } | Should -Throw "*signature invalide*"
    }

    It "signee par la cle de test mais verifiee avec la vraie cle embarquee : refusee" {
        { Resolve-HephRelease -Release (New-TestRelease -Contents (New-Contents)) -CurrentVersion "2.5.0" } | Should -Throw "*signature invalide*"
    }

    It "manifeste modifie apres signature : refuse" {
        $release = New-TestRelease -Contents (New-Contents)
        $text = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($release.manifest_b64)).Replace("9.0.0", "9.0.1")
        $release.manifest_b64 = ConvertTo-B64 ([System.Text.Encoding]::UTF8.GetBytes($text))
        { Resolve-HephRelease -Release $release -CurrentVersion "2.5.0" -PublicKeyXml $script:pub } | Should -Throw "*signature invalide*"
    }

    It "fichier modifie apres signature : refuse" {
        $release = New-TestRelease -Contents (New-Contents)
        $release.files."hephaestos-lib.ps1" = ConvertTo-B64 ([System.Text.Encoding]::UTF8.GetBytes("# piege"))
        { Resolve-HephRelease -Release $release -CurrentVersion "2.5.0" -PublicKeyXml $script:pub } | Should -Throw "*empreinte incorrecte*"
    }

    It "version <version> face a 2.5.0 : refusee (pas de retour en arriere)" -ForEach @(
        @{ version = "2.5.0" }, @{ version = "2.4.9" }
    ) {
        $release = New-TestRelease -Version $version -Contents (New-Contents)
        { Resolve-HephRelease -Release $release -CurrentVersion "2.5.0" -PublicKeyXml $script:pub } | Should -Throw "*non superieure*"
    }

    It "2.10.0 est plus recente que 2.9.0 (comparaison de versions, pas de texte)" {
        $release = New-TestRelease -Version "2.10.0" -Contents (New-Contents)
        (Resolve-HephRelease -Release $release -CurrentVersion "2.9.0" -PublicKeyXml $script:pub).Version | Should -Be "2.10.0"
    }

    It "nom de fichier <name> : refuse meme signe" -ForEach @(
        @{ name = "ssc-config.json" }, @{ name = "..\hephaestos-x.ps1" }, @{ name = "autre.exe" }
    ) {
        $contents = New-Contents; $contents[$name] = "x"
        { Resolve-HephRelease -Release (New-TestRelease -Contents $contents) -CurrentVersion "2.5.0" -PublicKeyXml $script:pub } |
            Should -Throw "*nom de fichier refuse*"
    }

    It "fichier obligatoire manquant : refuse" {
        $contents = New-Contents; $contents.Remove("hephaestos-lib.ps1")
        { Resolve-HephRelease -Release (New-TestRelease -Contents $contents) -CurrentVersion "2.5.0" -PublicKeyXml $script:pub } |
            Should -Throw "*absent du manifeste*"
    }
}

Describe "Install-HephRelease" {
    BeforeEach {
        $script:dir = Join-Path $TestDrive "agent-$(Get-Random)"
        New-Item -ItemType Directory -Path $script:dir | Out-Null
        foreach ($n in "hephaestos-agent.ps1", "hephaestos-lib.ps1") { Set-Content -LiteralPath (Join-Path $script:dir $n) -Value "ancien $n" }
        $script:config = Join-Path $script:dir "ssc-config.json"
        Set-Content -LiteralPath $script:config -Value "{}"
        function Get-Installed { param($Name) return (Get-Content -LiteralPath (Join-Path $script:dir $Name) -Raw).Trim() }
        function Install-Test {
            param($Contents)
            $r = Resolve-HephRelease -Release (New-TestRelease -Contents $Contents) -CurrentVersion "2.5.0" -PublicKeyXml $script:pub
            Install-HephRelease -Release $r -InstallDir $script:dir -ConfigPath $script:config -CurrentVersion "2.5.0"
        }
    }

    It "installe, garde l'ancienne version et ne touche pas a la config (autotest reel dans un process separe)" {
        Install-Test (New-Contents)
        Get-Installed "hephaestos-lib.ps1" | Should -Be "# lib neuve"
        Get-Content (Join-Path $script:dir "agent-backup-2.5.0/hephaestos-lib.ps1") | Should -Be "ancien hephaestos-lib.ps1"
        Get-Installed "ssc-config.json" | Should -Be "{}"
        Test-Path (Join-Path $script:dir "update-staging") | Should -BeFalse
    }

    It "nouvelle version qui ne demarre pas : rien n'est remplace" {
        $contents = New-Contents; $contents["hephaestos-agent.ps1"] = "param(`$ConfigPath, [switch]`$SelfTest)`nthrow 'casse'"
        { Install-Test $contents } | Should -Throw "*autotest*"
        Get-Installed "hephaestos-agent.ps1" | Should -Be "ancien hephaestos-agent.ps1"
        Test-Path (Join-Path $script:dir "update-staging") | Should -BeFalse
    }

    It "nouvelle version qui ne rend jamais la main : abandon, rien n'est remplace" {
        $contents = New-Contents; $contents["hephaestos-agent.ps1"] = "param(`$ConfigPath, [switch]`$SelfTest)`nStart-Sleep 30"
        $staged = Join-Path $script:dir "lent"
        New-Item -ItemType Directory $staged | Out-Null
        Set-Content -LiteralPath (Join-Path $staged "hephaestos-agent.ps1") -Value $contents["hephaestos-agent.ps1"]
        { Invoke-HephSelfTest -AgentDir $staged -ConfigPath $script:config -TimeoutSec 2 } | Should -Throw "*sans reponse*"
    }

    It "le script principal est remplace en dernier" {
        Mock Invoke-HephSelfTest { "9.0.0" }
        $script:order = @()
        Mock Move-Item { $script:order += Split-Path $Destination -Leaf; [System.IO.File]::Copy($LiteralPath[0], $Destination, $true) }
        Install-Test (New-Contents)
        $script:order.Count | Should -Be 3
        $script:order[-1] | Should -Be "hephaestos-agent.ps1"
    }

    It "version annoncee differente du manifeste : rien n'est remplace" {
        { Install-Test (New-Contents -Announced "8.0.0") } | Should -Throw "*s'annonce 8.0.0*"
        Get-Installed "hephaestos-lib.ps1" | Should -Be "ancien hephaestos-lib.ps1"
    }

    It "copie interrompue au milieu : l'ancienne version est remise en place" {
        Mock Invoke-HephSelfTest { "9.0.0" }
        $script:posed = 0
        Mock Move-Item {
            $script:posed++
            if ($script:posed -eq 2) { throw "disque plein" }
            [System.IO.File]::Copy($LiteralPath[0], $Destination, $true)
        }
        { Install-Test (New-Contents) } | Should -Throw "*remise en place*disque plein*"
        Get-Installed "hephaestos-agent.ps1" | Should -Be "ancien hephaestos-agent.ps1"
        Get-Installed "hephaestos-lib.ps1" | Should -Be "ancien hephaestos-lib.ps1"
    }
}

Describe "Update-HephAgent" {
    It "backend injoignable ou release refusee : ok=false avec la cause, sans exception" {
        Mock Invoke-HephApi { throw "backend injoignable" }
        $r = Update-HephAgent -Cfg ([pscustomobject]@{}) -InstallDir $TestDrive -ConfigPath "x" -CurrentVersion "2.5.0"
        $r.ok | Should -BeFalse
        $r.detail | Should -Match "backend injoignable"
    }
}

Describe "Release livree dans le depot" {
    It "le manifeste est signe par la vraie cle et correspond aux fichiers" {
        $manifestPath = Join-Path $script:agentDir "release.json"
        $served = [ordered]@{}
        foreach ($name in (Get-Content $manifestPath -Raw | ConvertFrom-Json).files.PSObject.Properties.Name) {
            $served[$name] = ConvertTo-B64 ([System.IO.File]::ReadAllBytes((Join-Path $script:agentDir $name)))
        }
        $release = [pscustomobject]@{
            manifest_b64  = ConvertTo-B64 ([System.IO.File]::ReadAllBytes($manifestPath))
            signature_b64 = (Get-Content (Join-Path $script:agentDir "release.sig") -Raw).Trim()
            files         = [pscustomobject]$served
        }
        $r = Resolve-HephRelease -Release $release -CurrentVersion "0.0.1"
        (Get-Content (Join-Path $script:agentDir "hephaestos-agent.ps1") -Raw) | Should -Match "HephAgentVersion = `"$([regex]::Escape($r.Version))`""
    }
}
