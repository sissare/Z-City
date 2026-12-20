--[[==========================================================================
    Z-City / Homigrad Toxicology — Replacement CBRN Gas Mask Filter Canister
    File: lua/entities/ent_gasmask_filter/init.lua
==========================================================================]]--

AddCSLuaFile("cl_init.lua")
AddCSLuaFile("shared.lua")
include("shared.lua")

local FILTER_MODELS = {
    "models/props_junk/PopCan01a.mdl",
    "models/Items/battery.mdl",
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
    local mdl = (Toxicology and Toxicology.SelectModel and Toxicology.SelectModel(FILTER_MODELS)) or "models/props_junk/PopCan01a.mdl"
    self:SetModel(mdl)
    self:SetColor(Color(85, 105, 85))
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

function ENT:Use(activator)
    if not IsValid(activator) or not activator:IsPlayer() or not activator:Alive() then return end
    if not Toxicology then return end

    if not Toxicology.IsWearingGasMask(activator) then
        if Toxicology.Bridge and Toxicology.Bridge.Notify then
            Toxicology.Bridge.Notify(activator, "I need to be wearing a gas mask to attach this filter canister.", 5, "filter_nomask")
        end
        return
    end

    local st = Toxicology.GetState(activator)
    if (st.FilterIntegrity or 100) >= 99.5 then
        if Toxicology.Bridge and Toxicology.Bridge.Notify then
            Toxicology.Bridge.Notify(activator, "My current gas mask filter is already fresh.", 5, "filter_full")
        end
        return
    end

    st.FilterIntegrity = 100
    Toxicology.SyncPlayer(activator, true)
    activator:EmitSound("items/ammopickup.wav", 65, 92)

    if Toxicology.Bridge and Toxicology.Bridge.Notify then
        Toxicology.Bridge.Notify(activator, "Screwed on a fresh CBRN filter canister (100%).", 6, "filter_replaced", Color(145, 235, 155))
    end

    self:Remove()
end
