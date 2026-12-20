--[[==========================================================================
    Z-City / Homigrad Toxicology — Belt-Clipped Geiger-Muller Dosimeter
    File: lua/entities/ent_geiger_counter/init.lua
==========================================================================]]--

AddCSLuaFile("cl_init.lua")
AddCSLuaFile("shared.lua")
include("shared.lua")

local GEIGER_MODELS = {
    "models/Items/battery.mdl",
    "models/props_lab/reciever01d.mdl",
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
    local mdl = (Toxicology and Toxicology.SelectModel and Toxicology.SelectModel(GEIGER_MODELS)) or "models/Items/battery.mdl"
    self:SetModel(mdl)
    self:SetColor(Color(225, 195, 75))
    self:PhysicsInit(SOLID_VPHYSICS)
    self:SetMoveType(MOVETYPE_VPHYSICS)
    self:SetSolid(SOLID_VPHYSICS)
    self:SetCollisionGroup(COLLISION_GROUP_WEAPON)
    self:SetUseType(SIMPLE_USE)

    local phys = self:GetPhysicsObject()
    if IsValid(phys) then
        phys:SetMass(3)
        phys:Wake()
    end
end

function ENT:Use(activator)
    if not IsValid(activator) or not activator:IsPlayer() or not activator:Alive() then return end

    if activator:GetNWBool("Toxicology_HasGeiger", false) then
        if Toxicology and Toxicology.Bridge and Toxicology.Bridge.Notify then
            Toxicology.Bridge.Notify(activator, "I already have a Geiger counter clipped to my belt.", 5, "geiger_dup")
        end
        return
    end

    activator:SetNWBool("Toxicology_HasGeiger", true)
    activator:EmitSound("player/geiger2.wav", 65, 100)
    activator:EmitSound("items/battery_pickup.wav", 62, 108)

    if Toxicology and Toxicology.Bridge and Toxicology.Bridge.Notify then
        Toxicology.Bridge.Notify(activator, "Clipped Geiger-Muller dosimeter onto belt.", 6, "geiger_equip", Color(235, 220, 120))
    end

    self:Remove()
end
