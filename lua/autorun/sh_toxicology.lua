--[[==========================================================================
    Z-City / Homigrad Toxicology, Gas & Acute Radiation System
    File: lua/autorun/sh_toxicology.lua
    Realm: Shared (Server & Client)

    Description:
        Shared core definitions, replicated ConVars, gas/toxin/radiation
        constants, Z-City organism detection helpers, spatial hazard queries,
        gas-mask / Geiger-counter checks, and predicted movement modifiers.
==========================================================================]]--

if SERVER then
    AddCSLuaFile()
    AddCSLuaFile("autorun/client/cl_toxicology.lua")
end

Toxicology = Toxicology or {}
Toxicology.Version = "1.0.0"

-- Active hazard registries (populated on Server and synced lightweight to Client)
Toxicology.GasZones = Toxicology.GasZones or {}
Toxicology.RadSources = Toxicology.RadSources or {}

--[[--------------------------------------------------------------------------
    ConVars (Server-authoritative & Replicated where needed)
--------------------------------------------------------------------------]]--
local FCVAR_SHARED_CFG = bit.bor(FCVAR_ARCHIVE, FCVAR_NOTIFY, FCVAR_REPLICATED)

Toxicology.ConVars = {
    Enabled         = CreateConVar("zc_tox_enabled", "1", FCVAR_SHARED_CFG, "Enable/disable the Toxicology, Gas & Radiation system.", 0, 1),
    TickRate        = CreateConVar("zc_tox_tickrate", "0.5", FCVAR_SHARED_CFG, "Server status processing interval in seconds (0.5 - 1.0).", 0.25, 2.0),
    HeadcrabDose    = CreateConVar("zc_tox_headcrab_dose", "55", FCVAR_SHARED_CFG, "Neurotoxin dose (0-100) injected per Poison Headcrab bite.", 5, 100),
    ToxinDecay      = CreateConVar("zc_tox_natural_decay", "0.15", FCVAR_SHARED_CFG, "Natural toxin decay per second without medical intervention.", 0, 5),
    SmokeNadeGas    = CreateConVar("zc_tox_smokenade_gas", "1", FCVAR_SHARED_CFG, "Integrate smoke grenades & indoor fires with smoke/CO inhalation.", 0, 1),
    FilterDrainMul  = CreateConVar("zc_tox_filter_drain_mul", "1.0", FCVAR_SHARED_CFG, "Gas mask filter durability drain multiplier.", 0, 10),
    RadScale        = CreateConVar("zc_tox_rad_scale", "1.0", FCVAR_SHARED_CFG, "Global radiation accumulation multiplier.", 0.1, 10),
    GeigerAlways    = CreateConVar("zc_tox_geiger_always", "0", FCVAR_SHARED_CFG, "If 1, players hear Geiger clicks without needing a Geiger counter item.", 0, 1),
}

--[[--------------------------------------------------------------------------
    Balance & Stage Threshold Configuration
--------------------------------------------------------------------------]]--
Toxicology.Config = {
    -- Toxin thresholds (0 - 100%)
    ToxinMax                = 100,
    ToxinStage1             = 20,   -- 20-50%: Blurred vision, vignette, elevated HR & stamina drain
    ToxinStage2             = 50,   -- 50-80%: Muscle spasms (ViewPunch + brief slow), muffled DSP, nausea
    ToxinStage3             = 80,   -- 80-100%: Respiratory failure, periodic collapse, O2/blood loss -> death

    -- Antidote parameters
    AntidoteDuration        = 10.0, -- Seconds over which ent_antidote neutralizes toxins
    AntidoteMinReduction    = 60.0, -- Minimum ToxinLevel points neutralized
    AntidoteMaxReduction    = 100.0,-- Maximum ToxinLevel points neutralized
    AntidoteLungHeal        = 35.0, -- Chemical lung damage healed over the antidote course

    -- Gas exposure & filter parameters (0 - 100%)
    GasExposureMax          = 100,
    GasDecayRate            = 4.5,  -- Exposure recovery per second in fresh air
    LungDamageMax           = 100,
    LungNaturalHealRate     = 0.04, -- Very slow natural lung recovery unless medically treated
    FilterMaxIntegrity      = 100,

    -- Radiation sickness thresholds (mSv / Rads, 0 - 1000+; NO natural decay)
    RadStage1               = 100,  -- 100-300: Minor film grain, occasional nausea
    RadStage2               = 300,  -- 300-600: Vomiting (drains hunger/thirst), fatigue, slow regen, chromatic aberration
    RadStage3               = 600,  -- 600+: Internal bleeding, hair/blood loss, rapid organ failure, death
    RadLethalCap            = 1200, -- Dose ceiling for scaling terminal organ failure rate

    -- Anti-Rad parameters
    AntiRadDuration         = 15.0, -- Seconds over which ent_antirad chelates/flushes RadDose
    AntiRadReduction        = 350.0,-- Total Rads reduced per dose
    AntiRadShieldDuration   = 90.0, -- Seconds of prophylactic KI radioprotection (60% incoming reduction)
    AntiRadShieldFactor     = 0.40, -- Multiplier on incoming rads while shielded
}

--[[--------------------------------------------------------------------------
    Poison Headcrab Entity Class & Model Registry
    Add custom Z-City / Workshop poison headcrab NPCs or NextBots here.
--------------------------------------------------------------------------]]--
Toxicology.PoisonHeadcrabClasses = {
    ["npc_headcrab_black"]              = true,
    ["npc_headcrab_poison"]             = true,
    ["npc_zcity_headcrab_poison"]       = true,
    ["npc_vj_hlr2_headcrab_poison"]     = true,
    ["terminator_nextbot_poisoncrab"]   = true,
}

Toxicology.PoisonHeadcrabModels = {
    ["models/headcrabblack.mdl"] = true,
}

--[[--------------------------------------------------------------------------
    Gas Type Definitions
    Used by Toxicology.CreateGasZone(pos, radius, gasType, duration, opts)
--------------------------------------------------------------------------]]--
Toxicology.GasTypes = {
    ["teargas"] = {
        id              = 1,
        name            = "Tear Gas (CS)",
        exposureRate    = 18.0,  -- GasExposure added per second at core
        lungDamageRate  = 1.2,   -- Mild bronchial irritation
        staminaDrain    = 28.0,  -- Stamina units drained per second
        eyeIrritation   = 1.0,   -- Irritates uncovered eyes even while holding breath
        skinDamage      = 0.0,
        coRate          = 0.0,
        filterDrain     = 0.55,  -- Filter % drained per second
        coughThreshold  = 12.0,
        overlayColor    = Color(255, 248, 210),
        cloudColor      = Color(235, 235, 220),
    },
    ["chlorine"] = {
        id              = 2,
        name            = "Chlorine Gas",
        exposureRate    = 22.0,
        lungDamageRate  = 7.5,   -- Severe pulmonary edema / chemical lung burn
        staminaDrain    = 35.0,
        eyeIrritation   = 0.85,
        skinDamage      = 0.4,
        coRate          = 0.0,
        filterDrain     = 0.85,
        coughThreshold  = 10.0,
        overlayColor    = Color(210, 240, 120),
        cloudColor      = Color(175, 215, 95),
    },
    ["mustard"] = {
        id              = 3,
        name            = "Sulfur Mustard Gas",
        exposureRate    = 20.0,
        lungDamageRate  = 8.5,   -- Severe blistering of airways & alveoli
        staminaDrain    = 32.0,
        eyeIrritation   = 1.0,
        skinDamage      = 1.5,   -- Vesicant skin burns unless in sealed suit
        coRate          = 0.0,
        filterDrain     = 1.0,
        coughThreshold  = 12.0,
        overlayColor    = Color(235, 205, 100),
        cloudColor      = Color(195, 165, 75),
    },
    ["co"] = {
        id              = 4,
        name            = "Carbon Monoxide",
        exposureRate    = 14.0,
        lungDamageRate  = 1.5,
        staminaDrain    = 20.0,
        eyeIrritation   = 0.15,  -- Nearly invisible/non-irritating silent killer
        skinDamage      = 0.0,
        coRate          = 1.0,   -- Feeds Z-City org.CO / org.lastCOBreathe directly
        filterDrain     = 0.65,
        coughThreshold  = 35.0,
        overlayColor    = Color(180, 175, 165),
        cloudColor      = Color(80, 80, 80),
    },
    ["smoke"] = {
        id              = 5,
        name            = "Toxic Smoke",
        exposureRate    = 15.0,
        lungDamageRate  = 3.2,   -- Hot soot & thermal airway damage
        staminaDrain    = 25.0,
        eyeIrritation   = 0.65,
        skinDamage      = 0.0,
        coRate          = 0.75,
        filterDrain     = 0.60,
        coughThreshold  = 15.0,
        overlayColor    = Color(215, 205, 185),
        cloudColor      = Color(95, 92, 88),
    },
}

-- Numeric ID reverse lookup for compact networking
Toxicology.GasTypesByID = {}
for key, def in pairs(Toxicology.GasTypes) do
    def.key = key
    Toxicology.GasTypesByID[def.id] = def
end

-- Convenient aliases so callers can pass "cs", "carbon_monoxide", etc.
local GAS_ALIASES = {
    ["cs"]              = "teargas",
    ["tear"]            = "teargas",
    ["tear_gas"]        = "teargas",
    ["chlorine_gas"]    = "chlorine",
    ["mustard_gas"]     = "mustard",
    ["blister"]         = "mustard",
    ["carbonmonoxide"]  = "co",
    ["carbon_monoxide"] = "co",
    ["firesmoke"]       = "smoke",
}

function Toxicology.ResolveGasType(gasType)
    if not isstring(gasType) then return "chlorine", Toxicology.GasTypes["chlorine"] end
    local lower = string.lower(gasType)
    local canonical = GAS_ALIASES[lower] or lower
    local def = Toxicology.GasTypes[canonical] or Toxicology.GasTypes["chlorine"]
    return def.key, def
end

--[[--------------------------------------------------------------------------
    Organism & Gamemode Detection Helpers
    --------------------------------------------------------------------------
    Z-City stores its global namespace in `hg` (`hg.organism`) and attaches
    the per-entity medical table to `ply.organism`. Some Homigrad forks expose
    `HG.Organism` instead. These helpers detect either convention cleanly and
    fall back to `ply.Toxicology` when running standalone.
--------------------------------------------------------------------------]]--
function Toxicology.HasOrganismSystem()
    if istable(hg) and istable(hg.organism) then return true end
    if istable(HG) and istable(HG.Organism) then return true end
    return false
end

function Toxicology.GetOrganism(ent)
    if not IsValid(ent) then return nil end
    if istable(ent.organism) then return ent.organism end
    if istable(HG) and istable(HG.Organism) and isfunction(HG.Organism.Get) then
        return HG.Organism.Get(ent)
    end
    return nil
end

--[[--------------------------------------------------------------------------
    Default Player Toxicology State Factory
--------------------------------------------------------------------------]]--
function Toxicology.CreateDefaultState()
    return {
        -- 1. Toxins & Venoms
        ToxinLevel          = 0,     -- 0..100
        ToxinType           = "neurotoxin",
        AntidoteRemaining   = 0,     -- Remaining toxin points queued for neutralization
        AntidoteEndTime     = 0,
        AntidoteRate        = 0,     -- Points neutralized per second
        SpasmUntil          = 0,     -- CurTime timestamp for brief muscle-spasm slowdown
        CollapseUntil       = 0,     -- CurTime timestamp for forced toxin collapse

        -- 2. Toxic Gases & Respirator Filter
        GasExposure         = 0,     -- 0..100 acute mucosal/airway exposure
        ActiveGasID         = 0,     -- 0 = none, else Toxicology.GasTypes[k].id
        EyeWatering         = 0,     -- 0..100 ocular irritation / blur intensity
        LungChemicalDamage  = 0,     -- 0..100 persistent chemical lung capacity loss
        FilterIntegrity     = 100,   -- 0..100 gas mask filter durability
        HasGasMask          = false, -- Synced bool for HUD/client feedback

        -- 3. Acute Radiation Syndrome (ARS)
        RadDose             = 0,     -- 0..1000+ mSv/Rads (does NOT decay naturally)
        RadFlux             = 0,     -- Instantaneous rads/sec at player's position
        AntiRadRemaining    = 0,     -- Remaining rads queued for chelation
        AntiRadRate         = 0,
        RadShieldUntil      = 0,     -- Prophylactic KI shield expiration CurTime

        -- Standalone Fallback Vitals (used ONLY if ply.organism is absent)
        FallbackO2          = 100,   -- 0..100
        FallbackMaxO2       = 100,   -- Reduced by LungChemicalDamage
        FallbackBlood       = 5000,  -- 0..5000 ml
        FallbackStamina     = 100,   -- 0..100
        FallbackUncon       = false,
    }
end

function Toxicology.GetState(ply)
    if not IsValid(ply) then return nil end
    if not istable(ply.Toxicology) then
        ply.Toxicology = Toxicology.CreateDefaultState()
    end
    return ply.Toxicology
end

--[[--------------------------------------------------------------------------
    Character / Ragdoll Position Helpers
    In Z-City, a ragdolled player's physical body is `ply.FakeRagdoll`
    (accessible via `hg.GetCurrentCharacter(ply)`). Always sample hazard
    distances at the active body's position rather than a frozen player origin!
--------------------------------------------------------------------------]]--
function Toxicology.GetCharacterEntity(ply)
    if not IsValid(ply) then return NULL end
    if istable(hg) and isfunction(hg.GetCurrentCharacter) then
        local charEnt = hg.GetCurrentCharacter(ply)
        if IsValid(charEnt) then return charEnt end
    end
    if SERVER and IsValid(ply.FallbackToxRagdoll) then
        return ply.FallbackToxRagdoll
    end
    local nwRag = ply:GetNWEntity("FakeRagdoll")
    if IsValid(nwRag) then return nwRag end
    return ply
end

function Toxicology.GetHeadPos(ply)
    local ent = Toxicology.GetCharacterEntity(ply)
    if not IsValid(ent) then return vector_origin end

    local bone = ent:LookupBone("ValveBiped.Bip01_Head1")
    if bone and bone >= 0 then
        local pos = ent:GetBonePosition(bone)
        if pos and not pos:IsZero() then return pos end
    end

    if ent:IsPlayer() then
        return ent:EyePos()
    end
    return ent:WorldSpaceCenter()
end

--[[--------------------------------------------------------------------------
    Model & Sound Asset Helpers (Workshop + Vanilla HL2 Fallback Safe)
--------------------------------------------------------------------------]]--
function Toxicology.SelectModel(candidates, fallback)
    if istable(candidates) then
        for i = 1, #candidates do
            local mdl = candidates[i]
            if isstring(mdl) and mdl ~= "" and file.Exists(mdl, "GAME") then
                return mdl
            end
        end
    end
    return fallback or "models/healthvial.mdl"
end

function Toxicology.PickSound(customList, vanillaList)
    if istable(customList) then
        for i = 1, #customList do
            local snd = customList[i]
            if file.Exists("sound/" .. snd, "GAME") then
                return customList[math.random(#customList)]
            end
        end
    end
    if istable(vanillaList) and #vanillaList > 0 then
        return vanillaList[math.random(#vanillaList)]
    end
    return "ambient/voices/cough1.wav"
end

--[[--------------------------------------------------------------------------
    Shared Gas Mask & Respirator Detection
    Checks:
      1. Custom hook `Toxicology_CheckGasProtection(ply, gasType)`
      2. Z-City legacy armor table (`ply.armors` / `GetNetVar("Armor")`):
         - `face == "mask2"` (M40 Gas Mask)
         - `head == "gordon_helmet"` (HEV Helmet)
         - `head == "cmb_helmet"` or Combine class
         - `torso == "ego_equalizer"` (Hazmat suit)
         * Rejects fouled masks if `ply:GetNetVar("zableval_masku", false)` is true!
      3. Z-City new equipment system (`ply:GetEquipmentBySlot(ZC_ARMOR_SLOT_FACE)`)
      4. Generic player bodygroups ("gasmask", "respirator", "mask", "filter")
         and NWBool/table flags (`ply:GetNWBool("GasMask")`, `ply.HasGasMask`).
--------------------------------------------------------------------------]]--
local GASMASK_BODYGROUP_NAMES = {
    ["gasmask"]     = true,
    ["gas_mask"]    = true,
    ["respirator"]  = true,
    ["filter"]      = true,
}

function Toxicology.IsWearingGasMask(ply, gasType)
    if not IsValid(ply) then return false, false end

    -- Allow external addons/gamemodes to override or supply custom masks
    local hookProtected, hookFullSuit = hook.Run("Toxicology_CheckGasProtection", ply, gasType)
    if hookProtected ~= nil then
        return hookProtected == true, hookFullSuit == true
    end

    -- If player vomited inside their Z-City mask, its airway seal/filter is fouled!
    local maskFouled = ply.GetNetVar and ply:GetNetVar("zableval_masku", false) or false

    -- 1. Z-City Legacy Armor System (`ply.armors` on SV, `GetNetVar("Armor")` on CL)
    local armors = ply.armors or (ply.GetNetVar and ply:GetNetVar("Armor"))
    if istable(armors) then
        if armors.torso == "ego_equalizer" or armors.head == "gordon_helmet" then
            return not maskFouled, true
        end
        if armors.face == "mask2" or armors.head == "cmb_helmet" then
            return not maskFouled, (armors.head == "cmb_helmet")
        end
    end

    -- Combine / Gordon player classes in Z-City have built-in sealed respirators
    local cls = ply.PlayerClassName
    if cls == "Combine" or cls == "Gordon" then
        return true, true
    end

    -- 2. Z-City New Equipment System (`ent_new_armor_gasmask1`, etc.)
    if isfunction(ply.GetEquipmentBySlot) and ZC_ARMOR_SLOT_FACE then
        local faceEquip = ply:GetEquipmentBySlot(ZC_ARMOR_SLOT_FACE)
        if IsValid(faceEquip) then
            local eqClass = faceEquip:GetClass()
            if faceEquip.IsGasMask or string.find(eqClass, "gasmask", 1, true) then
                return not maskFouled, false
            end
        end
    end

    -- 3. Bodygroup inspection for custom playermodels with toggleable gas masks
    local charEnt = Toxicology.GetCharacterEntity(ply)
    if IsValid(charEnt) and charEnt.GetBodyGroups then
        local bgs = charEnt:GetBodyGroups()
        if istable(bgs) then
            for i = 1, #bgs do
                local bg = bgs[i]
                local name = bg.name and string.lower(bg.name) or ""
                if GASMASK_BODYGROUP_NAMES[name] and charEnt:GetBodygroup(bg.id) > 0 then
                    return not maskFouled, false
                end
            end
        end
    end

    -- 4. Fallback NWBool / custom flag
    if ply.HasGasMaskEquip or ply:GetNWBool("Toxicology_GasMask", false) then
        return true, false
    end

    return false, false
end

--[[--------------------------------------------------------------------------
    Shared Geiger Counter Detection
    Returns true if the player is holding or carrying a Geiger counter item.
--------------------------------------------------------------------------]]--
local GEIGER_WEAPON_CLASSES = {
    ["weapon_geiger_counter"]   = true,
    ["weapon_geiger"]           = true,
    ["weapon_hg_geiger"]        = true,
    ["gmod_geiger"]             = true,
}

function Toxicology.HasGeigerCounter(ply)
    if not IsValid(ply) or not ply:IsPlayer() then return false end
    if Toxicology.ConVars.GeigerAlways:GetBool() then return true end

    local hookRes = hook.Run("Toxicology_HasGeigerCounter", ply)
    if hookRes ~= nil then return hookRes == true end

    -- Equipped belt/pocket Geiger counter entity (`ent_geiger_counter`)
    if ply:GetNWBool("Toxicology_HasGeiger", false) then
        return true
    end

    -- Gordon's HEV Suit in Z-City has a built-in Geiger-Muller counter
    if ply.PlayerClassName == "Gordon" then return true end
    local org = Toxicology.GetOrganism(ply)
    if org and org.HEV then return true end

    -- Check carried weapons
    local weps = ply:GetWeapons()
    for i = 1, #weps do
        local wep = weps[i]
        if IsValid(wep) then
            local cls = wep:GetClass()
            if GEIGER_WEAPON_CLASSES[cls] or wep.IsGeigerCounter or string.find(cls, "geiger", 1, true) then
                return true
            end
        end
    end

    -- Check Z-City custom inventory table (`ply:GetNetVar("Inventory")`)
    if ply.GetNetVar then
        local inv = ply:GetNetVar("Inventory")
        if istable(inv) and istable(inv.Weapons) then
            for cls, has in pairs(inv.Weapons) do
                if has and (GEIGER_WEAPON_CLASSES[cls] or string.find(cls, "geiger", 1, true)) then
                    return true
                end
            end
        end
    end

    return false
end

--[[--------------------------------------------------------------------------
    Spatial Queries: Radiation & Toxic Gas at a World Position
--------------------------------------------------------------------------]]--
local traceTbl = {
    mask = MASK_SOLID_BRUSHONLY,
}

-- Calculates total radiation flux (rads/sec) at `pos` from scripted point sources.
function Toxicology.GetRadiationAtPos(pos, checkLOS)
    local totalRads = 0
    local now = CurTime()

    for id, src in pairs(Toxicology.RadSources) do
        if src.endTime and src.endTime > 0 and src.endTime <= now then
            continue
        end

        local srcPos = src.pos
        if IsValid(src.ent) then
            srcPos = src.ent:WorldSpaceCenter()
        elseif src.hasEnt and not IsValid(src.ent) then
            continue
        end

        if not srcPos then continue end

        local radius = src.radius or 512
        local distSqr = pos:DistToSqr(srcPos)
        local radSqr = radius * radius
        if distSqr > radSqr then continue end

        local dist = math.sqrt(distSqr)
        -- Smooth inverse-quadratic/linear hybrid falloff: full intensity within 15% core
        local norm = math.Clamp(1 - (dist / radius), 0, 1)
        local falloff = norm * (0.45 + 0.55 * norm)
        local contribution = (src.radsPerSec or 10) * falloff

        -- Solid world geometry attenuates gamma/beta radiation by 70% rather than 100%
        if checkLOS and contribution > 0.05 then
            traceTbl.start = srcPos
            traceTbl.endpos = pos
            traceTbl.filter = src.ent
            local tr = util.TraceLine(traceTbl)
            if tr.Hit then
                contribution = contribution * 0.30
            end
        end

        totalRads = totalRads + contribution
    end

    return totalRads * Toxicology.ConVars.RadScale:GetFloat()
end

-- Evaluates active gas zones at `pos`. Returns dominant gasDef, intensity (0..1), and combined intensity.
function Toxicology.GetGasAtPos(pos)
    if bit.band(util.PointContents(pos), CONTENTS_WATER) == CONTENTS_WATER then
        return nil, 0, 0
    end

    local now = CurTime()
    local bestDef = nil
    local bestIntensity = 0
    local totalIntensity = 0

    for id, zone in pairs(Toxicology.GasZones) do
        if zone.endTime <= now then continue end

        local zPos = IsValid(zone.parent) and zone.parent:WorldSpaceCenter() or zone.pos
        if not zPos then continue end

        -- Smooth fade-in over first 1.5s and fade-out over final 3.0s
        local age = now - zone.startTime
        local rem = zone.endTime - now
        local envelope = math.min(math.Clamp(age / 1.5, 0.15, 1), math.Clamp(rem / 3.0, 0, 1))

        local radius = zone.radius * math.Clamp(age / 2.0, 0.35, 1.0)
        local distSqr = pos:DistToSqr(zPos)
        if distSqr > (radius * radius) then continue end

        -- Gas cannot pass through solid world brushes (walls/ceilings/doors)
        traceTbl.start = zPos
        traceTbl.endpos = pos
        traceTbl.filter = zone.parent
        if util.TraceLine(traceTbl).Hit then continue end

        local dist = math.sqrt(distSqr)
        local radialFactor = math.Clamp(1.15 - (dist / radius), 0, 1)
        local intensity = radialFactor * envelope * (zone.density or 1.0)

        if intensity > 0.01 then
            totalIntensity = math.min(totalIntensity + intensity, 2.0)
            local def = Toxicology.GasTypes[zone.gasType] or Toxicology.GasTypes["chlorine"]
            if intensity > bestIntensity then
                bestIntensity = intensity
                bestDef = def
            end
        end
    end

    return bestDef, bestIntensity, totalIntensity
end

--[[--------------------------------------------------------------------------
    Predicted Movement Modifiers (Shared: Server & Client)
    --------------------------------------------------------------------------
    Integrates into BOTH:
      1. Z-City's custom inertia hook `HG_MovementCalc_2(mul, ply, cmd, mv)`
      2. Standard Garry's Mod `SetupMove(ply, mv, cmd)` as a standalone fallback
--------------------------------------------------------------------------]]--
function Toxicology.GetSpeedMultiplier(ply)
    local st = ply.Toxicology
    if not st then return 1.0 end

    local mul = 1.0
    local now = CurTime()

    -- Neurotoxin Stage 2+ periodic muscle spasm slowdown
    if (st.SpasmUntil or 0) > now then
        mul = mul * 0.45
    elseif (st.ToxinLevel or 0) >= Toxicology.Config.ToxinStage2 then
        local tFrac = math.Clamp(((st.ToxinLevel or 0) - 50) / 50, 0, 1)
        mul = mul * (1.0 - 0.20 * tFrac)
    end

    -- Acute Radiation Syndrome Stage 2+ severe fatigue
    local rad = st.RadDose or 0
    if rad >= Toxicology.Config.RadStage2 then
        local rFrac = math.Clamp((rad - 300) / 500, 0, 1)
        mul = mul * (1.0 - 0.35 * rFrac)
    end

    -- Severe gas exposure / hypoxia stumble
    if (st.GasExposure or 0) > 50 then
        local gFrac = math.Clamp(((st.GasExposure or 0) - 50) / 50, 0, 1)
        mul = mul * (1.0 - 0.20 * gFrac)
    end

    return math.Clamp(mul, 0.20, 1.0)
end

-- 1. Z-City Inertia Hook (`lua/homigrad/movement/sh_inertia.lua`)
hook.Add("HG_MovementCalc_2", "Toxicology_ZCityMoveSpeed", function(mulTbl, ply)
    if not Toxicology.ConVars.Enabled:GetBool() then return end
    if not IsValid(ply) or not istable(mulTbl) then return end

    local factor = Toxicology.GetSpeedMultiplier(ply)
    if factor < 0.999 then
        mulTbl[1] = (mulTbl[1] or 1) * factor
    end
end)

-- 2. Standalone Gamemode Fallback (`SetupMove`)
hook.Add("SetupMove", "Toxicology_FallbackMoveSpeed", function(ply, mv, cmd)
    if not Toxicology.ConVars.Enabled:GetBool() then return end
    if not IsValid(ply) or not ply:Alive() then return end

    local st = ply.Toxicology
    if not st then return end

    -- Lock movement if unconscious in standalone fallback mode
    if st.FallbackUncon and not Toxicology.HasOrganismSystem() then
        cmd:ClearMovement()
        mv:SetForwardSpeed(0)
        mv:SetSideSpeed(0)
        mv:SetUpSpeed(0)
        return
    end

    -- Only scale CMoveData speeds directly when Z-City's inertia hook isn't active
    if Toxicology.HasOrganismSystem() then return end

    local factor = Toxicology.GetSpeedMultiplier(ply)
    -- Drain sprint if fallback stamina is depleted
    if (st.FallbackStamina or 100) < 10 and mv:KeyDown(IN_SPEED) then
        mv:SetButtons(bit.band(mv:GetButtons(), bit.bnot(IN_SPEED)))
        factor = math.min(factor, 0.75)
    end

    if factor < 0.999 then
        mv:SetMaxClientSpeed(mv:GetMaxClientSpeed() * factor)
        mv:SetMaxSpeed(mv:GetMaxSpeed() * factor)
    end
end)
