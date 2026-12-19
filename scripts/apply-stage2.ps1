param([Parameter(Mandatory = $true)][string]$SourceRoot)

$ErrorActionPreference = "Stop"
$enc = New-Object System.Text.UTF8Encoding($false)
$crlf = [string]([char]13) + [string]([char]10)
$lf = [string]([char]10)

function Replace-Once([string]$Text, [string]$Old, [string]$New, [string]$Name) {
    $p = $Text.IndexOf($Old, [StringComparison]::Ordinal)
    if ($p -lt 0) { throw "Stage 2 anchor missing: $Name" }
    if ($Text.IndexOf($Old, $p + $Old.Length, [StringComparison]::Ordinal) -ge 0) { throw "Stage 2 anchor ambiguous: $Name" }
    return $Text.Substring(0, $p) + $New + $Text.Substring($p + $Old.Length)
}
function Patch-File([string]$RelativePath, [scriptblock]$Transform) {
    $path = Join-Path $SourceRoot $RelativePath
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Stage 2 file missing: $RelativePath" }
    $raw = [IO.File]::ReadAllText($path)
    $nl = if ($raw.Contains($crlf)) { $crlf } else { $lf }
    $text = $raw.Replace($crlf, $lf)
    $result = & $Transform $text
    if ([string]::IsNullOrWhiteSpace($result) -or $result -ceq $text) { throw "Stage 2 made no changes: $RelativePath" }
    [IO.File]::WriteAllText($path, $result.Replace($lf, $nl), $enc)
    Write-Host "Stage 2 patched $RelativePath"
}

# Stable D3D9 proxies keep native descriptors; their D3D11 backing resources scale.
Patch-File "src/gfx/d3d11_device9.h" {
    param($t)
    $pattern = '(?m)^(\s*D11Surface9\s+\*m_mainDepth\s*=\s*nullptr;\r?\n)'
    if (![regex]::IsMatch($t, $pattern)) { throw "Stage 2 anchor missing: device main depth member" }
    return [regex]::Replace($t, $pattern, '$1' + "`tuint32_t m_appliedRenderScalePercent = 100u;`n", 1)
}
Patch-File "src/gfx/d3d11_device_core.cpp" {
    param($t)
    $needle = "const bool needDsSrv = !virtGpu || (g_cfg.ambientOcclusion > 0u);"
    if (!$t.Contains($needle)) { throw "Stage 2 anchor missing: needDsSrv" }
    $insert = @'
const bool needDsSrv = !virtGpu || (g_cfg.ambientOcclusion > 0u);
const uint32_t scalePercent =
    (g_cfg.renderScalePercent >= 50u && g_cfg.renderScalePercent <= 100u &&
     (g_cfg.renderScalePercent % 5u) == 0u) ? g_cfg.renderScalePercent : 100u;
const UINT targetW = (std::max)(64u, static_cast<UINT>((static_cast<uint64_t>(w) * scalePercent + 50u) / 100u));
const UINT targetH = (std::max)(64u, static_cast<UINT>((static_cast<uint64_t>(h) * scalePercent + 50u) / 100u));
'@
    $t = $t.Replace($needle, $insert)
    $t = Replace-Once $t "D3D11_TEXTURE2D_DESC cd{ w, h, 1u, 1u, DXGI_FORMAT_B8G8R8A8_UNORM," "D3D11_TEXTURE2D_DESC cd{ targetW, targetH, 1u, 1u, DXGI_FORMAT_B8G8R8A8_UNORM," "color target allocation"
    $t = Replace-Once $t "D3D11_TEXTURE2D_DESC dd{ w, h, 1u, 1u, dFmt," "D3D11_TEXTURE2D_DESC dd{ targetW, targetH, 1u, 1u, dFmt," "depth target allocation"
    $needle = 'm_scissor = { 0, 0, static_cast<LONG>(w), static_cast<LONG>(h) };'
    if (!$t.Contains($needle)) { throw "Stage 2 anchor missing: CreateMainTargets scissor" }
    $tail = @'
m_appliedRenderScalePercent = scalePercent;
if (scalePercent != 100u)
`tLogInfo("RenderScale: logical %ux%u -> physical %ux%u (%u%%)", w, h, targetW, targetH, scalePercent);
'@.Replace('`t', [string][char]9)
    $replacement = $needle + "`n`t" + $tail
    $t = $t.Replace($needle, $replacement)
    return $t
}
Patch-File "src/gfx/d3d11_presenter.h" {
    param($t)
    $old = @'
	void            Drain();
'@
    $new = @'
	void            Drain();
	void            InvalidateReplayCache() { m_exec.InvalidateReplayCache(); }
'@
    return Replace-Once $t $old $new "presenter cache invalidation"
}
Patch-File "src/gfx/d3d11_device_core.cpp" {
    param($t)
    $old = @'
	if (curFrameId == 300u || curFrameId == 600u || curFrameId == 1000u)
		LogInfo("SimFrame %llu reached (RenderFPS=%.1f)", static_cast<unsigned long long>(curFrameId), m_presenter.MeasuredRenderFps());

	const uint64_t nextFrameId = m_frameId.fetch_add(1u, std::memory_order_acq_rel) + 1u;
'@
    $new = @'
	if (curFrameId == 300u || curFrameId == 600u || curFrameId == 1000u)
		LogInfo("SimFrame %llu reached (RenderFPS=%.1f)", static_cast<unsigned long long>(curFrameId), m_presenter.MeasuredRenderFps());

	if (m_appliedRenderScalePercent != g_cfg.renderScalePercent) {
		m_presenter.Drain();
		m_presenter.InvalidateReplayCache();
		const D3DVIEWPORT9 savedVp = m_vp;
		const RECT savedScissor = m_scissor;
		if (CreateMainTargets(m_pp.BackBufferWidth, m_pp.BackBufferHeight)) {
			m_vp = savedVp;
			m_scissor = savedScissor;
			LogInfo("RenderScale applied live: %u%%", m_appliedRenderScalePercent);
		} else {
			g_cfg.renderScalePercent = m_appliedRenderScalePercent;
			SaveConfig();
			LogWarn("RenderScale allocation failed; restored %u%%", m_appliedRenderScalePercent);
		}
	}

	const uint64_t nextFrameId = m_frameId.fetch_add(1u, std::memory_order_acq_rel) + 1u;
'@
    return Replace-Once $t $old $new "live scale transition"
}

# Keep the virtual-GPU depth SRV physically matched to the color resource.
Patch-File "src/gfx/d3d11_device_core.cpp" {
    param($t)
    $old = @'
		const UINT w = m_mainDepth->Desc().Width, h = m_mainDepth->Desc().Height;
		D3D11_TEXTURE2D_DESC cDesc{};
		if (m_mainColor->D3DTex()) m_mainColor->D3DTex()->GetDesc(&cDesc);
		const DXGI_SAMPLE_DESC sDesc = (cDesc.SampleDesc.Count > 1u) ? cDesc.SampleDesc : DXGI_SAMPLE_DESC{ 1u, 0u };
'@
    $new = @'
		const UINT logicalW = m_mainDepth->Desc().Width, logicalH = m_mainDepth->Desc().Height;
		D3D11_TEXTURE2D_DESC cDesc{};
		if (m_mainColor->D3DTex()) m_mainColor->D3DTex()->GetDesc(&cDesc);
		const UINT w = cDesc.Width ? cDesc.Width : logicalW;
		const UINT h = cDesc.Height ? cDesc.Height : logicalH;
		const DXGI_SAMPLE_DESC sDesc = (cDesc.SampleDesc.Count > 1u) ? cDesc.SampleDesc : DXGI_SAMPLE_DESC{ 1u, 0u };
'@
    $t = Replace-Once $t $old $new "virtual depth physical size"
    return Replace-Once $t "m_mainDepth->UpdateMainTargets(dTex, nullptr, dDsv, dSrv, w, h);" "m_mainDepth->UpdateMainTargets(dTex, nullptr, dDsv, dSrv, logicalW, logicalH);" "virtual depth logical descriptor"
}

# Executor state for logical D3D9 coordinates and physical D3D11 dimensions.
Patch-File "src/gfx/d3d11_cmd_stream.h" {
    param($t)
    $oldPublic = @'
	void BlitCursorOverlay(ID3D11RenderTargetView *dstRtv, UINT dstW, UINT dstH,
	                       ID3D11ShaderResourceView *cursorSrv, int dstX, int dstY, UINT curW, UINT curH);
'@
    $newPublic = @'
	void BlitCursorOverlay(ID3D11RenderTargetView *dstRtv, UINT dstW, UINT dstH,
	                       ID3D11ShaderResourceView *cursorSrv, int dstX, int dstY, UINT curW, UINT curH);
	void CompositeNativeHudLayers(ID3D11RenderTargetView *targetRtv, UINT width, UINT height);
'@
    $t = Replace-Once $t $oldPublic $newPublic "native HUD compositor API"
    $oldInfo = @'
		bool             has3dAoWorld = false, mainIsMsaa = false;
		uint32_t         last3dAoCmdOff = UINT32_MAX, msaa2dStartOff = UINT32_MAX;
'@
    $newInfo = @'
		bool             has3dAoWorld = false, mainIsMsaa = false;
		uint32_t         mainLogicalW = 0u, mainLogicalH = 0u, mainPhysicalW = 0u, mainPhysicalH = 0u;
		uint32_t         last3dAoCmdOff = UINT32_MAX, msaa2dStartOff = UINT32_MAX;
'@
    $t = Replace-Once $t $oldInfo $newInfo "MainTargetInfo dimensions"
    $oldDecl = @'
	void            RestoreVpScissor();
'@
    $newDecl = @'
	D3DVIEWPORT9    BuildRenderViewport(const D3DVIEWPORT9 &vp) const;
	RECT            BuildRenderScissor(const RECT &rc) const;
	void            RestoreVpScissor();
'@
    $t = Replace-Once $t $oldDecl $newDecl "viewport transform declarations"
    $t = Replace-Once $t "uint32_t m_simSnapW = 0, m_simSnapH = 0, m_curRtW = 0, m_curRtH = 0, m_simSnapSamples = 1u;" "uint32_t m_simSnapW = 0, m_simSnapH = 0, m_curRtW = 0, m_curRtH = 0, m_curRtPhysicalW = 0, m_curRtPhysicalH = 0, m_simSnapSamples = 1u;" "active RT physical dimensions"
    $oldState = @'
	const D3DMATRIX          *m_replayLiveView        = nullptr;
	ID3D11RenderTargetView   *m_execMainRtv           = nullptr;
'@
    $newState = @'
	const D3DMATRIX          *m_replayLiveView        = nullptr;
	ID3D11RenderTargetView   *m_execMainRtv           = nullptr;
	uint32_t                  m_mainLogicalW = 0u, m_mainLogicalH = 0u, m_mainPhysicalW = 0u, m_mainPhysicalH = 0u;
	float                     m_mainScaleX = 1.0f, m_mainScaleY = 1.0f;
	bool                      m_mainScaled = false;
'@
    return Replace-Once $t $oldState $newState "executor scale state"
}

Patch-File "src/gfx/d3d11_exec_init.cpp" {
    param($t)
    $oldPhysical = @'
			mainW = td.Width; mainH = td.Height;
			info.mainIsMsaa = (td.SampleDesc.Count > 1u && td.Format == DXGI_FORMAT_B8G8R8A8_UNORM && td.MipLevels == 1u && td.ArraySize == 1u);
'@
    $newPhysical = @'
			mainW = td.Width; mainH = td.Height;
			info.mainPhysicalW = mainW; info.mainPhysicalH = mainH;
			info.mainIsMsaa = (td.SampleDesc.Count > 1u && td.Format == DXGI_FORMAT_B8G8R8A8_UNORM && td.MipLevels == 1u && td.ArraySize == 1u);
'@
    $t = Replace-Once $t $oldPhysical $newPhysical "physical main dimensions"
    $oldLogical = @'
			scanOnMain = (c.rtv == mainRtv);
			scanRtW = c.rtW; scanRtH = c.rtH;
'@
    $newLogical = @'
			scanOnMain = (c.rtv == mainRtv);
			scanRtW = c.rtW; scanRtH = c.rtH;
			if (scanOnMain) { info.mainLogicalW = c.rtW; info.mainLogicalH = c.rtH; }
'@
    return Replace-Once $t $oldLogical $newLogical "logical main dimensions"
}

Patch-File "src/gfx/d3d11_hud_cache.cpp" {
    param($t)
    $oldBegin = @'
	m_ctx->ClearRenderTargetView(slot.rtv, kZero);
	m_ctx->OMSetRenderTargets(1, &slot.rtv, nullptr);
	m_hudCaptureIdx = idx;
	m_hudCapturing  = true;
	m_dirtyFlags   |= 0x0088u;
	return true;
'@
    $newBegin = @'
	m_ctx->ClearRenderTargetView(slot.rtv, kZero);
	m_ctx->OMSetRenderTargets(1, &slot.rtv, nullptr);
	m_hudCaptureIdx = idx;
	m_hudCapturing  = true;
	D3D11_VIEWPORT nativeVp{
		static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
		static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height),
		1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ
	};
	m_ctx->RSSetViewports(1, &nativeVp);
	D3D11_RECT nativeScissor{ m_scissor.left, m_scissor.top, m_scissor.right, m_scissor.bottom };
	m_ctx->RSSetScissorRects(1, &nativeScissor);
	m_boundVp = m_vp; m_boundVpValid = true;
	m_boundScissor = m_scissor; m_boundScissorValid = true;
	m_dirtyFlags   |= 0x0088u;
	return true;
'@
    $t = Replace-Once $t $oldBegin $newBegin "native HUD capture viewport"

    $oldBind = @'
	bool changedRt = true;
	if (m_recordingReplayCl) {
		m_ctx->OMSetRenderTargets(1, &targetRtv, m_curDsv);
'@
    $newBind = @'
	bool changedRt = true;
	ID3D11DepthStencilView *targetDsv = (targetRtv == m_curRtv) ? m_curDsv : nullptr;
	if (m_recordingReplayCl) {
		m_ctx->OMSetRenderTargets(1, &targetRtv, targetDsv);
'@
    $t = Replace-Once $t $oldBind $newBind "HUD composition depth binding"
    $t = Replace-Once $t "if (changedRt) m_ctx->OMSetRenderTargets(1, &targetRtv, m_curDsv);" "if (changedRt) m_ctx->OMSetRenderTargets(1, &targetRtv, targetDsv);" "HUD composition depth restore"

    $oldRestore = @'
	D3D11_VIEWPORT rvp{
		static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
		static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height),
		1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ
	};
'@
    $newRestore = @'
	const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
	D3D11_VIEWPORT rvp{
		static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y),
		static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height),
		1.0f - renderVp.MaxZ, 1.0f - renderVp.MinZ
	};
'@
    $t = Replace-Once $t $oldRestore $newRestore "scaled HUD restore viewport"

    $oldFn = @'
void D3D11Executor::RestoreVpScissor()
{
	if (!m_ctx) return;
	if (!m_boundVpValid || memcmp(&m_boundVp, &m_vp, sizeof(m_vp)) != 0) {
		D3D11_VIEWPORT rvp{
			static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
			static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height),
			1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ
		};
		m_ctx->RSSetViewports(1, &rvp);
		m_boundVp      = m_vp;
		m_boundVpValid = true;
	}
	if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &m_scissor, sizeof(m_scissor)) != 0)) {
		D3D11_RECT dr{ m_scissor.left, m_scissor.top, m_scissor.right, m_scissor.bottom };
		m_ctx->RSSetScissorRects(1, &dr);
		m_boundScissor      = m_scissor;
		m_boundScissorValid = true;
	}
}
'@
    $newFn = @'
D3DVIEWPORT9 D3D11Executor::BuildRenderViewport(const D3DVIEWPORT9 &vp) const
{
	D3DVIEWPORT9 out = vp;
	if (!m_mainScaled || m_hudCapturing || m_curRtv != m_execMainRtv ||
	    m_mainLogicalW == 0u || m_mainLogicalH == 0u)
		return out;
	const UINT x0 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.X) * m_mainScaleX + 0.5f)));
	const UINT y0 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.Y) * m_mainScaleY + 0.5f)));
	const UINT x1 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.X + vp.Width) * m_mainScaleX + 0.5f)));
	const UINT y1 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.Y + vp.Height) * m_mainScaleY + 0.5f)));
	out.X = (std::min)(x0, m_mainPhysicalW);
	out.Y = (std::min)(y0, m_mainPhysicalH);
	out.Width = vp.Width ? (std::max)(1u, (std::min)(x1, m_mainPhysicalW) > out.X ? (std::min)(x1, m_mainPhysicalW) - out.X : 1u) : 0u;
	out.Height = vp.Height ? (std::max)(1u, (std::min)(y1, m_mainPhysicalH) > out.Y ? (std::min)(y1, m_mainPhysicalH) - out.Y : 1u) : 0u;
	return out;
}

RECT D3D11Executor::BuildRenderScissor(const RECT &rc) const
{
	RECT out = rc;
	if (!m_mainScaled || m_hudCapturing || m_curRtv != m_execMainRtv ||
	    m_mainLogicalW == 0u || m_mainLogicalH == 0u)
		return out;
	out.left = static_cast<LONG>(floorf(static_cast<float>(rc.left) * m_mainScaleX));
	out.top = static_cast<LONG>(floorf(static_cast<float>(rc.top) * m_mainScaleY));
	out.right = static_cast<LONG>(ceilf(static_cast<float>(rc.right) * m_mainScaleX));
	out.bottom = static_cast<LONG>(ceilf(static_cast<float>(rc.bottom) * m_mainScaleY));
	out.left = (std::max)(0L, out.left);
	out.top = (std::max)(0L, out.top);
	out.right = (std::min)(static_cast<LONG>(m_mainPhysicalW), out.right);
	out.bottom = (std::min)(static_cast<LONG>(m_mainPhysicalH), out.bottom);
	return out;
}

void D3D11Executor::CompositeNativeHudLayers(ID3D11RenderTargetView *targetRtv, UINT width, UINT height)
{
	if (!m_mainScaled || !m_ctx || !targetRtv || width == 0u || height == 0u)
		return;
	for (uint32_t i = 0u; i < 2u; ++i) {
		const HudLayerSlot &slot = m_hudLayers[i];
		if (slot.valid && slot.seq == m_curFrameSeq && slot.tileMask != 0u)
			CompositeHudLayer(i, targetRtv, width, height, false);
	}
}

void D3D11Executor::RestoreVpScissor()
{
	if (!m_ctx) return;
	const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
	if (!m_boundVpValid || memcmp(&m_boundVp, &renderVp, sizeof(renderVp)) != 0) {
		D3D11_VIEWPORT rvp{
			static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y),
			static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height),
			1.0f - renderVp.MaxZ, 1.0f - renderVp.MinZ
		};
		m_ctx->RSSetViewports(1, &rvp);
		m_boundVp = renderVp;
		m_boundVpValid = true;
	}
	const RECT renderScissor = BuildRenderScissor(m_scissor);
	if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &renderScissor, sizeof(renderScissor)) != 0)) {
		D3D11_RECT dr{ renderScissor.left, renderScissor.top, renderScissor.right, renderScissor.bottom };
		m_ctx->RSSetScissorRects(1, &dr);
		m_boundScissor = renderScissor;
		m_boundScissorValid = true;
	}
}
'@
    return Replace-Once $t $oldFn $newFn "viewport scale helpers and native composer"
}

Patch-File "src/gfx/d3d11_cmd_stream.cpp" {
    param($t)
    $oldAnalysis = @'
	if (!keepReplay && !mtHit) {
		mtInfo = AnalyzeMainTarget(buf, mainRtv, mainColorRes, !isReplay);
		if (!isReplay) { m_cachedMtInfo = mtInfo; m_cachedMtSeq = buf.FrameSeq(); m_cachedMtRtv = mainRtv; }
	}
	const bool effReusesOff = mtInfo.reusesOffscreenRt && !(isReplay && mtInfo.smallOffReuseOk);
'@
    $newAnalysis = @'
	if (!keepReplay && !mtHit) {
		mtInfo = AnalyzeMainTarget(buf, mainRtv, mainColorRes, !isReplay);
		if (!isReplay) { m_cachedMtInfo = mtInfo; m_cachedMtSeq = buf.FrameSeq(); m_cachedMtRtv = mainRtv; }
	}
	m_mainLogicalW = mtInfo.mainLogicalW;
	m_mainLogicalH = mtInfo.mainLogicalH;
	m_mainPhysicalW = mtInfo.mainPhysicalW;
	m_mainPhysicalH = mtInfo.mainPhysicalH;
	m_mainScaleX = (m_mainLogicalW > 0u) ? static_cast<float>(m_mainPhysicalW) / static_cast<float>(m_mainLogicalW) : 1.0f;
	m_mainScaleY = (m_mainLogicalH > 0u) ? static_cast<float>(m_mainPhysicalH) / static_cast<float>(m_mainLogicalH) : 1.0f;
	m_mainScaled = (m_mainLogicalW > 0u && m_mainLogicalH > 0u &&
	                m_mainPhysicalW > 0u && m_mainPhysicalH > 0u &&
	                (m_mainPhysicalW < m_mainLogicalW || m_mainPhysicalH < m_mainLogicalH));
	const bool effReusesOff = mtInfo.reusesOffscreenRt && !(isReplay && mtInfo.smallOffReuseOk);
'@
    $t = Replace-Once $t $oldAnalysis $newAnalysis "derive logical and physical scale"
    $t = Replace-Once $t "(isReplay || !mtInfo.reusesOffscreenRt);" "(isReplay || !mtInfo.reusesOffscreenRt) && !m_mainScaled;" "disable direct backbuffer optimization"
    $t = Replace-Once $t "const bool wantMsaa2d = !keepReplay && !directToBb && !m_prepSkipDraw && mtInfo.mainIsMsaa &&" "const bool wantMsaa2d = !keepReplay && !directToBb && !m_mainScaled && !m_prepSkipDraw && mtInfo.mainIsMsaa &&" "disable MSAA 2D resolve plane"
    $t = Replace-Once $t "(effectiveMainRtv != nullptr) && !dumping &&" "(effectiveMainRtv != nullptr) && !m_mainScaled && !dumping &&" "disable recorded replay command list"
    $t = Replace-Once $t "if (TryExecuteReplayCl(buf, isReplay, dumping, liveViewOverride, mainRtv, overrideMainRtv, subTickAlpha, projScale, radarDYaw, clDirectBb))" "if (!m_mainScaled && TryExecuteReplayCl(buf, isReplay, dumping, liveViewOverride, mainRtv, overrideMainRtv, subTickAlpha, projScale, radarDYaw, clDirectBb))" "skip replay command list while scaled"

    $oldTargets = @'
			m_curRtv = boundRtv; m_curDsv = boundDsv; m_curDsSrv = (isMainTarget && msaa2dActive) ? nullptr : c.dsSrv;
			m_curRtW = c.rtW; m_curRtH = c.rtH;
'@
    $newTargets = @'
			m_curRtv = boundRtv; m_curDsv = boundDsv; m_curDsSrv = (isMainTarget && msaa2dActive) ? nullptr : c.dsSrv;
			m_curRtW = c.rtW; m_curRtH = c.rtH;
			m_curRtPhysicalW = c.rtW; m_curRtPhysicalH = c.rtH;
			if (m_curRtRes) {
				ID3D11Texture2D *rtTex = nullptr;
				if (SUCCEEDED(m_curRtRes->QueryInterface(IID_PPV_ARGS(&rtTex))) && rtTex) {
					D3D11_TEXTURE2D_DESC rtDesc{}; rtTex->GetDesc(&rtDesc);
					m_curRtPhysicalW = rtDesc.Width; m_curRtPhysicalH = rtDesc.Height;
					rtTex->Release();
				}
			}
'@
    $t = Replace-Once $t $oldTargets $newTargets "active physical target dimensions"

    $oldVp = @'
			if (!m_boundVpValid || memcmp(&m_boundVp, &c.vp, sizeof(m_vp)) != 0) {
				D3D11_VIEWPORT dv{ static_cast<float>(c.vp.X), static_cast<float>(c.vp.Y), static_cast<float>(c.vp.Width), static_cast<float>(c.vp.Height), 1.0f - c.vp.MaxZ, 1.0f - c.vp.MinZ };
				m_ctx->RSSetViewports(1, &dv); m_boundVp = c.vp; m_boundVpValid = true;
			}
'@
    $newVp = @'
			const D3DVIEWPORT9 renderVp = BuildRenderViewport(c.vp);
			if (!m_boundVpValid || memcmp(&m_boundVp, &renderVp, sizeof(renderVp)) != 0) {
				D3D11_VIEWPORT dv{ static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y), static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height), 1.0f - renderVp.MaxZ, 1.0f - renderVp.MinZ };
				m_ctx->RSSetViewports(1, &dv); m_boundVp = renderVp; m_boundVpValid = true;
			}
'@
    $t = Replace-Once $t $oldVp $newVp "scaled viewport binding"

    $oldSc = @'
			if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &c.rc, sizeof(m_scissor)) != 0)) {
				D3D11_RECT dr{ c.rc.left, c.rc.top, c.rc.right, c.rc.bottom };
				m_ctx->RSSetScissorRects(1, &dr); m_boundScissor = c.rc; m_boundScissorValid = true;
			}
'@
    $newSc = @'
			const RECT renderScissor = BuildRenderScissor(c.rc);
			if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &renderScissor, sizeof(renderScissor)) != 0)) {
				D3D11_RECT dr{ renderScissor.left, renderScissor.top, renderScissor.right, renderScissor.bottom };
				m_ctx->RSSetScissorRects(1, &dr); m_boundScissor = renderScissor; m_boundScissorValid = true;
			}
'@
    $t = Replace-Once $t $oldSc $newSc "scaled scissor binding"
    $t = Replace-Once $t "CmdClear cc = c; cc.rtv = clearRtv; ExecuteClippedClear(cc);" "CmdClear cc = c; cc.rtv = clearRtv; if (targetsMain && m_mainScaled) cc.rect = BuildRenderScissor(c.rect); ExecuteClippedClear(cc);" "scaled clipped clear"

    $t = Replace-Once $t "if (!keepReplay && mtInfo.cfFold.valid) {" "if (!keepReplay && mtInfo.cfFold.valid && !m_mainScaled) {" "disable folded color filter for scaled target"

    $oldHbao = @'
			m_hbao.Apply(m_ctx, m_curRtv, m_curDsv, m_curDsSrv, m_vp, m_curRtW, m_curRtH, mtInfo.last3dProj,
'@
    $newHbao = @'
			const D3DVIEWPORT9 hbaoVp = BuildRenderViewport(m_vp);
			const UINT hbaoW = m_curRtPhysicalW ? m_curRtPhysicalW : m_curRtW;
			const UINT hbaoH = m_curRtPhysicalH ? m_curRtPhysicalH : m_curRtH;
			m_hbao.Apply(m_ctx, m_curRtv, m_curDsv, m_curDsSrv, hbaoVp, hbaoW, hbaoH, mtInfo.last3dProj,
'@
    $t = Replace-Once $t $oldHbao $newHbao "HBAO physical resolution"

    $oldHudFinish = @'
				if (m_hudCapturing) EndHudCaptureAndComposite(activeHudIdx, activeMainRtv, false);
				else { hudSkipping = false; RestoreVpScissor(); }
'@
    $newHudFinish = @'
				if (m_hudCapturing) {
					EndHudCaptureAndComposite(activeHudIdx, m_mainScaled ? nullptr : activeMainRtv, false);
					if (m_mainScaled) {
						m_ctx->OMSetRenderTargets(1u, &activeMainRtv, m_curDsv);
						RestoreVpScissor();
					}
				} else { hudSkipping = false; RestoreVpScissor(); }
'@
    $t = Replace-Once $t $oldHudFinish $newHudFinish "finish native HUD capture"

    $oldHudCached = @'
				} else if (spanCached[activeHudIdx]) {
					CompositeHudLayer(activeHudIdx, activeMainRtv, m_curRtW, m_curRtH, mtInfo.hudSpans[activeHudIdx].isTailOfFrame);
					if (mtInfo.hudSpans[activeHudIdx].isTailOfFrame) break;
					hudSkipping = true;
'@
    $newHudCached = @'
				} else if (spanCached[activeHudIdx]) {
					if (!m_mainScaled)
						CompositeHudLayer(activeHudIdx, activeMainRtv, m_curRtW, m_curRtH, mtInfo.hudSpans[activeHudIdx].isTailOfFrame);
					if (mtInfo.hudSpans[activeHudIdx].isTailOfFrame) break;
					hudSkipping = true;
'@
    $t = Replace-Once $t $oldHudCached $newHudCached "defer cached native HUD layer"

    $oldHudEnd = @'
	if (m_hudCapturing) EndHudCaptureAndComposite(m_hudCaptureIdx, activeMainRtv, mtInfo.hudSpans[m_hudCaptureIdx].isTailOfFrame);
'@
    $newHudEnd = @'
	if (m_hudCapturing) {
		const uint32_t captureIdx = m_hudCaptureIdx;
		EndHudCaptureAndComposite(captureIdx, m_mainScaled ? nullptr : activeMainRtv, mtInfo.hudSpans[captureIdx].isTailOfFrame);
		if (m_mainScaled) {
			m_ctx->OMSetRenderTargets(1u, &activeMainRtv, m_curDsv);
			RestoreVpScissor();
		}
	}
'@
    return Replace-Once $t $oldHudEnd $newHudEnd "finish trailing native HUD span"
}

Patch-File "src/gfx/d3d11_exec_bind.cpp" {
    param($t)
    $oldHalf = @'
			uint32_t halfPxX = 0u, halfPxY = 0u;
			if (UsesD3D9HalfPxOffset(m_curDsv != nullptr, m_rs[D3DRS_ZENABLE], m_rs[D3DRS_ZFUNC])) {
				const uint32_t vpW = m_vp.Width ? m_vp.Width : m_curRtW, vpH = m_vp.Height ? m_vp.Height : m_curRtH;
'@
    $newHalf = @'
			uint32_t halfPxX = 0u, halfPxY = 0u;
			if (UsesD3D9HalfPxOffset(m_curDsv != nullptr, m_rs[D3DRS_ZENABLE], m_rs[D3DRS_ZFUNC])) {
				const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
				const uint32_t vpW = renderVp.Width ? renderVp.Width : m_curRtPhysicalW, vpH = renderVp.Height ? renderVp.Height : m_curRtPhysicalH;
'@
    $t = Replace-Once $t $oldHalf $newHalf "physical half pixel offset"
    $oldCb = @'
				FillVsFrameCb(fcb, activeView, m_proj, m_vp, useLiveView, m_replayProjScale,
'@
    $newCb = @'
				const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
				FillVsFrameCb(fcb, activeView, m_proj, renderVp, useLiveView, m_replayProjScale,
'@
    return Replace-Once $t $oldCb $newCb "FFP physical viewport constants"
}

Patch-File "src/gfx/d3d11_exec_retained.cpp" {
    param($t)
    $oldWorld = @'
			D3D11_VIEWPORT dvp{ static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
			                    static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height), 0.0f, 1.0f };
			m_ctx->RSSetViewports(1, &dvp);
			bool wtUsed = false, wtAbort = false;
			m_worldText.Draw(m_ctx, useView, useProj, m_vp.Width, m_vp.Height,
'@
    $newWorld = @'
			const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
			D3D11_VIEWPORT dvp{ static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y),
			                    static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height), 0.0f, 1.0f };
			m_ctx->RSSetViewports(1, &dvp);
			bool wtUsed = false, wtAbort = false;
			m_worldText.Draw(m_ctx, useView, useProj, renderVp.Width, renderVp.Height,
'@
    $t = Replace-Once $t $oldWorld $newWorld "world text scene viewport"
    $oldRestore = @'
			D3D11_VIEWPORT rvp{ static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
			                    static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height), 1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ };
'@
    $newRestore = @'
			const D3DVIEWPORT9 restoreVp = BuildRenderViewport(m_vp);
			D3D11_VIEWPORT rvp{ static_cast<float>(restoreVp.X), static_cast<float>(restoreVp.Y),
			                    static_cast<float>(restoreVp.Width), static_cast<float>(restoreVp.Height), 1.0f - restoreVp.MaxZ, 1.0f - restoreVp.MinZ };
'@
    return Replace-Once $t $oldRestore $newRestore "world text viewport restore"
}

Patch-File "src/gfx/d3d11_device_draw.cpp" {
    param($t)
    $old = @'
	outEnv.rtWidth  = m_curRT ? m_curRT->Desc().Width  : m_pp.BackBufferWidth;
	outEnv.rtHeight = m_curRT ? m_curRT->Desc().Height : m_pp.BackBufferHeight;
'@
    $new = @'
	outEnv.rtWidth  = m_curRT ? m_curRT->Desc().Width  : m_pp.BackBufferWidth;
	outEnv.rtHeight = m_curRT ? m_curRT->Desc().Height : m_pp.BackBufferHeight;
	if (m_curRT && m_curRT->D3DTex()) {
		D3D11_TEXTURE2D_DESC rtDesc{};
		m_curRT->D3DTex()->GetDesc(&rtDesc);
		if (rtDesc.Width > 0u && rtDesc.Height > 0u) {
			outEnv.rtWidth = rtDesc.Width;
			outEnv.rtHeight = rtDesc.Height;
		}
	}
'@
    return Replace-Once $t $old $new "Retained Hi-Z physical dimensions"
}

Patch-File "src/gfx/d3d11_presenter.cpp" {
    param($t)
    $old = @'
		if (m_overlayFn && (UiIsHudVisible() || UiIsMenuOpen() || UiIsDebugHud()))
			m_overlayFn(m_dev, m_ctx, m_bbRtv, m_swapW, m_swapH);
'@
    $new = @'
		m_exec.CompositeNativeHudLayers(m_bbRtv, m_swapW, m_swapH);
		if (m_overlayFn && (UiIsHudVisible() || UiIsMenuOpen() || UiIsDebugHud()))
			m_overlayFn(m_dev, m_ctx, m_bbRtv, m_swapW, m_swapH);
'@
    return Replace-Once $t $old $new "native HUD composite after scene upscale"
}
Patch-File "src/ui/overlay_commands.cpp" {
    param($t)
    $t = $t.Replace("stored setting; renderer integration is not active yet", "active scene scale")
    $t = $t.Replace("renderer integration is the next stage", "applied to the 3D scene")
    $t = $t.Replace("render-target scaling is not enabled in this stage", "D3D11 color/depth targets are scaled")
    return $t
}

Write-Host "Stage 2 D3D11 RenderScale integration applied."

    if (![regex]::IsMatch($t, $tailPattern)) { throw "Stage 2 anchor missing: CreateMainTargets tail" }
    $tailInsert = "`tm_scissor = { 0, 0, static_cast<LONG>(w), static_cast<LONG>(h) };`n`t$m_appliedRenderScalePercent = scalePercent;`n`tif (scalePercent != 100u)`n`t`tLogInfo(`"RenderScale: logical %ux%u -> physical %ux%u (%u%%)`", w, h, targetW, targetH, scalePercent);`n`treturn true;"
    return [regex]::Replace($t, $tailPattern, $tailInsert, 1)
}
Patch-File "src/gfx/d3d11_presenter.h" {
    param($t)
    $old = @'
	void            Drain();
'@
    $new = @'
	void            Drain();
	void            InvalidateReplayCache() { m_exec.InvalidateReplayCache(); }
'@
    return Replace-Once $t $old $new "presenter cache invalidation"
}
Patch-File "src/gfx/d3d11_device_core.cpp" {
    param($t)
    $old = @'
	if (curFrameId == 300u || curFrameId == 600u || curFrameId == 1000u)
		LogInfo("SimFrame %llu reached (RenderFPS=%.1f)", static_cast<unsigned long long>(curFrameId), m_presenter.MeasuredRenderFps());

	const uint64_t nextFrameId = m_frameId.fetch_add(1u, std::memory_order_acq_rel) + 1u;
'@
    $new = @'
	if (curFrameId == 300u || curFrameId == 600u || curFrameId == 1000u)
		LogInfo("SimFrame %llu reached (RenderFPS=%.1f)", static_cast<unsigned long long>(curFrameId), m_presenter.MeasuredRenderFps());

	if (m_appliedRenderScalePercent != g_cfg.renderScalePercent) {
		m_presenter.Drain();
		m_presenter.InvalidateReplayCache();
		const D3DVIEWPORT9 savedVp = m_vp;
		const RECT savedScissor = m_scissor;
		if (CreateMainTargets(m_pp.BackBufferWidth, m_pp.BackBufferHeight)) {
			m_vp = savedVp;
			m_scissor = savedScissor;
			LogInfo("RenderScale applied live: %u%%", m_appliedRenderScalePercent);
		} else {
			g_cfg.renderScalePercent = m_appliedRenderScalePercent;
			SaveConfig();
			LogWarn("RenderScale allocation failed; restored %u%%", m_appliedRenderScalePercent);
		}
	}

	const uint64_t nextFrameId = m_frameId.fetch_add(1u, std::memory_order_acq_rel) + 1u;
'@
    return Replace-Once $t $old $new "live scale transition"
}

# Keep the virtual-GPU depth SRV physically matched to the color resource.
Patch-File "src/gfx/d3d11_device_core.cpp" {
    param($t)
    $old = @'
		const UINT w = m_mainDepth->Desc().Width, h = m_mainDepth->Desc().Height;
		D3D11_TEXTURE2D_DESC cDesc{};
		if (m_mainColor->D3DTex()) m_mainColor->D3DTex()->GetDesc(&cDesc);
		const DXGI_SAMPLE_DESC sDesc = (cDesc.SampleDesc.Count > 1u) ? cDesc.SampleDesc : DXGI_SAMPLE_DESC{ 1u, 0u };
'@
    $new = @'
		const UINT logicalW = m_mainDepth->Desc().Width, logicalH = m_mainDepth->Desc().Height;
		D3D11_TEXTURE2D_DESC cDesc{};
		if (m_mainColor->D3DTex()) m_mainColor->D3DTex()->GetDesc(&cDesc);
		const UINT w = cDesc.Width ? cDesc.Width : logicalW;
		const UINT h = cDesc.Height ? cDesc.Height : logicalH;
		const DXGI_SAMPLE_DESC sDesc = (cDesc.SampleDesc.Count > 1u) ? cDesc.SampleDesc : DXGI_SAMPLE_DESC{ 1u, 0u };
'@
    $t = Replace-Once $t $old $new "virtual depth physical size"
    return Replace-Once $t "m_mainDepth->UpdateMainTargets(dTex, nullptr, dDsv, dSrv, w, h);" "m_mainDepth->UpdateMainTargets(dTex, nullptr, dDsv, dSrv, logicalW, logicalH);" "virtual depth logical descriptor"
}

# Executor state for logical D3D9 coordinates and physical D3D11 dimensions.
Patch-File "src/gfx/d3d11_cmd_stream.h" {
    param($t)
    $oldPublic = @'
	void BlitCursorOverlay(ID3D11RenderTargetView *dstRtv, UINT dstW, UINT dstH,
	                       ID3D11ShaderResourceView *cursorSrv, int dstX, int dstY, UINT curW, UINT curH);
'@
    $newPublic = @'
	void BlitCursorOverlay(ID3D11RenderTargetView *dstRtv, UINT dstW, UINT dstH,
	                       ID3D11ShaderResourceView *cursorSrv, int dstX, int dstY, UINT curW, UINT curH);
	void CompositeNativeHudLayers(ID3D11RenderTargetView *targetRtv, UINT width, UINT height);
'@
    $t = Replace-Once $t $oldPublic $newPublic "native HUD compositor API"
    $oldInfo = @'
		bool             has3dAoWorld = false, mainIsMsaa = false;
		uint32_t         last3dAoCmdOff = UINT32_MAX, msaa2dStartOff = UINT32_MAX;
'@
    $newInfo = @'
		bool             has3dAoWorld = false, mainIsMsaa = false;
		uint32_t         mainLogicalW = 0u, mainLogicalH = 0u, mainPhysicalW = 0u, mainPhysicalH = 0u;
		uint32_t         last3dAoCmdOff = UINT32_MAX, msaa2dStartOff = UINT32_MAX;
'@
    $t = Replace-Once $t $oldInfo $newInfo "MainTargetInfo dimensions"
    $oldDecl = @'
	void            RestoreVpScissor();
'@
    $newDecl = @'
	D3DVIEWPORT9    BuildRenderViewport(const D3DVIEWPORT9 &vp) const;
	RECT            BuildRenderScissor(const RECT &rc) const;
	void            RestoreVpScissor();
'@
    $t = Replace-Once $t $oldDecl $newDecl "viewport transform declarations"
    $t = Replace-Once $t "uint32_t m_simSnapW = 0, m_simSnapH = 0, m_curRtW = 0, m_curRtH = 0, m_simSnapSamples = 1u;" "uint32_t m_simSnapW = 0, m_simSnapH = 0, m_curRtW = 0, m_curRtH = 0, m_curRtPhysicalW = 0, m_curRtPhysicalH = 0, m_simSnapSamples = 1u;" "active RT physical dimensions"
    $oldState = @'
	const D3DMATRIX          *m_replayLiveView        = nullptr;
	ID3D11RenderTargetView   *m_execMainRtv           = nullptr;
'@
    $newState = @'
	const D3DMATRIX          *m_replayLiveView        = nullptr;
	ID3D11RenderTargetView   *m_execMainRtv           = nullptr;
	uint32_t                  m_mainLogicalW = 0u, m_mainLogicalH = 0u, m_mainPhysicalW = 0u, m_mainPhysicalH = 0u;
	float                     m_mainScaleX = 1.0f, m_mainScaleY = 1.0f;
	bool                      m_mainScaled = false;
'@
    return Replace-Once $t $oldState $newState "executor scale state"
}

Patch-File "src/gfx/d3d11_exec_init.cpp" {
    param($t)
    $oldPhysical = @'
			mainW = td.Width; mainH = td.Height;
			info.mainIsMsaa = (td.SampleDesc.Count > 1u && td.Format == DXGI_FORMAT_B8G8R8A8_UNORM && td.MipLevels == 1u && td.ArraySize == 1u);
'@
    $newPhysical = @'
			mainW = td.Width; mainH = td.Height;
			info.mainPhysicalW = mainW; info.mainPhysicalH = mainH;
			info.mainIsMsaa = (td.SampleDesc.Count > 1u && td.Format == DXGI_FORMAT_B8G8R8A8_UNORM && td.MipLevels == 1u && td.ArraySize == 1u);
'@
    $t = Replace-Once $t $oldPhysical $newPhysical "physical main dimensions"
    $oldLogical = @'
			scanOnMain = (c.rtv == mainRtv);
			scanRtW = c.rtW; scanRtH = c.rtH;
'@
    $newLogical = @'
			scanOnMain = (c.rtv == mainRtv);
			scanRtW = c.rtW; scanRtH = c.rtH;
			if (scanOnMain) { info.mainLogicalW = c.rtW; info.mainLogicalH = c.rtH; }
'@
    return Replace-Once $t $oldLogical $newLogical "logical main dimensions"
}

Patch-File "src/gfx/d3d11_hud_cache.cpp" {
    param($t)
    $oldBegin = @'
	m_ctx->ClearRenderTargetView(slot.rtv, kZero);
	m_ctx->OMSetRenderTargets(1, &slot.rtv, nullptr);
	m_hudCaptureIdx = idx;
	m_hudCapturing  = true;
	m_dirtyFlags   |= 0x0088u;
	return true;
'@
    $newBegin = @'
	m_ctx->ClearRenderTargetView(slot.rtv, kZero);
	m_ctx->OMSetRenderTargets(1, &slot.rtv, nullptr);
	m_hudCaptureIdx = idx;
	m_hudCapturing  = true;
	D3D11_VIEWPORT nativeVp{
		static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
		static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height),
		1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ
	};
	m_ctx->RSSetViewports(1, &nativeVp);
	D3D11_RECT nativeScissor{ m_scissor.left, m_scissor.top, m_scissor.right, m_scissor.bottom };
	m_ctx->RSSetScissorRects(1, &nativeScissor);
	m_boundVp = m_vp; m_boundVpValid = true;
	m_boundScissor = m_scissor; m_boundScissorValid = true;
	m_dirtyFlags   |= 0x0088u;
	return true;
'@
    $t = Replace-Once $t $oldBegin $newBegin "native HUD capture viewport"

    $oldBind = @'
	bool changedRt = true;
	if (m_recordingReplayCl) {
		m_ctx->OMSetRenderTargets(1, &targetRtv, m_curDsv);
'@
    $newBind = @'
	bool changedRt = true;
	ID3D11DepthStencilView *targetDsv = (targetRtv == m_curRtv) ? m_curDsv : nullptr;
	if (m_recordingReplayCl) {
		m_ctx->OMSetRenderTargets(1, &targetRtv, targetDsv);
'@
    $t = Replace-Once $t $oldBind $newBind "HUD composition depth binding"
    $t = Replace-Once $t "if (changedRt) m_ctx->OMSetRenderTargets(1, &targetRtv, m_curDsv);" "if (changedRt) m_ctx->OMSetRenderTargets(1, &targetRtv, targetDsv);" "HUD composition depth restore"

    $oldRestore = @'
	D3D11_VIEWPORT rvp{
		static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
		static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height),
		1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ
	};
'@
    $newRestore = @'
	const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
	D3D11_VIEWPORT rvp{
		static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y),
		static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height),
		1.0f - renderVp.MaxZ, 1.0f - renderVp.MinZ
	};
'@
    $t = Replace-Once $t $oldRestore $newRestore "scaled HUD restore viewport"

    $oldFn = @'
void D3D11Executor::RestoreVpScissor()
{
	if (!m_ctx) return;
	if (!m_boundVpValid || memcmp(&m_boundVp, &m_vp, sizeof(m_vp)) != 0) {
		D3D11_VIEWPORT rvp{
			static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
			static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height),
			1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ
		};
		m_ctx->RSSetViewports(1, &rvp);
		m_boundVp      = m_vp;
		m_boundVpValid = true;
	}
	if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &m_scissor, sizeof(m_scissor)) != 0)) {
		D3D11_RECT dr{ m_scissor.left, m_scissor.top, m_scissor.right, m_scissor.bottom };
		m_ctx->RSSetScissorRects(1, &dr);
		m_boundScissor      = m_scissor;
		m_boundScissorValid = true;
	}
}
'@
    $newFn = @'
D3DVIEWPORT9 D3D11Executor::BuildRenderViewport(const D3DVIEWPORT9 &vp) const
{
	D3DVIEWPORT9 out = vp;
	if (!m_mainScaled || m_hudCapturing || m_curRtv != m_execMainRtv ||
	    m_mainLogicalW == 0u || m_mainLogicalH == 0u)
		return out;
	const UINT x0 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.X) * m_mainScaleX + 0.5f)));
	const UINT y0 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.Y) * m_mainScaleY + 0.5f)));
	const UINT x1 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.X + vp.Width) * m_mainScaleX + 0.5f)));
	const UINT y1 = static_cast<UINT>((std::max)(0.0f, floorf(static_cast<float>(vp.Y + vp.Height) * m_mainScaleY + 0.5f)));
	out.X = (std::min)(x0, m_mainPhysicalW);
	out.Y = (std::min)(y0, m_mainPhysicalH);
	out.Width = vp.Width ? (std::max)(1u, (std::min)(x1, m_mainPhysicalW) > out.X ? (std::min)(x1, m_mainPhysicalW) - out.X : 1u) : 0u;
	out.Height = vp.Height ? (std::max)(1u, (std::min)(y1, m_mainPhysicalH) > out.Y ? (std::min)(y1, m_mainPhysicalH) - out.Y : 1u) : 0u;
	return out;
}

RECT D3D11Executor::BuildRenderScissor(const RECT &rc) const
{
	RECT out = rc;
	if (!m_mainScaled || m_hudCapturing || m_curRtv != m_execMainRtv ||
	    m_mainLogicalW == 0u || m_mainLogicalH == 0u)
		return out;
	out.left = static_cast<LONG>(floorf(static_cast<float>(rc.left) * m_mainScaleX));
	out.top = static_cast<LONG>(floorf(static_cast<float>(rc.top) * m_mainScaleY));
	out.right = static_cast<LONG>(ceilf(static_cast<float>(rc.right) * m_mainScaleX));
	out.bottom = static_cast<LONG>(ceilf(static_cast<float>(rc.bottom) * m_mainScaleY));
	out.left = (std::max)(0L, out.left);
	out.top = (std::max)(0L, out.top);
	out.right = (std::min)(static_cast<LONG>(m_mainPhysicalW), out.right);
	out.bottom = (std::min)(static_cast<LONG>(m_mainPhysicalH), out.bottom);
	return out;
}

void D3D11Executor::CompositeNativeHudLayers(ID3D11RenderTargetView *targetRtv, UINT width, UINT height)
{
	if (!m_mainScaled || !m_ctx || !targetRtv || width == 0u || height == 0u)
		return;
	for (uint32_t i = 0u; i < 2u; ++i) {
		const HudLayerSlot &slot = m_hudLayers[i];
		if (slot.valid && slot.seq == m_curFrameSeq && slot.tileMask != 0u)
			CompositeHudLayer(i, targetRtv, width, height, false);
	}
}

void D3D11Executor::RestoreVpScissor()
{
	if (!m_ctx) return;
	const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
	if (!m_boundVpValid || memcmp(&m_boundVp, &renderVp, sizeof(renderVp)) != 0) {
		D3D11_VIEWPORT rvp{
			static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y),
			static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height),
			1.0f - renderVp.MaxZ, 1.0f - renderVp.MinZ
		};
		m_ctx->RSSetViewports(1, &rvp);
		m_boundVp = renderVp;
		m_boundVpValid = true;
	}
	const RECT renderScissor = BuildRenderScissor(m_scissor);
	if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &renderScissor, sizeof(renderScissor)) != 0)) {
		D3D11_RECT dr{ renderScissor.left, renderScissor.top, renderScissor.right, renderScissor.bottom };
		m_ctx->RSSetScissorRects(1, &dr);
		m_boundScissor = renderScissor;
		m_boundScissorValid = true;
	}
}
'@
    return Replace-Once $t $oldFn $newFn "viewport scale helpers and native composer"
}

Patch-File "src/gfx/d3d11_cmd_stream.cpp" {
    param($t)
    $oldAnalysis = @'
	if (!keepReplay && !mtHit) {
		mtInfo = AnalyzeMainTarget(buf, mainRtv, mainColorRes, !isReplay);
		if (!isReplay) { m_cachedMtInfo = mtInfo; m_cachedMtSeq = buf.FrameSeq(); m_cachedMtRtv = mainRtv; }
	}
	const bool effReusesOff = mtInfo.reusesOffscreenRt && !(isReplay && mtInfo.smallOffReuseOk);
'@
    $newAnalysis = @'
	if (!keepReplay && !mtHit) {
		mtInfo = AnalyzeMainTarget(buf, mainRtv, mainColorRes, !isReplay);
		if (!isReplay) { m_cachedMtInfo = mtInfo; m_cachedMtSeq = buf.FrameSeq(); m_cachedMtRtv = mainRtv; }
	}
	m_mainLogicalW = mtInfo.mainLogicalW;
	m_mainLogicalH = mtInfo.mainLogicalH;
	m_mainPhysicalW = mtInfo.mainPhysicalW;
	m_mainPhysicalH = mtInfo.mainPhysicalH;
	m_mainScaleX = (m_mainLogicalW > 0u) ? static_cast<float>(m_mainPhysicalW) / static_cast<float>(m_mainLogicalW) : 1.0f;
	m_mainScaleY = (m_mainLogicalH > 0u) ? static_cast<float>(m_mainPhysicalH) / static_cast<float>(m_mainLogicalH) : 1.0f;
	m_mainScaled = (m_mainLogicalW > 0u && m_mainLogicalH > 0u &&
	                m_mainPhysicalW > 0u && m_mainPhysicalH > 0u &&
	                (m_mainPhysicalW < m_mainLogicalW || m_mainPhysicalH < m_mainLogicalH));
	const bool effReusesOff = mtInfo.reusesOffscreenRt && !(isReplay && mtInfo.smallOffReuseOk);
'@
    $t = Replace-Once $t $oldAnalysis $newAnalysis "derive logical and physical scale"
    $t = Replace-Once $t "(isReplay || !mtInfo.reusesOffscreenRt);" "(isReplay || !mtInfo.reusesOffscreenRt) && !m_mainScaled;" "disable direct backbuffer optimization"
    $t = Replace-Once $t "const bool wantMsaa2d = !keepReplay && !directToBb && !m_prepSkipDraw && mtInfo.mainIsMsaa &&" "const bool wantMsaa2d = !keepReplay && !directToBb && !m_mainScaled && !m_prepSkipDraw && mtInfo.mainIsMsaa &&" "disable MSAA 2D resolve plane"
    $t = Replace-Once $t "(effectiveMainRtv != nullptr) && !dumping &&" "(effectiveMainRtv != nullptr) && !m_mainScaled && !dumping &&" "disable recorded replay command list"
    $t = Replace-Once $t "if (TryExecuteReplayCl(buf, isReplay, dumping, liveViewOverride, mainRtv, overrideMainRtv, subTickAlpha, projScale, radarDYaw, clDirectBb))" "if (!m_mainScaled && TryExecuteReplayCl(buf, isReplay, dumping, liveViewOverride, mainRtv, overrideMainRtv, subTickAlpha, projScale, radarDYaw, clDirectBb))" "skip replay command list while scaled"

    $oldTargets = @'
			m_curRtv = boundRtv; m_curDsv = boundDsv; m_curDsSrv = (isMainTarget && msaa2dActive) ? nullptr : c.dsSrv;
			m_curRtW = c.rtW; m_curRtH = c.rtH;
'@
    $newTargets = @'
			m_curRtv = boundRtv; m_curDsv = boundDsv; m_curDsSrv = (isMainTarget && msaa2dActive) ? nullptr : c.dsSrv;
			m_curRtW = c.rtW; m_curRtH = c.rtH;
			m_curRtPhysicalW = c.rtW; m_curRtPhysicalH = c.rtH;
			if (m_curRtRes) {
				ID3D11Texture2D *rtTex = nullptr;
				if (SUCCEEDED(m_curRtRes->QueryInterface(IID_PPV_ARGS(&rtTex))) && rtTex) {
					D3D11_TEXTURE2D_DESC rtDesc{}; rtTex->GetDesc(&rtDesc);
					m_curRtPhysicalW = rtDesc.Width; m_curRtPhysicalH = rtDesc.Height;
					rtTex->Release();
				}
			}
'@
    $t = Replace-Once $t $oldTargets $newTargets "active physical target dimensions"

    $oldVp = @'
			if (!m_boundVpValid || memcmp(&m_boundVp, &c.vp, sizeof(m_vp)) != 0) {
				D3D11_VIEWPORT dv{ static_cast<float>(c.vp.X), static_cast<float>(c.vp.Y), static_cast<float>(c.vp.Width), static_cast<float>(c.vp.Height), 1.0f - c.vp.MaxZ, 1.0f - c.vp.MinZ };
				m_ctx->RSSetViewports(1, &dv); m_boundVp = c.vp; m_boundVpValid = true;
			}
'@
    $newVp = @'
			const D3DVIEWPORT9 renderVp = BuildRenderViewport(c.vp);
			if (!m_boundVpValid || memcmp(&m_boundVp, &renderVp, sizeof(renderVp)) != 0) {
				D3D11_VIEWPORT dv{ static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y), static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height), 1.0f - renderVp.MaxZ, 1.0f - renderVp.MinZ };
				m_ctx->RSSetViewports(1, &dv); m_boundVp = renderVp; m_boundVpValid = true;
			}
'@
    $t = Replace-Once $t $oldVp $newVp "scaled viewport binding"

    $oldSc = @'
			if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &c.rc, sizeof(m_scissor)) != 0)) {
				D3D11_RECT dr{ c.rc.left, c.rc.top, c.rc.right, c.rc.bottom };
				m_ctx->RSSetScissorRects(1, &dr); m_boundScissor = c.rc; m_boundScissorValid = true;
			}
'@
    $newSc = @'
			const RECT renderScissor = BuildRenderScissor(c.rc);
			if (!m_radarScissorActive && (!m_boundScissorValid || memcmp(&m_boundScissor, &renderScissor, sizeof(renderScissor)) != 0)) {
				D3D11_RECT dr{ renderScissor.left, renderScissor.top, renderScissor.right, renderScissor.bottom };
				m_ctx->RSSetScissorRects(1, &dr); m_boundScissor = renderScissor; m_boundScissorValid = true;
			}
'@
    $t = Replace-Once $t $oldSc $newSc "scaled scissor binding"
    $t = Replace-Once $t "CmdClear cc = c; cc.rtv = clearRtv; ExecuteClippedClear(cc);" "CmdClear cc = c; cc.rtv = clearRtv; if (targetsMain && m_mainScaled) cc.rect = BuildRenderScissor(c.rect); ExecuteClippedClear(cc);" "scaled clipped clear"

    $t = Replace-Once $t "if (!keepReplay && mtInfo.cfFold.valid) {" "if (!keepReplay && mtInfo.cfFold.valid && !m_mainScaled) {" "disable folded color filter for scaled target"

    $oldHbao = @'
			m_hbao.Apply(m_ctx, m_curRtv, m_curDsv, m_curDsSrv, m_vp, m_curRtW, m_curRtH, mtInfo.last3dProj,
'@
    $newHbao = @'
			const D3DVIEWPORT9 hbaoVp = BuildRenderViewport(m_vp);
			const UINT hbaoW = m_curRtPhysicalW ? m_curRtPhysicalW : m_curRtW;
			const UINT hbaoH = m_curRtPhysicalH ? m_curRtPhysicalH : m_curRtH;
			m_hbao.Apply(m_ctx, m_curRtv, m_curDsv, m_curDsSrv, hbaoVp, hbaoW, hbaoH, mtInfo.last3dProj,
'@
    $t = Replace-Once $t $oldHbao $newHbao "HBAO physical resolution"

    $oldHudFinish = @'
				if (m_hudCapturing) EndHudCaptureAndComposite(activeHudIdx, activeMainRtv, false);
				else { hudSkipping = false; RestoreVpScissor(); }
'@
    $newHudFinish = @'
				if (m_hudCapturing) {
					EndHudCaptureAndComposite(activeHudIdx, m_mainScaled ? nullptr : activeMainRtv, false);
					if (m_mainScaled) {
						m_ctx->OMSetRenderTargets(1u, &activeMainRtv, m_curDsv);
						RestoreVpScissor();
					}
				} else { hudSkipping = false; RestoreVpScissor(); }
'@
    $t = Replace-Once $t $oldHudFinish $newHudFinish "finish native HUD capture"

    $oldHudCached = @'
				} else if (spanCached[activeHudIdx]) {
					CompositeHudLayer(activeHudIdx, activeMainRtv, m_curRtW, m_curRtH, mtInfo.hudSpans[activeHudIdx].isTailOfFrame);
					if (mtInfo.hudSpans[activeHudIdx].isTailOfFrame) break;
					hudSkipping = true;
'@
    $newHudCached = @'
				} else if (spanCached[activeHudIdx]) {
					if (!m_mainScaled)
						CompositeHudLayer(activeHudIdx, activeMainRtv, m_curRtW, m_curRtH, mtInfo.hudSpans[activeHudIdx].isTailOfFrame);
					if (mtInfo.hudSpans[activeHudIdx].isTailOfFrame) break;
					hudSkipping = true;
'@
    $t = Replace-Once $t $oldHudCached $newHudCached "defer cached native HUD layer"

    $oldHudEnd = @'
	if (m_hudCapturing) EndHudCaptureAndComposite(m_hudCaptureIdx, activeMainRtv, mtInfo.hudSpans[m_hudCaptureIdx].isTailOfFrame);
'@
    $newHudEnd = @'
	if (m_hudCapturing) {
		const uint32_t captureIdx = m_hudCaptureIdx;
		EndHudCaptureAndComposite(captureIdx, m_mainScaled ? nullptr : activeMainRtv, mtInfo.hudSpans[captureIdx].isTailOfFrame);
		if (m_mainScaled) {
			m_ctx->OMSetRenderTargets(1u, &activeMainRtv, m_curDsv);
			RestoreVpScissor();
		}
	}
'@
    return Replace-Once $t $oldHudEnd $newHudEnd "finish trailing native HUD span"
}

Patch-File "src/gfx/d3d11_exec_bind.cpp" {
    param($t)
    $oldHalf = @'
			uint32_t halfPxX = 0u, halfPxY = 0u;
			if (UsesD3D9HalfPxOffset(m_curDsv != nullptr, m_rs[D3DRS_ZENABLE], m_rs[D3DRS_ZFUNC])) {
				const uint32_t vpW = m_vp.Width ? m_vp.Width : m_curRtW, vpH = m_vp.Height ? m_vp.Height : m_curRtH;
'@
    $newHalf = @'
			uint32_t halfPxX = 0u, halfPxY = 0u;
			if (UsesD3D9HalfPxOffset(m_curDsv != nullptr, m_rs[D3DRS_ZENABLE], m_rs[D3DRS_ZFUNC])) {
				const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
				const uint32_t vpW = renderVp.Width ? renderVp.Width : m_curRtPhysicalW, vpH = renderVp.Height ? renderVp.Height : m_curRtPhysicalH;
'@
    $t = Replace-Once $t $oldHalf $newHalf "physical half pixel offset"
    $oldCb = @'
				FillVsFrameCb(fcb, activeView, m_proj, m_vp, useLiveView, m_replayProjScale,
'@
    $newCb = @'
				const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
				FillVsFrameCb(fcb, activeView, m_proj, renderVp, useLiveView, m_replayProjScale,
'@
    return Replace-Once $t $oldCb $newCb "FFP physical viewport constants"
}

Patch-File "src/gfx/d3d11_exec_retained.cpp" {
    param($t)
    $oldWorld = @'
			D3D11_VIEWPORT dvp{ static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
			                    static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height), 0.0f, 1.0f };
			m_ctx->RSSetViewports(1, &dvp);
			bool wtUsed = false, wtAbort = false;
			m_worldText.Draw(m_ctx, useView, useProj, m_vp.Width, m_vp.Height,
'@
    $newWorld = @'
			const D3DVIEWPORT9 renderVp = BuildRenderViewport(m_vp);
			D3D11_VIEWPORT dvp{ static_cast<float>(renderVp.X), static_cast<float>(renderVp.Y),
			                    static_cast<float>(renderVp.Width), static_cast<float>(renderVp.Height), 0.0f, 1.0f };
			m_ctx->RSSetViewports(1, &dvp);
			bool wtUsed = false, wtAbort = false;
			m_worldText.Draw(m_ctx, useView, useProj, renderVp.Width, renderVp.Height,
'@
    $t = Replace-Once $t $oldWorld $newWorld "world text scene viewport"
    $oldRestore = @'
			D3D11_VIEWPORT rvp{ static_cast<float>(m_vp.X), static_cast<float>(m_vp.Y),
			                    static_cast<float>(m_vp.Width), static_cast<float>(m_vp.Height), 1.0f - m_vp.MaxZ, 1.0f - m_vp.MinZ };
'@
    $newRestore = @'
			const D3DVIEWPORT9 restoreVp = BuildRenderViewport(m_vp);
			D3D11_VIEWPORT rvp{ static_cast<float>(restoreVp.X), static_cast<float>(restoreVp.Y),
			                    static_cast<float>(restoreVp.Width), static_cast<float>(restoreVp.Height), 1.0f - restoreVp.MaxZ, 1.0f - restoreVp.MinZ };
'@
    return Replace-Once $t $oldRestore $newRestore "world text viewport restore"
}

Patch-File "src/gfx/d3d11_device_draw.cpp" {
    param($t)
    $old = @'
	outEnv.rtWidth  = m_curRT ? m_curRT->Desc().Width  : m_pp.BackBufferWidth;
	outEnv.rtHeight = m_curRT ? m_curRT->Desc().Height : m_pp.BackBufferHeight;
'@
    $new = @'
	outEnv.rtWidth  = m_curRT ? m_curRT->Desc().Width  : m_pp.BackBufferWidth;
	outEnv.rtHeight = m_curRT ? m_curRT->Desc().Height : m_pp.BackBufferHeight;
	if (m_curRT && m_curRT->D3DTex()) {
		D3D11_TEXTURE2D_DESC rtDesc{};
		m_curRT->D3DTex()->GetDesc(&rtDesc);
		if (rtDesc.Width > 0u && rtDesc.Height > 0u) {
			outEnv.rtWidth = rtDesc.Width;
			outEnv.rtHeight = rtDesc.Height;
		}
	}
'@
    return Replace-Once $t $old $new "Retained Hi-Z physical dimensions"
}

Patch-File "src/gfx/d3d11_presenter.cpp" {
    param($t)
    $old = @'
		if (m_overlayFn && (UiIsHudVisible() || UiIsMenuOpen() || UiIsDebugHud()))
			m_overlayFn(m_dev, m_ctx, m_bbRtv, m_swapW, m_swapH);
'@
    $new = @'
		m_exec.CompositeNativeHudLayers(m_bbRtv, m_swapW, m_swapH);
		if (m_overlayFn && (UiIsHudVisible() || UiIsMenuOpen() || UiIsDebugHud()))
			m_overlayFn(m_dev, m_ctx, m_bbRtv, m_swapW, m_swapH);
'@
    return Replace-Once $t $old $new "native HUD composite after scene upscale"
}
Patch-File "src/ui/overlay_commands.cpp" {
    param($t)
    $t = $t.Replace("stored setting; renderer integration is not active yet", "active scene scale")
    $t = $t.Replace("renderer integration is the next stage", "applied to the 3D scene")
    $t = $t.Replace("render-target scaling is not enabled in this stage", "D3D11 color/depth targets are scaled")
    return $t
}

Write-Host "Stage 2 D3D11 RenderScale integration applied."
