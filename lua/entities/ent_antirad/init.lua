--[[==========================================================================
    Z-City / Homigrad Toxicology — Potassium Iodide / Anti-Rad Tablets
    File: lua/entities/ent_antirad/init.lua
==========================================================================]]--

AddCSLuaFile("cl_init.lua")
AddCSLuaFile("shared.lua")
include("shared.lua")

local ANTIRAD_MODELS = {
    "models/bloocobalt/l4d/items/w_eq_pills.mdl",
    "models/w_models/weapons/w_eq_painpills.mdl",
    "models/props_lab/jar01b.mdl",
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
    local mdl = (Toxicology and Toxicology.SelectModel and Toxicology.SelectModel(ANTIRAD_MODELS)) or "models/props_lab/jar01b.mdl"
    self:SetModel(mdl)
    self:SetColor(Color(235, 225, 130))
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

    -- Alt+E (WALK + USE): Pick up as handheld Z-City medicine SWEP
    if activator:KeyDown(IN_WALK) and weapons.GetStored("weapon_hg_antirad") and not activator:HasWeapon("weapon_hg_antirad") then
        local wep = activator:Give("weapon_hg_antirad")
        if IsValid(wep) then
            wep.ToxicologyContaminatedDose = self.ToxicologyContaminatedDose
            wep.poisoned2 = self.poisoned2
            activator:EmitSound("items/ammo_pickup.wav", 60, 105)
            self:Remove()
            return
        end
    end

    local target = ResolveUseTarget(activator)
    if not Toxicology or not Toxicology.ApplyAntiRad then return end

    if (self.ToxicologyContaminatedDose or 0) > 0 then
        Toxicology.AddToxin(target, self.ToxicologyContaminatedDose, self.ToxicologyContaminatedType or "neurotoxin", self.ToxicologyContaminator)
    else
        Toxicology.ApplyAntiRad(
            target,
            Toxicology.Config.AntiRadReduction,
            Toxicology.Config.AntiRadDuration,
            Toxicology.Config.AntiRadShieldDuration
        )
    end

    local snd = (Toxicology.PickSound and Toxicology.PickSound({ "snd_jack_hmcd_pillsuse.wav" }, { "items/smallmedkit1.wav" })) or "items/smallmedkit1.wav"
    local charEnt = Toxicology.GetCharacterEntity(target)
    if IsValid(charEnt) then
        charEnt:EmitSound(snd, 65, math.random(98, 106))
    end

    self:Remove()
end
