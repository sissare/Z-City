--[[==========================================================================
    Z-City / Homigrad Toxicology, Gas & Acute Radiation System
    File: lua/autorun/client/cl_toxicology.lua
    Realm: Client

    Description:
        Client-side state sync, Geiger-Muller counter audio clicks, gas-cloud
        visuals, screen-space post-processing (Toxin motion blur & vignette,
        DSP hearing muffle, muscle spasm ViewPunch, Gas watering-eye blur &
        edge overlays, Radiation film grain & RGB chromatic aberration), and
        compact respirator filter / dosimeter HUD indicators.
==========================================================================]]--

if not CLIENT then return end
if not Toxicology then
    include("autorun/sh_toxicology.lua")
end

local cvarShowHUD = CreateClientConVar("zc_tox_hud", "1", true, false, "Show compact gas mask filter & Geiger dosimeter HUD.", 0, 1)
local cvarGasParticles = CreateClientConVar("zc_tox_gas_particles", "1", true, false, "Render ambient gas cloud particles in active gas zones.", 0, 1)

--[[--------------------------------------------------------------------------
    Safe Material & Chromatic Aberration Setup
--------------------------------------------------------------------------]]--
local matBlurScreen = Material("pp/blurscreen")
local matGradUp     = Material("vgui/gradient-u")
local matGradDown   = Material("vgui/gradient-d")
local matGradLeft   = Material("vgui/gradient-l")
local matGradRight  = Material("vgui/gradient-r")

-- Additive RGB-split material using Source's built-in `_rt_FullFrameFB`
-- Guarantees zero missing-texture checkerboards on 100% of GMod installations!
local matChromaChannel = CreateMaterial("zc_tox_chroma_aberration_v1", "UnlitGeneric", {
    ["$basetexture"] = "_rt_FullFrameFB",
    ["$additive"]    = "1",
    ["$vertexcolor"] = "1",
    ["$vertexalpha"] = "1",
    ["$ignorez"]     = "1",
})

--[[--------------------------------------------------------------------------
    Interpolated Client Visual State
--------------------------------------------------------------------------]]--
local toxLerp   = 0
local gasLerp   = 0
local eyeLerp   = 0
local lungLerp  = 0
local radLerp   = 0
local dspApplied = false

local function ResetClientVisuals()
    toxLerp  = 0
    gasLerp  = 0
    eyeLerp  = 0
    lungLerp = 0
    radLerp  = 0

    if dspApplied then
        local ply = LocalPlayer()
        if IsValid(ply) then
            ply:SetDSP(0, false)
        end
        dspApplied = false
    end
end

--[[--------------------------------------------------------------------------
    Network Receivers
--------------------------------------------------------------------------]]--
net.Receive("Toxicology_SyncState", function()
    local ply = LocalPlayer()
    if not IsValid(ply) then return end

    local st = Toxicology.GetState(ply)
    st.ToxinLevel         = net.ReadFloat()
    st.GasExposure        = net.ReadFloat()
    st.ActiveGasID        = net.ReadUInt(4)
    st.EyeWatering        = net.ReadFloat()
    st.LungChemicalDamage = net.ReadFloat()
    st.FilterIntegrity    = net.ReadFloat()
    st.HasGasMask         = net.ReadBool()
    st.RadDose            = net.ReadFloat()
    st.RadFlux            = net.ReadFloat()
    st.SpasmUntil         = net.ReadFloat()
    st.FallbackUncon      = net.ReadBool()

    -- Snap immediately if completely cleared (e.g. respawn / round reset)
    if st.ToxinLevel == 0 and st.GasExposure == 0 and st.EyeWatering == 0 and st.LungChemicalDamage == 0 and st.RadDose == 0 then
        ResetClientVisuals()
    end
end)

net.Receive("Toxicology_SyncHazards", function()
    local newGas = {}
    local gasCount = net.ReadUInt(7)
    for i = 1, gasCount do
        local id        = net.ReadUInt(16)
        local typeId    = net.ReadUInt(4)
        local pos       = net.ReadVector()
        local parent    = net.ReadEntity()
        local radius    = net.ReadFloat()
        local startTime = net.ReadFloat()
        local endTime   = net.ReadFloat()
        local density   = net.ReadFloat()

        local def = Toxicology.GasTypesByID[typeId] or Toxicology.GasTypes["chlorine"]
        newGas[id] = {
            id        = id,
            gasType   = def.key,
            pos       = pos,
            parent    = IsValid(parent) and parent or nil,
            radius    = radius,
            startTime = startTime,
            endTime   = endTime,
            density   = density,
        }
    end
    Toxicology.GasZones = newGas

    local newRads = {}
    local radCount = net.ReadUInt(7)
    for i = 1, radCount do
        local numId  = net.ReadUInt(16)
        local hasEnt = net.ReadBool()
        local ent, pos
        if hasEnt then
            ent = net.ReadEntity()
        else
            pos = net.ReadVector()
        end
        local radsPerSec = net.ReadFloat()
        local radius     = net.ReadFloat()
        local endTime    = net.ReadFloat()

        newRads[numId] = {
            numId      = numId,
            hasEnt     = hasEnt,
            ent        = ent,
            pos        = pos,
            radsPerSec = radsPerSec,
            radius     = radius,
            endTime    = endTime,
        }
    end
    Toxicology.RadSources = newRads
end)

-- Client Camera Kick / Impulse Receiver (Muscle Spasms, Coughing, Vomiting)
local function ApplyCameraImpulse(ang)
    -- Use Z-City's spring-damped ViewPunch2 / ViewPunch if available
    if isfunction(ViewPunch2) then
        ViewPunch2(ang)
    elseif isfunction(ViewPunch) then
        ViewPunch(ang)
    else
        local ply = LocalPlayer()
        if IsValid(ply) then
            local ea = ply:EyeAngles()
            ply:SetEyeAngles(Angle(math.Clamp(ea.p + ang.p * 0.5, -89, 89), ea.y + ang.y * 0.5, 0))
        end
    end
end

net.Receive("Toxicology_ClientImpulse", function()
    local kind = net.ReadUInt(3)
    local strength = net.ReadFloat()

    if kind == 1 then -- Muscle spasm
        ApplyCameraImpulse(Angle(
            math.Rand(-6, 6) * strength,
            math.Rand(-9, 9) * strength,
            math.Rand(-8, 8) * strength
        ))
    elseif kind == 2 then -- Cough
        ApplyCameraImpulse(Angle(
            math.Rand(2.5, 5.0) * strength,
            math.Rand(-2, 2) * strength,
            0
        ))
    elseif kind == 3 then -- Vomit
        ApplyCameraImpulse(Angle(9.0 * strength, math.Rand(-3, 3), math.Rand(-3, 3)))
    end
end)

--[[--------------------------------------------------------------------------
    Geiger Counter Audio Clicks (`player/geiger1.wav` .. `player/geiger3.wav`)
    Scales smoothly in frequency with proximity & local radiation flux!
--------------------------------------------------------------------------]]--
local GEIGER_SOUNDS = {
    "player/geiger1.wav",
    "player/geiger2.wav",
    "player/geiger3.wav",
}

local nextGeigerClick = 0
local smoothedFlux = 0

local function UpdateGeigerCounter(ply, st, now, ft)
    if not Toxicology.HasGeigerCounter(ply) then
        smoothedFlux = 0
        return
    end

    local charEnt = Toxicology.GetCharacterEntity(ply)
    local samplePos = IsValid(charEnt) and charEnt:WorldSpaceCenter() or ply:WorldSpaceCenter()

    -- Combine real-time client distance calc (60Hz precision) with server brush flux
    local clientPointFlux = Toxicology.GetRadiationAtPos(samplePos, true)
    local rawFlux = math.max(clientPointFlux, st.RadFlux or 0)
    smoothedFlux = Lerp(math.Clamp(ft * 8, 0, 1), smoothedFlux, rawFlux)

    if smoothedFlux < 0.05 then return end
    if now < nextGeigerClick then return end

    -- Frequency curve: ~0.6 Hz at 0.1 rad/s -> ~6 Hz at 8 rad/s -> ~26 Hz crackling at 40+ rad/s
    local clicksPerSec = math.Clamp(0.5 + (smoothedFlux ^ 0.78) * 1.65, 0.5, 28.0)
    local baseInterval = 1.0 / clicksPerSec
    -- Stochastic Poisson-like jitter for realistic radioactive decay clicks
    nextGeigerClick = now + baseInterval * math.Rand(0.35, 1.55)

    local snd = GEIGER_SOUNDS[math.random(#GEIGER_SOUNDS)]
    local vol = math.Clamp(0.35 + (smoothedFlux / 35) * 0.55, 0.35, 0.95)
    local pitch = math.random(96, 106) + math.Clamp(smoothedFlux * 0.3, 0, 12)
    surface.PlaySound(snd)
    if smoothedFlux > 18 and math.random(3) == 1 then
        EmitSound(GEIGER_SOUNDS[math.random(#GEIGER_SOUNDS)], samplePos, -2, CHAN_STATIC, vol * 0.6, 55, 0, pitch)
    end
end

--[[--------------------------------------------------------------------------
    Ambient Gas Zone Visual Mist Emitter
--------------------------------------------------------------------------]]--
local gasEmitter = nil
local nextGasParticleTick = 0

local function UpdateGasZoneParticles(ply, now)
    if not cvarGasParticles:GetBool() then return end
    if now < nextGasParticleTick then return end
    nextGasParticleTick = now + 0.22

    local eyePos = ply:EyePos()
    for id, zone in pairs(Toxicology.GasZones) do
        if zone.endTime <= now then continue end

        local zPos = IsValid(zone.parent) and zone.parent:WorldSpaceCenter() or zone.pos
        if not zPos then continue end

        -- Carbon monoxide is invisible & odorless! Skip heavy cloud particles for pure CO.
        if zone.gasType == "co" then continue end

        if eyePos:DistToSqr(zPos) > (1500 * 1500) then continue end

        local def = Toxicology.GasTypes[zone.gasType] or Toxicology.GasTypes["chlorine"]
        local col = def.cloudColor or Color(200, 210, 160)

        if not IsValid(gasEmitter) then
            gasEmitter = ParticleEmitter(zPos, false)
        end
        if not IsValid(gasEmitter) then return end
        gasEmitter:SetPos(zPos)

        local age = now - zone.startTime
        local rem = zone.endTime - now
        local env = math.min(math.Clamp(age / 1.5, 0.2, 1), math.Clamp(rem / 3.0, 0, 1))
        local curRad = zone.radius * math.Clamp(age / 2.0, 0.35, 1.0)

        for i = 1, 2 do
            local offset = VectorRand() * math.Rand(0, curRad * 0.80)
            offset.z = offset.z * 0.45
            local p = gasEmitter:Add("particle/smokesprites_000" .. math.random(1, 9), zPos + offset)
            if p then
                p:SetVelocity(VectorRand() * 14 + Vector(0, 0, 4))
                p:SetDieTime(math.Rand(2.2, 3.6))
                p:SetStartAlpha(math.Clamp(42 * env * (zone.density or 1), 8, 70))
                p:SetEndAlpha(0)
                p:SetStartSize(math.Rand(curRad * 0.18, curRad * 0.28))
                p:SetEndSize(math.Rand(curRad * 0.30, curRad * 0.44))
                p:SetRoll(math.Rand(0, 360))
                p:SetRollDelta(math.Rand(-0.25, 0.25))
                p:SetColor(col.r, col.g, col.b)
                p:SetAirResistance(65)
                p:SetCollide(true)
            end
        end
    end
end

--[[--------------------------------------------------------------------------
    DSP Muffled Hearing Management (Toxin Stage 2+: 50-100%)
    Coordinated cleanly so it works both standalone AND after Z-City's
    `"Post Post Pre Post Processing"` (`organism-effects`) DSP reset!
--------------------------------------------------------------------------]]--
local function ApplyToxicologyDSP(ply)
    if not IsValid(ply) or not ply:Alive() then
        if dspApplied then
            ply:SetDSP(0, false)
            dspApplied = false
        end
        return
    end

    -- Respect Z-City unconsciousness (`otrub` uses DSP 17)
    local org = Toxicology.GetOrganism(ply)
    if org and org.otrub then return end

    if toxLerp >= Toxicology.Config.ToxinStage2 then
        -- DSP 14 = muffled underwater-like low-pass; DSP 16 = heavy toxic stupor muffle
        local targetDSP = (toxLerp >= Toxicology.Config.ToxinStage3) and 16 or 14
        ply:SetDSP(targetDSP, false)
        dspApplied = true
    elseif dspApplied then
        ply:SetDSP(0, false)
        dspApplied = false
    end
end

hook.Add("Think", "Toxicology_ClientThink", function()
    if not Toxicology.ConVars.Enabled:GetBool() then return end

    local ply = LocalPlayer()
    if not IsValid(ply) then return end

    if not ply:Alive() then
        ResetClientVisuals()
        return
    end

    local now = CurTime()
    local ft = FrameTime()
    local st = Toxicology.GetState(ply)

    UpdateGeigerCounter(ply, st, now, ft)
    UpdateGasZoneParticles(ply, now)

    -- In standalone mode (without Z-City's Post Post Pre Post Processing hook), manage DSP here
    if not Toxicology.HasOrganismSystem() then
        ApplyToxicologyDSP(ply)
    end
end)

-- Run AFTER Z-City's `"organism-effects"` inside `"Post Post Pre Post Processing"`
hook.Add("Post Post Pre Post Processing", "zzzz_Toxicology_DSP", function()
    if not Toxicology.ConVars.Enabled:GetBool() then return end
    ApplyToxicologyDSP(LocalPlayer())
end)

--[[--------------------------------------------------------------------------
    Drawing Helpers: Edge Vignette, Screen Blur, Film Grain & Chromatic Aberration
--------------------------------------------------------------------------]]--
local function DrawEdgeOverlay(r, g, b, alpha, thicknessFrac)
    if alpha <= 0.5 then return end
    local w, h = ScrW(), ScrH()
    local edgeW = math.floor(w * (thicknessFrac or 0.28))
    local edgeH = math.floor(h * (thicknessFrac or 0.28))
    local a = math.Clamp(math.Round(alpha), 0, 255)

    surface.SetDrawColor(r, g, b, a)

    surface.SetMaterial(matGradUp)
    surface.DrawTexturedRect(0, 0, w, edgeH)

    surface.SetMaterial(matGradDown)
    surface.DrawTexturedRect(0, h - edgeH, w, edgeH)

    surface.SetMaterial(matGradLeft)
    surface.DrawTexturedRect(0, 0, edgeW, h)

    surface.SetMaterial(matGradRight)
    surface.DrawTexturedRect(w - edgeW, 0, edgeW, h)
end

local function DrawWateringEyesBlur(amount)
    if amount <= 0.01 or matBlurScreen:IsError() then return end
    local w, h = ScrW(), ScrH()
    surface.SetMaterial(matBlurScreen)
    surface.SetDrawColor(255, 255, 255, math.Clamp(amount * 255, 0, 255))

    for i = 1, 3 do
        matBlurScreen:SetFloat("$blur", (i / 3) * (amount * 5.5))
        matBlurScreen:Recompute()
        render.UpdateScreenEffectTexture()
        surface.DrawTexturedRect(0, 0, w, h)
    end
end

-- True RGB Chromatic Aberration (ARS 300+ Rads) using `_rt_FullFrameFB` UV channel split
local function DrawChromaticAberration(intensity)
    if intensity <= 0.001 or matChromaChannel:IsError() then return end
    local w, h = ScrW(), ScrH()

    render.UpdateScreenEffectTexture()
    matChromaChannel:SetTexture("$basetexture", render.GetScreenEffectTexture())

    local pulseWobble = 1.0 + 0.25 * math.sin(CurTime() * 4.2)
    local du = math.Clamp(intensity * 0.0085 * pulseWobble, 0.0005, 0.016)
    local dv = du * 0.45

    -- Clear framebuffer RGB base before summing pure Red + Green + Blue channels
    surface.SetDrawColor(0, 0, 0, 255)
    surface.DrawRect(0, 0, w, h)

    surface.SetMaterial(matChromaChannel)

    -- Red channel shifted inward-left
    surface.SetDrawColor(255, 0, 0, 255)
    surface.DrawTexturedRectUV(0, 0, w, h, du, dv, 1, 1)

    -- Green channel unshifted anchor
    surface.SetDrawColor(0, 255, 0, 255)
    surface.DrawTexturedRectUV(0, 0, w, h, 0, 0, 1, 1)

    -- Blue channel shifted outward-right
    surface.SetDrawColor(0, 0, 255, 255)
    surface.DrawTexturedRectUV(0, 0, w, h, 0, 0, 1 - du, 1 - dv)
end

-- Fast procedural film grain visual noise (ARS 100+ Rads)
local function DrawRadiationFilmGrain(radDose)
    if radDose < Toxicology.Config.RadStage1 then return end
    local w, h = ScrW(), ScrH()
    local frac = math.Clamp((radDose - 100) / 600, 0.08, 1.0)
    local speckCount = math.floor(140 + 480 * frac)
    local maxAlpha = math.floor(22 + 68 * frac)

    for i = 1, speckCount do
        local lum = math.random(145, 255)
        -- Subtle ionizing Cherenkov/sensor tint on occasional specks at high rads
        if frac > 0.45 and (i % 11 == 0) then
            surface.SetDrawColor(180, 255, 210, maxAlpha)
        else
            surface.SetDrawColor(lum, lum, lum, math.random(8, maxAlpha))
        end
        local sx = math.random(0, w - 2)
        local sy = math.random(0, h - 2)
        local sz = (i % 5 == 0) and 2 or 1
        surface.DrawRect(sx, sy, sz, sz)
    end
end

local colorModTbl = {
    ["$pp_colour_addr"]       = 0,
    ["$pp_colour_addg"]       = 0,
    ["$pp_colour_addb"]       = 0,
    ["$pp_colour_brightness"] = 0,
    ["$pp_colour_contrast"]   = 1,
    ["$pp_colour_colour"]     = 1,
    ["$pp_colour_mulr"]       = 0,
    ["$pp_colour_mulg"]       = 0,
    ["$pp_colour_mulb"]       = 0,
}

hook.Add("RenderScreenspaceEffects", "Toxicology_ScreenspaceEffects", function()
    if not Toxicology.ConVars.Enabled:GetBool() then return end

    local ply = LocalPlayer()
    if not IsValid(ply) or not ply:Alive() then return end

    local st = ply.Toxicology
    if not st then return end

    local ft = FrameTime()
    local lerpRate = math.Clamp(ft * 4.5, 0.01, 1)

    toxLerp  = Lerp(lerpRate, toxLerp, st.ToxinLevel or 0)
    gasLerp  = Lerp(lerpRate, gasLerp, st.GasExposure or 0)
    eyeLerp  = Lerp(lerpRate, eyeLerp, st.EyeWatering or 0)
    lungLerp = Lerp(lerpRate, lungLerp, st.LungChemicalDamage or 0)
    radLerp  = Lerp(lerpRate, radLerp, st.RadDose or 0)

    -- 1. Radiation Stage 2+ (300+ Rads): Screen Chromatic Aberration (drawn first on scene buffer)
    if radLerp >= Toxicology.Config.RadStage2 then
        local caIntensity = math.Clamp((radLerp - 300) / 450, 0.08, 1.0)
        DrawChromaticAberration(caIntensity)
    end

    -- 2. Combined Color Grading (Toxin sickly pallor + Severe ARS 600+ anemia/desaturation)
    local needColorMod = false
    colorModTbl["$pp_colour_addr"]       = 0
    colorModTbl["$pp_colour_addg"]       = 0
    colorModTbl["$pp_colour_addb"]       = 0
    colorModTbl["$pp_colour_brightness"] = 0
    colorModTbl["$pp_colour_contrast"]   = 1
    colorModTbl["$pp_colour_colour"]     = 1

    if toxLerp >= Toxicology.Config.ToxinStage1 then
        local tFrac = math.Clamp((toxLerp - 20) / 80, 0, 1)
        colorModTbl["$pp_colour_addg"] = 0.025 * tFrac
        colorModTbl["$pp_colour_colour"] = colorModTbl["$pp_colour_colour"] - 0.30 * tFrac
        colorModTbl["$pp_colour_brightness"] = -0.04 * tFrac
        needColorMod = true
    end

    if radLerp >= Toxicology.Config.RadStage3 then
        local r3Frac = math.Clamp((radLerp - 600) / 400, 0, 1)
        colorModTbl["$pp_colour_colour"] = math.max(colorModTbl["$pp_colour_colour"] - 0.55 * r3Frac, 0.12)
        colorModTbl["$pp_colour_contrast"] = 1 + 0.14 * r3Frac
        needColorMod = true
    end

    if needColorMod then
        DrawColorModify(colorModTbl)
    end

    -- 3. Motion Blur (Toxin 20-100% + Gas Watering Eyes)
    local blurStrength = 0
    if toxLerp >= Toxicology.Config.ToxinStage1 then
        blurStrength = math.max(blurStrength, math.Clamp((toxLerp - 20) / 75, 0.08, 0.88))
    end
    if eyeLerp > 5 then
        blurStrength = math.max(blurStrength, math.Clamp(eyeLerp / 85, 0.10, 0.92))
    end
    if blurStrength > 0.01 then
        local addAlpha = Lerp(blurStrength, 0.28, 0.08)
        local drawAlpha = Lerp(blurStrength, 0.35, 0.92)
        DrawMotionBlur(addAlpha, drawAlpha, 0.01)
    end

    -- 4. Toxic Gas Watering Eyes: Heavy Screen Blur + White/Yellow Edge Overlay
    if eyeLerp > 2 or gasLerp > 5 then
        local eyeFrac = math.Clamp(eyeLerp / 100, 0, 1)
        DrawWateringEyesBlur(eyeFrac * 0.85)

        local gasDef = Toxicology.GasTypesByID[st.ActiveGasID or 0] or Toxicology.GasTypes["teargas"]
        local oc = gasDef.overlayColor or Color(255, 248, 210)
        local edgeAlpha = math.Clamp((eyeFrac * 185) + (gasLerp / 100) * 55, 0, 220)
        DrawEdgeOverlay(oc.r, oc.g, oc.b, edgeAlpha, 0.32)
    end

    -- 5. Toxin Vignette (20-100%): Dark neurotoxic peripheral tunnel vision
    if toxLerp >= Toxicology.Config.ToxinStage1 then
        local vFrac = math.Clamp((toxLerp - 20) / 80, 0, 1)
        local pulse = 0.88 + 0.12 * math.sin(CurTime() * (3.0 + vFrac * 4.0))
        DrawEdgeOverlay(12, 26, 16, (55 + 175 * vFrac) * pulse, 0.24 + 0.16 * vFrac)
    end

    -- 6. Chemical Lung Hypoxia Vignette (when persistent lung burn restricts breathing)
    if lungLerp > 20 then
        local lFrac = math.Clamp((lungLerp - 20) / 80, 0, 1)
        DrawEdgeOverlay(20, 18, 25, 95 * lFrac, 0.22)
    end

    -- 7. Radiation Stage 1+ (100+ Rads): Film Grain Noise & Stage 3 Internal-Bleed Edge Pulse
    if radLerp >= Toxicology.Config.RadStage1 then
        DrawRadiationFilmGrain(radLerp)
    end
    if radLerp >= Toxicology.Config.RadStage3 then
        local bleedPulse = math.abs(math.sin(CurTime() * 2.4))
        local r3Frac = math.Clamp((radLerp - 600) / 400, 0.15, 1.0)
        DrawEdgeOverlay(120, 12, 12, 115 * r3Frac * bleedPulse, 0.25)
    end
end)

--[[--------------------------------------------------------------------------
    Minimalist Tactical HUD (Gas Mask Filter Integrity & Geiger Dosimeter)
--------------------------------------------------------------------------]]--
hook.Add("HUDPaint", "Toxicology_StatusHUD", function()
    if not Toxicology.ConVars.Enabled:GetBool() or not cvarShowHUD:GetBool() then return end

    local ply = LocalPlayer()
    if not IsValid(ply) or not ply:Alive() then return end
    local org = Toxicology.GetOrganism(ply)
    if org and org.otrub then return end

    local st = ply.Toxicology
    if not st then return end

    local sw, sh = ScrW(), ScrH()
    local x = math.floor(sw * 0.018)
    local y = math.floor(sh * 0.88)
    local barW, barH = 156, 22

    -- 1. Gas Mask Filter Durability Indicator (shown when wearing mask & filter < 99.5% or in gas)
    if st.HasGasMask and ((st.FilterIntegrity or 100) < 99.5 or (st.GasExposure or 0) > 1) then
        local flt = math.Clamp(st.FilterIntegrity or 100, 0, 100)
        local fillCol = (flt > 40) and Color(115, 210, 135, 210)
            or ((flt > 15) and Color(235, 190, 75, 220) or Color(225, 70, 70, 230))

        draw.RoundedBox(4, x, y, barW, barH, Color(18, 20, 22, 185))
        draw.RoundedBox(3, x + 2, y + 2, math.floor((barW - 4) * (flt / 100)), barH - 4, fillCol)
        draw.SimpleText(
            string.format("FILTER: %d%%", math.Round(flt)),
            "DermaDefaultBold",
            x + barW * 0.5,
            y + barH * 0.5,
            Color(240, 245, 240, 235),
            TEXT_ALIGN_CENTER,
            TEXT_ALIGN_CENTER
        )
        y = y - (barH + 6)
    end

    -- 2. Geiger-Muller Dosimeter Readout (shown when carrying Geiger counter & near rads / irradiated)
    if Toxicology.HasGeigerCounter(ply) and (smoothedFlux >= 0.05 or (st.RadDose or 0) >= 15) then
        local dose = st.RadDose or 0
        local radCol = (dose >= 600) and Color(255, 75, 75, 235)
            or ((dose >= 300) and Color(245, 165, 65, 230)
            or ((dose >= 100) and Color(235, 225, 95, 225) or Color(155, 235, 155, 220)))

        draw.RoundedBox(4, x, y, barW + 34, barH, Color(18, 20, 18, 190))
        draw.SimpleText(
            string.format("RAD: %.1f/s | %d mSv", smoothedFlux, math.Round(dose)),
            "DermaDefaultBold",
            x + (barW + 34) * 0.5,
            y + barH * 0.5,
            radCol,
            TEXT_ALIGN_CENTER,
            TEXT_ALIGN_CENTER
        )
    end
end)
