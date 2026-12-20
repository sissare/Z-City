--[[==========================================================================
    Z-City / Homigrad Toxicology — Broad-Spectrum Antidote Autoinjector
    File: lua/entities/ent_antidote/init.lua
==========================================================================]]--

AddCSLuaFile("cl_init.lua")
AddCSLuaFile("shared.lua")
include("shared.lua")

local ANTIDOTE_MODELS = {
    "models/weapons/w_models/w_jyringe_proj.mdl",
    "models/bloocobalt/l4d/items/w_eq_adrenaline.mdl",
    "models/healthvial.mdl",
}

function ENT:SpawnFunction(ply, tr, className)
    if not tr.Hit then return end
    local ent = ents.Create(className)
    if not IsValid(ent) then return end
    ent:SetPos(tr.HitPos + tr.HitNormal * 8)
    ent:Spawn()
    ent:Activate()
    return ent
end

function ENT:Initialize()
    local mdl = (Toxicology and Toxicology.SelectModel and Toxicology.SelectModel(ANTIDOTE_MODELS)) or "models/healthvial.mdl"
    self:SetModel(mdl)
    self:SetColor(Color(150, 255, 175))
    self:PhysicsInit(SOLID_VPHYSICS)
    self:SetMoveType(MOVETYPE_VPHYSICS)
    self:SetSolid(SOLID_VPHYSICS)
    self:SetCollisionGroup(COLLISION_GROUP_WEAPON)
    self:SetUseType(SIMPLE_USE)

    local phys = self:GetPhysicsObject()
    if IsValid(phys) then
        phys:SetMass(2)
        phys:Wake()
    end
end

-- Resolve either `activator` or a downed teammate ragdoll directly under their crosshair
local function ResolveUseTarget(activator)
    if activator:Crouching() then
        local tr = util.TraceLine({
            start = activator:EyePos(),
            endpos = activator:EyePos() + activator:GetAimVector() * 78,
            filter = activator,
        })
        if IsValid(tr.Entity) then
            if tr.Entity:IsPlayer() and tr.Entity:Alive() then
                return tr.Entity
            elseif tr.Entity:IsRagdoll() and istable(hg) and isfunction(hg.RagdollOwner) then
                local ragOwner = hg.RagdollOwner(tr.Entity)
                if IsValid(ragOwner) and ragOwner:Alive() then
                    return ragOwner
                end
            end
        end
    end
    return activator
end

function ENT:Use(activator)
    if not IsValid(activator) or not activator:IsPlayer() or not activator:Alive() then return end

    -- Alt+E (WALK + USE): Pick up as handheld Z-City injector SWEP
    if activator:KeyDown(IN_WALK) and weapons.GetStored("weapon_hg_antidote") and not activator:HasWeapon("weapon_hg_antidote") then
        local wep = activator:Give("weapon_hg_antidote")
        if IsValid(wep) then
            wep.ToxicologyContaminatedDose = self.ToxicologyContaminatedDose
            wep.poisoned2 = self.poisoned2
            activator:EmitSound("items/ammo_pickup.wav", 60, 105)
            self:Remove()
            return
        end
    end

    local target = ResolveUseTarget(activator)
    if not Toxicology or not Toxicology.ApplyAntidote then return end

    -- Handle traitor contamination if someone poisoned the antidote itself
    if (self.ToxicologyContaminatedDose or 0) > 0 then
        Toxicology.AddToxin(target, self.ToxicologyContaminatedDose, self.ToxicologyContaminatedType or "neurotoxin", self.ToxicologyContaminator)
    else
        local reduction = math.Rand(Toxicology.Config.AntidoteMinReduction, Toxicology.Config.AntidoteMaxReduction)
        Toxicology.ApplyAntidote(target, reduction, Toxicology.Config.AntidoteDuration)
    end

    local snd = (Toxicology.PickSound and Toxicology.PickSound({ "snd_jack_hmcd_needleprick.wav" }, { "items/medshot4.wav" })) or "items/medshot4.wav"
    local charEnt = Toxicology.GetCharacterEntity(target)
    if IsValid(charEnt) then
        charEnt:EmitSound(snd, 68, math.random(96, 104))
    end

    self:Remove()
end
