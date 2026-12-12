param([string]$Token, [string]$Owner = "dengbiming-hash", [string]$Repo = "lutefarm-ios")
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$H = @{ Authorization = "Bearer $Token"; Accept = "application/vnd.github+json"; "X-GitHub-Api-Version" = "2022-11-28"; "User-Agent" = "lfp" }
function Api($m, $p) { Invoke-RestMethod -Method $m -Uri "https://api.github.com$p" -Headers $H }

$runs = Api GET "/repos/$Owner/$Repo/actions/runs?per_page=3"
$run = @($runs.workflow_runs | Where-Object { $_.path -like "*build-ipa.yml*" })[0]
Write-Host "run $($run.id)  status=$($run.status)  conclusion=$($run.conclusion)"
for ($i = 0; $i -lt 540; $i++) {
    Start-Sleep -Seconds 10
    $r = Api GET "/repos/$Owner/$Repo/actions/runs/$($run.id)"
    if ((($i + 1) % 6) -eq 0) { Write-Host ("  {0,5}s  {1} / {2}" -f (($i + 1) * 10), $r.status, $r.conclusion) }
    if ($r.status -eq "completed") { break }
}
$r = Api GET "/repos/$Owner/$Repo/actions/runs/$($run.id)"
Write-Host "FINAL: $($r.status) / $($r.conclusion)"
if ($r.conclusion -ne "success") {
    $jobs = Api GET "/repos/$Owner/$Repo/actions/runs/$($r.id)/jobs"
    foreach ($j in @($jobs.jobs)) {
        Write-Host "job $($j.name) $($j.conclusion)"
        foreach ($s in @($j.steps)) { Write-Host ("   {0,-38} {1,-10} {2}" -f $s.name, $s.status, $s.conclusion) }
        try {
            $anns = Api GET "/repos/$Owner/$Repo/check-runs/$($j.id)/annotations"
            foreach ($a in @($anns)) { Write-Host "   [原因] $($a.message)" }
        } catch { }
    }
    exit 1
}

$arts = Api GET "/repos/$Owner/$Repo/actions/artifacts?per_page=20"
$art = @(@($arts.artifacts) | Where-Object { $_.name -eq "LutubeFarm-unsigned-ipa" })[0]
Write-Host "artifact: $($art.name)  $([math]::Round($art.size_in_bytes/1MB,1)) MB"
$req = [System.Net.WebRequest]::Create("https://api.github.com/repos/$Owner/$Repo/actions/artifacts/$($art.id)/zip")
$req.AllowAutoRedirect = $false
$req.Headers.Add("Authorization", "Bearer $Token")
$req.Headers.Add("User-Agent", "lfp")
$resp = $req.GetResponse()
$loc = $resp.Headers["Location"]
$resp.Close()
$wc = New-Object System.Net.WebClient
$wc.Headers.Add("User-Agent", "lfp")
$zip = Join-Path $env:TEMP "lf-art.zip"
$wc.DownloadFile($loc, $zip)
$tmp = Join-Path $env:TEMP ("lf-" + [guid]::NewGuid().ToString("N").Substring(0, 6))
Expand-Archive -Path $zip -DestinationPath $tmp -Force
$ipa = Get-ChildItem -Path $tmp -Recurse -Filter "*.ipa" | Select-Object -First 1
$dest = Join-Path ([Environment]::GetFolderPath("Desktop")) $ipa.Name
Copy-Item $ipa.FullName $dest -Force
Write-Host "IPA: $dest  $([math]::Round((Get-Item $dest).Length/1MB,1)) MB"
