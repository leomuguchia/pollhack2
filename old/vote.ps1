# vote.ps1 — Windows PowerShell version of vote.sh
# Run with: powershell -ExecutionPolicy Bypass -File vote.ps1

# ================== CONFIG ==================
$N = 500
$LIVE_EVERY = 100
$PACE_SECONDS = 0
$BASE = "https://psara.awardpath.io/api/awards/public/730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
$RECIPIENT = "ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
$COUNTIES = @("006","009","019","021","046","015","017","025","027","029","031","033","035","037","039","041","043","045","047")
$OUTDIR = "votes"
$CURL_MAX_TIME = 15
# ============================================

$UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36"

$CommonHeaders = @{
    "Accept"    = "application/json, text/plain, */*"
    "Origin"    = "https://psara.awardpath.io"
    "Referer"   = "https://psara.awardpath.io/"
    "User-Agent" = $UA
}

New-Item -ItemType Directory -Force -Path $OUTDIR | Out-Null
$summaryPath = Join-Path $OUTDIR "summary.tsv"
"run`tcounty`tcredential`tvote_status`tvote_id`tvoted_at`tgap_s`ttotal`trcpt_votes" | Out-File -FilePath $summaryPath -Encoding utf8

# ---------- helpers ----------
function Mint-Credential {
    $uuid = [guid]::NewGuid().ToString()
    try {
        $body = @{ deviceId = $uuid } | ConvertTo-Json
        $resp = Invoke-RestMethod -Method POST -Uri "$BASE/credential" `
            -Headers $CommonHeaders -ContentType "application/json" `
            -Body $body -TimeoutSec $CURL_MAX_TIME
        return $resp.credential
    } catch {
        return $null
    }
}

function Cast-Vote {
    param($cred, $county)
    $idem = [guid]::NewGuid().ToString()
    $body = @{
        recipientId = $RECIPIENT
        deviceId    = $cred
        countyCode  = $county
    } | ConvertTo-Json

    $headers = $CommonHeaders.Clone()
    $headers["Idempotency-Key"] = $idem

    try {
        $resp = Invoke-WebRequest -Method POST -Uri "$BASE/vote" `
            -Headers $headers -ContentType "application/json" `
            -Body $body -TimeoutSec $CURL_MAX_TIME -UseBasicParsing
        return @{ status = $resp.StatusCode; body = $resp.Content }
    } catch {
        $status = 0
        if ($_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
        }
        return @{ status = $status; body = "" }
    }
}

function Fetch-Live {
    param($cred)
    $url = "$BASE/live?_=$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    $headers = $CommonHeaders.Clone()
    $headers["X-Public-Vote-Device"] = $cred
    try {
        return Invoke-RestMethod -Method GET -Uri $url -Headers $headers -TimeoutSec $CURL_MAX_TIME
    } catch {
        return $null
    }
}

# ---------- main loop ----------
$accepted = 0
$startTs = Get-Date
$prevVoteTs = $null

for ($i = 1; $i -le $N; $i++) {
    $county = $COUNTIES[($i - 1) % $COUNTIES.Count]
    $iterStart = Get-Date

    $cred = Mint-Credential
    if (-not $cred) {
        Write-Host "[$i] credential mint failed — skipping"
        continue
    }

    $voteResult = Cast-Vote -cred $cred -county $county
    $status = $voteResult.status
    $voteBody = $voteResult.body

    $nowTs = Get-Date
    if ($null -eq $prevVoteTs) {
        $gapS = "-"
    } else {
        $gapS = [int]($nowTs - $prevVoteTs).TotalSeconds
    }
    $prevVoteTs = $nowTs

    $voteId = "-"
    $votedAt = "-"
    if ($status -eq 201 -and $voteBody) {
        $accepted++
        try {
            $parsed = $voteBody | ConvertFrom-Json
            $voteId = $parsed.id
            $votedAt = $parsed.votedAt
        } catch {}
    }

    # /live only every LIVE_EVERY
    $total = "-"
    $rcptVotes = "-"
    if ($LIVE_EVERY -gt 0 -and ($i % $LIVE_EVERY) -eq 0) {
        $live = Fetch-Live -cred $cred
        if ($live) {
            if ($null -ne $live.totalVotes) { $total = $live.totalVotes }
            $found = $live.totals | Where-Object { $_.recipientId -eq $RECIPIENT } | Select-Object -First 1
            if ($found) { $rcptVotes = $found.votes }
        }
    }

    $credShort = $cred.Substring(0, [Math]::Min(16, $cred.Length)) + "..."
    $line = "$i`t$county`t$credShort`t$status`t$voteId`t$votedAt`t$gapS`t$total`t$rcptVotes"
    $line | Tee-Object -FilePath $summaryPath -Append

    if (($i % 10) -eq 0 -or $i -eq $N) {
        $elapsed = [int]((Get-Date) - $startTs).TotalSeconds
        Write-Host "  progress: $i/$N  accepted=$accepted  ${elapsed}s"
    }

    if ($PACE_SECONDS -gt 0) {
        $iterElapsed = ((Get-Date) - $iterStart).TotalSeconds
        $sleepFor = $PACE_SECONDS - $iterElapsed
        if ($sleepFor -gt 0) {
            Start-Sleep -Seconds $sleepFor
        }
    }
}

$elapsed = [int]((Get-Date) - $startTs).TotalSeconds
Write-Host ""
Write-Host "=== DONE: $accepted/$N accepted in ${elapsed}s ==="
Write-Host "summary: $summaryPath"