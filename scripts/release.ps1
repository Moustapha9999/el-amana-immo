<#
.SYNOPSIS
  Prépare une version livrable de BEA DIGITAL (machine de développement).

.DESCRIPTION
  1. Vérifie que le code est commité et que la version n'existe pas déjà.
  2. Contrôles : import de l'API, tests backend (optionnel, base de test locale).
  3. Construit les images backend et frontend avec le même numéro de version.
  4. Produit dist\releases\<version>\ :
       images.tar (+ .sha256)   backend, frontend, postgres:17, redis:7-alpine
       deploiement.tar.gz       compose, scripts, modèles .env, nginx, docs (fins de ligne LF)
       manifest.json            version, commit, date, révision de base, images
       LISEZMOI.txt             commandes à lancer sur le serveur
  5. Crée le tag Git annoté (sauf -SansTag) et le pousse (si -PousserTag).

.EXAMPLE
  .\scripts\release.ps1 -Version v1.0.0 -Tests -PousserTag
#>
param(
  [Parameter(Mandatory = $true)][string]$Version,
  [switch]$Tests,
  [switch]$SansTag,
  [switch]$PousserTag,
  [switch]$SansArchive
)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

function Etape($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Echec($m) { Write-Host "ERREUR: $m" -ForegroundColor Red; exit 1 }

if ($Version -notmatch '^v\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$') { Echec "version attendue au format vX.Y.Z (ex. v1.0.0)" }

Etape "Contrôles Git"
git diff --quiet HEAD -- backend frontend deployment docs database docker-compose.yml
if ($LASTEXITCODE -ne 0) { Echec "modifications non commitées dans le code : commiter avant de livrer" }
if (-not $SansTag -and (git tag -l $Version)) { Echec "le tag $Version existe déjà" }
$shaRaw = git rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $null -eq $shaRaw -or [string]::IsNullOrWhiteSpace([string]$shaRaw)) {
  Echec "commit HEAD introuvable"
}
$sha = ([string]$shaRaw).Trim()
$branche = ''
$brancheRaw = git branch --show-current
if ($null -ne $brancheRaw -and -not [string]::IsNullOrWhiteSpace([string]$brancheRaw)) {
  $branche = ([string]$brancheRaw).Trim()
}
if ([string]::IsNullOrWhiteSpace($branche)) {
  $sourceBranch = $env:BEA_RELEASE_SOURCE_BRANCH
  if ($null -ne $sourceBranch -and -not [string]::IsNullOrWhiteSpace([string]$sourceBranch)) {
    $branche = ([string]$sourceBranch).Trim()
  } else {
    $branche = 'DETACHED'
  }
}
Write-Host "Commit $sha (branche $branche)"

Etape "Contrôle de l'API (import de l'application)"
& backend\.venv\Scripts\python.exe -c "import sys; sys.path.insert(0, 'backend'); from app.main import app; print('API OK :', len(app.routes), 'routes')"
if ($LASTEXITCODE -ne 0) { Echec "l'application backend ne démarre pas" }
$head = (& backend\.venv\Scripts\python.exe -c "import sys,os; os.chdir('backend'); from alembic.config import Config; from alembic.script import ScriptDirectory; print(','.join(ScriptDirectory.from_config(Config('alembic.ini')).get_heads()))").Trim()
if ($head -match ',') { Echec "plusieurs têtes de migration ($head) : fusionner avant de livrer" }
Write-Host "Révision de base attendue : $head"
Push-Location backend
& .\.venv\Scripts\python.exe scripts\migrations_retour.py --verifier
$rc = $LASTEXITCODE
Pop-Location
if ($rc -ne 0) { Echec "migration sans déclaration retour_arriere (voir docs/runbook-migrations.md)" }

if ($Tests) {
  Etape "Tests backend (base de test unique bea_digital_test, scripts/test-db.ps1)"
  $u = docker exec bea-backend printenv DATABASE_URL
  $env:DATABASE_URL = ($u -replace '@postgres:5432/[^/?]+', '@localhost:5432/bea_digital_test')
  Push-Location backend
  $eapPytest = $ErrorActionPreference
  $rc = 1
  try {
    # Un RuntimeWarning pytest sur stderr ne doit pas devenir une erreur terminante.
    $ErrorActionPreference = 'Continue'
    & .\.venv\Scripts\python.exe -m pytest tests -q -p no:warnings
    $rc = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $eapPytest
    Pop-Location
    Remove-Item Env:DATABASE_URL -ErrorAction SilentlyContinue
  }
  if ($rc -ne 0) { Echec "tests en échec (code $rc) : packaging interrompu" }
}

$imgBe = "bea-digital/backend:$Version"
$imgFe = "bea-digital/frontend:$Version"

Etape "Construction des images $Version"
$eapDocker = $ErrorActionPreference
$rc = 1
try {
  # La progression Docker sur stderr ne doit pas devenir une erreur terminante.
  $ErrorActionPreference = 'Continue'
  docker build --pull --build-arg "APP_VERSION=$Version" --build-arg "GIT_SHA=$sha" -t $imgBe backend
  $rc = $LASTEXITCODE
} finally {
  $ErrorActionPreference = $eapDocker
}
if ($rc -ne 0) { Echec "construction backend (code $rc)" }
Write-Host "docker build backend : code $rc"

$rc = 1
try {
  $ErrorActionPreference = 'Continue'
  docker build --pull -t $imgFe frontend
  $rc = $LASTEXITCODE
} finally {
  $ErrorActionPreference = $eapDocker
}
if ($rc -ne 0) { Echec "construction frontend (build Angular production) (code $rc)" }
Write-Host "docker build frontend : code $rc"

$v = $null
$rc = 1
try {
  $ErrorActionPreference = 'Continue'
  $v = docker run --rm --entrypoint python $imgBe -c "import os; print(os.environ.get('APP_VERSION'))"
  $rc = $LASTEXITCODE
} finally {
  $ErrorActionPreference = $eapDocker
}
if ($rc -ne 0) { Echec "vérification de version de l'image backend (code $rc)" }
Write-Host "docker run backend APP_VERSION : code $rc"
if ($null -eq $v -or ([string]$v).Trim() -ne $Version) { Echec "l'image backend annonce '$v' au lieu de $Version" }

$out = "dist\releases\$Version"
New-Item -ItemType Directory -Force $out | Out-Null

if (-not $SansArchive) {
  Etape "Images tierces (postgres:17, redis:7-alpine)"
  foreach ($i in 'postgres:17', 'redis:7-alpine') {
    $rc = 1
    try {
      $ErrorActionPreference = 'Continue'
      docker pull $i
      $rc = $LASTEXITCODE
    } finally {
      $ErrorActionPreference = $eapDocker
    }
    Write-Host "docker pull $i : code $rc"
    if ($rc -ne 0) {
      $rcInspect = 1
      try {
        $ErrorActionPreference = 'Continue'
        docker image inspect $i *> $null
        $rcInspect = $LASTEXITCODE
      } finally {
        $ErrorActionPreference = $eapDocker
      }
      Write-Host "docker image inspect $i : code $rcInspect"
      if ($rcInspect -ne 0) { Echec "image $i indisponible (pas d'accès Internet ?) (code pull $rc, inspect $rcInspect)" }
      Write-Host "  $i : copie locale utilisée"
    }
  }
  Etape "Archive des images → $out\images.tar"
  $rc = 1
  try {
    $ErrorActionPreference = 'Continue'
    docker save -o "$out\images.tar" $imgBe $imgFe postgres:17 redis:7-alpine
    $rc = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $eapDocker
  }
  if ($rc -ne 0) { Echec "docker save (code $rc)" }
  Write-Host "docker save : code $rc"
  $h = (Get-FileHash "$out\images.tar" -Algorithm SHA256).Hash.ToLower()
  [IO.File]::WriteAllText((Join-Path (Resolve-Path $out) 'images.tar.sha256'), "$h  images.tar`n")
}

Etape "Paquet de déploiement (scripts, compose, modèles .env, docs)"
git archive --format=tar.gz -o "$out\deploiement.tar.gz" HEAD deployment docs/deployment docs/runbook-migrations.md database/init
if ($LASTEXITCODE -ne 0) { Echec "git archive" }

$idBeRaw = $null
$rc = 1
try {
  $ErrorActionPreference = 'Continue'
  $idBeRaw = docker image inspect $imgBe --format '{{.Id}}'
  $rc = $LASTEXITCODE
} finally {
  $ErrorActionPreference = $eapDocker
}
if ($rc -ne 0 -or $null -eq $idBeRaw -or [string]::IsNullOrWhiteSpace([string]$idBeRaw)) {
  Echec "inspect de l'image backend (code $rc)"
}
Write-Host "docker image inspect backend : code $rc"
$idBe = ([string]$idBeRaw).Trim()
$idFeRaw = $null
$rc = 1
try {
  $ErrorActionPreference = 'Continue'
  $idFeRaw = docker image inspect $imgFe --format '{{.Id}}'
  $rc = $LASTEXITCODE
} finally {
  $ErrorActionPreference = $eapDocker
}
if ($rc -ne 0 -or $null -eq $idFeRaw -or [string]::IsNullOrWhiteSpace([string]$idFeRaw)) {
  Echec "inspect de l'image frontend (code $rc)"
}
Write-Host "docker image inspect frontend : code $rc"
$idFe = ([string]$idFeRaw).Trim()
$manifest = [ordered]@{
  version = $Version; commit = $sha; branche = $branche
  date = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
  revision_base = $head
  images = [ordered]@{ backend = "$imgBe ($idBe)"; frontend = "$imgFe ($idFe)"; postgres = 'postgres:17'; redis = 'redis:7-alpine' }
}
$manifest | ConvertTo-Json | Set-Content "$out\manifest.json" -Encoding UTF8

$lisezmoi = @"
BEA DIGITAL $Version (commit $sha, révision de base $head)

Sur le serveur (Linux, dossier d'installation /home/moustapha/bea-digital) :

  1. Copier ce dossier dans /home/moustapha/bea-digital/releases/$Version/
  2. Première installation uniquement :
       cd /home/moustapha/bea-digital && tar -xzf releases/$Version/deploiement.tar.gz
       cp deployment/env.production.example .env.production   (puis renseigner les secrets, chmod 600)
       IMAGES_TAR=releases/$Version/images.tar ./deployment/scripts/restore.sh backups/<dump de reprise>.dump [backups/<fichiers>.tar.gz]
  3. Mise à jour (ou installation) :
       cd /home/moustapha/bea-digital
       tar -xzf releases/$Version/deploiement.tar.gz           (scripts à jour)
       BEA_VERSION=$Version IMAGES_TAR=releases/$Version/images.tar ./deployment/scripts/deploy.sh
  4. En cas de problème : ./deployment/scripts/rollback.sh

Le script vérifie l'archive, sauvegarde la base et les fichiers, applique les migrations,
redémarre et contrôle la santé. En cas d'échec, il revient automatiquement à la version précédente.
Ne jamais lancer : docker compose down -v
"@
$lisezmoi | Set-Content "$out\LISEZMOI.txt" -Encoding UTF8

if (-not $SansTag) {
  Etape "Tag Git $Version"
  git tag -a $Version -m "BEA DIGITAL $Version (révision de base $head)"
  if ($PousserTag) { git push origin $Version }
}

Etape "Livraison prête"
Get-ChildItem $out | Select-Object Name, @{ n = 'Taille (Mo)'; e = { [math]::Round($_.Length / 1MB, 1) } } | Format-Table -AutoSize
Write-Host "RELEASE_OK $Version → $out" -ForegroundColor Green
