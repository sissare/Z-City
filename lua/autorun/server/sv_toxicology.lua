--[[==========================================================================
    Z-City / Homigrad Toxicology, Gas & Acute Radiation System
    File: lua/autorun/server/sv_toxicology.lua
    Realm: Server

    Description:
        Server-authoritative status processor, Z-City organism bridge (with
        standalone `ply.Toxicology` fallback), Poison Headcrab damage
        interceptor, Toxic Gas Zone manager + respirator filter durability,
        Radiation Source manager + ARS progression, medical item integrations,
        and delta-throttled client networking.
==========================================================================]]--

if not SERVER then return end
if not Toxicology then
    include("autorun/sh_toxicology.lua")
end

--[[==========================================================================
    Z-CITY ORGANISM VARIABLE MAPPING GUIDE
    ==========================================================================
    If your fork of Z-City or Homigrad renames internal `ply.organism` keys,
    adjust `ZCITY_ORG_KEYS` and the adapter methods in `Toxicology.Bridge`
    below. All rest of the toxicology code talks ONLY to `Toxicology.Bridge`.

    Current Z-City (`hg.organism` / `ply.organism`) Reference:
      * Oxygen Table:       `org.o2` -> `org.o2[1]` (current O2, 0..30),
                            `org.o2.range` (max O2 capacity, default 30),
                            `org.o2.regen` (O2 regen rate, default 4)
      * Carbon Monoxide:    `org.CO` (0..30), `org.lastCOBreathe` (CurTime)
      * Holding Breath:     `org.holdingbreath` (boolean)
      * Lungs & Airway:     `org.lungsL` ({damage 0..1, pneumothorax 0..1}),
                            `org.lungsR` ({damage 0..1, pneumothorax 0..1}),
                            `org.trachea` (damage 0..1),
                            `org.lungsfunction` (boolean)
      * Blood & Bleeding:   `org.blood` (mL, 0..5000; <2400 uncon, <1500 fatal),
                            `org.internalBleed` (0..20+ bleed rate),
                            `org.internalBleedHeal` (tranexamic acid buffer)
      * Pain & Neuro:       `org.pain` (computed effective pain),
                            `org.painadd` (queued pain input 0..150),
                            `org.shock` (0..70),
                            `org.disorientation` (0..10, drives blur/sway),
                            `org.consciousness` (0..1; <0.4 fake, <0.1 otrub),
                            `org.brain` (0..1 brain damage; >=0.7 fatal)
      * Cardiovascular:     `org.pulse` (blood pressure ~70),
                            `org.heartbeat` (BPM ~70..300; >300 cardiac arrest),
                            `org.heart` (0..1 damage), `org.heartstop` (bool)
      * Stamina & Hunger:   `org.stamina[1]` (0..180), `org.stamina.max` (180),
                            `org.satiety` (0..100 food/hydration buffer),
                            `org.hungry` (0..100 starvation),
                            `org.healthRegen` (next passive HP regen CurTime)
      * Internal Organs:    `org.liver`, `org.stomach`, `org.intestines`
                            (NOTE: 0.0 = healthy, 1.0 = completely destroyed!)
      * Ragdoll / Fake:     `org.otrub` (unconscious bool),
                            `org.needotrub` (set true in Org Think to KO),
                            `org.needfake` (set true in Org Think to ragdoll),
                            `ply.FakeRagdoll` (active ragdoll entity),
                            `hg.Fake(ply, nil, true)` / `hg.FakeUp(ply)` /
                            `hg.LightStunPlayer(ply, duration)` /
                            `hg.StunPlayer(ply, duration)`
==========================================================================]]--

local ZCITY_ORG_KEYS = {
    o2              = "o2",             -- Table: [1] = current, .range = max (30), .regen = rate (4)
    co              = "CO",             -- Number: 0..30 carboxyhemoglobin
    lastCOBreathe   = "lastCOBreathe",  -- Number: CurTime() when CO was last inhaled
    holdingBreath   = "holdingbreath",  -- Boolean: player holding breath (`hmcd_holdbreath`)
    lungsL          = "lungsL",         -- Table: [1] = parenchymal damage (0..1)
    lungsR          = "lungsR",         -- Table: [1] = parenchymal damage (0..1)
    trachea         = "trachea",        -- Number: airway damage (0..1)
    lungsFunction   = "lungsfunction",  -- Boolean: active respiration
    blood           = "blood",          -- Number: mL (default 5000)
    internalBleed   = "internalBleed",  -- Number: internal hemorrhage rate
    painAdd         = "painadd",        -- Number: queued pain addition
    shock           = "shock",          -- Number: traumatic shock
    disorientation  = "disorientation", -- Number: vestibular/visual disorientation (0..10)
    consciousness   = "consciousness",  -- Number: 0..1 alertness
    brain           = "brain",          -- Number: 0..1 anoxic/toxic brain injury
    pulse           = "pulse",          -- Number: arterial pressure (~70)
    heartbeat       = "heartbeat",      -- Number: heart rate BPM (~70..300)
    heart           = "heart",          -- Number: 0..1 myocardial damage
    liver           = "liver",          -- Number: 0..1 hepatic damage
    stomach         = "stomach",        -- Number: 0..1 gastric damage
    intestines      = "intestines",     -- Number: 0..1 GI tract damage
    stamina         = "stamina",        -- Table: [1] = current (0..180), .max = max
    satiety         = "satiety",        -- Number: 0..100 nutrition/hydration reserve
    hungry          = "hungry",         -- Number: 0..100 hunger level
    healthRegen     = "healthRegen",    -- Number: CurTime() of next passive HP tick
    otrub           = "otrub",          -- Boolean: unconscious state
    alive           = "alive",          -- Boolean: organism viability
}

Toxicology.OrgKeys = ZCITY_ORG_KEYS
Toxicology.Bridge = Toxicology.Bridge or {}
local Bridge = Toxicology.Bridge

--[[--------------------------------------------------------------------------
    Network Strings
--------------------------------------------------------------------------]]--
util.AddNetworkString("Toxicology_SyncState")
util.AddNetworkString("Toxicology_SyncHazards")
util.AddNetworkString("Toxicology_ClientImpulse")

local IMPULSE_SPASM = 1
local IMPULSE_COUGH = 2
local IMPULSE_VOMIT = 3

local function SendClientImpulse(ply, impulseType, strength)
    if not IsValid(ply) or not ply:IsPlayer() then return end
    net.Start("Toxicology_ClientImpulse")
        net.WriteUInt(impulseType, 3)
        net.WriteFloat(strength or 1.0)
    net.Send(ply)
end

--[[--------------------------------------------------------------------------
    Sound Lists (Uses Z-City custom audio if mounted, else HL2 base sounds)
--------------------------------------------------------------------------]]--
local SND_COUGH_MALE_ZC   = { "zcitysnd/real_sonar/male_cough1.mp3", "zcitysnd/real_sonar/male_cough2.mp3", "zcitysnd/real_sonar/male_cough3.mp3", "zcitysnd/real_sonar/male_cough4.mp3" }
local SND_COUGH_FEM_ZC    = { "zcitysnd/real_sonar/female_cough1.mp3", "zcitysnd/real_sonar/female_cough2.mp3", "zcitysnd/real_sonar/female_cough3.mp3", "zcitysnd/real_sonar/female_cough4.mp3" }
local SND_COUGH_HL2       = { "ambient/voices/cough1.wav", "ambient/voices/cough2.wav", "ambient/voices/cough3.wav", "ambient/voices/cough4.wav" }

local SND_NAUSEA_MALE_HL2 = { "vo/npc/male01/moan01.wav", "vo/npc/male01/moan02.wav", "vo/npc/male01/moan03.wav", "vo/npc/male01/moan04.wav", "vo/npc/male01/mygut02.wav" }
local SND_NAUSEA_FEM_HL2  = { "vo/npc/female01/moan01.wav", "vo/npc/female01/moan02.wav", "vo/npc/female01/moan03.wav", "vo/npc/female01/moan04.wav", "vo/npc/female01/mygut02.wav" }

local SND_VOMIT_ZC        = { "vomit/vomit5.mp3" }
local SND_VOMIT_HL2       = { "npc/barnacle/barnacle_digesting1.wav", "npc/barnacle/barnacle_digesting2.wav" }

local SND_HEADCRAB_BITE   = { "npc/headcrab_poison/ph_poisonbite1.wav", "npc/headcrab_poison/ph_poisonbite2.wav", "npc/headcrab_poison/ph_poisonbite3.wav" }

local function IsFemaleCharacter(ply)
    if isfunction(ThatPlyIsFemale) then
        return ThatPlyIsFemale(ply) == true
    end
    local mdl = string.lower(ply:GetModel() or "")
    return string.find(mdl, "female", 1, true) ~= nil or string.find(mdl, "alyx", 1, true) ~= nil or string.find(mdl, "mossman", 1, true) ~= nil
end

--[[==========================================================================
    TOXICOLOGY <-> Z-CITY ORGANISM BRIDGE (WITH STANDALONE FALLBACK)
==========================================================================]]--

-- Mirror core toxicology numbers onto `ply.organism` when Z-City is active so
-- admin inspection tools (`hg_developer`, medical scanners, etc.) can read them.
function Bridge.MirrorToOrganism(ply, st)
    local org = Toxicology.GetOrganism(ply)
    if not org then return end
    org.toxicology          = st
    org.ToxinLevel          = st.ToxinLevel
    org.GasExposure         = st.GasExposure
    org.LungChemicalDamage  = st.LungChemicalDamage
    org.RadDose             = st.RadDose
end

-- Send immersive Z-City status notification (or subtle HUD/chat print fallback)
function Bridge.Notify(ply, message, cooldown, key, clr)
    if not IsValid(ply) or not ply:IsPlayer() or not ply:Alive() then return end

    if isfunction(ply.Notify) and Toxicology.HasOrganismSystem() then
        ply:Notify(message, cooldown or 20, key or "tox_msg", 0.5, nil, clr or Color(235, 220, 180))
        return
    end

    ply._toxMsgCooldowns = ply._toxMsgCooldowns or {}
    local cdKey = key or message
    if (ply._toxMsgCooldowns[cdKey] or 0) > CurTime() then return end
    ply._toxMsgCooldowns[cdKey] = CurTime() + (cooldown or 20)
    ply:PrintMessage(HUD_PRINTTALK, "[Medical] " .. message)
end

-- Check if the player is currently holding their breath (Z-City `hmcd_holdbreath`)
function Bridge.IsHoldingBreath(ply)
    local org = Toxicology.GetOrganism(ply)
    if org and org[ZCITY_ORG_KEYS.holdingBreath] then
        return true
    end
    return false
end

-- Drain stamina & optionally elevate heart rate
function Bridge.DrainStamina(ply, st, amount, heartRateBoost)
    local org = Toxicology.GetOrganism(ply)
    if org then
        local stam = org[ZCITY_ORG_KEYS.stamina]
        if istable(stam) and isnumber(stam[1]) then
            stam[1] = math.max(stam[1] - amount, 0)
        elseif isnumber(stam) then
            org[ZCITY_ORG_KEYS.stamina] = math.max(stam - amount, 0)
        end

        if heartRateBoost and heartRateBoost > 0 and isnumber(org[ZCITY_ORG_KEYS.heartbeat]) then
            org[ZCITY_ORG_KEYS.heartbeat] = math.min(org[ZCITY_ORG_KEYS.heartbeat] + heartRateBoost, 285)
        end
    else
        st.FallbackStamina = math.Clamp((st.FallbackStamina or 100) - amount * 0.55, 0, 100)
    end
end

-- Apply oxygen loss and update maximum oxygen ceiling from chemical lung damage
function Bridge.ApplyRespiratoryEffects(ply, st, o2Drain, dt)
    local lungDmgFrac = math.Clamp((st.LungChemicalDamage or 0) / 100, 0, 0.80)
    local org = Toxicology.GetOrganism(ply)

    if org then
        -- Link to Z-City `org.o2` table (`sv_lungs.lua`: default `o2.range = 30`)
        local o2 = org[ZCITY_ORG_KEYS.o2]
        if istable(o2) then
            org._baseO2Range = org._baseO2Range or o2.range or 30
            -- Chemical lung damage directly caps maximum oxygen capacity until treated
            o2.range = math.max(org._baseO2Range * (1.0 - lungDmgFrac * 0.70), 8)
            if isnumber(o2[1]) then
                o2[1] = math.Clamp(o2[1] - o2Drain, 0, o2.range)
            end
        elseif isnumber(o2) then
            org[ZCITY_ORG_KEYS.o2] = math.max(o2 - o2Drain, 0)
        end

        -- Mirror structural chemical lung injury onto Z-City's left/right lung damage
        if lungDmgFrac > 0.05 then
            local targetParenchyma = lungDmgFrac * 0.75
            local lL, lR = org[ZCITY_ORG_KEYS.lungsL], org[ZCITY_ORG_KEYS.lungsR]
            if istable(lL) and isnumber(lL[1]) and lL[1] < targetParenchyma then
                lL[1] = math.Approach(lL[1], targetParenchyma, dt * 0.04)
            end
            if istable(lR) and isnumber(lR[1]) and lR[1] < targetParenchyma then
                lR[1] = math.Approach(lR[1], targetParenchyma, dt * 0.04)
            end
        end
    else
        -- Standalone fallback oxygen simulation
        st.FallbackMaxO2 = math.max(100 * (1.0 - lungDmgFrac * 0.70), 25)
        if o2Drain > 0 then
            st.FallbackO2 = math.max((st.FallbackO2 or 100) - o2Drain * 3.2, 0)
        else
            st.FallbackO2 = math.min((st.FallbackO2 or 100) + dt * 9.0, st.FallbackMaxO2)
        end
    end
end

-- Feed Carbon Monoxide inhalation into Z-City's `sv_lungs.lua` CO system
function Bridge.InhaleCarbonMonoxide(ply, st, intensity, dt)
    local org = Toxicology.GetOrganism(ply)
    if org then
        org[ZCITY_ORG_KEYS.lastCOBreathe] = CurTime()
        if isnumber(org[ZCITY_ORG_KEYS.co]) then
            org[ZCITY_ORG_KEYS.co] = math.min(org[ZCITY_ORG_KEYS.co] + intensity * dt * 2.2, 30)
        end
    else
        st.FallbackO2 = math.max((st.FallbackO2 or 100) - intensity * dt * 7.5, 0)
    end
end

-- Apply pain, disorientation, and shock
function Bridge.AddPainAndDisorientation(ply, painAmt, disorientAmt, shockAmt)
    local org = Toxicology.GetOrganism(ply)
    if org then
        if painAmt and painAmt > 0 and isnumber(org[ZCITY_ORG_KEYS.painAdd]) then
            org[ZCITY_ORG_KEYS.painAdd] = math.min(org[ZCITY_ORG_KEYS.painAdd] + painAmt, 150)
        end
        if disorientAmt and disorientAmt > 0 and isnumber(org[ZCITY_ORG_KEYS.disorientation]) then
            org[ZCITY_ORG_KEYS.disorientation] = math.min(math.max(org[ZCITY_ORG_KEYS.disorientation], disorientAmt), 10)
        end
        if shockAmt and shockAmt > 0 and isnumber(org[ZCITY_ORG_KEYS.shock]) then
            org[ZCITY_ORG_KEYS.shock] = math.min(org[ZCITY_ORG_KEYS.shock] + shockAmt, 70)
        end
    end
end

-- Drain blood volume & trigger internal bleeding
function Bridge.ApplyHemorrhage(ply, st, bloodLossMl, internalBleedAdd, dt, dmgType, attacker)
    local org = Toxicology.GetOrganism(ply)
    if org then
        if bloodLossMl and bloodLossMl > 0 and isnumber(org[ZCITY_ORG_KEYS.blood]) then
            org[ZCITY_ORG_KEYS.blood] = math.max(org[ZCITY_ORG_KEYS.blood] - bloodLossMl, 0)
        end
        if internalBleedAdd and internalBleedAdd > 0 and isnumber(org[ZCITY_ORG_KEYS.internalBleed]) then
            -- Respect Z-City tranexamic acid (`internalBleedHeal`) if active
            local txMul = ((org.internalBleedHeal or 0) > 0) and 0.35 or 1.0
            org[ZCITY_ORG_KEYS.internalBleed] = math.min(org[ZCITY_ORG_KEYS.internalBleed] + internalBleedAdd * txMul, 25)
        end
    else
        -- Standalone fallback blood + direct HP attrition
        st.FallbackBlood = math.max((st.FallbackBlood or 5000) - (bloodLossMl or 0) - (internalBleedAdd or 0) * 60 * dt, 0)
        local hpDrain = ((bloodLossMl or 0) / 45) + ((internalBleedAdd or 0) * 3.5 * dt)
        st._hpFracAcc = (st._hpFracAcc or 0) + hpDrain
        if st._hpFracAcc >= 1.0 then
            local whole = math.floor(st._hpFracAcc)
            st._hpFracAcc = st._hpFracAcc - whole
            local dmg = DamageInfo()
            dmg:SetDamage(whole)
            dmg:SetDamageType(dmgType or DMG_DIRECT)
            dmg:SetAttacker(IsValid(attacker) and attacker or ply)
            dmg:SetInflictor(IsValid(attacker) and attacker or game.GetWorld())
            ply:TakeDamageInfo(dmg)
        end
    end
end

-- Apply multi-organ degradation (for severe 600+ ARS or terminal toxin failure)
function Bridge.DamageInternalOrgans(ply, amount, dmgType)
    local org = Toxicology.GetOrganism(ply)
    if not org then return end

    -- Use Z-City's native `hg.organism.RadDamage` if available for authentic organ scaling
    if dmgType == DMG_RADIATION and istable(hg) and istable(hg.organism) and isfunction(hg.organism.RadDamage) then
        local dmgInfo = DamageInfo()
        dmgInfo:SetDamage(amount * 20)
        dmgInfo:SetDamageType(DMG_RADIATION)
        dmgInfo:SetAttacker(ply)
        pcall(hg.organism.RadDamage, org, amount * 2, dmgInfo)
    end

    -- Direct progressive degradation (in Z-City, 0 = healthy, 1 = complete organ failure)
    for _, key in ipairs({ ZCITY_ORG_KEYS.liver, ZCITY_ORG_KEYS.stomach, ZCITY_ORG_KEYS.intestines, ZCITY_ORG_KEYS.heart }) do
        if isnumber(org[key]) then
            org[key] = math.min(org[key] + amount, 1.0)
        end
    end
    if isnumber(org[ZCITY_ORG_KEYS.brain]) then
        org[ZCITY_ORG_KEYS.brain] = math.min(org[ZCITY_ORG_KEYS.brain] + amount * 0.45, 1.0)
    end
end

-- Suppress passive health regeneration (used by ARS 300-600+)
function Bridge.SuppressHealthRegen(ply, delaySeconds)
    local org = Toxicology.GetOrganism(ply)
    if org and ZCITY_ORG_KEYS.healthRegen then
        org[ZCITY_ORG_KEYS.healthRegen] = math.max(org[ZCITY_ORG_KEYS.healthRegen] or 0, CurTime() + delaySeconds)
    end
end

-- Drain hunger / hydration if present in Z-City (`satiety`/`hungry`) or DarkRP/survival addons
function Bridge.DrainNutritionAndHydration(ply, amount)
    local org = Toxicology.GetOrganism(ply)
    if org then
        if isnumber(org[ZCITY_ORG_KEYS.satiety]) then
            org[ZCITY_ORG_KEYS.satiety] = math.max(org[ZCITY_ORG_KEYS.satiety] - amount, 0)
        end
        if isnumber(org[ZCITY_ORG_KEYS.hungry]) then
            org[ZCITY_ORG_KEYS.hungry] = math.min(org[ZCITY_ORG_KEYS.hungry] + amount * 0.65, 100)
        end
    end

    -- Compatibility with DarkRP Hungermod & generic survival NWVars
    if isfunction(ply.getDarkRPVar) and isfunction(ply.setSelfDarkRPVar) then
        local energy = ply:getDarkRPVar("Energy")
        if isnumber(energy) then
            ply:setSelfDarkRPVar("Energy", math.max(energy - amount, 0))
        end
    end
    for _, nwKey in ipairs({ "Hunger", "Thirst", "Hydration" }) do
        local cur = ply:GetNWFloat(nwKey, -1)
        if cur >= 0 then
            ply:SetNWFloat(nwKey, math.max(cur - amount, 0))
        end
    end
end

-- Trigger vomiting animation, sound, and gastric loss
function Bridge.TriggerVomit(ply, st)
    if not IsValid(ply) or not ply:Alive() then return end

    -- Drain nutrition/hydration upon vomiting
    Bridge.DrainNutritionAndHydration(ply, 18)
    SendClientImpulse(ply, IMPULSE_VOMIT, 1.0)

    -- Use Z-City's native vomit system if present (handles bloodsquirt2, mask fouling & ducking)
    if istable(hg) and istable(hg.organism) and isfunction(hg.organism.Vomit) and Toxicology.GetOrganism(ply) then
        hg.organism.Vomit(ply)
        return
    end

    -- Standalone Fallback Vomit
    local charEnt = Toxicology.GetCharacterEntity(ply)
    local snd = Toxicology.PickSound(SND_VOMIT_ZC, SND_VOMIT_HL2)
    if IsValid(charEnt) then
        charEnt:EmitSound(snd, 75, math.random(92, 106), 0.95, CHAN_VOICE)
    end
    ply:ViewPunch(Angle(10, math.Rand(-4, 4), math.Rand(-3, 3)))
    ply:DoAnimationEvent(ACT_GMOD_GESTURE_RANGE_ZOMBIE)

    -- Small vomit decal splash beneath the player's face
    local tr = util.TraceLine({
        start = ply:EyePos(),
        endpos = ply:EyePos() + ply:GetAimVector() * 48 - Vector(0, 0, 72),
        filter = ply,
    })
    if tr.Hit then
        util.Decal("BeerSplash", tr.HitPos + tr.HitNormal, tr.HitPos - tr.HitNormal)
    end
end

-- Standalone Fallback Ragdoll Recovery helper (used ONLY when Z-City's `hg.Fake` is absent)
local function WakeFallbackCollapse(ply)
    if not IsValid(ply) then return end
    local st = Toxicology.GetState(ply)
    if st then st.FallbackUncon = false end

    local rag = ply.FallbackToxRagdoll
    ply.FallbackToxRagdoll = nil

    if IsValid(rag) then
        local wakePos = rag:GetPos() + Vector(0, 0, 10)
        local hp = ply._preRagHP or math.max(ply:Health(), 10)
        local armor = ply._preRagArmor or ply:Armor()
        local wepClasses = ply._preRagWeps or {}
        local activeCls = ply._preRagActiveWep

        ply:UnSpectate()
        ply._toxInternalWakeSpawn = true
        ply:Spawn()
        ply._toxInternalWakeSpawn = nil

        ply:SetPos(wakePos)
        ply:SetHealth(hp)
        ply:SetArmor(armor)
        for i = 1, #wepClasses do
            ply:Give(wepClasses[i], true)
        end
        if activeCls and ply:HasWeapon(activeCls) then
            ply:SelectWeapon(activeCls)
        end
        rag:Remove()
    end

    ply:ScreenFade(SCREENFADE.IN, Color(0, 0, 0, 220), 1.2, 0.1)
end

-- Trigger periodic ragdoll / unconsciousness collapse (Stage 3 Toxin or Terminal ARS)
function Bridge.TriggerCollapse(ply, st, duration, unconscious)
    if not IsValid(ply) or not ply:Alive() then return end
    duration = duration or 4.0
    st.CollapseUntil = math.max(st.CollapseUntil or 0, CurTime() + duration)

    local org = Toxicology.GetOrganism(ply)
    if org and istable(hg) then
        -- Native Z-City Fake / Ragdoll & Otrub integration
        if unconscious then
            if isfunction(hg.StunPlayer) then
                hg.StunPlayer(ply, duration)
            elseif isfunction(hg.Fake) then
                hg.Fake(ply, nil, true)
            end
            org[ZCITY_ORG_KEYS.otrub] = true
            org.needotrub = true
            org.needfake = true
            if isnumber(org[ZCITY_ORG_KEYS.consciousness]) then
                org[ZCITY_ORG_KEYS.consciousness] = math.min(org[ZCITY_ORG_KEYS.consciousness], 0.08)
            end
        else
            if isfunction(hg.LightStunPlayer) then
                hg.LightStunPlayer(ply, duration)
            elseif isfunction(hg.Fake) then
                hg.Fake(ply, nil, true)
            end
            org.needfake = true
        end
        return
    end

    -- Clean Standalone Fallback Collapse (spawns temporary ragdoll & spectates it)
    if st.FallbackUncon or ply:InVehicle() then return end
    st.FallbackUncon = true

    ply._preRagHP = ply:Health()
    ply._preRagArmor = ply:Armor()
    ply._preRagActiveWep = IsValid(ply:GetActiveWeapon()) and ply:GetActiveWeapon():GetClass() or nil
    ply._preRagWeps = {}
    for _, wep in ipairs(ply:GetWeapons()) do
        if IsValid(wep) then
            ply._preRagWeps[#ply._preRagWeps + 1] = wep:GetClass()
        end
    end

    local rag = ents.Create("prop_ragdoll")
    if IsValid(rag) then
        rag:SetModel(ply:GetModel())
        rag:SetPos(ply:GetPos())
        rag:SetAngles(ply:GetAngles())
        rag:Spawn()
        rag:Activate()
        rag:SetCollisionGroup(COLLISION_GROUP_WEAPON)

        local vel = ply:GetVelocity()
        for i = 0, rag:GetPhysicsObjectCount() - 1 do
            local phys = rag:GetPhysicsObjectNum(i)
            if IsValid(phys) then phys:SetVelocity(vel) end
        end

        ply.FallbackToxRagdoll = rag
        ply:StripWeapons()
        ply:Spectate(OBS_MODE_CHASE)
        ply:SpectateEntity(rag)
    end

    if unconscious then
        ply:ScreenFade(SCREENFADE.OUT, Color(0, 0, 0, 245), 0.6, duration - 0.6)
    end

    local timerID = "Toxicology_FallbackWake_" .. ply:EntIndex()
    timer.Create(timerID, duration, 1, function()
        if IsValid(ply) and ply:Alive() then
            WakeFallbackCollapse(ply)
        end
    end)
end

-- Prevent Z-City players from standing up prematurely while actively collapsing from neurotoxin
hook.Add("Should Fake Up", "Toxicology_BlockFakeUpDuringCollapse", function(ply)
    local st = ply.Toxicology
    if st and (st.CollapseUntil or 0) > CurTime() then
        return false
    end
end)

-- Execute lethal organ/respiratory failure cleanly in both Z-City and standalone
function Bridge.KillFromFailure(ply, st, dmgType)
    if not IsValid(ply) or not ply:Alive() then return end

    -- Clear standalone collapse ragdoll before killing so normal death ragdoll spawns
    if IsValid(ply.FallbackToxRagdoll) then
        WakeFallbackCollapse(ply)
    end

    local attacker = IsValid(st._lastAttacker) and st._lastAttacker or ply
    local org = Toxicology.GetOrganism(ply)
    if org and istable(hg) then
        org[ZCITY_ORG_KEYS.alive] = false
        org.heartstop = true
        org[ZCITY_ORG_KEYS.lungsFunction] = false
    end

    local dmg = DamageInfo()
    dmg:SetDamage(math.max(ply:Health() * 4, 500))
    dmg:SetDamageType(dmgType or DMG_POISON)
    dmg:SetAttacker(attacker)
    dmg:SetInflictor(attacker)
    ply:TakeDamageInfo(dmg)

    if ply:Alive() then
        ply:Kill()
    end
end

--[[==========================================================================
    COMPACT DELTA NETWORKING
==========================================================================]]--

function Toxicology.SyncPlayer(ply, force)
    if not IsValid(ply) or not ply:IsPlayer() or ply:IsBot() then return end
    local st = Toxicology.GetState(ply)
    if not st then return end

    local hasMask = Toxicology.IsWearingGasMask(ply)
    st.HasGasMask = hasMask

    -- Delta-check so idle healthy players emit zero net messages
    local snap = st._netSnap
    if not force and snap then
        local unchanged =
            math.abs(snap.tox - st.ToxinLevel) < 0.25 and
            math.abs(snap.gas - st.GasExposure) < 0.35 and
            math.abs(snap.eye - st.EyeWatering) < 0.50 and
            math.abs(snap.lung - st.LungChemicalDamage) < 0.35 and
            math.abs(snap.flt - st.FilterIntegrity) < 0.35 and
            math.abs(snap.rad - st.RadDose) < 0.50 and
            math.abs(snap.flux - st.RadFlux) < 0.15 and
            snap.gasId == st.ActiveGasID and
            snap.mask == st.HasGasMask and
            snap.spasm == ((st.SpasmUntil or 0) > CurTime()) and
            snap.uncon == st.FallbackUncon
        if unchanged then return end
    end

    st._netSnap = {
        tox   = st.ToxinLevel,
        gas   = st.GasExposure,
        eye   = st.EyeWatering,
        lung  = st.LungChemicalDamage,
        flt   = st.FilterIntegrity,
        rad   = st.RadDose,
        flux  = st.RadFlux,
        gasId = st.ActiveGasID,
        mask  = st.HasGasMask,
        spasm = (st.SpasmUntil or 0) > CurTime(),
        uncon = st.FallbackUncon,
    }

    net.Start("Toxicology_SyncState")
        net.WriteFloat(st.ToxinLevel)
        net.WriteFloat(st.GasExposure)
        net.WriteUInt(st.ActiveGasID or 0, 4)
        net.WriteFloat(st.EyeWatering)
        net.WriteFloat(st.LungChemicalDamage)
        net.WriteFloat(st.FilterIntegrity)
        net.WriteBool(st.HasGasMask)
        net.WriteFloat(st.RadDose)
        net.WriteFloat(st.RadFlux)
        net.WriteFloat(st.SpasmUntil or 0)
        net.WriteBool(st.FallbackUncon == true)
    net.Send(ply)
end

-- Sync active gas clouds & point radiation sources to clients (for visuals & smooth Geiger clicks)
function Toxicology.BroadcastHazards(targetPly)
    local now = CurTime()

    local activeZones = {}
    for id, z in pairs(Toxicology.GasZones) do
        if z.endTime > now then
            activeZones[#activeZones + 1] = z
        end
    end

    local activeRads = {}
    for id, r in pairs(Toxicology.RadSources) do
        if (not r.endTime or r.endTime == 0 or r.endTime > now) and (not r.hasEnt or IsValid(r.ent)) then
            activeRads[#activeRads + 1] = r
        end
    end

    net.Start("Toxicology_SyncHazards")
        net.WriteUInt(math.min(#activeZones, 64), 7)
        for i = 1, math.min(#activeZones, 64) do
            local z = activeZones[i]
            local def = Toxicology.GasTypes[z.gasType] or Toxicology.GasTypes["chlorine"]
            net.WriteUInt(z.id, 16)
            net.WriteUInt(def.id, 4)
            net.WriteVector(z.pos or vector_origin)
            net.WriteEntity(IsValid(z.parent) and z.parent or NULL)
            net.WriteFloat(z.radius)
            net.WriteFloat(z.startTime)
            net.WriteFloat(z.endTime)
            net.WriteFloat(z.density or 1.0)
        end

        net.WriteUInt(math.min(#activeRads, 64), 7)
        for i = 1, math.min(#activeRads, 64) do
            local r = activeRads[i]
            net.WriteUInt(r.numId, 16)
            net.WriteBool(r.hasEnt == true)
            if r.hasEnt then
                net.WriteEntity(r.ent)
            else
                net.WriteVector(r.pos or vector_origin)
            end
            net.WriteFloat(r.radsPerSec)
            net.WriteFloat(r.radius)
            net.WriteFloat(r.endTime or 0)
        end
    if IsValid(targetPly) then
        net.Send(targetPly)
    else
        net.Broadcast()
    end
end

--[[==========================================================================
    LIFECYCLE & FULL RESET HOOKS
    (`PlayerDeath`, `PlayerSpawn`, `PostCleanupMap`, Z-City round & Org Clear)
==========================================================================]]--

function Toxicology.ResetPlayer(ply, preserveFilter)
    if not IsValid(ply) then return end

    timer.Remove("Toxicology_FallbackWake_" .. ply:EntIndex())
    if IsValid(ply.FallbackToxRagdoll) then
        ply.FallbackToxRagdoll:Remove()
        ply.FallbackToxRagdoll = nil
    end

    local prevFilter = preserveFilter and ply.Toxicology and ply.Toxicology.FilterIntegrity or 100
    ply.Toxicology = Toxicology.CreateDefaultState()
    ply.Toxicology.FilterIntegrity = prevFilter
    ply._toxMsgCooldowns = {}
    ply:SetNWBool("Toxicology_HasGeiger", false)
    ply:SetNWBool("Toxicology_GasMask", false)

    -- Restore Z-City `org.o2.range` if previously reduced by chemical lung damage
    local org = Toxicology.GetOrganism(ply)
    if org then
        if istable(org.o2) and org._baseO2Range then
            org.o2.range = org._baseO2Range
        end
        Bridge.MirrorToOrganism(ply, ply.Toxicology)
    end

    Toxicology.SyncPlayer(ply, true)
end

function Toxicology.ResetWorldHazards()
    Toxicology.GasZones = {}
    -- Preserve map-created static entities that re-register themselves, clear dynamic ones
    for k, src in pairs(Toxicology.RadSources) do
        if not src.persistent then
            Toxicology.RadSources[k] = nil
        end
    end
    Toxicology.BroadcastHazards()
end

hook.Add("PlayerInitialSpawn", "Toxicology_InitSpawn", function(ply)
    ply.Toxicology = Toxicology.CreateDefaultState()
    timer.Simple(1.0, function()
        if IsValid(ply) then
            Toxicology.SyncPlayer(ply, true)
            Toxicology.BroadcastHazards(ply)
        end
    end)
end)

hook.Add("PlayerSpawn", "Toxicology_PlayerSpawn", function(ply)
    -- CRITICAL Z-CITY DETAIL:
    -- `hg.FakeUp(ply)` sets global `OverrideSpawn = true` and calls `ply:Spawn()`
    -- when standing up from a ragdoll! Do NOT wipe toxicology status on fake-up!
    if OverrideSpawn or ply._toxInternalWakeSpawn then return end
    Toxicology.ResetPlayer(ply, false)
end)

-- Z-City's internal post-spawn event (`hook.Run("Player Spawn", ply)`)
hook.Add("Player Spawn", "Toxicology_ZCityPlayerSpawn", function(ply)
    if OverrideSpawn then return end
    Toxicology.ResetPlayer(ply, false)
end)

-- Z-City's `hg.organism.Clear(org)` hook (called on medical admin clear & respawns)
hook.Add("Org Clear", "Toxicology_ZCityOrgClear", function(org)
    if istable(org) and IsValid(org.owner) and org.owner:IsPlayer() then
        if OverrideSpawn then return end
        Toxicology.ResetPlayer(org.owner, false)
    end
end)

hook.Add("PlayerDeath", "Toxicology_PlayerDeath", function(ply)
    -- Drop belt Geiger counter on death if carried
    if ply:GetNWBool("Toxicology_HasGeiger", false) then
        ply:SetNWBool("Toxicology_HasGeiger", false)
        if scripted_ents.GetStored("ent_geiger_counter") then
            local dropped = ents.Create("ent_geiger_counter")
            if IsValid(dropped) then
                dropped:SetPos(ply:WorldSpaceCenter())
                dropped:Spawn()
            end
        end
    end
    Toxicology.ResetPlayer(ply, false)
end)

hook.Add("PostPlayerDeath", "Toxicology_PostPlayerDeath", function(ply)
    Toxicology.ResetPlayer(ply, false)
end)

hook.Add("PlayerDisconnected", "Toxicology_PlayerDisconnect", function(ply)
    timer.Remove("Toxicology_FallbackWake_" .. ply:EntIndex())
    if IsValid(ply.FallbackToxRagdoll) then
        ply.FallbackToxRagdoll:Remove()
    end
end)

hook.Add("PostCleanupMap", "Toxicology_PostCleanupMap", function()
    Toxicology.ResetWorldHazards()
    for _, ply in player.Iterator() do
        Toxicology.ResetPlayer(ply, false)
    end
end)

hook.Add("ZB_PreRoundStart", "Toxicology_ZCityPreRound", function()
    Toxicology.ResetWorldHazards()
    for _, ply in player.Iterator() do
        Toxicology.ResetPlayer(ply, false)
    end
end)

hook.Add("ZB_StartRound", "Toxicology_ZCityStartRound", function()
    Toxicology.BroadcastHazards()
end)

--[[==========================================================================
    1. TOXINS & VENOMS (POISON HEADCRABS, SYRINGES, CONTAMINATED FOOD/WATER)
==========================================================================]]--

-- Public API: Inject toxin/venom into a player's bloodstream
function Toxicology.AddToxin(ply, amount, toxinType, attacker)
    if not Toxicology.ConVars.Enabled:GetBool() then return 0 end
    if not IsValid(ply) or not ply:IsPlayer() or not ply:Alive() then return 0 end

    local st = Toxicology.GetState(ply)
    local prev = st.ToxinLevel or 0
    st.ToxinLevel = math.Clamp(prev + (amount or 0), 0, Toxicology.Config.ToxinMax)
    if toxinType then st.ToxinType = tostring(toxinType) end
    if IsValid(attacker) then st._lastAttacker = attacker end

    Bridge.MirrorToOrganism(ply, st)
    hook.Run("Toxicology_OnToxinChanged", ply, prev, st.ToxinLevel, st.ToxinType, attacker)
    Toxicology.SyncPlayer(ply)
    return st.ToxinLevel
end

function Toxicology.SetToxin(ply, amount)
    if not IsValid(ply) or not ply:IsPlayer() then return end
    local st = Toxicology.GetState(ply)
    st.ToxinLevel = math.Clamp(amount or 0, 0, Toxicology.Config.ToxinMax)
    Bridge.MirrorToOrganism(ply, st)
    Toxicology.SyncPlayer(ply, true)
end

-- Public API: Administer Antidote (reduces ToxinLevel by 60-100% over 10 seconds)
function Toxicology.ApplyAntidote(ply, reductionAmount, duration)
    if not IsValid(ply) then return false end
    -- Resolve ragdoll owner if injected into a downed Z-City `FakeRagdoll`
    if ply:IsRagdoll() and istable(hg) and isfunction(hg.RagdollOwner) then
        ply = hg.RagdollOwner(ply)
    end
    if not IsValid(ply) or not ply:IsPlayer() or not ply:Alive() then return false end

    local st = Toxicology.GetState(ply)
    duration = math.max(duration or Toxicology.Config.AntidoteDuration, 0.5)
    local reduction = reductionAmount or math.Rand(Toxicology.Config.AntidoteMinReduction, Toxicology.Config.AntidoteMaxReduction)

    st.AntidoteRemaining = math.min((st.AntidoteRemaining or 0) + reduction, 150)
    st.AntidoteEndTime = CurTime() + duration
    st.AntidoteRate = st.AntidoteRemaining / duration
    -- Also clears Z-City legacy traitor poisons if present on `ply.organism`
    local org = Toxicology.GetOrganism(ply)
    if org then
        org.poison1 = nil
        org.poison2 = nil
        org.poison3 = nil
        org.poison4 = nil
        org.Poison_KCN = nil
    end

    Bridge.Notify(ply, "Antidote injected. Neutralizing bloodstream toxins...", 8, "antidote_use", Color(140, 235, 160))
    hook.Run("Toxicology_OnAntidoteApplied", ply, reduction, duration)
    Toxicology.SyncPlayer(ply, true)
    return true
end

-- Public API: Contaminate food, water, medical items, or world props with toxin
function Toxicology.ContaminateEntity(ent, dose, toxinType, attacker)
    if not IsValid(ent) then return false end
    ent.ToxicologyContaminatedDose = (ent.ToxicologyContaminatedDose or 0) + (dose or 45)
    ent.ToxicologyContaminatedType = toxinType or "neurotoxin"
    ent.ToxicologyContaminator = attacker
    return true
end

-- Resolve a damaged entity (Player, Z-City FakeRagdoll, or npc_bullseye) to its living Player
local function ResolveVictimPlayer(ent)
    if not IsValid(ent) then return nil end
    if ent:IsPlayer() then return ent end
    if ent:IsRagdoll() then
        if istable(hg) and isfunction(hg.RagdollOwner) then
            local owner = hg.RagdollOwner(ent)
            if IsValid(owner) then return owner end
        end
        local nwPly = ent:GetNWEntity("ply")
        if IsValid(nwPly) and nwPly:IsPlayer() then return nwPly end
    end
    if ent:GetClass() == "npc_bullseye" and IsValid(ent.ply) then
        return ent.ply
    end
    return nil
end

-- Determine if an entity is a Poison Headcrab (vanilla HL2, Black Mesa, or custom Z-City)
function Toxicology.IsPoisonHeadcrab(ent, dmgInfo)
    if not IsValid(ent) then return false end
    local custom = hook.Run("Toxicology_IsPoisonHeadcrab", ent, dmgInfo)
    if custom ~= nil then return custom == true end

    if ent.IsPoisonHeadcrab then return true end
    local cls = ent:GetClass()
    if Toxicology.PoisonHeadcrabClasses[cls] then return true end

    local mdl = string.lower(ent:GetModel() or "")
    if Toxicology.PoisonHeadcrabModels[mdl] then return true end

    -- Poison Zombie throwing a poison headcrab or raking with neurotoxic claws
    if cls == "npc_poisonzombie" and dmgInfo and dmgInfo:IsDamageType(DMG_POISON) then
        return true
    end

    return false
end

-- Compute armor mitigation against venom fangs (ballistic vests/helmets blunt fang penetration)
local function GetVenomArmorFactor(ply)
    local armors = ply.armors or (ply.GetNetVar and ply:GetNetVar("Armor"))
    local factor = 1.0
    if istable(armors) then
        if armors.torso then factor = factor * 0.60 end
        if armors.head then factor = factor * 0.80 end
    end
    if ply.PlayerClassName == "Gordon" or ply.PlayerClassName == "Combine" then
        factor = factor * 0.45
    end
    return factor
end

-- Core Damage Interceptor:
--   1. Intercepts Poison Headcrab attacks BEFORE HL2 clamps HP to 1 and BEFORE
--      Z-City's `sv_input.lua` converts the player into a normal zombie.
--   2. Converts `DMG_RADIATION` (e.g. map `trigger_hurt` rad pits) into `RadDose`.
--   3. Supports custom venom weapons/syringes via `inflictor.ToxicologyVenomDose`.
function Toxicology.HandleEntityTakeDamage(target, dmgInfo)
    if not Toxicology.ConVars.Enabled:GetBool() then return end

    local ply = ResolveVictimPlayer(target)
    if not IsValid(ply) or not ply:Alive() then return end

    local attacker = dmgInfo:GetAttacker()
    local inflictor = dmgInfo:GetInflictor()

    -- 1. Poison Headcrab Interception
    if Toxicology.IsPoisonHeadcrab(attacker, dmgInfo) or Toxicology.IsPoisonHeadcrab(inflictor, dmgInfo) then
        local tickNow = engine.TickCount()
        if ply._lastHeadcrabVenomTick == tickNow then
            dmgInfo:SetDamage(0)
            return true
        end
        ply._lastHeadcrabVenomTick = tickNow

        local preHP = ply:Health()
        local armorMul = GetVenomArmorFactor(ply)
        local baseDose = Toxicology.ConVars.HeadcrabDose:GetFloat()
        local injectedDose = baseDose * armorMul

        -- Inject Neurotoxin into bloodstream instead of vanilla instant drop to 1 HP
        local crabEnt = Toxicology.IsPoisonHeadcrab(inflictor, dmgInfo) and inflictor or attacker
        Toxicology.AddToxin(ply, injectedDose, "neurotoxin", crabEnt)

        -- Realistic minor physical fang puncture (4-6 trauma, bite sound, viewpunch)
        local charEnt = Toxicology.GetCharacterEntity(ply)
        if IsValid(charEnt) then
            charEnt:EmitSound(SND_HEADCRAB_BITE[math.random(#SND_HEADCRAB_BITE)], 78, math.random(95, 105))
        end
        ply:ViewPunch(Angle(math.Rand(5, 9), math.Rand(-7, 7), math.Rand(-4, 4)))
        Bridge.AddPainAndDisorientation(ply, 14 * armorMul, 2.5, 8 * armorMul)

        local org = Toxicology.GetOrganism(ply)
        if org and istable(hg) and istable(hg.organism) and isfunction(hg.organism.AddWoundManual) then
            hg.organism.AddWoundManual(charEnt, 8 * armorMul, vector_origin, angle_zero, 0, CurTime())
        else
            local biteHP = math.max(1, math.Round(5 * armorMul))
            ply:SetHealth(math.max(preHP - biteHP, 2))
        end

        Bridge.Notify(
            ply,
            "Something venomous sank its fangs into me! My veins are burning!",
            10,
            "headcrab_neurotoxin",
            Color(255, 95, 95)
        )

        -- Safeguard against HL2 C++ `CBlackHeadcrab` directly mutating `m_iHealth`
        local safeHP = math.max(preHP - 5, 2)
        timer.Simple(0, function()
            if IsValid(ply) and ply:Alive() and ply:Health() == 1 and preHP > 6 then
                ply:SetHealth(safeHP)
            end
        end)

        dmgInfo:SetDamage(0)
        return true -- Block vanilla 1-HP drop & Z-City's regular-headcrab zombie latch
    end

    -- 2. Custom venomous weapons / melee / syringes (`wep.ToxicologyVenomDose`)
    local wep = IsValid(inflictor) and inflictor or (IsValid(attacker) and attacker:IsPlayer() and attacker:GetActiveWeapon())
    if IsValid(wep) and isnumber(wep.ToxicologyVenomDose) and wep.ToxicologyVenomDose > 0 then
        Toxicology.AddToxin(ply, wep.ToxicologyVenomDose, wep.ToxicologyVenomType or "venom", attacker)
        if wep.ToxicologySingleDose then
            wep.ToxicologyVenomDose = nil
        end
    end

    -- 3. Map `trigger_hurt` or weapons dealing `DMG_RADIATION`
    if dmgInfo:IsDamageType(DMG_RADIATION) then
        local radGain = math.max(dmgInfo:GetDamage() * 3.5, 1)
        Toxicology.AddRadiation(ply, radGain, attacker)
        -- Scale direct raw HP damage down so Acute Radiation Syndrome handles progression
        dmgInfo:ScaleDamage(0.15)
    end
end

-- Register with HOOK_HIGH (-1) when ULib is active
hook.Add("EntityTakeDamage", "Toxicology_DamageIntercept", Toxicology.HandleEntityTakeDamage, HOOK_HIGH or -1)

-- Deterministic hook wrapper for Z-City's `"homigrad-damage"` even if ULib is absent
local function EnsurePreHomigradOrder()
    local dmgHooks = hook.GetTable()["EntityTakeDamage"]
    if not istable(dmgHooks) then return end
    local origHomigrad = dmgHooks["homigrad-damage"]
    if isfunction(origHomigrad) and not Toxicology._wrappedHomigradDmg then
        Toxicology._wrappedHomigradDmg = true
        dmgHooks["homigrad-damage"] = function(ent, dmgInfo, ...)
            if Toxicology.HandleEntityTakeDamage(ent, dmgInfo) == true then
                return true
            end
            return origHomigrad(ent, dmgInfo, ...)
        end
    end
end
hook.Add("InitPostEntity", "Toxicology_EnsureHookOrder", EnsurePreHomigradOrder)
hook.Add("HomigradRun", "Toxicology_EnsureHookOrderHG", EnsurePreHomigradOrder)
timer.Simple(0, EnsurePreHomigradOrder)

-- Contaminated Food / Water / Props Hook:
-- Works with Z-City consumables (`weapon_smallconsumable`, `weapon_bigconsumable`) & world `PlayerUse`
hook.Add("PlayerUse", "Toxicology_ContaminatedPropUse", function(ply, ent)
    if not IsValid(ply) or not IsValid(ent) then return end
    if ent:IsWeapon() then return end -- Handled when the consumable SWEP is actually eaten!
    if (ent.ToxicologyContaminatedDose or 0) > 0 then
        local dose = ent.ToxicologyContaminatedDose
        local tType = ent.ToxicologyContaminatedType or "toxin"
        local att = ent.ToxicologyContaminator
        ent.ToxicologyContaminatedDose = nil
        Toxicology.AddToxin(ply, dose, tType, att)
    end
end)

-- Detect when a contaminated Z-City consumable SWEP is eaten/used
hook.Add("EntityRemoved", "Toxicology_ContaminatedConsumableEaten", function(ent)
    if not IsValid(ent) or not ent:IsWeapon() then return end
    if (ent.ToxicologyContaminatedDose or 0) <= 0 then return end

    local owner = ent:GetOwner()
    if IsValid(owner) and owner:IsPlayer() and owner:Alive() and (ent.Eating or 0) > 0 then
        Toxicology.AddToxin(owner, ent.ToxicologyContaminatedDose, ent.ToxicologyContaminatedType or "enterotoxin", ent.ToxicologyContaminator)
    end
end)

--[[==========================================================================
    2. TOXIC GASES & GAS MASK FILTER DURABILITY
==========================================================================]]--

local nextGasZoneID = 0

--[[--------------------------------------------------------------------------
    Public API: Toxicology.CreateGasZone(pos, radius, gasType, duration, opts)
    @param pos      Vector  World center of the gas cloud
    @param radius   number  Cloud radius in Hammer units (e.g. 220)
    @param gasType  string  "teargas", "chlorine", "mustard", "co", or "smoke"
    @param duration number  Cloud lifetime in seconds (e.g. 25)
    @param opts     table   Optional: { parent = ent, attacker = ply, density = 1.0, silent = bool }
    @return number          Unique gas zone ID
--------------------------------------------------------------------------]]--
function Toxicology.CreateGasZone(pos, radius, gasType, duration, opts)
    opts = istable(opts) and opts or {}
    local canonicalType = Toxicology.ResolveGasType(gasType)
    nextGasZoneID = (nextGasZoneID % 65000) + 1
    local id = nextGasZoneID

    local now = CurTime()
    local zone = {
        id          = id,
        pos         = pos or (IsValid(opts.parent) and opts.parent:WorldSpaceCenter()) or vector_origin,
        parent      = opts.parent,
        radius      = math.max(tonumber(radius) or 220, 32),
        gasType     = canonicalType,
        startTime   = now,
        endTime     = now + math.max(tonumber(duration) or 20, 1),
        density     = tonumber(opts.density) or 1.0,
        attacker    = opts.attacker,
    }

    Toxicology.GasZones[id] = zone

    if not opts.silent and canonicalType ~= "co" and canonicalType ~= "smoke" then
        sound.Play("weapons/smokegrenade/sg_explode.wav", zone.pos, 75, math.random(92, 105), 0.75)
    end

    Toxicology.BroadcastHazards()
    return id, zone
end

function Toxicology.RemoveGasZone(id)
    if Toxicology.GasZones[id] then
        Toxicology.GasZones[id] = nil
        Toxicology.BroadcastHazards()
    end
end

-- Persist gas mask filter integrity across dropping & picking up `ent_armor_mask2` in Z-City
hook.Add("OnEntityCreated", "Toxicology_TrackGasEntities", function(ent)
    timer.Simple(0, function()
        if not IsValid(ent) then return end
        local cls = ent:GetClass()

        -- Copy remaining FilterIntegrity onto dropped Z-City gas mask entity
        if cls == "ent_armor_mask2" or cls == "ent_new_armor_gasmask1" then
            local nearestPly, bestDist = nil, 96 * 96
            for _, ply in player.Iterator() do
                local d = ply:GetPos():DistToSqr(ent:GetPos())
                if d < bestDist and ply.Toxicology and ply.Toxicology._lastMaskFilter then
                    bestDist = d
                    nearestPly = ply
                end
            end
            if IsValid(nearestPly) then
                ent.FilterIntegrity = nearestPly.Toxicology._lastMaskFilter
                nearestPly.Toxicology._lastMaskFilter = nil
            else
                ent.FilterIntegrity = ent.FilterIntegrity or 100
            end

            -- Wrap `TakeByPlayer` on Z-City's `armor_base` so picking the mask up restores its exact filter level
            if isfunction(ent.TakeByPlayer) and not ent._toxWrappedPickup then
                ent._toxWrappedPickup = true
                local origTake = ent.TakeByPlayer
                ent.TakeByPlayer = function(selfEnt, activator, ...)
                    local savedFilter = selfEnt.FilterIntegrity or 100
                    local res = origTake(selfEnt, activator, ...)
                    if IsValid(activator) and activator:IsPlayer() and not IsValid(selfEnt) then
                        local st = Toxicology.GetState(activator)
                        st.FilterIntegrity = savedFilter
                        Toxicology.SyncPlayer(activator, true)
                    end
                    return res
                end
            end
        end

        -- Auto-integrate Z-City smoke grenades & chlorine canisters with GasZones
        if cls == "ent_hg_smokenade" and Toxicology.ConVars.SmokeNadeGas:GetBool() then
            local gasType = ent.ToxicGasType or "smoke"
            timer.Simple(1.0, function()
                if IsValid(ent) then
                    Toxicology.CreateGasZone(ent:GetPos(), ent.ToxicGasRadius or 210, gasType, 25, {
                        parent = ent,
                        attacker = ent:GetOwner(),
                        density = (gasType == "smoke") and 0.65 or 1.0,
                        silent = true,
                    })
                end
            end)
        elseif cls == "ent_hg_cyanide_plotnypih" then
            timer.Simple(3.0, function()
                if IsValid(ent) then
                    Toxicology.CreateGasZone(ent:GetPos(), 220, "chlorine", 55, {
                        parent = ent,
                        attacker = ent:GetOwner(),
                        density = 1.0,
                        silent = true,
                    })
                end
            end)
        end
    end)
end)

-- Environmental Fire Smoke / Carbon Monoxide check (vFire clusters & Source `env_fire`)
local function SampleFireSmokeAtHead(headPos)
    if not Toxicology.ConVars.SmokeNadeGas:GetBool() then return 0 end
    if bit.band(util.PointContents(headPos), CONTENTS_WATER) == CONTENTS_WATER then return 0 end

    -- Check if player is under a ceiling (indoor smoke accumulation)
    local upTr = util.TraceLine({
        start = headPos,
        endpos = headPos + Vector(0, 0, 340),
        mask = MASK_SOLID_BRUSHONLY,
    })
    local indoorMul = upTr.Hit and 1.25 or 0.45

    local nearEntities = ents.FindInSphere(headPos, 280)
    local smokeScore = 0
    for i = 1, #nearEntities do
        local e = nearEntities[i]
        if not IsValid(e) then continue end
        local c = e:GetClass()
        if c == "vfire_cluster" or c == "vfire" or c == "env_fire" or c == "entityflame" then
            local fPos = e:GetPos()
            -- Smoke rises: stronger when player's head is at or above the fire base
            if headPos.z >= (fPos.z - 32) then
                local dist = headPos:Distance(fPos)
                smokeScore = smokeScore + math.Clamp(1 - (dist / 280), 0, 1) * 0.40 * indoorMul
                if smokeScore >= 1.0 then break end
            end
        end
    end
    return math.Clamp(smokeScore, 0, 1.0)
end

--[[==========================================================================
    3. RADIATION SICKNESS (SOURCES, BRUSHES & ARS MECHANICS)
==========================================================================]]--

local nextRadSourceNumID = 0

--[[--------------------------------------------------------------------------
    Public API: Toxicology.AddRadSource(entOrPos, radsPerSec, radius, opts)
    @param entOrPos   Entity|Vector  Source entity (auto-removed onRemove) or world Vector
    @param radsPerSec number         Peak radiation intensity (mSv/s or Rads/s) at center
    @param radius     number         Maximum radiation falloff radius in Hammer units
    @param opts       table          Optional: { id = string, duration = sec, persistent = bool }
    @return any                      Source key in `Toxicology.RadSources`
--------------------------------------------------------------------------]]--
function Toxicology.AddRadSource(entOrPos, radsPerSec, radius, opts)
    opts = istable(opts) and opts or {}
    nextRadSourceNumID = (nextRadSourceNumID % 65000) + 1

    local isEnt = isentity(entOrPos) and IsValid(entOrPos)
    local key = opts.id or (isEnt and ("ent_" .. entOrPos:EntIndex()) or ("pt_" .. nextRadSourceNumID))

    local src = {
        key         = key,
        numId       = nextRadSourceNumID,
        hasEnt      = isEnt,
        ent         = isEnt and entOrPos or nil,
        pos         = isvector(entOrPos) and entOrPos or (isEnt and entOrPos:WorldSpaceCenter()) or vector_origin,
        radsPerSec  = math.max(tonumber(radsPerSec) or 15, 0.1),
        radius      = math.max(tonumber(radius) or 450, 16),
        endTime     = (opts.duration and opts.duration > 0) and (CurTime() + opts.duration) or 0,
        persistent  = opts.persistent == true,
    }

    Toxicology.RadSources[key] = src

    if isEnt then
        entOrPos:CallOnRemove("Toxicology_CleanRadSource_" .. tostring(key), function()
            if Toxicology.RadSources[key] then
                Toxicology.RadSources[key] = nil
                Toxicology.BroadcastHazards()
            end
        end)
    end

    Toxicology.BroadcastHazards()
    return key
end

function Toxicology.RemoveRadSource(keyOrEnt)
    local key = (isentity(keyOrEnt) and IsValid(keyOrEnt)) and ("ent_" .. keyOrEnt:EntIndex()) or keyOrEnt
    if Toxicology.RadSources[key] then
        Toxicology.RadSources[key] = nil
        Toxicology.BroadcastHazards()
    end
end

-- Compute radiation protection factor (Hazmat / HEV / Gas Mask alpha-beta inhalation block / KI shield)
local function GetRadiationProtectionMul(ply, st)
    local mul = 1.0
    local hasMask, fullSuit = Toxicology.IsWearingGasMask(ply)
    if fullSuit then
        mul = mul * 0.25 -- Sealed HEV / Hazmat suit blocks 75% of environmental radiation
    elseif hasMask and (st.FilterIntegrity or 0) > 0 then
        mul = mul * 0.80 -- Respirator blocks inhaled radioactive particulates (20% reduction)
    end

    if (st.RadShieldUntil or 0) > CurTime() then
        mul = mul * Toxicology.Config.AntiRadShieldFactor
    end
    return mul
end

-- Public API: Add absorbed radiation dose (`RadDose` does NOT decay naturally)
function Toxicology.AddRadiation(ply, rads, attacker)
    if not Toxicology.ConVars.Enabled:GetBool() then return 0 end
    if not IsValid(ply) or not ply:IsPlayer() or not ply:Alive() then return 0 end

    local st = Toxicology.GetState(ply)
    local protectedRads = (rads or 0) * GetRadiationProtectionMul(ply, st)
    if protectedRads <= 0 then return st.RadDose end

    local prev = st.RadDose or 0
    st.RadDose = math.max(prev + protectedRads, 0)
    if IsValid(attacker) then st._lastAttacker = attacker end

    Bridge.MirrorToOrganism(ply, st)
    hook.Run("Toxicology_OnRadDoseChanged", ply, prev, st.RadDose)
    return st.RadDose
end

-- Public API: Administer Anti-Rad (Potassium Iodide / Prussian Blue Chelator)
function Toxicology.ApplyAntiRad(ply, reductionAmount, duration, shieldDuration)
    if not IsValid(ply) then return false end
    if ply:IsRagdoll() and istable(hg) and isfunction(hg.RagdollOwner) then
        ply = hg.RagdollOwner(ply)
    end
    if not IsValid(ply) or not ply:IsPlayer() or not ply:Alive() then return false end

    local st = Toxicology.GetState(ply)
    duration = math.max(duration or Toxicology.Config.AntiRadDuration, 0.5)
    local reduction = reductionAmount or Toxicology.Config.AntiRadReduction

    st.AntiRadRemaining = math.min((st.AntiRadRemaining or 0) + reduction, 1200)
    st.AntiRadRate = st.AntiRadRemaining / duration
    st.RadShieldUntil = math.max(st.RadShieldUntil or 0, CurTime() + (shieldDuration or Toxicology.Config.AntiRadShieldDuration))

    Bridge.Notify(ply, "Took Anti-Rad tablets. Chelating radioisotopes and shielding thyroid...", 8, "antirad_use", Color(140, 210, 255))
    hook.Run("Toxicology_OnAntiRadApplied", ply, reduction, duration)
    Toxicology.SyncPlayer(ply, true)
    return true
end

--[[==========================================================================
    MAIN SERVER STATUS TICK PROCESSOR (0.5 - 1.0s THROTTLED THINK)
==========================================================================]]--

local function EmitPlayerCough(ply, intensity)
    if not IsValid(ply) or not ply:Alive() then return end
    local org = Toxicology.GetOrganism(ply)
    if org and org[ZCITY_ORG_KEYS.otrub] then return end

    local charEnt = Toxicology.GetCharacterEntity(ply)
    if not IsValid(charEnt) then return end

    local fem = IsFemaleCharacter(ply)
    local snd = Toxicology.PickSound(fem and SND_COUGH_FEM_ZC or SND_COUGH_MALE_ZC, SND_COUGH_HL2)
    -- Audible 76-84 dB sound level alerts nearby players!
    local dB = math.Clamp(74 + math.Round(intensity * 10), 72, 85)
    charEnt:EmitSound(snd, dB, math.random(95, 105), math.Clamp(0.75 + intensity * 0.25, 0.6, 1.0), CHAN_VOICE)

    SendClientImpulse(ply, IMPULSE_COUGH, intensity)
    hook.Run("Toxicology_PlayerCough", ply, intensity, charEnt:GetPos())
end

local function ProcessToxinStatus(ply, st, dt, now)
    local org = Toxicology.GetOrganism(ply)

    -- 1. Antidote neutralization vs very slow natural hepatic clearance
    if (st.AntidoteRemaining or 0) > 0 then
        local step = math.min(st.AntidoteRemaining, (st.AntidoteRate or 8) * dt)
        st.AntidoteRemaining = math.max(st.AntidoteRemaining - step, 0)
        st.ToxinLevel = math.max((st.ToxinLevel or 0) - step, 0)
        -- Antidote bronchodilator component also heals acute chemical lung spasm
        if (st.LungChemicalDamage or 0) > 0 then
            local lungStep = (Toxicology.Config.AntidoteLungHeal / Toxicology.Config.AntidoteDuration) * dt
            st.LungChemicalDamage = math.max(st.LungChemicalDamage - lungStep, 0)
        end
    elseif (st.ToxinLevel or 0) > 0 then
        local decay = Toxicology.ConVars.ToxinDecay:GetFloat()
        -- Z-City medical synergies: damaged liver slows clearance; Thiamine speeds clearance
        if org then
            local liverHealth = 1.0 - math.Clamp(org[ZCITY_ORG_KEYS.liver] or 0, 0, 0.9)
            local thiamineBoost = ((org.thiamine or 0) > 0.05) and 2.5 or 1.0
            decay = decay * liverHealth * thiamineBoost
        end
        st.ToxinLevel = math.max(st.ToxinLevel - decay * dt, 0)
    end

    local tox = st.ToxinLevel or 0
    if tox < Toxicology.Config.ToxinStage1 then return end

    local adrenMul = (org and (org.adrenaline or 0) > 0.5) and 0.55 or 1.0

    -- Stage 1 (20-50%+): Elevated heart rate, stamina drain, blurred vision (handled on CL)
    local stage1Frac = math.Clamp((tox - 20) / 80, 0, 1)
    Bridge.DrainStamina(ply, st, (4.0 + 14.0 * stage1Frac) * dt, (8 + 25 * stage1Frac) * dt)

    if tox >= 22 and tox < 50 and math.Rand(0, 1) < (0.04 * dt) then
        Bridge.Notify(ply, "My heart is racing and my vision is starting to blur...", 35, "tox_s1")
    end

    -- Stage 2 (50-80%+): Periodic muscle spasms (ViewPunch + brief slowdown), muffled hearing (CL DSP), nausea
    if tox >= Toxicology.Config.ToxinStage2 then
        local stage2Frac = math.Clamp((tox - 50) / 50, 0, 1)
        Bridge.AddPainAndDisorientation(ply, 1.5 * stage2Frac * dt, 1.5 + 3.5 * stage2Frac, 0)

        -- Periodic involuntary muscle spasms
        st._nextSpasm = st._nextSpasm or (now + math.Rand(4, 9))
        if now >= st._nextSpasm then
            local interval = Lerp(stage2Frac, 9.0, 3.8) / adrenMul
            st._nextSpasm = now + math.Rand(interval * 0.75, interval * 1.25)
            st.SpasmUntil = now + math.Rand(1.0, 1.8)

            local punch = Angle(
                math.Rand(-9, 9) * (0.6 + stage2Frac),
                math.Rand(-12, 12) * (0.6 + stage2Frac),
                math.Rand(-7, 7) * (0.6 + stage2Frac)
            )
            ply:ViewPunch(punch)
            SendClientImpulse(ply, IMPULSE_SPASM, 0.5 + stage2Frac * 0.7)

            -- Apply physical twitch to Z-City ragdoll if currently ragdolled
            local charEnt = Toxicology.GetCharacterEntity(ply)
            if IsValid(charEnt) and charEnt:IsRagdoll() then
                for b = 0, math.min(charEnt:GetPhysicsObjectCount() - 1, 8) do
                    local phys = charEnt:GetPhysicsObjectNum(b)
                    if IsValid(phys) then
                        phys:ApplyForceCenter(VectorRand(-220, 220))
                    end
                end
            end
        end

        -- Periodic nausea groans
        st._nextToxNausea = st._nextToxNausea or (now + math.Rand(8, 16))
        if now >= st._nextToxNausea then
            st._nextToxNausea = now + math.Rand(10, 20)
            local charEnt = Toxicology.GetCharacterEntity(ply)
            if IsValid(charEnt) and not (org and org[ZCITY_ORG_KEYS.otrub]) then
                local list = IsFemaleCharacter(ply) and SND_NAUSEA_FEM_HL2 or SND_NAUSEA_MALE_HL2
                charEnt:EmitSound(list[math.random(#list)], 65, math.random(94, 104), 0.75, CHAN_VOICE)
            end
            Bridge.Notify(ply, "My muscles are cramping... I feel violently sick...", 28, "tox_s2", Color(235, 175, 120))
        end
    end

    -- Stage 3 (80-100%): Severe respiratory failure, periodic ragdoll/uncon collapse, O2 & blood loss -> death
    if tox >= Toxicology.Config.ToxinStage3 then
        local stage3Frac = math.Clamp((tox - 80) / 20, 0.1, 1.0)
        local o2Loss = (1.6 + 3.2 * stage3Frac) * adrenMul * dt
        Bridge.ApplyRespiratoryEffects(ply, st, o2Loss, dt)
        Bridge.ApplyHemorrhage(ply, st, (18 + 45 * stage3Frac) * dt, 0.35 * stage3Frac * dt, dt, DMG_POISON, st._lastAttacker)

        -- Periodic respiratory/paralytic collapse
        st._nextCollapse = st._nextCollapse or (now + math.Rand(4, 8))
        if now >= st._nextCollapse then
            st._nextCollapse = now + math.Rand(10, 17)
            local collapseDur = Lerp(stage3Frac, 3.5, 7.5) * adrenMul
            Bridge.Notify(ply, "My chest is paralyzed—I can't stay on my feet!", 15, "tox_s3", Color(255, 80, 80))
            Bridge.TriggerCollapse(ply, st, collapseDur, stage3Frac > 0.55)
        end

        -- Check terminal respiratory/hypovolemic arrest in standalone mode (Z-City handles O2/blood death natively too)
        if not org and ((st.FallbackO2 or 100) <= 0 or (st.FallbackBlood or 5000) <= 900) then
            Bridge.KillFromFailure(ply, st, DMG_POISON)
        elseif org and tox >= 98 and (org.o2 and istable(org.o2) and org.o2[1] <= 1) then
            Bridge.DamageInternalOrgans(ply, 0.08 * dt, DMG_POISON)
        end
    end
end

local function ProcessGasStatus(ply, st, dt, now)
    local headPos = Toxicology.GetHeadPos(ply)
    local gasDef, zoneIntensity = Toxicology.GetGasAtPos(headPos)

    -- Check environmental fire smoke / CO if not already in a stronger scripted gas zone
    local fireSmoke = SampleFireSmokeAtHead(headPos)
    if fireSmoke > zoneIntensity then
        gasDef = Toxicology.GasTypes["smoke"]
        zoneIntensity = fireSmoke
    end

    local hasMask, fullSuit = Toxicology.IsWearingGasMask(ply, gasDef and gasDef.key)
    local holdingBreath = Bridge.IsHoldingBreath(ply)
    -- Remember current filter level in case player drops their gas mask this tick
    if hasMask then
        st._lastMaskFilter = st.FilterIntegrity
    else
        st._lastMaskFilter = nil
    end

    if gasDef and zoneIntensity > 0.01 then
        local maskBlocks = false
        if hasMask and (st.FilterIntegrity or 0) > 0 then
            maskBlocks = true
            -- Drain filter durability proportionally to gas concentration
            local drain = (gasDef.filterDrain or 0.6) * zoneIntensity * Toxicology.ConVars.FilterDrainMul:GetFloat() * dt
            local prevFilter = st.FilterIntegrity
            st.FilterIntegrity = math.max(prevFilter - drain, 0)

            if prevFilter > 20 and st.FilterIntegrity <= 20 then
                Bridge.Notify(ply, "My gas mask filter is getting clogged—breathing resistance is rising!", 20, "filter_low", Color(255, 210, 95))
            elseif prevFilter > 0 and st.FilterIntegrity <= 0 then
                Bridge.Notify(ply, "My gas mask filter is completely depleted! Gas is leaking through!", 15, "filter_empty", Color(255, 85, 85))
            end
        end

        if not maskBlocks then
            st.ActiveGasID = gasDef.id

            -- Holding breath blocks lung inhalation briefly, but uncovered eyes still water in Tear/Chlorine/Mustard!
            local inhaleMul = holdingBreath and 0.08 or 1.0
            local eyeMul = 1.0

            st.GasExposure = math.Clamp((st.GasExposure or 0) + gasDef.exposureRate * zoneIntensity * inhaleMul * dt, 0, Toxicology.Config.GasExposureMax)
            st.EyeWatering = math.Clamp((st.EyeWatering or 0) + (gasDef.eyeIrritation * 34.0) * zoneIntensity * eyeMul * dt, 0, 100)

            -- Persistent chemical lung damage (reduces max O2 capacity until treated)
            if inhaleMul > 0.2 and gasDef.lungDamageRate > 0 then
                st.LungChemicalDamage = math.Clamp(
                    (st.LungChemicalDamage or 0) + gasDef.lungDamageRate * zoneIntensity * dt,
                    0,
                    Toxicology.Config.LungDamageMax
                )
            end

            -- Rapid stamina depletion & CO accumulation
            Bridge.DrainStamina(ply, st, gasDef.staminaDrain * zoneIntensity * (0.4 + 0.6 * inhaleMul) * dt, 12 * zoneIntensity * dt)

            if inhaleMul > 0.2 and gasDef.coRate > 0 then
                Bridge.InhaleCarbonMonoxide(ply, st, gasDef.coRate * zoneIntensity, dt)
            end

            -- Vesicant skin blistering (Mustard / heavy Chlorine) unless in full sealed suit
            if not fullSuit and gasDef.skinDamage > 0 then
                Bridge.AddPainAndDisorientation(ply, gasDef.skinDamage * zoneIntensity * 3.0 * dt, zoneIntensity * 2.0, 0)
            end
        else
            -- Protected by intact gas mask: exposure & eyes recover
            st.GasExposure = math.max((st.GasExposure or 0) - Toxicology.Config.GasDecayRate * dt, 0)
            st.EyeWatering = math.max((st.EyeWatering or 0) - 12.0 * dt, 0)
        end
    else
        -- Fresh air recovery (acute exposure & watering eyes clear; chemical lung damage persists!)
        st.GasExposure = math.max((st.GasExposure or 0) - Toxicology.Config.GasDecayRate * dt, 0)
        st.EyeWatering = math.max((st.EyeWatering or 0) - 9.0 * dt, 0)
        if st.GasExposure <= 0.5 and st.EyeWatering <= 0.5 then
            st.ActiveGasID = 0
        end
    end

    -- Z-City Mannitol reduces pulmonary edema (`LungChemicalDamage`) faster when administered
    local org = Toxicology.GetOrganism(ply)
    local lungHeal = Toxicology.Config.LungNaturalHealRate
    if org and (org.mannitol or 0) > 0.1 then
        lungHeal = lungHeal + 1.8
    end
    if (st.LungChemicalDamage or 0) > 0 and (not gasDef or zoneIntensity <= 0.01 or hasMask) then
        st.LungChemicalDamage = math.max(st.LungChemicalDamage - lungHeal * dt, 0)
    end

    -- Apply max oxygen capacity reduction & acute choking O2 drain
    local acuteO2Drain = ((st.GasExposure or 0) > 35) and (((st.GasExposure - 35) / 65) * 1.8 * dt) or 0
    Bridge.ApplyRespiratoryEffects(ply, st, acuteO2Drain, dt)

    -- Intense coughing fits (alerts nearby players!)
    local coughDriver = math.max(st.GasExposure or 0, (st.LungChemicalDamage or 0) * 0.65)
    local gasThreshold = (gasDef and gasDef.coughThreshold) or 15
    if coughDriver >= gasThreshold and not holdingBreath then
        local intensity = math.Clamp(coughDriver / 85, 0.25, 1.0)
        st._nextGasCough = st._nextGasCough or (now + 0.5)
        if now >= st._nextGasCough then
            local interval = Lerp(intensity, 5.5, 1.8)
            st._nextGasCough = now + math.Rand(interval * 0.8, interval * 1.25)

            -- Severe chemical lung burns can cause hemoptysis (coughing blood) in Z-City
            if (st.LungChemicalDamage or 0) > 65 and org and istable(hg) and istable(hg.organism) and isfunction(hg.organism.CoughBlood) and math.random(3) == 1 then
                hg.organism.CoughBlood(org)
                SendClientImpulse(ply, IMPULSE_COUGH, 1.0)
            else
                EmitPlayerCough(ply, intensity)
            end

            Bridge.DrainStamina(ply, st, 8 * intensity, 5)
            if (st.LungChemicalDamage or 0) > 40 then
                Bridge.Notify(ply, "My lungs feel scorched... every breath burns!", 25, "gas_lung_burn", Color(255, 150, 110))
            elseif (st.EyeWatering or 0) > 35 then
                Bridge.Notify(ply, "My eyes are stinging and watering—I can barely see!", 22, "gas_eyes", Color(255, 240, 160))
            end
        end
    end

    -- Terminal asphyxiation check in standalone mode
    if not org and (st.FallbackO2 or 100) <= 0 then
        Bridge.KillFromFailure(ply, st, DMG_NERVEGAS)
    end
end

local function ProcessRadiationStatus(ply, st, dt, now)
    local bodyEnt = Toxicology.GetCharacterEntity(ply)
    local samplePos = IsValid(bodyEnt) and bodyEnt:WorldSpaceCenter() or ply:WorldSpaceCenter()

    -- Sample scripted point sources + any `trigger_radiation` brush exposure accumulated since last tick
    local pointFlux = Toxicology.GetRadiationAtPos(samplePos, true)
    local brushFlux = ply._toxBrushRadRate or 0
    ply._toxBrushRadRate = 0 -- Reset per tick; active `trigger_radiation:Touch` refreshes it

    local rawFlux = pointFlux + brushFlux
    st.RadFlux = rawFlux

    if rawFlux > 0.001 then
        Toxicology.AddRadiation(ply, rawFlux * dt)
    end

    -- Anti-Rad chelation (NOTE: `RadDose` NEVER decays naturally without medicine!)
    if (st.AntiRadRemaining or 0) > 0 and (st.RadDose or 0) > 0 then
        local step = math.min(st.AntiRadRemaining, (st.AntiRadRate or 20) * dt, st.RadDose)
        st.AntiRadRemaining = math.max(st.AntiRadRemaining - step, 0)
        st.RadDose = math.max(st.RadDose - step, 0)
    elseif (st.RadDose or 0) <= 0 then
        st.AntiRadRemaining = 0
    end

    local rad = st.RadDose or 0
    if rad < Toxicology.Config.RadStage1 then return end

    local org = Toxicology.GetOrganism(ply)

    -- Stage 1 (100 - 300+ Rads): Minor film grain (handled on CL), occasional nausea
    if rad >= Toxicology.Config.RadStage1 then
        st._nextRadNausea = st._nextRadNausea or (now + math.Rand(15, 28))
        if now >= st._nextRadNausea then
            st._nextRadNausea = now + math.Rand(18, 34)
            local charEnt = Toxicology.GetCharacterEntity(ply)
            if IsValid(charEnt) and not (org and org[ZCITY_ORG_KEYS.otrub]) then
                local list = IsFemaleCharacter(ply) and SND_NAUSEA_FEM_HL2 or SND_NAUSEA_MALE_HL2
                charEnt:EmitSound(list[math.random(#list)], 62, math.random(95, 103), 0.65, CHAN_VOICE)
            end
            Bridge.Notify(ply, "I have a metallic taste in my mouth and waves of nausea...", 35, "rad_s1", Color(210, 235, 175))
        end
    end

    -- Stage 2 (300 - 600+ Rads): Vomiting (drains hunger/hydration), severe fatigue,
    -- slowed health regeneration, and chromatic aberration (handled on CL)
    if rad >= Toxicology.Config.RadStage2 then
        local s2Frac = math.Clamp((rad - 300) / 300, 0.1, 1.0)

        -- Severe fatigue & suppressed passive health regeneration
        Bridge.DrainStamina(ply, st, (8.0 + 18.0 * s2Frac) * dt, 10 * s2Frac * dt)
        Bridge.SuppressHealthRegen(ply, 45)
        Bridge.DrainNutritionAndHydration(ply, 0.8 * s2Frac * dt)

        -- Periodic radiation-induced emesis (vomiting)
        st._nextRadVomit = st._nextRadVomit or (now + math.Rand(10, 22))
        if now >= st._nextRadVomit then
            local vomitInterval = Lerp(s2Frac, 36.0, 16.0)
            st._nextRadVomit = now + math.Rand(vomitInterval * 0.8, vomitInterval * 1.25)
            Bridge.Notify(ply, "My stomach is wrenching violently—I'm going to throw up!", 20, "rad_s2", Color(235, 195, 110))
            Bridge.TriggerVomit(ply, st)
        end
    end

    -- Stage 3 (600+ Rads): Internal bleeding, hair/blood loss, rapid organ failure & eventual death
    if rad >= Toxicology.Config.RadStage3 then
        local s3Frac = math.Clamp((rad - 600) / (Toxicology.Config.RadLethalCap - 600), 0.15, 1.5)

        -- Progressive bone marrow failure, blood loss & GI internal bleeding
        Bridge.ApplyHemorrhage(
            ply,
            st,
            (22 + 55 * s3Frac) * dt,
            (0.45 + 1.1 * s3Frac) * dt,
            dt,
            DMG_RADIATION,
            st._lastAttacker
        )

        -- Rapid systemic multi-organ failure
        Bridge.DamageInternalOrgans(ply, (0.012 + 0.038 * s3Frac) * dt, DMG_RADIATION)
        Bridge.AddPainAndDisorientation(ply, (3.5 + 6.0 * s3Frac) * dt, 3.0 + 4.5 * s3Frac, 2.0 * s3Frac * dt)

        st._nextRadFailureMsg = st._nextRadFailureMsg or (now + 6)
        if now >= st._nextRadFailureMsg then
            st._nextRadFailureMsg = now + math.Rand(18, 28)
            local msg = (math.random(2) == 1)
                and "Clumps of hair are falling out and my gums won't stop bleeding..."
                or "Everything inside me is failing... I'm burning up from radiation..."
            Bridge.Notify(ply, msg, 18, "rad_s3", Color(255, 75, 75))

            if math.random(3) == 1 then
                Bridge.TriggerCollapse(ply, st, math.Rand(3.5, 6.5), s3Frac >= 0.75)
            end
        end

        -- Lethal threshold check
        if not org and (ply:Health() <= 1 or (st.FallbackBlood or 5000) <= 800) then
            Bridge.KillFromFailure(ply, st, DMG_RADIATION)
        elseif org and rad >= 1000 and (org.blood or 5000) < 1600 then
            Bridge.KillFromFailure(ply, st, DMG_RADIATION)
        end
    end
end

-- Prune expired gas zones & temporary radiation sources cleanly
local function PruneExpiredHazards(now)
    local dirty = false
    for id, z in pairs(Toxicology.GasZones) do
        if z.endTime <= now then
            Toxicology.GasZones[id] = nil
            dirty = true
        end
    end
    for k, r in pairs(Toxicology.RadSources) do
        if (r.endTime and r.endTime > 0 and r.endTime <= now) or (r.hasEnt and not IsValid(r.ent)) then
            Toxicology.RadSources[k] = nil
            dirty = true
        end
    end
    if dirty then
        Toxicology.BroadcastHazards()
    end
end

-- Throttled Master Think Hook (runs every 0.5 - 1.0s to prevent server lag)
local nextMasterTick = 0
local lastMasterTime = nil

hook.Add("Think", "Toxicology_MasterStatusThink", function()
    if not Toxicology.ConVars.Enabled:GetBool() then return end

    local now = CurTime()
    if now < nextMasterTick then return end

    local interval = math.Clamp(Toxicology.ConVars.TickRate:GetFloat(), 0.25, 2.0)
    nextMasterTick = now + interval

    if not lastMasterTime then
        lastMasterTime = now
        return
    end

    local dt = math.Clamp(now - lastMasterTime, 0.05, 2.5)
    lastMasterTime = now

    PruneExpiredHazards(now)

    for _, ply in player.Iterator() do
        if not IsValid(ply) or not ply:Alive() or ply:Team() == TEAM_SPECTATOR then
            continue
        end

        local st = Toxicology.GetState(ply)
        ProcessToxinStatus(ply, st, dt, now)
        if ply:Alive() then
            ProcessGasStatus(ply, st, dt, now)
        end
        if ply:Alive() then
            ProcessRadiationStatus(ply, st, dt, now)
        end

        Bridge.MirrorToOrganism(ply, st)
        Toxicology.SyncPlayer(ply, false)
    end
end)

--[[==========================================================================
    ADMIN & DEVELOPER CONSOLE COMMANDS
==========================================================================]]--

local function RequireAdmin(ply)
    return not IsValid(ply) or ply:IsAdmin() or ply:IsSuperAdmin()
end

concommand.Add("zc_tox_status", function(ply)
    if not RequireAdmin(ply) then return end
    local target = IsValid(ply) and ply or player.GetAll()[1]
    if not IsValid(target) then return end
    local st = Toxicology.GetState(target)
    local msg = string.format(
        "[Toxicology] %s | Toxin: %.1f%% | GasExp: %.1f%% | LungDmg: %.1f%% | Filter: %.1f%% | RadDose: %.1f mSv (Flux: %.2f/s) | Organism: %s",
        target:Nick(),
        st.ToxinLevel,
        st.GasExposure,
        st.LungChemicalDamage,
        st.FilterIntegrity,
        st.RadDose,
        st.RadFlux,
        tostring(Toxicology.GetOrganism(target) ~= nil)
    )
    if IsValid(ply) then ply:PrintMessage(HUD_PRINTCONSOLE, msg .. "\n") else print(msg) end
end)

concommand.Add("zc_tox_set", function(ply, _, args)
    if not RequireAdmin(ply) then return end
    local target = IsValid(ply) and ply or player.GetAll()[1]
    if not IsValid(target) then return end

    local kind = string.lower(args[1] or "")
    local val = tonumber(args[2]) or 0
    local st = Toxicology.GetState(target)

    if kind == "toxin" then
        st.ToxinLevel = math.Clamp(val, 0, 100)
    elseif kind == "gas" then
        st.GasExposure = math.Clamp(val, 0, 100)
    elseif kind == "lung" then
        st.LungChemicalDamage = math.Clamp(val, 0, 100)
    elseif kind == "filter" then
        st.FilterIntegrity = math.Clamp(val, 0, 100)
    elseif kind == "rad" then
        st.RadDose = math.max(val, 0)
    else
        if IsValid(ply) then
            ply:ChatPrint("Usage: zc_tox_set <toxin|gas|lung|filter|rad> <value>")
        end
        return
    end

    Bridge.MirrorToOrganism(target, st)
    Toxicology.SyncPlayer(target, true)
end)

concommand.Add("zc_tox_spawn_gas", function(ply, _, args)
    if not RequireAdmin(ply) or not IsValid(ply) then return end
    local gasType = args[1] or "chlorine"
    local radius = tonumber(args[2]) or 240
    local duration = tonumber(args[3]) or 25
    local tr = ply:GetEyeTrace()
    Toxicology.CreateGasZone(tr.HitPos + Vector(0, 0, 16), radius, gasType, duration, { attacker = ply })
    ply:ChatPrint(string.format("[Toxicology] Created '%s' gas zone (r=%d, t=%ds).", gasType, radius, duration))
end)

concommand.Add("zc_tox_add_rad", function(ply, _, args)
    if not RequireAdmin(ply) or not IsValid(ply) then return end
    local radsPerSec = tonumber(args[1]) or 25
    local radius = tonumber(args[2]) or 450
    local duration = tonumber(args[3]) or 0
    local tr = ply:GetEyeTrace()
    if IsValid(tr.Entity) and not tr.Entity:IsWorld() then
        Toxicology.AddRadSource(tr.Entity, radsPerSec, radius, { duration = duration })
        ply:ChatPrint(string.format("[Toxicology] Attached radiation source (%.1f rad/s, r=%d) to %s.", radsPerSec, radius, tostring(tr.Entity)))
    else
        Toxicology.AddRadSource(tr.HitPos + Vector(0, 0, 12), radsPerSec, radius, { duration = duration })
        ply:ChatPrint(string.format("[Toxicology] Placed point radiation source (%.1f rad/s, r=%d).", radsPerSec, radius))
    end
end)

concommand.Add("zc_tox_contaminate", function(ply, _, args)
    if not RequireAdmin(ply) or not IsValid(ply) then return end
    local tr = ply:GetEyeTrace()
    if IsValid(tr.Entity) and not tr.Entity:IsWorld() then
        local dose = tonumber(args[1]) or 55
        Toxicology.ContaminateEntity(tr.Entity, dose, "neurotoxin", ply)
        ply:ChatPrint(string.format("[Toxicology] Contaminated %s with %.0f neurotoxin.", tostring(tr.Entity), dose))
    end
end)

concommand.Add("zc_tox_clear", function(ply)
    if not RequireAdmin(ply) then return end
    if IsValid(ply) then
        Toxicology.ResetPlayer(ply, false)
        ply:ChatPrint("[Toxicology] Cleared your toxicology, gas, and radiation status.")
    end
end)
