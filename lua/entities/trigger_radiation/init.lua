--[[==========================================================================
    Z-City / Homigrad Toxicology — Hammer Brush Radiation Volume
    File: lua/entities/trigger_radiation/init.lua
    Entity: trigger_radiation (Brush Entity)

    Hammer KeyValues:
      - rad_rate / radiation / rads / damage : Rads (mSv) per second (default 15)
      - StartDisabled                        : 0 or 1

    Hammer Inputs:
      - Enable / Disable / Toggle
      - SetRadiationRate <float>
==========================================================================]]--

ENT.Type = "brush"
ENT.Base = "base_brush"

function ENT:Initialize()
    self:SetSolid(SOLID_BSP)
    self:SetTrigger(true)
    self.RadRate = self.RadRate or 15.0
    self.Disabled = self.Disabled or false
end

function ENT:KeyValue(key, value)
    local k = string.lower(key)
    if k == "rad_rate" or k == "radiation" or k == "rads" or k == "damage" or k == "dmg" then
        self.RadRate = math.max(tonumber(value) or 15.0, 0)
    elseif k == "startdisabled" then
        self.Disabled = (tonumber(value) == 1) or (value == "true")
    end
end

function ENT:AcceptInput(name, activator, caller, data)
    local inputName = string.lower(name or "")
    if inputName == "enable" then
        self.Disabled = false
        return true
    elseif inputName == "disable" then
        self.Disabled = true
        return true
    elseif inputName == "toggle" then
        self.Disabled = not self.Disabled
        return true
    elseif inputName == "setradiationrate" then
        self.RadRate = math.max(tonumber(data) or self.RadRate, 0)
        return true
    end
    return false
end

local function ResolveBrushPlayer(ent)
    if not IsValid(ent) then return nil end
    if ent:IsPlayer() then return ent end
    if ent:IsRagdoll() and istable(hg) and isfunction(hg.RagdollOwner) then
        local owner = hg.RagdollOwner(ent)
        if IsValid(owner) and owner:IsPlayer() then
            return owner
        end
    end
    return nil
end

function ENT:Touch(ent)
    if self.Disabled or (self.RadRate or 0) <= 0 then return end
    local ply = ResolveBrushPlayer(ent)
    if not IsValid(ply) or not ply:Alive() then return end

    ply._toxBrushRadRate = math.max(ply._toxBrushRadRate or 0, self.RadRate)
end

function ENT:StartTouch(ent)
    self:Touch(ent)
end
