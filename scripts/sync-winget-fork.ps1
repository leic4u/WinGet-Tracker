# 将 fork 的 winget-pkgs 仓库主分支同步到上游 microsoft/winget-pkgs
#
# 背景：上游改动 .github/workflows/* 时，GitHub 会拒绝没有 workflow 权限的
#       Personal Access Token 同步 fork（merge-upstream 返回 422，直接更新 ref 同样被拒），
#       报错为 "refusing to allow a Personal Access Token to create or update workflow ... without `workflow` scope"。
#       网页端 Sync fork 使用的是登录会话，不受 PAT scope 限制，因此手动同步能成功。
#
# 同步策略（逐级降级，前一种失败自动尝试下一种）：
#   0. 令牌候选：若配置了 WINGET_SYNC_TOKEN（可选，专用同步、建议带 workflow scope）优先使用，
#      否则使用 WINGET_TOKEN；前一个失败会自动换下一个重试
#   1. merge-upstream API：与网页 Sync fork 同一接口，由 GitHub 完成快进或合并
#   2. 强制重置 ref：PATCH git/refs/heads/<branch>，把 fork 主分支直接指向上游提交
#   3. 全部方法均失败：输出带缺失 scope 说明的错误并抛出异常，中断后续依赖 fork 的步骤
#
# 说明：无 token / fork 不存在时跳过，不视为失败

param(
    [string]$ForkOwner,
    [string]$Branch = "master",
    [string]$UpstreamRepo = "microsoft/winget-pkgs"
)

$ErrorActionPreference = "Stop"

# ==================== 令牌候选 ====================

$tokenCandidates = @()
if ($env:WINGET_SYNC_TOKEN) {
    $tokenCandidates += @{ Name = "WINGET_SYNC_TOKEN"; Value = $env:WINGET_SYNC_TOKEN }
}
if ($env:WINGET_TOKEN) {
    $tokenCandidates += @{ Name = "WINGET_TOKEN"; Value = $env:WINGET_TOKEN }
}

if ($tokenCandidates.Count -eq 0) {
    Write-Host "Warning: WINGET_TOKEN not set, skipping winget-pkgs fork sync" -ForegroundColor Yellow
    return
}

$script:Headers = $null

function Set-ApiToken {
    param([string]$Token)

    $script:Headers = @{
        Authorization          = "Bearer $Token"
        Accept                 = "application/vnd.github+json"
        "X-GitHub-Api-Version" = "2022-11-28"
    }
}

function Invoke-GitHubApi {
    param(
        [string]$Uri,
        [string]$Method = "GET",
        [hashtable]$Body
    )

    $params = @{ Uri = $Uri; Method = $Method; Headers = $script:Headers }
    if ($Body) {
        $params.Body = $Body | ConvertTo-Json -Compress
        $params.ContentType = "application/json"
    }

    return Invoke-RestMethod @params
}

function Get-ApiErrorInfo {
    param($ErrorRecord)

    $statusCode = 0
    if ($ErrorRecord.Exception -and $ErrorRecord.Exception.Response) {
        try { $statusCode = [int]$ErrorRecord.Exception.Response.StatusCode } catch { $statusCode = 0 }
    }

    $rawBody = ""
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $rawBody = $ErrorRecord.ErrorDetails.Message
    }

    $message = $rawBody
    if (-not $message -and $ErrorRecord.Exception) {
        $message = $ErrorRecord.Exception.Message
    }
    if ($rawBody) {
        try {
            $parsed = $rawBody | ConvertFrom-Json
            if ($parsed.message) { $message = [string]$parsed.message }
        } catch {
            # 响应体不是 JSON 时保留原文
        }
    }

    # 识别「缺少 workflow 权限」：常见于上游修改了 .github/workflows/* 而令牌只有 repo/public_repo
    $isWorkflowScope = ($message -match 'workflow') -and ($message -match 'scope|permission')

    return @{
        StatusCode      = $statusCode
        Message         = [string]$message
        RawBody         = [string]$rawBody
        IsWorkflowScope = $isWorkflowScope
    }
}

function Get-BranchHeadSha {
    param(
        [string]$Repo,
        [string]$BranchName
    )

    return (Invoke-GitHubApi -Uri "https://api.github.com/repos/$Repo/git/ref/heads/$BranchName").object.sha
}

function Wait-ForkInSync {
    param(
        [string]$Repo,
        [string]$BranchName,
        [string]$TargetSha,
        [int]$Attempts,
        [int]$IntervalSeconds
    )

    for ($i = 1; $i -le $Attempts; $i++) {
        Start-Sleep -Seconds $IntervalSeconds
        $currentSha = Get-BranchHeadSha -Repo $Repo -BranchName $BranchName
        if ($currentSha -eq $TargetSha) {
            return $true
        }
        Write-Host "  Waiting for fork branch to update ($i/$Attempts): fork=$currentSha"
    }

    return $false
}

# ==================== 定位 fork 与上游 ====================

# 1. 确定 fork 所有者：默认为 token 所属账号（komac 使用的是同一账号下的 fork）
Set-ApiToken $tokenCandidates[0].Value
if (-not $ForkOwner) {
    $ForkOwner = (Invoke-GitHubApi -Uri "https://api.github.com/user").login
}
$forkRepo = "$ForkOwner/winget-pkgs"
Write-Host "Fork repository: $forkRepo (branch: $Branch)" -ForegroundColor Cyan

# 2. 确认 fork 主分支可访问；fork 不存在时跳过，交由 komac 自行处理
try {
    $null = Get-BranchHeadSha -Repo $forkRepo -BranchName $Branch
} catch {
    Write-Host "Warning: Cannot access $forkRepo/$Branch, skipping fork sync" -ForegroundColor Yellow
    return
}

# 3. 获取上游主分支最新提交
$upstreamSha = Get-BranchHeadSha -Repo $UpstreamRepo -BranchName $Branch
Write-Host "Upstream $UpstreamRepo/$Branch is at $upstreamSha"

$forkSha = Get-BranchHeadSha -Repo $forkRepo -BranchName $Branch
if ($forkSha -eq $upstreamSha) {
    Write-Host "Fork $forkRepo/$Branch is already up to date" -ForegroundColor Green
    return
}

Write-Host "Fork is out of sync with upstream (fork=$forkSha), syncing..." -ForegroundColor Cyan

# ==================== 逐令牌、逐方法同步 ====================

$attemptErrors = New-Object System.Collections.Generic.List[string]
$synced = $false

foreach ($candidate in $tokenCandidates) {
    Set-ApiToken $candidate.Value
    Write-Host "Syncing with secret $($candidate.Name) ..." -ForegroundColor Cyan

    # 每轮重新取上游提交，避免上一轮耗时导致目标过期
    $upstreamSha = Get-BranchHeadSha -Repo $UpstreamRepo -BranchName $Branch
    $forkSha = Get-BranchHeadSha -Repo $forkRepo -BranchName $Branch

    if ($forkSha -eq $upstreamSha) {
        $synced = $true
        break
    }

    $workflowScopeBlocked = $false

    # 方法一：merge-upstream 快进 / 合并（与网页 Sync fork 同一接口）
    try {
        $result = Invoke-GitHubApi -Method Post -Uri "https://api.github.com/repos/$forkRepo/merge-upstream" -Body @{ branch = $Branch }
        Write-Host "  merge-upstream: $($result.message)"

        $synced = Wait-ForkInSync -Repo $forkRepo -BranchName $Branch -TargetSha $upstreamSha -Attempts 4 -IntervalSeconds 3
        if (-not $synced) {
            # merge-upstream 成功但产生的是合并提交（fork 有独有提交）或尚未生效，继续走强制重置
            Write-Host "  merge-upstream succeeded but fork head is not equal to upstream commit, trying force reset" -ForegroundColor Yellow
        }
    } catch {
        $info = Get-ApiErrorInfo -ErrorRecord $_
        $msg = "merge-upstream failed (HTTP $($info.StatusCode)): $($info.Message)"
        Write-Host "  $msg" -ForegroundColor Yellow
        $attemptErrors.Add("[$($candidate.Name)] $msg")

        if ($info.IsWorkflowScope) {
            $workflowScopeBlocked = $true
            Write-Host "  Hint: upstream changed .github/workflows/* and this token lacks workflow scope; trying next method" -ForegroundColor Yellow
        }
    }

    if ($synced) { break }

    # 方法二：强制把 fork 主分支重置到上游最新提交
    try {
        Write-Host "  Force resetting $forkRepo/$Branch to upstream commit $upstreamSha..." -ForegroundColor Yellow
        Invoke-GitHubApi -Method Patch -Uri "https://api.github.com/repos/$forkRepo/git/refs/heads/$Branch" -Body @{ sha = $upstreamSha; force = $true } | Out-Null

        $synced = Wait-ForkInSync -Repo $forkRepo -BranchName $Branch -TargetSha $upstreamSha -Attempts 6 -IntervalSeconds 5
        if (-not $synced) {
            $msg = "force reset did not reach upstream commit $upstreamSha within timeout"
            Write-Host "  $msg" -ForegroundColor Yellow
            $attemptErrors.Add("[$($candidate.Name)] $msg")
        }
    } catch {
        $info = Get-ApiErrorInfo -ErrorRecord $_
        $msg = "force reset failed (HTTP $($info.StatusCode)): $($info.Message)"
        Write-Host "  $msg" -ForegroundColor Yellow
        $attemptErrors.Add("[$($candidate.Name)] $msg")
        if ($info.IsWorkflowScope) {
            $workflowScopeBlocked = $true
        }
    }

    if ($synced) { break }

    if ($workflowScopeBlocked) {
        Write-Host "  Token secret $($candidate.Name) has no workflow permission; both sync methods were refused" -ForegroundColor Yellow
    }
}

if ($synced) {
    Write-Host "Fork $forkRepo/$Branch is now in sync with upstream ($upstreamSha)" -ForegroundColor Green
    return
}

# ==================== 全部失败：给出可操作的诊断 ====================

$errorText = "Failed to sync $forkRepo/$Branch with $UpstreamRepo/$Branch ($upstreamSha)."
Write-Host "Error: $errorText" -ForegroundColor Red
foreach ($attemptError in $attemptErrors) {
    Write-Host "  - $attemptError" -ForegroundColor Red
}

$remediation = "如果报错提到 workflow scope：说明上游本次改动包含 .github/workflows/*，而 PAT 没有 workflow 权限。" +
    "请到 GitHub 个人设置重新生成 classic PAT（勾选 repo 与 workflow），更新仓库 Secret WINGET_TOKEN；" +
    "或新建带 workflow scope 的令牌保存为 Secret WINGET_SYNC_TOKEN。网页端 Sync fork 不受此限制。"

Write-Host "::error title=winget-pkgs fork sync failed::$errorText $remediation"

throw "$errorText $remediation"
