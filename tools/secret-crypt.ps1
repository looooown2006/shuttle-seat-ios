param(
    [Parameter(Mandatory=$true)][ValidateSet('encrypt','decrypt')][string]$Mode,
    [Parameter(Mandatory=$true)][string]$InputPath,
    [Parameter(Mandatory=$true)][string]$OutputPath,
    [string]$Recipient,
    [string]$Identity = "$HOME\.config\age\key.txt"
)

if (-not (Get-Command age -ErrorAction SilentlyContinue)) {
    throw "age CLI not found. Install via: winget install FiloSottile.age"
}

if ($Mode -eq 'encrypt') {
    if (-not $Recipient) {
        throw "Provide -Recipient 'age1...' public key for encryption."
    }
    age -r $Recipient -o $OutputPath $InputPath
} else {
    if (-not (Test-Path $Identity)) {
        throw "Identity file not found: $Identity"
    }
    age -d -i $Identity -o $OutputPath $InputPath
}

if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
Write-Output "$Mode succeeded: $OutputPath"
