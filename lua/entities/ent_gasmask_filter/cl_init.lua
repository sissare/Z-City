--[[==========================================================================
    Z-City / Homigrad Toxicology — Replacement CBRN Gas Mask Filter Canister
    File: lua/entities/ent_gasmask_filter/cl_init.lua
==========================================================================]]--

include("shared.lua")

function ENT:Draw()
    self:DrawModel()

    local ply = LocalPlayer()
    if not IsValid(ply) then return end
    if ply:EyePos():DistToSqr(self:GetPos()) > (110 * 110) then return end

    local tr = ply:GetEyeTrace()
    if tr.Entity ~= self then return end

    local pos = self:WorldSpaceCenter() + Vector(0, 0, 9)
    local ang = Angle(0, ply:EyeAngles().y - 90, 90)

    cam.Start3D2D(pos, ang, 0.08)
        draw.SimpleTextOutlined(
            "MASK FILTER [E]",
            "DermaDefaultBold",
            0, 0,
            Color(165, 225, 165, 240),
            TEXT_ALIGN_CENTER,
            TEXT_ALIGN_CENTER,
            1,
            Color(10, 14, 10, 210)
        )
    cam.End3D2D()
end
