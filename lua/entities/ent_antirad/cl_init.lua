--[[==========================================================================
    Z-City / Homigrad Toxicology — Potassium Iodide / Anti-Rad Tablets
    File: lua/entities/ent_antirad/cl_init.lua
==========================================================================]]--

include("shared.lua")

function ENT:Draw()
    self:DrawModel()

    local ply = LocalPlayer()
    if not IsValid(ply) then return end
    if ply:EyePos():DistToSqr(self:GetPos()) > (110 * 110) then return end

    local tr = ply:GetEyeTrace()
    if tr.Entity ~= self then return end

    local pos = self:WorldSpaceCenter() + Vector(0, 0, 10)
    local ang = Angle(0, ply:EyeAngles().y - 90, 90)

    cam.Start3D2D(pos, ang, 0.08)
        draw.SimpleTextOutlined(
            "ANTI-RAD (KI) [E]",
            "DermaDefaultBold",
            0, 0,
            Color(245, 225, 130, 240),
            TEXT_ALIGN_CENTER,
            TEXT_ALIGN_CENTER,
            1,
            Color(15, 12, 8, 210)
        )
    cam.End3D2D()
end
